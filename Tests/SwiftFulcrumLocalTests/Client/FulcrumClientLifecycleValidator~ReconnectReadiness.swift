// FulcrumClientLifecycleValidator~ReconnectReadiness.swift

import Foundation
import Testing
import SwiftFulcrumTestSupport
@testable import SwiftFulcrum

extension FulcrumClientLifecycleValidator {
    enum ReconnectTrigger: CaseIterable, Sendable {
        case manual
        case disconnectedRequest
        case automaticTransport
    }

    @Test("queued read completes while 80 subscriptions restore",
          .timeLimit(.minutes(1)), arguments: ReconnectTrigger.allCases)
    func foregroundReadDuringRestore(trigger: ReconnectTrigger) async throws {
        let (fulcrum, transport) = try await makeStartedFulcrum()
        let count = 80
        let acknowledgementDelay = Duration.milliseconds(100)
        let tipHex = String(repeating: "8", count: 160)
        let methodPath = "blockchain.scripthash.subscribe"
        let tipPath = "blockchain.headers.get_tip"
        var subscriptions: [SwiftFulcrum.Client.Subscription<
            SwiftFulcrum.Response.Blockchain.ScriptHash.Subscribe,
            SwiftFulcrum.Response.Blockchain.ScriptHash.SubscribeNotification
        >] = []
        for index in 0..<count {
            let hash = String(repeating: "0", count: 62) + String(format: "%02x", index)
            let task = Task {
                try await fulcrum.subscribe(SwiftFulcrum.API.blockchain.scriptHash.subscribe(scriptHash: hash),
                    options: .init(timeout: .seconds(5)))
            }
            let request = try await decodeRequestObject(await transport.dequeueOutgoing())
            try await transport.enqueueIncoming(.data(TransportTestActor.encodeResponsePayload(
                identifier: extractRequestIdentifier(from: request), result: NSNull()
            )))
            subscriptions.append(try await task.value)
        }
        #expect(await fulcrum.makeActiveSubscriptionCount() == count)

        let network = await fulcrum.client
        let first = await transport.sentMessages.count
        let reconnect: Task<Void, Swift.Error>?
        switch trigger {
        case .manual:
            // Hold the old session in place while the manual reconnect starts.
            await transport.pauseEndpointRead()
            reconnect = Task { try await fulcrum.reconnect() }
            try #require(await waitUntil(timeout: .seconds(2)) {
                await transport.makePendingEndpointReadCount() == 1
            })
        case .disconnectedRequest:
            await transport.enqueueLifecycleEvent(.disconnected(code: .goingAway, reason: nil))
            reconnect = nil
        case .automaticTransport:
            await transport.pauseNextConnectionStateRead()
            try await transport.reconnect(with: nil)
            try #require(await waitUntil(timeout: .seconds(2)) {
                await transport.makePendingConnectionStateReadCount() == 1
            })
            reconnect = nil
        }

        let clock = ContinuousClock()
        let start = clock.now
        let read = Task {
            let tip = try await fulcrum.request(SwiftFulcrum.API.blockchain.headers.tip,
                options: .init(timeout: .seconds(5)))
            return (tip, clock.now)
        }

        let sentBeforeVersion = await waitUntil(timeout: .milliseconds(50), pollingInterval: .milliseconds(5)) {
            (try? await countSentMethodOccurrences(tipPath, transport: transport)) != 0
        }
        #expect(!sentBeforeVersion)
        if trigger == .manual { await transport.resumePendingEndpointReads() }
        if trigger == .automaticTransport { await transport.configureConnectionState(.connected) }
        let version = try await decodeRequestObject(transport.dequeueOutgoing(method: "server.version"))
        if trigger == .automaticTransport {
            await transport.resumePendingConnectionStateReads()
            await transport.enqueueLifecycleEvent(.connected(isReconnect: true))
        } else {
            await transport.configureConnectionState(.connected)
        }
        try await transport.enqueueIncoming(.data(TransportTestActor.encodeResponsePayload(
            identifier: extractRequestIdentifier(from: version), result: ["Test server", "1.5.3"]
        )))

        let limit = start + .seconds(15)
        var cursor = first
        var pending: [(id: String, replyAt: ContinuousClock.Instant)] = []
        var restored = Set<String>()
        var acknowledged = 0
        var lastAcknowledgement: ContinuousClock.Instant?
        var peak = 0
        var readSent: ContinuousClock.Instant?
        var readID: String?
        while acknowledged < count, clock.now < limit {
            let sent = await transport.sentMessages
            for message in sent.dropFirst(cursor) {
                let request = try await decodeRequestObject(message)
                let id = try extractRequestIdentifier(from: request)
                switch request["method"] as? String {
                case methodPath:
                    let hash = try #require((request["params"] as? [String])?.first)
                    #expect(restored.insert(hash).inserted)
                    pending.append((id, clock.now + acknowledgementDelay))
                    peak = max(peak, pending.count)
                case tipPath:
                    #expect(readSent == nil)
                    readSent = clock.now
                    readID = id
                case "server.features":
                    try await transport.enqueueIncoming(.data(TransportTestActor.encodeErrorPayload(
                        identifier: id, code: -32601, message: "Method not found"
                    )))
                case "server.version":
                    break
                default:
                    Issue.record("Unexpected request during recovery")
                }
            }
            cursor = sent.count
            if let id = readID, !pending.isEmpty {
                #expect(await network.recoveryObservation.state == .recovering)
                try await transport.enqueueIncoming(.data(TransportTestActor.encodeResponsePayload(
                    identifier: id, result: ["height": 935_001, "hex": tipHex]
                )))
                readID = nil
            }
            let replyCutoff = clock.now
            for item in pending where item.replyAt <= replyCutoff {
                try await transport.enqueueIncoming(.data(TransportTestActor.encodeResponsePayload(
                    identifier: item.id, result: NSNull()
                )))
                acknowledged += 1
                lastAcknowledgement = clock.now
            }
            pending.removeAll { $0.replyAt <= replyCutoff }
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(acknowledged == count)
        try await reconnect?.value
        try #require(await waitUntil(timeout: .seconds(2), pollingInterval: .milliseconds(2)) {
            await network.recoveryObservation.state == .ready
        })
        #expect((2...4).contains(peak))
        let (tip, completed) = try await read.value
        #expect(try #require(readSent) <= completed)
        #expect(tip.height == 935_001)
        #expect(completed < (try #require(lastAcknowledgement)))
        #expect(start.duration(to: completed) < .seconds(5))
        await fulcrum.stop()
        withExtendedLifetime(subscriptions) {}
    }

    @Test("request waits for automatic reconnect recovery", .timeLimit(.minutes(1)))
    func requestWaitsForAutomaticReconnectRecovery() async throws {
        let (fulcrum, transport) = try await makeStartedFulcrum()
        let requestMethod = SwiftFulcrum.RPC.Method.blockchain(.headers(.getTip))

        try await transport.reconnect(with: nil)

        let requestTask = Task {
            try await fulcrum.request(
                method: requestMethod,
                responseType: SwiftFulcrum.Response.Blockchain.Headers.Tip.self,
                options: .init(timeout: .seconds(30))
            )
        }

        let didSendRequestEarly = await waitUntil(timeout: .milliseconds(150)) {
            let requestCount = (try? await countSentMethodOccurrences(
                requestMethod.path,
                transport: transport
            )) ?? 0
            return requestCount > 0
        }
        #expect(didSendRequestEarly == false)

        guard !didSendRequestEarly else {
            requestTask.cancel()
            await fulcrum.stop()
            return
        }

        await transport.enqueueLifecycleEvent(.connected(isReconnect: true))

        let versionRequest = try await decodeRequestObject(await transport.dequeueOutgoing())
        #expect(versionRequest["method"] as? String == "server.version")
        let versionIdentifier = try extractRequestIdentifier(from: versionRequest)
        let versionPayload = try TransportTestActor.encodeResponsePayload(
            identifier: versionIdentifier,
            result: ["SwiftFulcrum.Client 2.0", "1.5.3"]
        )
        await transport.enqueueIncoming(.data(versionPayload))

        let featuresRequest = try await decodeRequestObject(try await transport.dequeueOutgoing(method: "server.features"))
        #expect(featuresRequest["method"] as? String == "server.features")
        let featuresIdentifier = try extractRequestIdentifier(from: featuresRequest)
        let featuresPayload = try TransportTestActor.encodeResponsePayload(
            identifier: featuresIdentifier,
            result: [
                "genesis_hash": String(repeating: "0", count: 64),
                "hash_function": "sha256",
                "server_version": "SwiftFulcrum.Client 2.0",
                "protocol_max": "1.6.0",
                "protocol_min": "1.4.0"
            ]
        )
        await transport.enqueueIncoming(.data(featuresPayload))

        let request = try await dequeueNextRequestObject(
            matching: requestMethod.path,
            transport: transport
        )
        let requestIdentifier = try extractRequestIdentifier(from: request)
        let requestPayload = try TransportTestActor.encodeResponsePayload(
            identifier: requestIdentifier,
            result: ["height": 936_001, "hex": String(repeating: "9", count: 160)]
        )
        await transport.enqueueIncoming(.data(requestPayload))

        let result = try await requestTask.value
        #expect(result.height == 936_001)
        #expect(result.hex == String(repeating: "9", count: 160))

        await fulcrum.stop()
    }

}
