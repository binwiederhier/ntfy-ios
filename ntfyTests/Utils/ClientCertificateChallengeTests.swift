import Foundation
import Testing
@testable import ntfy

/// Some of these use the app's own store, because that is what the app's sessions read; they
/// add a certificate for a host nothing else uses and remove it again.
@Suite(.serialized)
struct ClientCertificateChallengeTests {
    // MARK: Answering challenges

    @Test func aServerAskingForACertificateGetsItsOwn() async throws {
        try await TemporaryServerConfigStore.with { store in
            try store.saveClientCertificate(baseUrl: "https://ntfy.example.com", certificate: try clientCertificate())
            let (disposition, credential) = await answer(
                ClientCertificateChallengeHandler(store: store),
                challenge(NSURLAuthenticationMethodClientCertificate),
                requestUrl: "https://ntfy.example.com/alerts/json"
            )
            #expect(disposition == .useCredential)
            #expect(credential?.identity != nil)
            // The test CA's certificate, which the file carries along with the client's own.
            #expect(credential?.certificates.count == 1)
        }
    }

    @Test func otherServersGetNoCertificate() async throws {
        try await TemporaryServerConfigStore.with { store in
            try store.saveClientCertificate(baseUrl: "https://ntfy.example.com", certificate: try clientCertificate())
            let (disposition, credential) = await answer(
                ClientCertificateChallengeHandler(store: store),
                challenge(NSURLAuthenticationMethodClientCertificate, host: "other.example.com"),
                requestUrl: "https://other.example.com/alerts/json"
            )
            #expect(disposition == .performDefaultHandling)
            #expect(credential == nil)
        }
    }

    @Test func serverTrustIsLeftToTheSystem() async throws {
        try await TemporaryServerConfigStore.with { store in
            try store.saveClientCertificate(baseUrl: "https://ntfy.example.com", certificate: try clientCertificate())
            let (disposition, credential) = await answer(
                ClientCertificateChallengeHandler(store: store),
                challenge(NSURLAuthenticationMethodServerTrust),
                requestUrl: "https://ntfy.example.com/alerts/json"
            )
            #expect(disposition == .performDefaultHandling)
            #expect(credential == nil)
        }
    }

    @Test func aCertificateThatNoLongerImportsIsNotSent() async throws {
        try await TemporaryServerConfigStore.with { store in
            var broken = try clientCertificate()
            broken.passphrase = "changed"
            try store.saveClientCertificate(baseUrl: "https://ntfy.example.com", certificate: broken)
            let (disposition, _) = await answer(
                ClientCertificateChallengeHandler(store: store),
                challenge(NSURLAuthenticationMethodClientCertificate),
                requestUrl: "https://ntfy.example.com/alerts/json"
            )
            #expect(disposition == .performDefaultHandling)
        }
    }

    // MARK: Wiring

    @Test func sessionsFromApiServiceAnswerChallenges() {
        #expect(ApiService.newSession(configuration: .default).delegate is ClientCertificateChallengeHandler)
    }

    @Test func attachmentDownloadsAnswerChallenges() async throws {
        let baseUrl = "https://\(UUID().uuidString.lowercased()).example.com"
        try ServerConfigStore.shared.saveClientCertificate(baseUrl: baseUrl, certificate: try clientCertificate())
        defer { ServerConfigStore.shared.deleteClientCertificate(baseUrl: baseUrl) }

        let delegate = DownloadDelegate(maxSize: nil, onProgress: nil)
        let session = ApiService.newSession(configuration: .ephemeral, delegate: delegate)
        defer { session.invalidateAndCancel() }
        // Never resumed; it only gives the delegate a request URL to match.
        let task = session.downloadTask(with: URL(string: "\(baseUrl)/file/abc.jpg")!)
        let (disposition, credential) = await withCheckedContinuation { continuation in
            delegate.urlSession(session, task: task, didReceive: challenge(NSURLAuthenticationMethodClientCertificate)) {
                continuation.resume(returning: ($0, $1))
            }
        }
        #expect(disposition == .useCredential)
        #expect(credential?.identity != nil)
    }

    // MARK: A real handshake

