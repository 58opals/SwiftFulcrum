// ClientProtocolNegotiationValidator.swift

import Foundation
import Testing
import SwiftFulcrumTestSupport
@testable import SwiftFulcrum

@Suite(.tags(.local))
struct ClientProtocolNegotiationValidator {
    @Test("silent required version releases shared startup waiters with heartbeat disabled",
          .timeLimit(.minutes(1)))
    func silentVersionTimesOut() async throws {
        let transport = TransportTestActor()
        let network = FulcrumNetworkClient(transport: transport, heartbeatInterval: .zero,
            protocolNegotiation: .init())
        let client = await SwiftFulcrum.Client(client: network)
        let first = Task { try await client.start() }
        let request = try TransportTestActor.decodeJSONObject(from: await transport.dequeueOutgoing())
        #expect(request["method"] as? String == "server.version")
        let second = Task { try await client.start() }
        let watchdog = Task {
            try await Task.sleep(for: .seconds(7))
            first.cancel()
            second.cancel()
        }
        defer { watchdog.cancel() }
        for waiter in [first, second] {
            do {
                try await waiter.value
                Issue.record("Startup succeeded without a version response")
            } catch {
                guard case .client(.timeout) = error as? SwiftFulcrum.Client.Error else {
                    Issue.record("Expected negotiation timeout, got \(error)")
                    continue
                }
            }
        }
        #expect(await transport.connectionState == .disconnected)
        #expect(await transport.sentMessages.count == 1)
        #expect(await client.makeInflightUnaryCallCount() == 0)
        await client.stop()
    }

    @Test("silent optional features do not block the first read with heartbeat disabled",
          .timeLimit(.minutes(1)))
    func silentFeaturesAllowRead() async throws {
        let transport = TransportTestActor()
        let network = FulcrumNetworkClient(transport: transport, heartbeatInterval: .zero,
            protocolNegotiation: .init())
        let client = await SwiftFulcrum.Client(client: network)
        let read = Task {
            try await client.request(SwiftFulcrum.API.blockchain.headers.tip,
                options: .init(timeout: .seconds(1)))
        }
        let version = try TransportTestActor.decodeJSONObject(from: await transport.dequeueOutgoing())
        #expect(version["method"] as? String == "server.version")
        try await transport.enqueueIncoming(.data(TransportTestActor.encodeResponsePayload(
            identifier: try #require(version["id"] as? String), result: ["Test server", "1.5.3"]
        )))
        _ = try await transport.dequeueOutgoing(method: "server.features")
        let clock = ContinuousClock()
        let started = clock.now
        var didSendRead = false
        while clock.now < started + .seconds(1) {
            let messages = try await transport.sentMessages.map(TransportTestActor.decodeJSONObject)
            if let tip = messages.first(where: { $0["method"] as? String == "blockchain.headers.get_tip" }) {
                try await transport.enqueueIncoming(.data(TransportTestActor.encodeResponsePayload(
                    identifier: try #require(tip["id"] as? String),
                    result: ["height": 42, "hex": String(repeating: "1", count: 160)]
                )))
                didSendRead = true
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(didSendRead)
        #expect(try await read.value.height == 42)
        await client.stop()
    }

    @Test("FulcrumNetworkClient rejects negotiated protocol outside supported range", .timeLimit(.minutes(1)))
    func rejectNegotiatedProtocolOutsideSupportedRange() async throws {
        let minimum = try #require(SwiftFulcrum.ProtocolVersion(string: "1.6"))
        let maximum = try #require(SwiftFulcrum.ProtocolVersion(string: "1.6"))

        let transport = TransportTestActor()
        let negotiation = try SwiftFulcrum.Client.Configuration.ProtocolNegotiation(
            minimumVersion: minimum,
            maximumVersion: maximum
        )
        let client = FulcrumNetworkClient(transport: transport, protocolNegotiation: negotiation)

        let startTask = Task { try await client.start() }

        let versionRequest = await transport.dequeueOutgoing()
        let requestObject = try TransportTestActor.decodeJSONObject(from: versionRequest)
        guard let identifier = requestObject["id"] as? String else {
            Issue.record("Version request is missing an identifier")
            startTask.cancel()
            return
        }

        let unsupportedVersion = ["ElectrumX", "1.0"]
        let payload = try TransportTestActor.encodeResponsePayload(
            identifier: identifier,
            result: unsupportedVersion
        )
        await transport.enqueueIncoming(.data(payload))

        await #expect(throws: SwiftFulcrum.ProtocolVersion.Range.Error.unsupportedVersionRange) {
            try await startTask.value
        }
        #expect(await transport.connectionState == .disconnected)

        await client.stop()
    }
}
