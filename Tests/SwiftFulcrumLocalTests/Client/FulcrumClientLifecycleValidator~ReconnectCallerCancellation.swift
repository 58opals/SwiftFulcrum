// FulcrumClientLifecycleValidator~ReconnectCallerCancellation.swift

import Foundation
import Testing
import SwiftFulcrumTestSupport
@testable import SwiftFulcrum

extension FulcrumClientLifecycleValidator {
    @Test("cancelling one reconnect waiter preserves shared recovery", .timeLimit(.minutes(1)))
    func preserveSharedReconnectAfterCancellingOneWaiter() async throws {
        let (fulcrum, transport) = try await makeStartedFulcrum()
        let networkClient = await fulcrum.client
        await transport.configureOutgoingSendPaused(true)

        let firstReconnectTask = Task {
            try await fulcrum.reconnect()
        }
        let secondReconnectTask = Task {
            try await fulcrum.reconnect()
        }
        let didPauseNegotiation = await waitUntil(timeout: .seconds(2)) {
            await transport.makePendingOutgoingSendCount() == 1
        }
        #expect(didPauseNegotiation)
        let didRegisterBothWaiters = await waitUntil(timeout: .seconds(2)) {
            guard let generationIdentifier = await networkClient
                .reconnectTaskGenerationIdentifier else {
                return false
            }
            return await networkClient
                .reconnectTaskWaiterCountsByGeneration[generationIdentifier] == 2
        }
        #expect(didRegisterBothWaiters)

        firstReconnectTask.cancel()
        await #expect(throws: CancellationError.self) {
            try await firstReconnectTask.value
        }
        #expect(secondReconnectTask.isCancelled == false)

        await transport.configureOutgoingSendPaused(false)
        try await transport.completeProtocolNegotiation()
        try await secondReconnectTask.value

        #expect(await transport.makeReconnectAttempts() == 1)
        #expect(await fulcrum.isRunning)
        await fulcrum.stop()
    }

    @Test("caller cancellation interrupts an active subscription restore", .timeLimit(.minutes(1)))
    func interruptActiveSubscriptionRestoreByCancellingCaller() async throws {
        let (fulcrum, transport) = try await makeStartedFulcrum()
        let subscription = try await makeActiveHeadersSubscription(
            on: fulcrum,
            transport: transport
        )
        let reconnectCompletion = ReconnectCompletionState()
        let reconnectTask = Task {
            do {
                try await fulcrum.reconnect()
                await reconnectCompletion.markCompleted()
                return false
            } catch is CancellationError {
                await reconnectCompletion.markCompleted()
                return true
            } catch {
                Issue.record("Expected reconnect cancellation, got \(error)")
                await reconnectCompletion.markCompleted()
                return false
            }
        }

        try await transport.completeProtocolNegotiation()
        let restoreRequest = try await decodeRequestObject(await transport.dequeueOutgoing())
        #expect(
            restoreRequest["method"] as? String
                == SwiftFulcrum.RPC.Method.blockchain(.headers(.subscribe)).path
        )
        let registeredRestoreRoute = await waitUntil(timeout: .seconds(2)) {
            await fulcrum.makeInflightUnaryCallCount() == 1
        }
        #expect(registeredRestoreRoute)

        reconnectTask.cancel()
        let completedCancellation = await waitUntil(timeout: .seconds(2)) {
            await reconnectCompletion.isCompleted
        }
        #expect(completedCancellation)
        if completedCancellation {
            #expect(await reconnectTask.value)
        }

        #expect(await fulcrum.makeInflightUnaryCallCount() == 0)
        #expect(await transport.connectionState == .disconnected)
        #expect(
            await NetworkTestClient.detectStreamTermination(
                subscription.updates,
                within: .seconds(2)
            )
        )

        await fulcrum.stop()
    }

    @Test("pending unsubscribe completion does not block a surviving restore", .timeLimit(.minutes(1)))
    func restoreSurvivorWhileOldUnsubscribeIsPending() async throws {
        let (fulcrum, transport) = try await makeStartedFulcrum()
        let survivor = try await makeActiveHeadersSubscription(on: fulcrum, transport: transport)
        let hash = String(repeating: "b", count: 64)
        let subscribe = Task {
            try await fulcrum.subscribe(SwiftFulcrum.API.blockchain.scriptHash.subscribe(scriptHash: hash),
                options: .init(timeout: .seconds(5)))
        }
        let setup = try await decodeRequestObject(transport.dequeueOutgoing(method: "blockchain.scripthash.subscribe"))
        try await transport.enqueueIncoming(.data(TransportTestActor.encodeResponsePayload(
            identifier: extractRequestIdentifier(from: setup), result: NSNull()
        )))
        let cancelled = try await subscribe.value

        let unsubscribeMethod = "blockchain.scripthash.unsubscribe"
        await transport.pauseNextSendCompletion(method: unsubscribeMethod)
        await cancelled.cancel()
        _ = try await transport.dequeueOutgoing(method: unsubscribeMethod)
        #expect(await fulcrum.makeActiveSubscriptionCount() == 1)

        let networkClient = await fulcrum.client
        let reconnect = Task { try await fulcrum.reconnect() }
        do {
            try await transport.completeProtocolNegotiation()
            let restore = try await decodeRequestObject(transport.dequeueOutgoing(method: "blockchain.headers.subscribe"))
            try await transport.enqueueIncoming(.data(TransportTestActor.encodeResponsePayload(
                identifier: extractRequestIdentifier(from: restore),
                result: ["height": 935_001, "hex": String(repeating: "a", count: 160)]
            )))
            let snapshot = try await waitForFirstStreamElement(survivor.updates, within: .seconds(2))
            #expect(snapshot?.blocks.first?.height == 935_001)
            let didFinishRecovery = await waitUntil(timeout: .seconds(2)) {
                await networkClient.recoveryObservation.state == .ready
            }
            #expect(didFinishRecovery)
        } catch {
            await transport.resumeSendCompletion()
            reconnect.cancel()
            _ = await reconnect.result
            await fulcrum.stop()
            throw error
        }

        await transport.resumeSendCompletion()
        try await reconnect.value
        #expect(await fulcrum.makeActiveSubscriptionCount() == 1)
        #expect(try await countSentMethodOccurrences("blockchain.scripthash.subscribe", transport: transport) == 1)
        await fulcrum.stop()
    }
}
