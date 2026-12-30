import Foundation
import Testing
import UserNotifications
@testable import ntfy

/// ActionExecutor against canned HTTP answers from StatusProtocol
@MainActor
struct ActionExecutorTests {
    private func action(_ type: String = "http", url: String?, clear: Bool? = true) -> Action {
        Action(id: "a1", action: type, label: "Open door", url: url, clear: clear)
    }

    /// Runs the action for message "m1". Returns whether it succeeded, and the messages cleared by then.
    private func execute(_ action: Action) async -> (succeeded: Bool, cleared: [String]) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StatusProtocol.self]
        let session = URLSession(configuration: configuration)
        var cleared: [String] = []
        let succeeded = await withCheckedContinuation { continuation in
            ActionExecutor.execute(action, messageId: "m1", session: session, clear: { cleared.append($0) }) {
                continuation.resume(returning: $0)
            }
        }
        return (succeeded, cleared)
    }

    @Test(arguments: [200, 204])
    func httpClearsWhenTheRequestSucceeds(status: Int) async {
        let result = await execute(action(url: "https://example.com/\(status)"))
        #expect(result.succeeded)
        #expect(result.cleared == ["m1"])
    }

    /// The docs promise this: "If the request fails, the notification is not cleared"
    @Test(arguments: ["404", "500", "offline"])
    func httpKeepsTheNotificationWhenTheRequestFails(answer: String) async {
        let result = await execute(action(url: "https://example.com/\(answer)"))
        #expect(!result.succeeded)
        #expect(result.cleared.isEmpty)
    }

    @Test(arguments: [nil, false])
    func nothingIsClearedWithoutTheFlag(clear: Bool?) async {
        let result = await execute(action(url: "https://example.com/200", clear: clear))
        #expect(result.succeeded)
        #expect(result.cleared.isEmpty)
    }

    @Test(arguments: ["http", "view", "broadcast"])
    func anActionThatCannotRunKeepsTheNotification(type: String) async {
        let result = await execute(action(type, url: nil))
        #expect(!result.succeeded)
        #expect(result.cleared.isEmpty)
    }

    /// APNs picks the identifier of a pushed notification, so only the userInfo tells which message it shows
    @Test func deliveredNotificationsAreFoundByTheirMessage() {
        func request(_ identifier: String, messageId: String) -> UNNotificationRequest {
            let content = UNMutableNotificationContent()
            content.userInfo = ["id": messageId]
            return UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        }
        let requests = [request("pushed", messageId: "m1"), request("m1", messageId: "m1"), request("m2", messageId: "m2")]
        #expect(ActionExecutor.identifiers(of: requests, forMessage: "m1") == ["pushed", "m1"])
    }
}

/// Answers with the status in the URL's path, or fails if that isn't a number
private final class StatusProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let status = Int(url.lastPathComponent),
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
