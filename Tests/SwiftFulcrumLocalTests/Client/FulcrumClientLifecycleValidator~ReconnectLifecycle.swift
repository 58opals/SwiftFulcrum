// FulcrumClientLifecycleValidator~ReconnectLifecycle.swift

import Foundation
import Testing
import SwiftFulcrumTestSupport
@testable import SwiftFulcrum

extension FulcrumClientLifecycleValidator {
    @Test("reconnect cleanup allows immediate same-key resubscribe", .timeLimit(.minutes(1)))
    func reconnectCleanupAllowsImmediateSameKeyResubscribe() async throws {
        let (fulcrum, transport) = try await makeStartedFulcrum()
        let subscribeMethod = SwiftFulcrum.RPC.Method.blockchain(.headers(.subscribe))

        let initialSubscribeTask = Task<HeadersSubscription, Swift.Error> {
            try await fulcrum.subscribe(method: subscribeMethod, options: .init(timeout: .seconds(30)))
        }

        let initialSubscribeRequest = try await decodeRequestObject(
            transport.dequeueOutgoing(method: subscribeMethod.path)
        )
        let initialSubscribeIdentifier = try extractRequestIdentifier(from: initialSubscribeRequest)
        let initialSubscribePayload = try TransportTestActor.encodeResponsePayload(
            identifier: initialSubscribeIdentifier,
            result: ["height": 940_000, "hex": String(repeating: "f", count: 160)]
        )
        await transport.enqueueIncoming(.data(initialSubscribePayload))

        let initialSubscription = try await initialSubscribeTask.value
        let updates = initialSubscription.updates
        let baselineSubscribeCount = try await countSentMethodOccurrences(subscribeMethod.path, transport: transport)

        await transport.enqueueLifecycleEvent(.disconnected(code: .goingAway, reason: "same-key reconnect test"))
        try await transport.reconnect(with: nil)
        await transport.configureConnectionState(.connected)
        await transport.enqueueLifecycleEvent(.connected(isReconnect: true))

        let versionReply = try await transport.prepareVersionReply()
        #expect(await transport.outgoingQueue.isEmpty, "Restore must wait for the version reply")
        await transport.enqueueIncoming(versionReply)
        try await transport.completeFeatureDiscovery()

        let reconnectResubscribeRequest = try await decodeRequestObject(
            transport.dequeueOutgoing(method: subscribeMethod.path)
        )
        let subscribeCount = try await countSentMethodOccurrences(subscribeMethod.path, transport: transport)
        #expect(subscribeCount == baselineSubscribeCount + 1)
        let reconnectResubscribeIdentifier = try extractRequestIdentifier(from: reconnectResubscribeRequest)
        let reconnectResubscribePayload = try TransportTestActor.encodeResponsePayload(
            identifier: reconnectResubscribeIdentifier,
            result: ["height": 940_000, "hex": String(repeating: "f", count: 160)]
        )
        await transport.enqueueIncoming(.data(reconnectResubscribePayload))

        await initialSubscription.cancel()
        #expect(await NetworkTestClient.detectStreamTermination(updates, within: .seconds(5)))

        let didClearInitialSubscription = await waitUntil(timeout: .seconds(5)) {
            await fulcrum.makeActiveSubscriptionStates().isEmpty
        }
        #expect(didClearInitialSubscription)

        let postReconnectSubscribeCount = try await countSentMethodOccurrences(subscribeMethod.path, transport: transport)
        let replacementSubscribeTask = Task<HeadersSubscription, Swift.Error> {
            try await fulcrum.subscribe(method: subscribeMethod, options: .init(timeout: .seconds(30)))
        }

        let replacementSubscribeRequest = try await decodeRequestObject(
            transport.dequeueOutgoing(method: subscribeMethod.path)
        )
        let replacementCount = try await countSentMethodOccurrences(subscribeMethod.path, transport: transport)
        try #require(replacementCount == postReconnectSubscribeCount + 1)
        let replacementSubscribeIdentifier = try extractRequestIdentifier(from: replacementSubscribeRequest)
        let replacementSubscribePayload = try TransportTestActor.encodeResponsePayload(
            identifier: replacementSubscribeIdentifier,
            result: ["height": 940_001, "hex": String(repeating: "1", count: 160)]
        )
        await transport.enqueueIncoming(.data(replacementSubscribePayload))

        let replacementSubscription = try await replacementSubscribeTask.value
        #expect(replacementSubscription.initial.height == 940_001)
        #expect(await fulcrum.makeActiveSubscriptionCount() == 1)

        await replacementSubscription.cancel()
        #expect(await NetworkTestClient.detectStreamTermination(replacementSubscription.updates, within: .seconds(5)))

        await fulcrum.stop()
    }
}
