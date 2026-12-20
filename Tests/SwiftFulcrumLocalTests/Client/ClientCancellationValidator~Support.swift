// ClientCancellationValidator~Support.swift

import Foundation
import Testing
import SwiftFulcrumTestSupport
@testable import SwiftFulcrum

extension ClientCancellationValidator {
    func captureClientError(
        operation: () async throws -> Void
    ) async -> SwiftFulcrum.Client.Error {
        do {
            try await operation()
            Issue.record("Operation should throw a SwiftFulcrum.Client.Error.")
            return .client(.unknown(nil))
        } catch let error as SwiftFulcrum.Client.Error {
            return error
        } catch {
            Issue.record("Unexpected non-SwiftFulcrum.Client error: \(error)")
            return .client(.unknown(error))
        }
    }

    func isCancelledError(_ error: SwiftFulcrum.Client.Error) -> Bool {
        if case .client(.cancelled) = error {
            return true
        }

        return false
    }

    func isTimeoutError(_ error: SwiftFulcrum.Client.Error) -> Bool {
        if case .client(.timeout) = error {
            return true
        }

        return false
    }

    func extractRequestIdentifier(from object: [String: Any]) throws -> String {
        guard let identifier = object["id"] as? String else {
            throw SupportError.missingRequestIdentifier
        }

        return identifier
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
