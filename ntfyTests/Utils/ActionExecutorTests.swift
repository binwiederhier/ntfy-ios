import Foundation
import Testing
import UIKit
@testable import ntfy

/// iOS may suspend the app as soon as the completion handler is called, so it has to wait for the request.
/// UIKit also expects it on the main thread.
@MainActor
@Suite(.serialized)
struct ActionExecutorTests {
    init() {
        StubProtocol.reset()
        URLProtocol.registerClass(StubProtocol.self)
    }

    private func execute(_ type: String, url: String?) async {
        let action = Action(id: "a1", action: type, label: "Turn off", url: url)
        await withCheckedContinuation { continuation in
            ActionExecutor.execute(action) {
                #expect(Thread.isMainThread)
                #expect(StubProtocol.started == StubProtocol.finished)
                continuation.resume()
            }
        }
    }

    @Test func httpCompletesAfterTheRequest() async {
        await execute("http", url: "https://\(stubHost)/off")
        #expect(StubProtocol.finished == 1)
    }

    @Test func httpCompletesWhenTheRequestFails() async {
        StubProtocol.error = URLError(.notConnectedToInternet)
        await execute("http", url: "https://\(stubHost)/off")
        #expect(StubProtocol.finished == 1)
    }

    /// iOS ends the app if it is still waiting for a server when its background time has run out
    @Test func httpGivesUpWhenTheBackgroundTimeRunsOut() async throws {
        StubProtocol.answers = false
        // iOS says so through this handler, so catch it to call it right away
        var expirationHandler: (() -> Void)?
        let begin: @convention(block) (UIApplication, (() -> Void)?) -> UIBackgroundTaskIdentifier = { _, handler in
            expirationHandler = handler
            return .invalid
        }
        let selector = #selector(UIApplication.beginBackgroundTask(expirationHandler:))
        let method = try #require(class_getInstanceMethod(UIApplication.self, selector))
        let original = method_setImplementation(method, imp_implementationWithBlock(begin))
        defer { method_setImplementation(method, original) }

        let action = Action(id: "a1", action: "http", label: "Turn off", url: "https://\(stubHost)/off")
        let start = Date()
        await withCheckedContinuation { continuation in
            ActionExecutor.execute(action) { continuation.resume() }
            expirationHandler?()
        }
        #expect(Date().timeIntervalSince(start) < 10)
    }

    @Test(arguments: [("http", nil), ("http", ""), ("view", nil), ("broadcast", nil)] as [(String, String?)])
    func completesWhenThereIsNothingToDo(type: String, url: String?) async {
        await execute(type, url: url)
        #expect(StubProtocol.started == 0)
    }
}

private let stubHost = "action.invalid"

/// Answers requests to `stubHost` after a moment, so that completing too early shows
private final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var answers = true
    nonisolated(unsafe) static var error: URLError?
    nonisolated(unsafe) static var started = 0
    nonisolated(unsafe) static var finished = 0

    static func reset() {
        answers = true
        error = nil
        started = 0
        finished = 0
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == stubHost
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        StubProtocol.started += 1
        guard StubProtocol.answers else { return }
        Thread.sleep(forTimeInterval: 0.1)
        StubProtocol.finished += 1
        if let error = StubProtocol.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
