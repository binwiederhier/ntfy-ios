import Foundation
import Testing
@testable import ntfy

/// ApiService against canned HTTP answers from StubProtocol
@MainActor
@Suite(.serialized)
struct ApiServiceTests {
    private let store = Store(inMemory: true)
    private let api = ApiService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return configuration
    }

    init() {
        StubProtocol.reset()
    }

    private func subscription(topic: String = "alerts", lastId: String? = nil) -> Subscription {
        let subscription = store.saveSubscription(baseUrl: "https://\(stubHost)", topic: topic)
        subscription.lastNotificationId = lastId
        return subscription
    }

    private func line(_ id: String, time: Int = 1, message: String = "hi") -> String {
        #"{"id":"\#(id)","time":\#(time),"event":"message","topic":"alerts","message":"\#(message)"}"#
    }

    private func poll(_ subscription: Subscription, user: BasicUser? = nil) async -> ([Message]?, Error?) {
        await withCheckedContinuation { continuation in
            api.poll(subscription: subscription, user: user) { messages, error in
                continuation.resume(returning: (messages, error))
            }
        }
    }

    @Test func pollAsksSinceTheCursorAndParsesEachLine() async throws {
        StubProtocol.reply = .init(body: line("a", time: 5) + "\n" + line("b", time: 6) + "\n")

        let (messages, error) = await poll(subscription(lastId: "x1"))
        #expect(error == nil)
        #expect(messages?.map(\.id) == ["a", "b"])
        #expect(messages?.map(\.time) == [5, 6])
        let request = try #require(StubProtocol.requests.first)
        #expect(request.url?.absoluteString == "https://\(stubHost)/alerts/json?poll=1&since=x1")
    }

    @Test func firstPollAsksForAll() async throws {
        StubProtocol.reply = .init(body: "")

        let (messages, _) = await poll(subscription())
        #expect(messages?.isEmpty == true)
        #expect(StubProtocol.requests.first?.url?.query == "poll=1&since=all")
    }

    @Test func pollSendsTheUsersCredentials() async throws {
        StubProtocol.reply = .init(body: "")
        let user = BasicUser(username: "phil", password: "secret")

        _ = await poll(subscription(), user: user)
        #expect(StubProtocol.requests.first?.value(forHTTPHeaderField: "Authorization") == user.toHeader())
        #expect(StubProtocol.requests.first?.value(forHTTPHeaderField: "User-Agent") == ApiService.userAgent)
    }

    @Test(arguments: [401, 403, 500])
    func pollFailsOnAnErrorStatus(status: Int) async {
        StubProtocol.reply = .init(status: status, body: #"{"code":40101}"#)

        let (messages, error) = await poll(subscription())
        #expect(messages == nil)
        #expect((error as? URLError)?.code == .badServerResponse)
    }

    /// One bad line fails the poll, so the cursor doesn't move past messages that were never stored
    @Test func pollFailsOnAMalformedLine() async {
        StubProtocol.reply = .init(body: line("a") + "\nnot json\n")

        let (messages, error) = await poll(subscription())
        #expect(messages == nil)
        #expect(error != nil)
    }

    @Test func pollByIdAsksForThatMessage() async throws {
        StubProtocol.reply = .init(body: line("m1", message: "full text"))

        let message: Message? = await withCheckedContinuation { continuation in
            api.poll(baseUrl: "https://\(stubHost)", topic: "alerts", messageId: "m1", user: nil) { message, _ in
                continuation.resume(returning: message)
            }
        }
        #expect(message?.message == "full text")
        #expect(StubProtocol.requests.first?.url?.query == "poll=1&id=m1")
    }

    @Test func publishSendsTitlePriorityAndTags() async throws {
        StubProtocol.reply = .init(body: line("p1"))

        await withCheckedContinuation { continuation in
            api.publish(subscription: subscription(), user: nil, message: "body", title: "T", priority: 5, tags: ["a", "b"]) { _ in
                continuation.resume()
            }
        }
        let request = try #require(StubProtocol.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Title") == "T")
        #expect(request.value(forHTTPHeaderField: "Priority") == "5")
        #expect(request.value(forHTTPHeaderField: "Tags") == "a,b")
        #expect(StubProtocol.bodies.first == Data("body".utf8))
    }

    @Test func registerDevicePostsTheStateAsJson() async throws {
        StubProtocol.reply = .init(body: #"{"success":true,"id":"d_x","requested_delivery":"device","rejected":[]}"#)
        let registration = DeviceDeliveryRequestFixture.make()

        let outcome: DeviceRegistrationOutcome = await withCheckedContinuation { continuation in
            api.registerDevice(registration, user: nil) { continuation.resume(returning: $0) }
        }
        #expect(outcome == .registered(DeviceRegistrationResponse(success: true, id: "d_x", requestedDelivery: .device, rejected: [])))
        let request = try #require(StubProtocol.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == devicesUrl(baseUrl: Config.appBaseUrl))
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let data = try #require(StubProtocol.bodies.first)
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["fid"] as? String == "fid1")
        #expect(body["delivery"] as? String == "topic")
    }

    @Test func deleteDeviceDeletesById() async throws {
        StubProtocol.reply = .init(body: #"{"success":true}"#)

        let outcome: DeviceRegistrationOutcome = await withCheckedContinuation { continuation in
            api.deleteDevice(id: "d_x", user: nil) { continuation.resume(returning: $0) }
        }
        #expect(outcome == .deleted)
        #expect(StubProtocol.requests.first?.httpMethod == "DELETE")
        #expect(StubProtocol.requests.first?.url?.absoluteString == devicesUrl(baseUrl: Config.appBaseUrl) + "/d_x")
    }

    /// "Send test notification" refreshes on success and shows the error otherwise, so every answer must call back
    @Test(arguments: [(200, false), (403, true), (500, true)])
    func publishReportsTheOutcome(status: Int, failed: Bool) async {
        StubProtocol.reply = .init(status: status, body: "")

        let error: Error? = await withCheckedContinuation { continuation in
            api.publish(subscription: subscription(), user: nil, message: "body", title: "T") { continuation.resume(returning: $0) }
        }
        #expect((error != nil) == failed)
    }

    /// The alert tells the user why: the status and the server's own reason
    @Test func publishErrorNamesTheServersReason() async {
        StubProtocol.reply = .init(status: 403, body: #"{"code":40301,"http":403,"error":"forbidden"}"#)

        let error: Error? = await withCheckedContinuation { continuation in
            api.publish(subscription: subscription(), user: nil, message: "body", title: "T") { continuation.resume(returning: $0) }
        }
        #expect(error?.localizedDescription == "The server answered 403: forbidden")
    }

    @Test(arguments: [
        (200, #"{"success":true}"#, "success"),
        (200, #"{"success":false}"#, "error"),
        (200, "<html>", "error"),
        (401, "", "unauthorized"),
        (403, "", "unauthorized"),
        (502, "", "error"),
    ])
    func checkAuthMapsTheAnswer(status: Int, body: String, expected: String) async {
        StubProtocol.reply = .init(status: status, body: body)

        let result: AuthResult = await withCheckedContinuation { continuation in
            api.checkAuth(baseUrl: "https://\(stubHost)", topic: "alerts", user: nil) { result in
                continuation.resume(returning: result)
            }
        }
        switch (result, expected) {
        case (.Success, "success"), (.Unauthorized, "unauthorized"), (.Error, "error"):
            break
        default:
            Issue.record("got \(result), expected \(expected)")
        }
    }
}

private let stubHost = "stub.ntfy.test"

private enum DeviceDeliveryRequestFixture {
    static func make() -> DeviceRegistrationRequest {
        DeviceRegistrar.makeRequest(
            subscriptions: [DeviceSubscription(baseUrl: "https://ntfy.sh", topic: "alerts")],
            id: nil, fid: "fid1", version: "1.0", delivery: .topic
        )
    }
}

/// Answers every request with `reply`, and records what was sent
private final class StubProtocol: URLProtocol {
    struct Reply {
        var status = 200
        var body = ""
    }

    nonisolated(unsafe) static var reply = Reply()
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var bodies: [Data] = []

    static func reset() {
        reply = Reply()
        requests = []
        bodies = []
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        StubProtocol.requests.append(request)
        StubProtocol.bodies.append(request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: StubProtocol.reply.status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(StubProtocol.reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
