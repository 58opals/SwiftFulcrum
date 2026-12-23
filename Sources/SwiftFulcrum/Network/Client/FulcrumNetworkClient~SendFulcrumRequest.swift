// FulcrumNetworkClient~SendFulcrumRequest.swift

import Foundation
import OpalDiagnostics

extension FulcrumNetworkClient {
    func send(request: FulcrumRequest,
              sendAuthorization: SwiftFulcrum.Client.Call.SendAuthorization? = nil) async throws {
        try Task.checkCancellation()

        switch request.method {
        case .server(.version):
            break
        default:
            let negotiatedSession = try await ensureNegotiatedProtocol()
            try Task.checkCancellation()
            try await validateRequestSupport(for: request.method, in: negotiatedSession)
            guard negotiatedSession.generationIdentifier == state.negotiatedSession.generationIdentifier,
                  negotiatedSession.recoveryGeneration == connectionRecoveryGeneration,
                  reconnectTask == nil || manualReconnectRecoverySuccessCount == negotiatedSession.reconnectSuccessCount else {
                throw makeReconnectSupersededRouteError()
            }
        }

        guard let data = request.data else { throw SwiftFulcrum.Client.Error.coding(.encode(nil)) }
        try Task.checkCancellation()
        try await self.send(data: data, sendAuthorization: sendAuthorization)
        OpalDiagnostics.logger(category: .fulcrum).record(
            event: request.method.isSubscription
                ? .swiftFulcrumClientSubscribeSent
                : .swiftFulcrumClientCallSent,
            level: .debug,
            traceID: OpalDiagnostics.TraceID(swiftFulcrumRequestID: request.id),
            fields: makeRequestDiagnosticFields(methodPath: request.method.path, [
                .swiftFulcrumField("byte_count", data.count)
            ])
        )
    }

    func cancelUnary(_ id: UUID, error: Swift.Error? = nil) async {
        let inflight = await router.cancel(identifier: .uuid(id), error: error)
        await recordClientState(inflightUnaryCallCount: inflight)
    }
}
