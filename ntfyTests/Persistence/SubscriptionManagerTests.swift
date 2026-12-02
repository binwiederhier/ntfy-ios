import Foundation
import Network
import Testing
@testable import ntfy

@MainActor
struct SubscriptionManagerTests {
    let store = Store(inMemory: true)
    let pollErrors = PollErrors()

    private var manager: SubscriptionManager {
        SubscriptionManager(store: store, pollErrors: pollErrors)
    }

    @Test(arguments: [401, 403])
    func pollRecordsAccessDenied(statusCode: Int) async throws {
        let server = try await StatusServer(statusCode: statusCode)
        let subscription = store.saveSubscription(baseUrl: server.baseUrl, topic: "garage")

        await poll(subscription)

        #expect((pollErrors.error(for: subscription) as? URLError)?.code == .userAuthenticationRequired)
    }

    @Test func pollRecordsUnexpectedResponse() async throws {
        let server = try await StatusServer(statusCode: 500)
        let subscription = store.saveSubscription(baseUrl: server.baseUrl, topic: "garage")

        await poll(subscription)

        let error = try #require(pollErrors.error(for: subscription) as? URLError)
        #expect(error.code == .badServerResponse)
        #expect(error.localizedDescription == "Unexpected response from server: 500")
    }

    @Test func pollRecordsUnreachableServer() async throws {
        let subscription = store.saveSubscription(baseUrl: try await StatusServer.closedPortBaseUrl(), topic: "garage")

        await poll(subscription)

        #expect((pollErrors.error(for: subscription) as? URLError)?.code == .cannotConnectToHost)
    }

    @Test func successfulPollClearsError() async throws {
        let server = try await StatusServer(statusCode: 401)
        let subscription = store.saveSubscription(baseUrl: server.baseUrl, topic: "garage")
        await poll(subscription)
        #expect(pollErrors.error(for: subscription) != nil)

        server.statusCode = 200
        await poll(subscription)

        #expect(pollErrors.error(for: subscription) == nil)
    }

    @Test func failedPollRecordsWhenItFailed() async throws {
        let server = try await StatusServer(statusCode: 500)
        let subscription = store.saveSubscription(baseUrl: server.baseUrl, topic: "garage")
        let before = Date()

        await poll(subscription)

        let failure = try #require(pollErrors.failure(for: subscription))
        #expect(failure.date >= before)
        #expect(failure.date <= Date())
    }

    @Test func newerFailureReplacesTheTime() throws {
        let subscription = store.saveSubscription(baseUrl: "https://ntfy.example", topic: "garage")
        let first = Date(timeIntervalSince1970: 1_800_000_000)
        let second = first.addingTimeInterval(3600)

        pollErrors.set(URLError(.cannotConnectToHost), for: subscription.urlString(), at: first)
        pollErrors.set(URLError(.timedOut), for: subscription.urlString(), at: second)

        let failure = try #require(pollErrors.failure(for: subscription))
        #expect(failure.date == second)
        #expect((failure.error as? URLError)?.code == .timedOut)
    }

    @Test func successClearsTheTime() {
        let subscription = store.saveSubscription(baseUrl: "https://ntfy.example", topic: "garage")
        pollErrors.set(URLError(.timedOut), for: subscription.urlString(), at: Date(timeIntervalSince1970: 1_800_000_000))

        pollErrors.set(nil, for: subscription.urlString())

        #expect(pollErrors.failure(for: subscription) == nil)
    }

    /// Polls, then waits for the result to be recorded, which happens on the main queue.
    private func poll(_ subscription: Subscription) async {
        await withCheckedContinuation { continuation in
            manager.poll(subscription) { _ in continuation.resume() }
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

/// An HTTP server on the loopback interface that answers every request with one status code and
/// an empty body, so tests can run the app's real polling code against a failing server.
private final class StatusServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "StatusServer")
    private let lock = NSLock()
    private var currentStatusCode: Int

    /// Changing it affects the next request.
    var statusCode: Int {
        get {
            lock.lock()
            defer { lock.unlock() }
            return currentStatusCode
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            currentStatusCode = newValue
        }
    }

    var baseUrl: String {
        "http://127.0.0.1:\(listener.port?.rawValue ?? 0)"
    }

    /// Starts listening on a free port and returns once the port is known.
    init(statusCode: Int) async throws {
        currentStatusCode = statusCode
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            self?.serve(connection)
        }
        try await withCheckedThrowingContinuation { [listener, queue] (continuation: CheckedContinuation<Void, Error>) in
            // Cleared after the first ready or failed state, so the continuation resumes once.
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume()
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    deinit {
        listener.cancel()
    }

    /// The URL of a port nothing listens on: one a server just released.
    static func closedPortBaseUrl() async throws -> String {
        let server = try await StatusServer(statusCode: 200)
        let baseUrl = server.baseUrl
        server.listener.cancel()
        return baseUrl
    }

    /// Reads the request head, answers, and closes. The poll is a GET, so there is no body to wait for.
    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] _, _, _, _ in
            guard let self else { return }
            let response = "HTTP/1.1 \(self.statusCode) Status\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }
}
