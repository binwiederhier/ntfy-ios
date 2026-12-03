import Foundation
import Testing
@testable import ntfy

/// Downloads from a server on the loopback interface, through the same code the app uses.
/// They use the app's own header store, so the server's headers are removed again afterwards.
@Suite(.serialized)
struct AttachmentFileStoreTests {
    @Test func downloadsCarryTheServersCustomHeadersAndUser() async throws {
        let server = try await LocalTestServer(responseBody: Data("attachment".utf8))
        ServerConfigStore.shared.saveHeaders(baseUrl: server.baseUrl, headers: ["X-Token": "secret"])
        defer { ServerConfigStore.shared.deleteHeaders(baseUrl: server.baseUrl) }

        let notificationID = "test-\(UUID().uuidString)"
        let url = URL(string: "\(server.baseUrl)/file/\(notificationID).txt")!
        let downloaded = try await AttachmentFileStore.download(
            notificationID: notificationID,
            remoteUrl: url,
            attachment: MessageAttachment(name: "note.txt", type: "text/plain", size: nil, expires: nil, url: url.absoluteString),
            authorizationHeader: BasicUser(username: "phil", password: "secret").toHeader()
        )
        defer { try? FileManager.default.removeItem(at: downloaded.localFileUrl) }

        #expect(try Data(contentsOf: downloaded.localFileUrl) == Data("attachment".utf8))
        let request = try #require(server.requests.first)
        #expect(request.headers["x-token"] == "secret")
        #expect(request.headers["authorization"] == "Basic cGhpbDpzZWNyZXQ=")
    }

    @Test func downloadsFromAnotherHostDoNot() async throws {
        let server = try await LocalTestServer(responseBody: Data("attachment".utf8))
        // The same server under another name, so only the host differs.
        let otherBaseUrl = server.baseUrl.replacingOccurrences(of: "127.0.0.1", with: "localhost")
        ServerConfigStore.shared.saveHeaders(baseUrl: server.baseUrl, headers: ["X-Token": "secret"])
        defer { ServerConfigStore.shared.deleteHeaders(baseUrl: server.baseUrl) }

        let notificationID = "test-\(UUID().uuidString)"
        let url = URL(string: "\(otherBaseUrl)/file/\(notificationID).txt")!
        let downloaded = try await AttachmentFileStore.download(
            notificationID: notificationID,
            remoteUrl: url,
            attachment: MessageAttachment(name: "note.txt", type: "text/plain", size: nil, expires: nil, url: url.absoluteString),
            authorizationHeader: nil
        )
        defer { try? FileManager.default.removeItem(at: downloaded.localFileUrl) }

        let request = try #require(server.requests.first)
        #expect(request.headers["x-token"] == nil)
    }
}
