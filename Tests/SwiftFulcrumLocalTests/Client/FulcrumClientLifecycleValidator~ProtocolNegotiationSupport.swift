// FulcrumClientLifecycleValidator~ProtocolNegotiationSupport.swift

import Foundation
@testable import SwiftFulcrum

extension FulcrumClientLifecycleValidator {
    func makeActiveHeadersSubscription(
        on fulcrum: SwiftFulcrum.Client,
        transport: TransportTestActor,
        height: Int = 930_000
    ) async throws -> HeadersSubscription {
        let method = SwiftFulcrum.RPC.Method.blockchain(.headers(.subscribe))
        let subscribeTask = Task<HeadersSubscription, Swift.Error> {
            try await fulcrum.subscribe(
                method: method,
                options: .init(timeout: .seconds(30))
            )
        }

        let request = try await decodeRequestObject(await transport.dequeueOutgoing())
        let identifier = try extractRequestIdentifier(from: request)
        let payload = try TransportTestActor.encodeResponsePayload(
            identifier: identifier,
            result: [
                "height": height,
                "hex": String(repeating: "a", count: 160)
            ]
        )
        await transport.enqueueIncoming(.data(payload))
        return try await subscribeTask.value
    }

}
