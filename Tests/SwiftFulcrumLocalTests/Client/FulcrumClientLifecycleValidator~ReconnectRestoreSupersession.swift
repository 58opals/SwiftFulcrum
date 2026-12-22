// FulcrumClientLifecycleValidator~ReconnectRestoreSupersession.swift

import Foundation
import Testing
import SwiftFulcrumTestSupport
@testable import SwiftFulcrum

extension FulcrumClientLifecycleValidator {
    @Test("new reconnect restores surviving interest and ignores old replies", .timeLimit(.minutes(1)))
    func preserveSubscriptionWhenReconnectSupersedesRestore() async throws {
        let (fulcrum, transport) = try await makeStartedFulcrum()
        let networkClient = await fulcrum.client
        let method = SwiftFulcrum.RPC.Method.blockchain(.headers(.subscribe))
        let subscription = try await makeActiveHeadersSubscription(
            on: fulcrum,
            transport: transport
        )
        let updates = subscription.updates
        let scriptHashMethod = SwiftFulcrum.RPC.Method.blockchain(.scripthash(.subscribe(
            scripthash: String(repeating: "b", count: 64)
        )))
        let otherSetup = Task<ScriptHashSubscription, Swift.Error> {
            try await fulcrum.subscribe(method: scriptHashMethod, options: .init(timeout: .seconds(5)))
        }
        let otherRequest = try await decodeRequestObject(await transport.dequeueOutgoing())
        try await transport.enqueueIncoming(.data(TransportTestActor.encodeResponsePayload(
            identifier: extractRequestIdentifier(from: otherRequest), result: NSNull()
        )))
        let cancelled = try await otherSetup.value


        try await transport.reconnect(with: nil)
        await transport.configureConnectionState(.connected)
        let firstReconnectSuccessCount = await transport.reconnectSuccesses
        let firstRecoveryTask = try #require(
            await networkClient.beginAutomaticReconnectRecovery(
                reconnectSuccessCount: firstReconnectSuccessCount
            )
        )

        try await transport.completeProtocolNegotiation()
        let firstRestoreRequest = try await decodeRequestObject(
            transport.dequeueOutgoing(method: method.path)
        )
        let otherRestoreRequest = try await decodeRequestObject(
            transport.dequeueOutgoing(method: scriptHashMethod.path)
        )
        let firstRestoreIdentifier = try extractRequestIdentifier(from: firstRestoreRequest)
        #expect(await fulcrum.makeActiveSubscriptionCount() == 2)
        await cancelled.cancel()
        #expect(await NetworkTestClient.detectStreamTermination(cancelled.updates, within: .seconds(2)))
        #expect(await fulcrum.makeActiveSubscriptionCount() == 1)
        #expect(await fulcrum.makeInflightUnaryCallCount() == 1)
        let firstRecoveryGeneration = try #require(
            await networkClient.reconnectRecoveryTaskGenerationIdentifier
        )

        await transport.configureConnectionState(.reconnecting)
        await networkClient.prepareForAutomaticReconnectRecoveryIfNeeded()

        #expect(firstRecoveryTask.isCancelled == false)
        #expect(
            await networkClient.reconnectRecoveryTaskGenerationIdentifier
                == firstRecoveryGeneration
        )
        #expect(await fulcrum.makeActiveSubscriptionCount() == 1)

        try await transport.reconnect(with: nil)
        await transport.configureConnectionState(.connected)
        let secondReconnectSuccessCount = await transport.reconnectSuccesses
        #expect(secondReconnectSuccessCount > firstReconnectSuccessCount)
        let secondRecoveryTask = try #require(
            await networkClient.beginAutomaticReconnectRecovery(
                reconnectSuccessCount: secondReconnectSuccessCount
            )
        )

        await #expect(throws: CancellationError.self) {
            try await firstRecoveryTask.value
        }

        let secondVersionRequest = try await decodeRequestObject(
            await transport.dequeueOutgoing()
        )
        #expect(secondVersionRequest["method"] as? String == "server.version")
        let preservedSubscriptions = await fulcrum.makeActiveSubscriptionStates()
        #expect(preservedSubscriptions.count == 1)
        #expect(preservedSubscriptions.first?.phase.contains("active") == true)
        #expect(await fulcrum.makeInflightUnaryCallCount() == 1)

        try await transport.enqueueIncoming(.data(TransportTestActor.encodeResponsePayload(
            identifier: extractRequestIdentifier(from: secondVersionRequest),
            result: ["SwiftFulcrum.Client 2.0", "1.5.3"]
        )))
        _ = try await transport.dequeueOutgoing(method: "server.features")

        let secondRestoreRequest = try await decodeRequestObject(
            await transport.dequeueOutgoing()
        )
        #expect(secondRestoreRequest["method"] as? String == method.path)
        let secondRestoreIdentifier = try extractRequestIdentifier(
            from: secondRestoreRequest
        )
        let obsoleteRestorePayload = try TransportTestActor.encodeResponsePayload(
            identifier: firstRestoreIdentifier,
            result: ["height": 920_000, "hex": String(repeating: "a", count: 160)]
        )
        try await transport.enqueueIncoming(.data(TransportTestActor.encodeResponsePayload(
            identifier: extractRequestIdentifier(from: otherRestoreRequest), result: "obsolete"
        )))
        await transport.enqueueIncoming(.data(obsoleteRestorePayload))
        let secondRestorePayload = try TransportTestActor.encodeResponsePayload(
            identifier: secondRestoreIdentifier,
            result: [
                "height": 930_000,
                "hex": String(repeating: "b", count: 160)
            ]
        )
        await transport.enqueueIncoming(.data(secondRestorePayload))

        try await secondRecoveryTask.value
        #expect(await fulcrum.makeActiveSubscriptionCount() == 1)
        #expect(try await countSentMethodOccurrences(scriptHashMethod.path, transport: transport) == 2)
        let restoredUpdate = try await waitForFirstStreamElement(updates, within: .seconds(2))
        #expect(restoredUpdate?.blocks.first?.height == 930_000)

        let notificationPayload = try TransportTestActor.encodeSubscriptionNotification(
            method: method.path,
            parameters: [[
                "height": 930_001,
                "hex": String(repeating: "c", count: 160)
            ]]
        )
        await transport.enqueueIncoming(.data(notificationPayload))

        let update = try await waitForFirstStreamElement(
            updates,
            within: .seconds(2)
        )
        #expect(update?.blocks.first?.height == 930_001)

        await subscription.cancel()
        await fulcrum.stop()
    }
}
