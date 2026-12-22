// FulcrumNetworkClient~SubscriptionRestore.swift

import Foundation
import OpalDiagnostics

extension FulcrumNetworkClient {
    private static let maximumConcurrentSubscriptionRestores = 4

    func resubscribeStoredMethods(
        reconnectSuccessCount: Int,
        recoveryGeneration: UInt64
    ) async throws {
        try Task.checkCancellation()
        try await ensureSubscriptionRestoreIsCurrent(
            reconnectSuccessCount: reconnectSuccessCount,
            recoveryGeneration: recoveryGeneration
        )
        let methods = subscriptionRegistry.makeStoredMethods()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, entry) in methods.enumerated() {
                if index >= Self.maximumConcurrentSubscriptionRestores { _ = try await group.next() }
                try Task.checkCancellation()
                group.addTask {
                    try await self.restoreStoredSubscription(
                        entry.method,
                        for: entry.key,
                        reconnectSuccessCount: reconnectSuccessCount,
                        recoveryGeneration: recoveryGeneration
                    )
                }
            }
            try await group.waitForAll()
        }
        try Task.checkCancellation()
        try await ensureSubscriptionRestoreIsCurrent(
            reconnectSuccessCount: reconnectSuccessCount,
            recoveryGeneration: recoveryGeneration
        )
    }

    func restoreStoredSubscription(
        _ method: SwiftFulcrum.RPC.Method,
        for subscriptionKey: SubscriptionKey,
        reconnectSuccessCount: Int,
        recoveryGeneration: UInt64? = nil
    ) async throws {
        let recoveryGeneration = recoveryGeneration ?? connectionRecoveryGeneration
        try await ensureSubscriptionRestoreIsCurrent(
            reconnectSuccessCount: reconnectSuccessCount,
            recoveryGeneration: recoveryGeneration
        )

        try Task.checkCancellation()
        guard let origin = subscriptionRegistry.originRequestIdentifier(for: subscriptionKey),
              !subscriptionRegistry.isCleaningUpSubscription(for: subscriptionKey) else { return }
        let requestIdentifier = UUID()
        let context = SubscriptionRestoreContext(
            subscriptionKey: subscriptionKey,
            requestIdentifier: requestIdentifier,
            streamRegistrationIdentifier: origin,
            reconnectSuccessCount: reconnectSuccessCount,
            recoveryGeneration: recoveryGeneration,
            recoveryGenerationAuthority: connectionRecoveryGenerationAuthority
        )
        let restoreTask = Task {
            try await self.sendSubscriptionRestore(method, context: context)
        }

        recordSubscriptionSetupRequestIdentifier(requestIdentifier, task: restoreTask, for: subscriptionKey)

        let execution = Call.ExecutionContext(
            task: restoreTask, token: nil, timeout: .seconds(5), timeoutState: .init()
        ) { [self] error in
            await cancelUnary(requestIdentifier, error: error)
        }

        do {
            try await execution.value()
            try await ensureSubscriptionRestoreIsCurrent(
                reconnectSuccessCount: reconnectSuccessCount,
                recoveryGeneration: recoveryGeneration
            )
        } catch {
            if await isSubscriptionRestoreSuperseded(
                reconnectSuccessCount: reconnectSuccessCount,
                recoveryGeneration: recoveryGeneration
            ) {
                await preserveStoredSubscriptionAfterSupersededRestore(
                    for: subscriptionKey,
                    requestIdentifier: requestIdentifier
                )
                throw CancellationError()
            }

            let shouldLogFailure = isCurrentSubscriptionSetupRequestIdentifier(
                requestIdentifier,
                for: subscriptionKey
            )
            let didRemove = await cleanUpSubscriptionSetup(
                for: subscriptionKey,
                requestIdentifier: requestIdentifier,
                reason: .streamTermination(error)
            )
            if shouldLogFailure || didRemove {
                OpalDiagnostics.logger(category: .fulcrum).record(
                    event: .swiftFulcrumClientSubscriptionRestoreFailed,
                    level: .info,
                    traceID: OpalDiagnostics.TraceID(swiftFulcrumRequestID: requestIdentifier),
                    fields: makeClientDiagnosticFields([
                        .swiftFulcrumPrivateField("subscription_identifier", subscriptionKey.identifier ?? ""),
                        .swiftFulcrumMethodPath(method.path),
                        .swiftFulcrumField("removed", didRemove)
                    ] + OpalDiagnostics.Field.swiftFulcrumErrorFields(error))
                )
            }

            if Task.isCancelled {
                throw CancellationError()
            }
        }
    }

    private func sendSubscriptionRestore(
        _ method: SwiftFulcrum.RPC.Method,
        context: SubscriptionRestoreContext
    ) async throws {
        let id = context.requestIdentifier
        let key = context.subscriptionKey
        guard let data = method.createRequest(with: id).data else {
            throw SwiftFulcrum.Client.Error.coding(.encode(nil))
        }

        do {
            try Task.checkCancellation()
            let responseStream = try await registerUnaryResponse(for: id, subscriptionRestore: context)
            guard await isSubscriptionRestoreCurrent(context) else { throw CancellationError() }
            try Task.checkCancellation()
            try await send(data: data, sendAuthorization: .init {
                context.recoveryGenerationAuthority.value == context.recoveryGeneration
            })

            let response = try await awaitUnaryResponse(from: responseStream)
            guard await isSubscriptionRestoreCurrent(context) else { throw CancellationError() }
            try Task.checkCancellation()
            switch try SwiftFulcrum.RPC.Response.JSONRPC.classifyErasedResponse(from: response) {
            case .regular:
                clearSubscriptionSetupRequestIdentifier(id, for: key)
                OpalDiagnostics.logger(category: .fulcrum).record(
                    event: .swiftFulcrumClientSubscriptionRestored,
                    level: .info,
                    traceID: OpalDiagnostics.TraceID(swiftFulcrumRequestID: id),
                    fields: makeClientDiagnosticFields([
                        .swiftFulcrumPrivateField("subscription_identifier", key.identifier ?? ""),
                        .swiftFulcrumMethodPath(method.path)
                    ])
                )
            case .error(let error):
                throw error
            case .empty(let identifier):
                throw SwiftFulcrum.Client.Error.client(.emptyResponse(identifier))
            }
        } catch {
            // A timed-out send can finish after the restore owner has already moved on.
            await cancelUnary(id, error: error)
            throw error
        }
    }

}
