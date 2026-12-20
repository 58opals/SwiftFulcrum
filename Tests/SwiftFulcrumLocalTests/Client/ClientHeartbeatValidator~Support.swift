// ClientHeartbeatValidator~Support.swift

import Foundation
import Testing
import SwiftFulcrumTestSupport
@testable import SwiftFulcrum

extension ClientHeartbeatValidator {
    func startAndNegotiate(client: FulcrumNetworkClient, transport: TransportTestActor) async throws {
        let startTask = Task { try await client.start() }

        try await transport.completeProtocolNegotiation()
        _ = try await startTask.value
    }

    func countSentMethodOccurrences(
        _ methodPath: String,
        transport: TransportTestActor
    ) async throws -> Int {
        let messages = await transport.sentMessages
        return try messages.reduce(into: 0) { count, message in
            guard let data = message.dataPayload else { return }
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            if object["method"] as? String == methodPath {
                count += 1
            }
        }
    }

    func waitUntil(
        timeout: Duration,
        pollingInterval: Duration = .milliseconds(25),
        _ condition: @Sendable @escaping () async -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout

        while clock.now < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(for: pollingInterval)
        }

        return await condition()
    }
}
