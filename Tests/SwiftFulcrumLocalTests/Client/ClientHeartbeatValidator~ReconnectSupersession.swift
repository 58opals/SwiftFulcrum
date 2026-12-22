// ClientHeartbeatValidator~ReconnectSupersession.swift

import Foundation
import Testing
import SwiftFulcrumTestSupport
@testable import SwiftFulcrum

extension ClientHeartbeatValidator {
    @Test(
        "reconnect-superseded heartbeat awaits recovery without reconnecting",
        .timeLimit(.minutes(1))
    )
    func awaitRecoveryWhenReconnectSupersedesHeartbeat() async throws {
        let transport = TransportTestActor()
        let client = FulcrumNetworkClient(
            transport: transport,
            heartbeatInterval: .milliseconds(20),
            heartbeatTimeout: .seconds(2),
            protocolNegotiation: .init()
        )
        try await startAndNegotiate(client: client, transport: transport)

        let pingRequest = try TransportTestActor.decodeJSONObject(
            from: await transport.dequeueOutgoing()
        )
        #expect(pingRequest["method"] as? String == "server.ping")

        try await transport.reconnect(with: nil)
        await transport.configureConnectionState(.connected)
        await transport.enqueueLifecycleEvent(.connected(isReconnect: true))

        let didBeginRecovery = await waitUntil(timeout: .seconds(2)) {
            await client.reconnectRecoveryState.recoveryTask != nil
        }
        try #require(didBeginRecovery)
        let recoveryTask = try #require(
            await client.reconnectRecoveryState.recoveryTask
        )
        try await transport.completeProtocolNegotiation()
        try await recoveryTask.value
        try await Task.sleep(for: .milliseconds(50))
        #expect(await transport.makeReconnectAttempts() == 1)

        await client.stop()
    }
}
