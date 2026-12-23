// FulcrumRequest.swift

import Foundation
import OpalDiagnostics

struct FulcrumRequest {
    let id: UUID
    let method: SwiftFulcrum.RPC.Method
    let params: Encodable
}

extension FulcrumRequest: Encodable {
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode("2.0", forKey: .jsonrpc)
        try container.encode(id, forKey: .id)
        try container.encode(method.path, forKey: .method)
        try container.encode(params, forKey: .params)
    }
}

extension FulcrumRequest {
    var data: Data? {
        let traceID = OpalDiagnostics.TraceID(swiftFulcrumRequestID: id)
        do {
            let data = try JSONRPCCodec.Coder.encoder.encode(self)
            OpalDiagnostics.logger(category: .swiftFulcrumJSONRPC).record(
                event: .swiftFulcrumJSONRPCRequestEncoded,
                level: .debug,
                traceID: traceID,
                fields: [
                    .swiftFulcrumMethodPath(method.path),
                    .swiftFulcrumField("request_id", id),
                    .swiftFulcrumField("byte_count", data.count)
                ]
            )
            return data
        } catch {
            OpalDiagnostics.logger(category: .swiftFulcrumJSONRPC).record(
                event: .swiftFulcrumJSONRPCRequestEncodeFailed,
                level: .info,
                traceID: traceID,
                fields: [
                    .swiftFulcrumMethodPath(method.path),
                    .swiftFulcrumField("request_id", id)
                ] + OpalDiagnostics.Field.swiftFulcrumErrorFields(error)
            )
            return nil
        }
    }
}