    /// A TLS server on the loopback interface that refuses any client without a certificate.
    /// The client trusts the test server explicitly, since the test CA is not trusted by the
    /// system, and passes every other challenge to the handler under test.
    @Test func mutualTlsHandshakeWithAServerThatRequiresACertificate() async throws {
        let server = try await LocalTestServer(tls: .init(identity: TestCertificates.identity(TestCertificates.server), requireClientCertificate: true))
        try await TemporaryServerConfigStore.with { store in
            try store.saveClientCertificate(baseUrl: server.baseUrl, certificate: try clientCertificate())
            let (data, response) = try await session(trusting: server, handler: ClientCertificateChallengeHandler(store: store))
                .data(from: URL(string: "\(server.baseUrl)/alerts/json")!)

            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(data == Data("ok".utf8))
            #expect(server.requests.first?.clientCertificateSubject == TestCertificates.clientSubject)
        }
    }

    @Test func withoutACertificateThatServerRefusesTheConnection() async throws {
        let server = try await LocalTestServer(tls: .init(identity: TestCertificates.identity(TestCertificates.server), requireClientCertificate: true))
        try await TemporaryServerConfigStore.with { store in
            try await expectRefused(session(trusting: server, handler: ClientCertificateChallengeHandler(store: store)), server: server)
            #expect(server.requests.isEmpty)
        }
    }

    /// With the same default session configuration, and so the same credential storage, as the app.
    @Test func aDeletedCertificateIsNotPresentedAgain() async throws {
        let server = try await LocalTestServer(tls: .init(identity: TestCertificates.identity(TestCertificates.server), requireClientCertificate: true))
        try await TemporaryServerConfigStore.with { store in
            let handler = ClientCertificateChallengeHandler(store: store)
            try store.saveClientCertificate(baseUrl: server.baseUrl, certificate: try clientCertificate())
            _ = try await session(trusting: server, handler: handler).data(from: URL(string: "\(server.baseUrl)/alerts/json")!)

            store.deleteClientCertificate(baseUrl: server.baseUrl)
            try await expectRefused(session(trusting: server, handler: handler), server: server)
            #expect(server.requests.count == 1)
        }
    }

    // MARK: Helpers

    private func clientCertificate() throws -> ClientCertificate {
        try ClientCertificate.load(pkcs12: TestCertificates.clientAes, passphrase: TestCertificates.passphrase)
    }

    private func challenge(_ method: String, host: String = "ntfy.example.com") -> URLAuthenticationChallenge {
        URLAuthenticationChallenge(
            protectionSpace: URLProtectionSpace(host: host, port: 443, protocol: "https", realm: nil, authenticationMethod: method),
            proposedCredential: nil,
            previousFailureCount: 0,
            failureResponse: nil,
            error: nil,
            sender: ChallengeSender()
        )
    }

    private func answer(
        _ handler: ClientCertificateChallengeHandler,
        _ challenge: URLAuthenticationChallenge,
        requestUrl: String
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await withCheckedContinuation { continuation in
            handler.handle(challenge, requestUrl: URL(string: requestUrl)) {
                continuation.resume(returning: ($0, $1))
            }
        }
    }

    private func session(trusting server: LocalTestServer, handler: ClientCertificateChallengeHandler) -> URLSession {
        URLSession(configuration: .default, delegate: TrustingTestServer(handler: handler), delegateQueue: nil)
    }

    /// Refused in the TLS handshake, as opposed to failing for some unrelated reason.
    private func expectRefused(_ session: URLSession, server: LocalTestServer) async throws {
        do {
            _ = try await session.data(from: URL(string: "\(server.baseUrl)/alerts/json")!)
            Issue.record("The server accepted a client without a certificate")
        } catch let error as URLError {
            let handshakeFailures: [URLError.Code] = [.secureConnectionFailed, .clientCertificateRequired, .clientCertificateRejected, .networkConnectionLost]
            #expect(handshakeFailures.contains(error.code), "unexpected error \(error.code.rawValue)")
        }
    }
}

/// URLAuthenticationChallenge needs a sender; the handler answers through its completion
/// handler instead, so nothing here is called.
private final class ChallengeSender: NSObject, URLAuthenticationChallengeSender {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
}

private final class TrustingTestServer: NSObject, URLSessionTaskDelegate {
    private let handler: ClientCertificateChallengeHandler

    init(handler: ClientCertificateChallengeHandler) {
        self.handler = handler
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            handler.urlSession(session, task: task, didReceive: challenge, completionHandler: completionHandler)
        }
    }
}
