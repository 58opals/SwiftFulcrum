// FulcrumClientLifecycleValidator~ReconnectResubscribe.swift

import Foundation
import Testing
import SwiftFulcrumTestSupport
@testable import SwiftFulcrum

extension FulcrumClientLifecycleValidator {
    @Test("reconnect renegotiates and resubscribes even without reconnect lifecycle events", .timeLimit(.minutes(1)))
    func reconnectRenegotiatesAndResubscribesWithoutLifecycleEvents() async throws {
        let (fulcrum, transport) = try await makeStartedFulcrum()
        let subscribeMethod = SwiftFulcrum.RPC.Method.blockchain(.headers(.subscribe))

        var subscribeTask: Task<HeadersSubscription, Swift.Error>? = Task {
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
            result: ["height": 910_000, "hex": String(repeating: "c", count: 160)]
        )
        await transport.enqueueIncoming(.data(subscribePayload))
        let initialSubscription: HeadersSubscription
        do {
            guard let task = subscribeTask else {
                Issue.record("Subscribe task should exist while awaiting the initial response")
                await fulcrum.stop()
                return
            }
            initialSubscription = try await task.value
        }
        subscribeTask = nil
        let updates = initialSubscription.updates

        let baselineSubscribeCount = try await countSentMethodOccurrences(
            subscribeMethod.path,
            transport: transport
        )

        let reconnectCompletion = ReconnectCompletionState()
        let reconnectTask = Task {
            do {
                try await fulcrum.reconnect()
                await reconnectCompletion.markCompleted()
            } catch {
                await reconnectCompletion.markCompleted()
                throw error
            }
        }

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

        let didFinishBeforeAck = await waitUntil(timeout: .milliseconds(150)) {
            await reconnectCompletion.isCompleted
        }
        #expect(didFinishBeforeAck == false)

        let reconnectResubscribePayload = try TransportTestActor.encodeResponsePayload(
            identifier: reconnectResubscribeIdentifier,
            result: ["height": 910_000, "hex": String(repeating: "c", count: 160)]
        )
        await transport.enqueueIncoming(.data(reconnectResubscribePayload))

        try await reconnectTask.value
        #expect(await fulcrum.makeActiveSubscriptionCount() == 1)

        await initialSubscription.cancel()
        #expect(await NetworkTestClient.detectStreamTermination(updates, within: .seconds(5)))
        await fulcrum.stop()
    }
}
