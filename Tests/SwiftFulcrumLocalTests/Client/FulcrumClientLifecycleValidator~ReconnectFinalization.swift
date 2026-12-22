// FulcrumClientLifecycleValidator~ReconnectFinalization.swift

import Foundation
import Testing
import SwiftFulcrumTestSupport
@testable import SwiftFulcrum

extension FulcrumClientLifecycleValidator {
    @Test(
        "manual reconnect recovers success arriving during final state recording",
        .timeLimit(.minutes(1))
    )
    func recoverReconnectSuccessDuringManualFinalization() async throws {
        let (fulcrum, transport) = try await makeStartedFulcrum()
        let networkClient = await fulcrum.client
        let subscription = try await makeActiveHeadersSubscription(on: fulcrum, transport: transport)
        let reconnectTask = Task { try await fulcrum.reconnect() }
        try await transport.completeProtocolNegotiation()
        let firstRestore = try await decodeRequestObject(await transport.dequeueOutgoing())

        await transport.pauseEndpointRead(continuously: true)
        try await acknowledgeRestore(firstRestore, on: transport)

        var didPauseFinalStateRecording = await waitUntil(
            timeout: .seconds(2)
        ) {
            await transport.makePendingEndpointReadCount() > 0
        }
        try #require(didPauseFinalStateRecording)

        let firstReconnectSuccessCount = await transport.reconnectSuccesses
        while await networkClient.recoveredReconnectSuccessCount
                != firstReconnectSuccessCount {
            await transport.resumePendingEndpointReads(pausingNextRead: true)
            didPauseFinalStateRecording = await waitUntil(
                timeout: .seconds(2)
            ) {
                await transport.makePendingEndpointReadCount() > 0
            }
            try #require(didPauseFinalStateRecording)
        }
        try #require(await networkClient.reconnectTask != nil)

        try await transport.reconnect(with: nil)
        await transport.configureConnectionState(.connected)
        let secondReconnectSuccessCount = await transport.reconnectSuccesses
        let observeSecondReconnect = Task { await networkClient.handleSuccessfulTransportReconnect() }
        let didRegisterSecondReconnect = await waitUntil(timeout: .seconds(2)) {
            await networkClient.pendingManualReconnectRecoverySuccessCount == secondReconnectSuccessCount
        }
        let tipMethod = "blockchain.headers.get_tip"
        let read = Task {
            try await fulcrum.request(SwiftFulcrum.API.blockchain.headers.tip,
                options: .init(timeout: .seconds(2)))
        }
        let sentBeforeSecondVersion = await waitUntil(timeout: .milliseconds(50)) {
            ((try? await countSentMethodOccurrences(tipMethod, transport: transport)) ?? 0) > 0
        }
        #expect(!sentBeforeSecondVersion)
        await transport.resumePendingEndpointReads()
        #expect(didRegisterSecondReconnect)
        await observeSecondReconnect.value
        try await transport.completeProtocolNegotiation()
        let nextRestore = try await decodeRequestObject(transport.dequeueOutgoing(method: "blockchain.headers.subscribe"))
        let tipRequest = try await decodeRequestObject(transport.dequeueOutgoing(method: tipMethod))
        try await transport.enqueueIncoming(.data(TransportTestActor.encodeResponsePayload(
            identifier: extractRequestIdentifier(from: tipRequest),
            result: ["height": 935_001, "hex": String(repeating: "2", count: 160)]
        )))
        #expect(try await read.value.height == 935_001)
        try await acknowledgeRestore(nextRestore, on: transport)
        try await reconnectTask.value

        #expect(
            await networkClient.recoveredReconnectSuccessCount
                == secondReconnectSuccessCount
        )
        #expect(
            await networkClient.pendingManualReconnectRecoverySuccessCount
                == nil
        )
        await subscription.cancel()
        await fulcrum.stop()
    }

    private func acknowledgeRestore(_ request: [String: Any], on transport: TransportTestActor) async throws {
        #expect(request["method"] as? String == "blockchain.headers.subscribe")
        try await transport.enqueueIncoming(.data(TransportTestActor.encodeResponsePayload(
            identifier: extractRequestIdentifier(from: request),
            result: ["height": 935_000, "hex": String(repeating: "1", count: 160)]
        )))
    }
}
