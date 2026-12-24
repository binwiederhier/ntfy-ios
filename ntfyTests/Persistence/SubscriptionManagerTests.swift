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

    @Test(arguments: [401, 403])
    func accessDeniedMessagePointsAtTheUser(statusCode: Int) async throws {
        let server = try await StatusServer(statusCode: statusCode)
        let subscription = store.saveSubscription(baseUrl: server.baseUrl, topic: "garage")

        await poll(subscription)

        let error = try #require(pollErrors.error(for: subscription))
        #expect(PollErrors.message(for: error) == "Access denied. Check the user for this server in Settings.")
    }

    @Test func unreachableServerMessageUsesTheSystemDescription() async throws {
        let subscription = store.saveSubscription(baseUrl: try await StatusServer.closedPortBaseUrl(), topic: "garage")

        await poll(subscription)

        let error = try #require(pollErrors.error(for: subscription))
        let message = PollErrors.message(for: error)
        #expect(message == error.localizedDescription)
        // A URLError with no description of its own reads "The operation couldn't be completed. (NSURLErrorDomain ...)"
        #expect(!message.contains("NSURLErrorDomain"))
    }

    @Test func refreshReturnsWithEveryResultRecorded() async throws {
        let deniedServer = try await StatusServer(statusCode: 401)
        let workingServer = try await StatusServer(statusCode: 200)
        let denied = store.saveSubscription(baseUrl: deniedServer.baseUrl, topic: "garage")
        let unreachable = store.saveSubscription(baseUrl: try await StatusServer.closedPortBaseUrl(), topic: "garage")
        let working = store.saveSubscription(baseUrl: workingServer.baseUrl, topic: "garage")

        await manager.refresh([denied, unreachable, working])

        #expect((pollErrors.error(for: denied) as? URLError)?.code == .userAuthenticationRequired)
        #expect((pollErrors.error(for: unreachable) as? URLError)?.code == .cannotConnectToHost)
        #expect(pollErrors.error(for: working) == nil)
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

    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let english = Locale(identifier: "en_US")

    /// Seconds before `now` and the age shown for them. Typed up front: as an inline literal in
    /// `@Test(arguments:)` it is too slow for the compiler to type-check.
    private static let ages: [(TimeInterval, String)] = [
        (0, "now"),
        (45, "45 sec. ago"),
        (3 * 60, "3 min. ago"),
        (3 * 3600, "3 hr. ago"),
        (24 * 3600, "yesterday"),
        (3 * 24 * 3600, "3 days ago")
    ]

    @Test(arguments: ages)
    func ageSaysHowLongAgo(secondsAgo: TimeInterval, expected: String) {
        let failed = Self.now.addingTimeInterval(-secondsAgo)
        #expect(PollErrors.age(of: failed, relativeTo: Self.now, locale: Self.english) == expected)
    }

    @Test func ageOfAFailureAfterNowIsNow() {
        let failed = Self.now.addingTimeInterval(120)
        #expect(PollErrors.age(of: failed, relativeTo: Self.now, locale: Self.english) == "now")
    }

    @Test func summaryAppendsTheAge() {
        let failure = PollErrors.Failure(error: URLError(.userAuthenticationRequired), date: Self.now.addingTimeInterval(-3 * 3600))
        #expect(PollErrors.summary(of: failure, relativeTo: Self.now, locale: Self.english)
            == "Access denied. Check the user for this server in Settings. · 3 hr. ago")
    }

    private func poll(_ subscription: Subscription) async {
        await manager.refresh([subscription])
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
