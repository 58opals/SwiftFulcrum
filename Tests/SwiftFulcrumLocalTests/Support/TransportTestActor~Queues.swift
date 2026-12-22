// TransportTestActor~Queues.swift

import Foundation
@testable import SwiftFulcrum

extension TransportTestActor {
    func enqueueIncoming(_ message: URLSessionWebSocketTask.Message) {
        incomingBuffer.append(.success(message))
        flushIncomingBuffer()
    }

    func enqueueLifecycleEvent(_ event: SwiftFulcrum.Transport.State.Event) {
        apply(event)
        for continuation in lifecycleContinuationsBySubscriberIdentifier.values {
            continuation.yield(event)
        }
    }

    func dequeueOutgoing() async -> URLSessionWebSocketTask.Message {
        if !outgoingQueue.isEmpty {
            return outgoingQueue.removeFirst()
        }
        return await withCheckedContinuation { continuation in
            pendingOutgoingContinuations.append(continuation)
        }
    }

    func dequeueOutgoing(method: String) async throws -> URLSessionWebSocketTask.Message {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        repeat {
            if let index = outgoingQueue.firstIndex(where: { message in
                (try? Self.decodeJSONObject(from: message)["method"] as? String) == method
            }) {
                return outgoingQueue.remove(at: index)
            }
            try await Task.sleep(for: .milliseconds(1))
        } while clock.now < deadline
        throw SwiftFulcrum.Client.Error.client(.timeout(.seconds(2)))
    }

    func flushIncomingBuffer() {
        guard let incomingContinuation else { return }
        for entry in incomingBuffer {
            switch entry {
            case .success(let message):
                incomingContinuation.yield(message)
            case .failure(let error):
                incomingContinuation.finish(throwing: error)
            }
        }
        incomingBuffer.removeAll()
    }

    func flushConnectionStateBuffer() {
        guard !connectionStateContinuationsBySubscriberIdentifier.isEmpty else { return }
        for state in connectionStateBuffer {
            for continuation in connectionStateContinuationsBySubscriberIdentifier.values {
                continuation.yield(state)
            }
        }
        connectionStateBuffer.removeAll()
    }
}
