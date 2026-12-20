// TransportTestActor~Lifecycle.swift

import Foundation
@testable import SwiftFulcrum

extension TransportTestActor {
    func connect() async throws {
        try await applyConnectDelayIfNeeded()
        updateConnectionState(to: .connected)
        enqueueLifecycleEvent(.connected(isReconnect: false))
    }

    func disconnect(with reason: String?) async {
        if shouldPauseDisconnect {
            await withCheckedContinuation { continuation in
                pendingDisconnectContinuations.append(continuation)
            }
        }
        closeInformationValue = (.normalClosure, reason)
        updateConnectionState(to: .disconnected)
        enqueueLifecycleEvent(.disconnected(code: .normalClosure, reason: reason))
    }

    func reconnect(with url: URL?) async throws {
        reconnectAttempts += 1
        if let reconnectFailure {
            throw reconnectFailure
        }
        reconnectSuccessCount += 1
        if let url { currentEndpoint = url }
        updateConnectionState(to: .reconnecting)
    }

    func updateConnectionState(to newState: SwiftFulcrum.Client.ConnectionState) {
        guard connectionStateValue != newState else { return }
        connectionStateValue = newState
        connectionStateBuffer.append(newState)
        flushConnectionStateBuffer()
    }

    func apply(_ event: SwiftFulcrum.Transport.State.Event) {
        switch event {
        case .connected(let isReconnect):
            if isReconnect { updateConnectionState(to: .reconnecting) }
            updateConnectionState(to: .connected)
        case .disconnected(let code, let reason):
            closeInformationValue = (code, reason)
            updateConnectionState(to: .disconnected)
        }
    }
}

func makeStartedFulcrum() async throws -> (SwiftFulcrum.Client, TransportTestActor) {
    let transport = TransportTestActor()
    let client = FulcrumNetworkClient(transport: transport, protocolNegotiation: .init())
    let fulcrum = await SwiftFulcrum.Client(client: client)
    try await startAndNegotiate(fulcrum, transport: transport)
    return (fulcrum, transport)
}

func startAndNegotiate(_ fulcrum: SwiftFulcrum.Client, transport: TransportTestActor) async throws {
    let startTask = Task { try await fulcrum.start() }

    try await transport.completeProtocolNegotiation()
    try await startTask.value
}
