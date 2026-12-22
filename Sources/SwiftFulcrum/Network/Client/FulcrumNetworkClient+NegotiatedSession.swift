// FulcrumNetworkClient+NegotiatedSession.swift

import Foundation

extension FulcrumNetworkClient {
    struct NegotiatedSession: Sendable {
        let generationIdentifier = UUID()
        var reconnectSuccessCount: Int?
        var recoveryGeneration: UInt64?
        var negotiatedProtocol: SwiftFulcrum.ProtocolVersion?
        var serverSoftwareVersion: String?
        var serverFeatures: ServerFeatures?
        var featuresTask: Task<Void, Never>?
        var negotiationTask: Task<Void, Swift.Error>?
        var negotiationWaiterCount = 0
        let negotiationCancellationCoordinator = SharedTaskCancellationCoordinator()
    }
}
