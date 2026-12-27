// TransportTestActor~PayloadCodec.swift

import Foundation
import Testing

extension TransportTestActor {
    func completeProtocolNegotiation() async throws {
        enqueueIncoming(try await prepareVersionReply())
        try await completeFeatureDiscovery()
    }

    // Tests can change the clock or pause outgoing traffic before releasing the version gate.
    func prepareVersionReply() async throws -> URLSessionWebSocketTask.Message {
        let version = try Self.decodeJSONObject(from: await dequeueOutgoing(method: "server.version"))
        let versionID = try #require(version["id"] as? String)
        return .data(try Self.encodeResponsePayload(
            identifier: versionID,
            result: ["SwiftFulcrum.Client 2.0", "1.5.3"]
        ))
    }

    func completeFeatureDiscovery() async throws {
        // After server.version, application requests can arrive before server.features.
        let features = try Self.decodeJSONObject(from: await dequeueOutgoing(method: "server.features"))
        let featuresID = try #require(features["id"] as? String)
        enqueueIncoming(.data(try Self.encodeResponsePayload(
            identifier: featuresID,
            result: [
                "genesis_hash": String(repeating: "0", count: 64),
                "hash_function": "sha256",
                "server_version": "SwiftFulcrum.Client 2.0",
                "protocol_max": "1.6.0",
                "protocol_min": "1.4.0"
            ]
        )))
    }

    static func decodeJSONObject(
        from message: URLSessionWebSocketTask.Message
    ) throws -> [String: Any] {
        guard
            let data = message.dataPayload,
            let jsonObject = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw NSError(domain: "TransportTestActor", code: 0)
        }
        return jsonObject
    }

    static func encodeResponsePayload(
        identifier: String,
        result: Any
    ) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: [
                "jsonrpc": "2.0",
                "id": identifier,
                "result": result
            ]
        )
    }

    static func encodeErrorPayload(
        identifier: String,
        code: Int,
        message: String
    ) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: [
                "jsonrpc": "2.0",
                "id": identifier,
                "error": [
                    "code": code,
                    "message": message
                ]
            ]
        )
    }

    static func encodeSubscriptionNotification(
        method: String,
        parameters: [Any]
    ) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: [
                "jsonrpc": "2.0",
                "method": method,
                "params": parameters
            ]
        )
    }
}
