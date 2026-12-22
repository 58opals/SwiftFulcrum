// FulcrumNetworkClient~ProtocolNegotiation.swift

import Foundation

extension FulcrumNetworkClient {
    private static let protocolRequestTimeout = Duration.seconds(5)

    func ensureNegotiatedProtocol() async throws -> NegotiatedSession {
        if state.negotiatedSession.negotiatedProtocol != nil {
            return state.negotiatedSession
        }

        let generationIdentifier = state.negotiatedSession.generationIdentifier
        let negotiationTask: Task<Void, Swift.Error>
        if let existingNegotiationTask = state.negotiatedSession.negotiationTask {
            negotiationTask = existingNegotiationTask
        } else {
            negotiationTask = Task {
                try await self.performProtocolNegotiation(
                    generationIdentifier: generationIdentifier
                )
            }
            state.negotiatedSession.negotiationTask = negotiationTask
        }

        let cancellationCoordinator = state.negotiatedSession.negotiationCancellationCoordinator
        state.negotiatedSession.negotiationWaiterCount += 1
        cancellationCoordinator.addWaiter()
        defer {
            let remainingWaiterCount = cancellationCoordinator.removeWaiter()
            if state.negotiatedSession.generationIdentifier == generationIdentifier {
                state.negotiatedSession.negotiationWaiterCount -= 1
                if Task.isCancelled, remainingWaiterCount == 0,
                   state.negotiatedSession.negotiatedProtocol == nil {
                    clearNegotiatedSession(generationIdentifier: generationIdentifier)
                }
            }
        }

        do {
            try await negotiationTask.awaitCancellableValue(
                shouldCancelUnderlyingTask: {
                    cancellationCoordinator.shouldCancelUnderlyingTaskForCancellingWaiter
                }
            )
            guard state.negotiatedSession.generationIdentifier == generationIdentifier else {
                throw CancellationError()
            }
            return state.negotiatedSession
        } catch {
            try Task.checkCancellation()
            guard state.negotiatedSession.generationIdentifier == generationIdentifier else {
                // Both supersession and another waiter clearing a failed attempt can change the session.
                if error as? SwiftFulcrum.Client.Error == .client(.cancelled) { throw CancellationError() }
                throw error
            }
            clearNegotiatedSession(generationIdentifier: generationIdentifier)
            throw error
        }
    }

    private func clearNegotiatedSession(generationIdentifier: UUID) {
        guard state.negotiatedSession.generationIdentifier == generationIdentifier else {
            return
        }
        resetNegotiatedSession()
    }

    private func performProtocolNegotiation(generationIdentifier: UUID) async throws {
        let recoveryGeneration = connectionRecoveryGeneration
        let reconnectSuccessCount = await transport.reconnectSuccesses
        let (_, version): (UUID, SwiftFulcrum.Response.Server.Version) = try await call(
            method: .server(.version(
                clientName: protocolNegotiation.clientName,
                protocolNegotiation: protocolNegotiation.makeArgument()
            )),
            options: .init(timeout: Self.protocolRequestTimeout)
        )
        let negotiatedProtocol = try protocolNegotiation.supportedRange.validateNegotiatedVersion(
            version.negotiatedProtocolVersion
        )

        let currentReconnectSuccessCount = await transport.reconnectSuccesses
        try Task.checkCancellation()
        guard currentReconnectSuccessCount == reconnectSuccessCount,
              recoveryGeneration == connectionRecoveryGeneration,
              state.negotiatedSession.generationIdentifier == generationIdentifier else {
            throw CancellationError()
        }

        state.negotiatedSession.reconnectSuccessCount = reconnectSuccessCount
        state.negotiatedSession.recoveryGeneration = recoveryGeneration
        state.negotiatedSession.negotiatedProtocol = negotiatedProtocol
        state.negotiatedSession.serverSoftwareVersion = version.serverVersion
        state.negotiatedSession.negotiationTask = nil
        state.negotiatedSession.featuresTask = Task {
            await discoverServerFeatures(generationIdentifier: generationIdentifier)
        }
    }

    private func discoverServerFeatures(generationIdentifier: UUID) async {
        guard !Task.isCancelled,
              state.negotiatedSession.generationIdentifier == generationIdentifier else { return }
        let response: (UUID, ServerFeatures)? = try? await call(
            method: .server(.features),
            options: .init(timeout: Self.protocolRequestTimeout)
        )
        guard state.negotiatedSession.generationIdentifier == generationIdentifier else { return }
        state.negotiatedSession.serverFeatures = response?.1
        state.negotiatedSession.featuresTask = nil
    }
}
