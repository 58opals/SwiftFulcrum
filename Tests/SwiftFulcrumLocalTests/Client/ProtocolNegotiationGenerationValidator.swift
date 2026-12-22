// ProtocolNegotiationGenerationValidator.swift

import Foundation
import Testing
import SwiftFulcrumTestSupport
@testable import SwiftFulcrum

@Suite(.tags(.local))
struct ProtocolNegotiationGenerationValidator {
    @Test("late features cannot overwrite their replacement session", .timeLimit(.minutes(1)))
    func preventStaleFeaturesFromOverwritingReplacement() async throws {
        let transport = TransportTestActor()
        let client = FulcrumNetworkClient(transport: transport, protocolNegotiation: .init())
        await client.startReceivingTask()

        let first = Task { try await client.ensureNegotiatedProtocol() }
        let firstVersion = try decodeRequest(await transport.dequeueOutgoing(), expectedMethod: "server.version")
        try await respond(to: firstVersion, result: ["Generation A", "1.5.3"], using: transport)
        let firstFeatures = try decodeRequest(await transport.dequeueOutgoing(), expectedMethod: "server.features")
        let firstSession = try await first.value
        await client.resetNegotiatedSession()

        let second = Task { try await client.ensureNegotiatedProtocol() }
        let secondVersion = try decodeRequest(await transport.dequeueOutgoing(), expectedMethod: "server.version")
        try await respond(to: secondVersion, result: ["Generation B", "1.5.3"], using: transport)
        let secondFeatures = try decodeRequest(await transport.dequeueOutgoing(), expectedMethod: "server.features")
        try await respond(to: firstFeatures, result: features(server: "Generation A"), using: transport)
        try await respond(to: secondFeatures, result: features(server: "Generation B"), using: transport)

        await firstSession.featuresTask?.value
        let secondSession = try await second.value
        await secondSession.featuresTask?.value
        let finalSession = await client.state.negotiatedSession
        #expect(finalSession.serverSoftwareVersion == "Generation B")
        #expect(finalSession.serverFeatures?.serverVersion == "Generation B")
        #expect(finalSession.negotiationWaiterCount == 0)
        await client.cancelBackgroundTasks()
    }

    private func features(server: String) -> [String: Any] {
        [
            "genesis_hash": String(repeating: "0", count: 64),
            "hash_function": "sha256",
            "server_version": server,
            "protocol_max": "1.6.0",
            "protocol_min": "1.4.0"
        ]
    }

    private func decodeRequest(
        _ message: URLSessionWebSocketTask.Message,
        expectedMethod: String
    ) throws -> [String: Any] {
        let request = try TransportTestActor.decodeJSONObject(from: message)
        #expect(request["method"] as? String == expectedMethod)
        return request
    }

    private func respond(
        to request: [String: Any],
        result: Any,
        using transport: TransportTestActor
    ) async throws {
        let identifier = try #require(request["id"] as? String)
        let payload = try TransportTestActor.encodeResponsePayload(
            identifier: identifier,
            result: result
        )
        await transport.enqueueIncoming(.data(payload))
    }
}
