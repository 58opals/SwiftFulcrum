// FulcrumNetworkClient~Reconnect.swift

import Foundation

extension FulcrumNetworkClient {
    struct ProtocolReadiness {
        let task: Task<Void, Swift.Error>
        let continuation: AsyncThrowingStream<Void, Swift.Error>.Continuation

        init() {
            let (events, continuation) = AsyncThrowingStream<Void, Swift.Error>.makeStream()
            self.continuation = continuation
            task = Task {
                var iterator = events.makeAsyncIterator()
                _ = try await iterator.next()
            }
        }
    }

    func finishProtocolReadiness(for recovery: UUID, error: Swift.Error? = nil) {
        protocolReadinessByRecovery.removeValue(forKey: recovery)?.continuation.finish(throwing: error)
    }

    func advanceManualProtocolReadiness(for recovery: UUID) {
        guard let readiness = protocolReadinessByRecovery[recovery] else { return }
        // The same manual reconnect can negotiate another socket before it finishes.
        protocolReadinessByRecovery[recovery] = ProtocolReadiness()
        readiness.continuation.finish()
    }

    func awaitReconnectReadiness(waitForSubscriptions: Bool = true) async throws {
        while true {
            try Task.checkCancellation()
            if let reconnectTask, let id = reconnectTaskGenerationIdentifier {
                if try await awaitRecoveryProgress(reconnectTask, generationIdentifier: id,
                    waitForSubscriptions: waitForSubscriptions) {
                    return
                }
                continue
            }
            if let recoveryTask = reconnectRecoveryState.recoveryTask,
               let id = reconnectRecoveryTaskGenerationIdentifier {
                do {
                    if try await awaitRecoveryProgress(recoveryTask, generationIdentifier: id,
                        waitForSubscriptions: waitForSubscriptions) {
                        return
                    }
                } catch is CancellationError {
                    try Task.checkCancellation()
                    // Superseded recovery releases its waiters to recheck the current connection.
                    if reconnectRecoveryTaskGenerationIdentifier == id {
                        let count = await transport.reconnectSuccesses
                        let state = await transport.connectionState
                        if reconnectRecoveryTaskGenerationIdentifier == id {
                            if state == .connected, count != automaticReconnectRecoverySuccessCount {
                                _ = await beginAutomaticReconnectRecovery(reconnectSuccessCount: count)
                            } else if state == .connecting || state == .reconnecting {
                                prepareForAutomaticReconnectRecovery()
                            } else {
                                throw CancellationError()
                            }
                        }
                    }
                }
                continue
            }

            let reconnectSuccessCountBeforeStateRead = await transport.reconnectSuccesses
            let connectionState = await transport.connectionState
            let reconnectSuccessCount = await transport.reconnectSuccesses
            guard reconnectTask == nil, reconnectRecoveryState.recoveryTask == nil,
                  reconnectSuccessCount == reconnectSuccessCountBeforeStateRead else {
                continue
            }

            switch connectionState {
            case .connected:
                if reconnectSuccessCount > recoveredReconnectSuccessCount || reconnectRecoveryState.needsRecovery {
                    if await beginAutomaticReconnectRecovery(reconnectSuccessCount: reconnectSuccessCount) != nil
                        || reconnectTask != nil {
                        continue
                    }
                }
                return
            case .reconnecting, .connecting:
                let events = await transport.makeConnectionStateEvents()
                guard await events.first(where: { $0 != .connecting && $0 != .reconnecting }) != nil else {
                    throw CancellationError()
                }
            case .disconnected:
                reconnectRecoveryState = .idle
                let info = await transport.closeInformation
                throw SwiftFulcrum.Client.Error.transport(.connectionClosed(info.code, info.reason))
            case .idle:
                reconnectRecoveryState = .idle
                throw CancellationError()
            }
        }
    }

    /// Returns true only when this connection has negotiated its required protocol.
    /// Full-recovery callers keep waiting for the task that owns subscription restoration.
    func awaitRecoveryProgress(
        _ recoveryTask: Task<Void, Swift.Error>,
        generationIdentifier: UUID,
        waitForSubscriptions: Bool
    ) async throws -> Bool {
        if waitForSubscriptions {
            try await recoveryTask.awaitCancellableValue(cancelUnderlyingTask: false)
            return false
        }

        let count = await transport.reconnectSuccesses
        let connectionState = await transport.connectionState
        let confirmedCount = await transport.reconnectSuccesses
        let isManual = generationIdentifier == reconnectTaskGenerationIdentifier
        let isAutomatic = reconnectTask == nil && generationIdentifier == reconnectRecoveryTaskGenerationIdentifier
        let recoveringCount = isManual ? manualReconnectRecoverySuccessCount : automaticReconnectRecoverySuccessCount
        if connectionState == .connected, count == confirmedCount {
            if isAutomatic, let recoveringCount, count > recoveringCount {
                _ = await beginAutomaticReconnectRecovery(reconnectSuccessCount: count)
                return false
            }
            if (isManual || isAutomatic), recoveringCount == count,
               state.negotiatedSession.reconnectSuccessCount == count,
               state.negotiatedSession.recoveryGeneration == connectionRecoveryGeneration {
                try Task.checkCancellation()
                return true
            }
        }

        guard isManual || isAutomatic else {
            try await recoveryTask.awaitCancellableValue(cancelUnderlyingTask: false)
            return false
        }

        // Only the recovery owner installs a signal. A late caller can still observe its task's result.
        let progress = protocolReadinessByRecovery[generationIdentifier]?.task ?? recoveryTask
        try await progress.awaitCancellableValue(cancelUnderlyingTask: false)
        return false
    }
}
