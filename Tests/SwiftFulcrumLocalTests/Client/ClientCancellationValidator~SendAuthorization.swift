// ClientCancellationValidator~SendAuthorization.swift

import Foundation
import Synchronization
import Testing
@testable import SwiftFulcrum

extension ClientCancellationValidator {
    enum AuthorizationWait: CaseIterable, Sendable {
        case startup, reconnect, transport
    }

    enum AuthorizationTime: CaseIterable, Sendable {
        case timely, equality, expired, notANumber, infinite

        var value: Double {
            switch self {
            case .timely: 199
            case .equality: 200
            case .expired: 201
            case .notANumber: .nan
            case .infinite: .infinity
            }
        }
    }

    @Test("Outbound authorization is evaluated after preparation and transport waits",
          .timeLimit(.minutes(1)), arguments: AuthorizationWait.allCases, AuthorizationTime.allCases)
    func authorizeBroadcastAfterWait(_ wait: AuthorizationWait, _ time: AuthorizationTime) async throws {
        let client: SwiftFulcrum.Client
        let transport: TransportTestActor
        if wait == .startup {
            transport = TransportTestActor()
            client = await SwiftFulcrum.Client(client: FulcrumNetworkClient(
                transport: transport, protocolNegotiation: .init()))
        } else {
            (client, transport) = try await makeStartedFulcrum()
        }
        let clock = AuthorizationClock()
        let authorization = SwiftFulcrum.Client.Call.SendAuthorization {
            clock.isAuthorized(before: 200)
        }
        let completion = BroadcastCompletion()
        if wait == .reconnect {
            // Let the guarded request start recovery so it must be waiting on this handshake.
            await transport.configureConnectionState(.disconnected)
        }
        if wait == .transport { await transport.configureOutgoingSendPaused(true) }

        let call = Task {
            do {
                let response = try await client.request(
                    SwiftFulcrum.API.blockchain.transaction.broadcast(rawTransaction: "010203"),
                    options: .init(timeout: .seconds(30), sendAuthorization: authorization))
                await completion.finish(.success(response.transactionHash))
            } catch let error as SwiftFulcrum.Client.Error {
                await completion.finish(.failure(error))
            } catch {
                await completion.finish(.failure(.client(.unknown(error))))
            }
        }

        do {
            if wait == .transport {
                let paused = await waitUntil(timeout: .seconds(2)) {
                    await transport.makePendingOutgoingSendCount() == 1
                }
                try #require(paused)
                #expect(clock.checkCount == 0)
                clock.set(time.value)
                await transport.configureOutgoingSendPaused(false)
            } else {
                let versionReply = try await transport.prepareVersionReply()
                if wait == .reconnect {
                    #expect(await transport.makeReconnectAttempts() == 1)
                    await transport.configureConnectionState(.connected)
                }
                // Only the version reply gates the request. Feature discovery runs independently.
                #expect(clock.checkCount == 0)
                clock.set(time.value)
                await transport.enqueueIncoming(versionReply)
                try await transport.completeFeatureDiscovery()
            }

            // Answer an unexpected submission too, so a broken guard fails without hanging.
            let settled = await waitUntil(timeout: .seconds(2)) {
                if await completion.result != nil { return true }
                return await self.broadcasts(on: transport).isEmpty == false
            }
            try #require(settled)
            let submitted = await broadcasts(on: transport)
            for request in submitted {
                #expect(request["params"] as? [String] == ["010203"])
                await transport.enqueueIncoming(.data(try TransportTestActor.encodeResponsePayload(
                    identifier: extractRequestIdentifier(from: request), result: String(repeating: "ab", count: 32))))
            }
            await call.value
            #expect(clock.checkCount == 1)
            let result = await completion.result
            if time == .timely {
                #expect(submitted.count == 1)
                #expect(result == .success(Data(repeating: 0xab, count: 32)))
            } else {
                #expect(submitted.isEmpty)
                #expect(result == .failure(.client(.sendNotAuthorized)))
            }
            await client.client.state.negotiatedSession.featuresTask?.value
            #expect(await client.makeInflightUnaryCallCount() == 0)
            await client.stop()
        } catch {
            call.cancel()
            await transport.configureOutgoingSendPaused(false)
            await client.stop()
            await call.value
            throw error
        }
    }

