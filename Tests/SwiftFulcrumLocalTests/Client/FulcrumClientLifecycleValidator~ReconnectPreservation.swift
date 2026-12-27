// FulcrumClientLifecycleValidator~ReconnectPreservation.swift

import Foundation
import Testing
import SwiftFulcrumTestSupport
@testable import SwiftFulcrum

extension FulcrumClientLifecycleValidator {
    @Test("transport reconnect preserves active subscriptions and updates", .timeLimit(.minutes(1)))
    func transportReconnectPreservesActiveSubscriptionsAndUpdates() async throws {
        let (fulcrum, transport) = try await makeStartedFulcrum()
        let subscribeMethod = SwiftFulcrum.RPC.Method.blockchain(.headers(.subscribe))

        let subscribeTask = Task<HeadersSubscription, Swift.Error> {
            try await fulcrum.subscribe(
                method: subscribeMethod,
                options: .init(timeout: .seconds(30))
            )
        }

        let subscribeRequest = try await decodeRequestObject(
            transport.dequeueOutgoing(method: subscribeMethod.path)
        )
        let subscribeIdentifier = try extractRequestIdentifier(from: subscribeRequest)
        let subscribePayload = try TransportTestActor.encodeResponsePayload(
            identifier: subscribeIdentifier,
            result: ["height": 930_000, "hex": String(repeating: "f", count: 160)]
        )
        await transport.enqueueIncoming(.data(subscribePayload))

        let subscription = try await subscribeTask.value
        #expect(subscription.initial.height == 930_000)
        let updates = subscription.updates

        let baselineSubscribeCount = try await countSentMethodOccurrences(
            subscribeMethod.path,
            transport: transport
        )

        await transport.enqueueLifecycleEvent(.disconnected(code: .goingAway, reason: "transport reconnect test"))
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
            result: ["height": 930_000, "hex": String(repeating: "f", count: 160)]
        )
        await transport.enqueueIncoming(.data(reconnectResubscribePayload))
        #expect(await fulcrum.makeActiveSubscriptionCount() == 1)
        var iterator = updates.makeAsyncIterator()
        let restoredUpdate = try await iterator.next()
        #expect(restoredUpdate?.blocks.first?.height == 930_000)

        let notificationPayload = try TransportTestActor.encodeSubscriptionNotification(
            method: subscribeMethod.path,
            parameters: [[
                "height": 930_001,
                "hex": String(repeating: "1", count: 160)
            ]]
        )
        await transport.enqueueIncoming(.data(notificationPayload))

        let update = try await iterator.next()
        #expect(update?.blocks.first?.height == 930_001)

        await subscription.cancel()
        #expect(await NetworkTestClient.detectStreamTermination(updates, within: .seconds(5)))
        await fulcrum.stop()
    }
}
