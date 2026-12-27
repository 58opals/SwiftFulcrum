// FulcrumClientLifecycleValidator~ReconnectCancellation.swift

import Foundation
import Testing
import SwiftFulcrumTestSupport
@testable import SwiftFulcrum

extension FulcrumClientLifecycleValidator {
    @Test("cancel during reconnect restore completes without restore response", .timeLimit(.minutes(1)))
    func cancelDuringReconnectRestoreCompletesWithoutRestoreResponse() async throws {
        let (fulcrum, transport) = try await makeStartedFulcrum()
        let subscribeMethod = SwiftFulcrum.RPC.Method.blockchain(.headers(.subscribe))

        let subscribeTask = Task<HeadersSubscription, Swift.Error> {
            try await fulcrum.subscribe(method: subscribeMethod, options: .init(timeout: .seconds(30)))
        }

        let subscribeRequest = try await decodeRequestObject(
            transport.dequeueOutgoing(method: subscribeMethod.path)
        )
        let subscribeIdentifier = try extractRequestIdentifier(from: subscribeRequest)
        let subscribePayload = try TransportTestActor.encodeResponsePayload(
            identifier: subscribeIdentifier,
            result: ["height": 920_000, "hex": String(repeating: "d", count: 160)]
        )
        await transport.enqueueIncoming(.data(subscribePayload))
        let subscription = try await subscribeTask.value
        let updates = subscription.updates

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

        _ = try await transport.dequeueOutgoing(method: subscribeMethod.path)

        let didFinishBeforeCancel = await waitUntil(timeout: .milliseconds(150)) {
            await reconnectCompletion.isCompleted
        }
        #expect(didFinishBeforeCancel == false)

        await subscription.cancel()

        let didReconnectFinish = await waitUntil(timeout: .seconds(2)) {
            await reconnectCompletion.isCompleted
        }
        #expect(didReconnectFinish)

        if didReconnectFinish {
            try await reconnectTask.value
        } else {
            reconnectTask.cancel()
        }

        let didClearSubscriptions = await waitUntil(timeout: .seconds(2)) {
            await fulcrum.makeActiveSubscriptionStates().isEmpty
        }
        #expect(didClearSubscriptions)
        #expect(await NetworkTestClient.detectStreamTermination(updates, within: .seconds(5)))

        await fulcrum.stop()
    }

    @Test("cancel during paused reconnect restore send does not emit a late request", .timeLimit(.minutes(1)))
    func cancelDuringPausedReconnectRestoreSendDoesNotEmitLateRequest() async throws {
        let (fulcrum, transport) = try await makeStartedFulcrum()
        let subscribeMethod = SwiftFulcrum.RPC.Method.blockchain(.headers(.subscribe))

        let subscribeTask = Task<HeadersSubscription, Swift.Error> {
            try await fulcrum.subscribe(method: subscribeMethod, options: .init(timeout: .seconds(30)))
        }

        let subscribeRequest = try await decodeRequestObject(
            transport.dequeueOutgoing(method: subscribeMethod.path)
        )
        let subscribeIdentifier = try extractRequestIdentifier(from: subscribeRequest)
        let subscribePayload = try TransportTestActor.encodeResponsePayload(
            identifier: subscribeIdentifier,
            result: ["height": 925_000, "hex": String(repeating: "e", count: 160)]
        )
        await transport.enqueueIncoming(.data(subscribePayload))
        let subscription = try await subscribeTask.value
        let updates = subscription.updates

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
        let baselineOutgoingCount = await transport.sentMessages.count
        await transport.configureOutgoingSendPaused(true)
        await transport.enqueueIncoming(versionReply)

        // The restore and optional feature request can reach the paused transport in either order.
        let didPauseRestoreSend = await waitUntil(timeout: .seconds(2)) {
            await transport.makePendingOutgoingSendCount() == 2
        }
        #expect(didPauseRestoreSend)

        let didFinishBeforeCancel = await waitUntil(timeout: .milliseconds(150)) {
            await reconnectCompletion.isCompleted
        }
        #expect(didFinishBeforeCancel == false)
        #expect(await transport.sentMessages.count == baselineOutgoingCount)

        await subscription.cancel()

        let didClearSubscriptions = await waitUntil(timeout: .seconds(2)) {
            await fulcrum.makeActiveSubscriptionStates().isEmpty
        }
        #expect(didClearSubscriptions)
        #expect(await NetworkTestClient.detectStreamTermination(updates, within: .seconds(5)))

        await transport.configureOutgoingSendPaused(false)
        try await transport.completeFeatureDiscovery()

        let didReconnectFinish = await waitUntil(timeout: .seconds(2)) {
            await reconnectCompletion.isCompleted
        }
        #expect(didReconnectFinish)

        if didReconnectFinish {
            try await reconnectTask.value
        } else {
            reconnectTask.cancel()
        }

        try? await Task.sleep(for: .milliseconds(150))
        #expect(await transport.sentMessages.count == baselineOutgoingCount + 1)

        await fulcrum.stop()
    }

    @Test("subscription overflow during reconnect restore removes subscription", .timeLimit(.minutes(1)))
    func subscriptionOverflowDuringReconnectRestoreRemovesSubscription() async throws {
        let (fulcrum, transport) = try await makeStartedFulcrum()
        let networkClient = await fulcrum.client
        let subscribeMethod = SwiftFulcrum.RPC.Method.blockchain(.headers(.subscribe))
        let subscriptionKey = FulcrumNetworkClient.SubscriptionKey(methodPath: .headers, identifier: nil)

        let subscribeTask = Task<HeadersSubscription, Swift.Error> {
            try await fulcrum.subscribe(
                method: subscribeMethod,
                options: .init(timeout: .seconds(30), subscriptionBufferPolicy: .bounded(capacity: 1))
            )
        }

        let subscribeRequest = try await decodeRequestObject(
            transport.dequeueOutgoing(method: subscribeMethod.path)
        )
        let subscribeIdentifier = try extractRequestIdentifier(from: subscribeRequest)
        let subscribeRequestIdentifier = try #require(UUID(uuidString: subscribeIdentifier))
        let subscribePayload = try TransportTestActor.encodeResponsePayload(
            identifier: subscribeIdentifier,
            result: ["height": 926_000, "hex": String(repeating: "f", count: 160)]
        )
        await transport.enqueueIncoming(.data(subscribePayload))
        let subscription = try await subscribeTask.value
        let updates = subscription.updates

        let restoreRequestIdentifier = UUID()
        await networkClient.recordSubscriptionSetupRequestIdentifier(
            restoreRequestIdentifier,
            for: subscriptionKey
        )
        let expectedOverflowError = SwiftFulcrum.Client.Error.client(
            .subscriptionUpdateBufferOverflow(1)
        )
        let didRemove = await networkClient.cleanUpSubscriptionSetup(
            for: subscriptionKey,
            requestIdentifier: subscribeRequestIdentifier,
            reason: .overflow(expectedOverflowError),
            scope: .currentSetupThenActiveRequest
        )

        #expect(didRemove)

        let overflowError = try #require(
            await waitForStreamTerminalError(updates, within: .seconds(5)) as? SwiftFulcrum.Client.Error
        )
        #expect(overflowError == expectedOverflowError)

        let didClearSubscriptions = await waitUntil(timeout: .seconds(2)) {
            await fulcrum.makeActiveSubscriptionStates().isEmpty
        }
        #expect(didClearSubscriptions)

        await fulcrum.stop()
    }
}