    @Test("Authorization applies to handoff and is not reevaluated after submission", .timeLimit(.minutes(1)))
    func preserveAlreadySubmittedBroadcastAfterAuthorizationExpires() async throws {
        let (client, transport) = try await makeStartedFulcrum()
        let clock = AuthorizationClock()
        await transport.pauseNextSendCompletion(method: "blockchain.transaction.broadcast")
        let call = Task {
            try await client.request(SwiftFulcrum.API.blockchain.transaction.broadcast(rawTransaction: "010203"),
                options: .init(timeout: .seconds(30), sendAuthorization: .init {
                    clock.isAuthorized(before: 200)
                }))
        }
        let request = try await TransportTestActor.decodeJSONObject(
            from: transport.dequeueOutgoing(method: "blockchain.transaction.broadcast")
        )
        let completionPaused = await waitUntil(timeout: .seconds(2)) {
            await transport.pausedSendCompletionContinuations.count == 1
        }
        if !completionPaused {
            call.cancel()
            await transport.resumeSendCompletion()
            await client.stop()
            _ = try? await call.value
        }
        try #require(completionPaused)
        clock.set(200)
        await transport.enqueueIncoming(.data(try TransportTestActor.encodeResponsePayload(
            identifier: extractRequestIdentifier(from: request), result: String(repeating: "ab", count: 32))))
        await transport.resumeSendCompletion()
        let response = try await call.value
        #expect(response.transactionHash == Data(repeating: 0xab, count: 32))
        #expect(await broadcasts(on: transport).count == 1)
        #expect(clock.checkCount == 1)
        await client.stop()
    }

    @Test("Subscriptions reject unary send authorization before starting transport",
          .timeLimit(.minutes(1)), arguments: [false, true])
    func rejectSendAuthorizationForSubscriptions(observed: Bool) async throws {
        let transport = TransportTestActor()
        let client = await SwiftFulcrum.Client(client: FulcrumNetworkClient(
            transport: transport, protocolNegotiation: .init()))
        let options = SwiftFulcrum.Client.Call.Options(sendAuthorization: .init { true })
        do {
            if observed {
                _ = try await client.subscribeObserved(SwiftFulcrum.API.blockchain.headers.subscribe,
                    options: options)
            } else {
                _ = try await client.subscribe(SwiftFulcrum.API.blockchain.headers.subscribe,
                    options: options)
            }
            Issue.record("A subscription must reject unary-only send authorization.")
        } catch let error as SwiftFulcrum.Client.Error {
            #expect(error == .client(.invalidConfiguration("sendAuthorization is supported only for unary requests.")))
        }
        #expect(await transport.sentMessages.isEmpty)
        #expect(await client.isRunning == false)
        #expect(await client.makeActiveSubscriptionCount() == 0)
        await client.stop()
    }

    private func broadcasts(on transport: TransportTestActor) async -> [[String: Any]] {
        await transport.sentMessages.compactMap {
            guard let object = try? TransportTestActor.decodeJSONObject(from: $0),
                  object["method"] as? String == "blockchain.transaction.broadcast" else { return nil }
            return object
        }
    }

    private final class AuthorizationClock: Sendable {
        private let state = Mutex((now: 100.0, checkCount: 0))

        func set(_ now: Double) { state.withLock { $0.now = now } }
        var checkCount: Int { state.withLock { $0.checkCount } }

        func isAuthorized(before expiry: Double) -> Bool {
            state.withLock {
                $0.checkCount += 1
                return $0.now.isFinite && $0.now > 0 && $0.now < expiry
            }
        }
    }

    private actor BroadcastCompletion {
        private(set) var result: Result<Data, SwiftFulcrum.Client.Error>?
        func finish(_ result: Result<Data, SwiftFulcrum.Client.Error>) { self.result = result }
    }
}
