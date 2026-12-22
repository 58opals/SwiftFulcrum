// FulcrumClientLifecycleValidator~ReconnectObservationOrdering.swift

import Foundation
import Testing
import SwiftFulcrumTestSupport
@testable import SwiftFulcrum

extension FulcrumClientLifecycleValidator {
    @Test("delayed reconnecting observation preserves active recovery", .timeLimit(.minutes(1)))
    func preserveActiveRecoveryAfterDelayedReconnectObservation() async throws {
        let (fulcrum, transport) = try await makeStartedFulcrum()
        let networkClient = await fulcrum.client

        await transport.pauseNextConnectionStateRead()
        await transport.configureConnectionState(.reconnecting)

        let didPauseReconnectStateConfirmation = await waitUntil(timeout: .seconds(2)) {
            await transport.makePendingConnectionStateReadCount() == 1
        }
        try #require(didPauseReconnectStateConfirmation)

        try await transport.reconnect(with: nil)
        await transport.enqueueLifecycleEvent(.connected(isReconnect: true))

        let didBeginRecovery = await waitUntil(timeout: .seconds(2)) {
            await networkClient.reconnectRecoveryState.recoveryTask != nil
        }
        try #require(didBeginRecovery)
        let recoveryTask = try #require(
            await networkClient.reconnectRecoveryState.recoveryTask
        )

        await transport.resumePendingConnectionStateReads()
        try await transport.completeProtocolNegotiation()
        try await recoveryTask.value

        #expect(await networkClient.reconnectRecoveryState.needsRecovery == false)
        #expect(await transport.connectionState == .connected)

        await fulcrum.stop()
    }
}
