import Foundation
import Testing
@testable import ntfy

/// These run against the simulator's real keychain, the same storage the app uses.
struct ServerConfigStoreTests {
    @Test func savedHeadersAreReadBack() {
        TemporaryServerConfigStore.with { store in
            store.saveHeaders(baseUrl: "https://ntfy.example.com", headers: ["X-Token": "secret"])
            #expect(store.getHeaders(baseUrl: "https://ntfy.example.com") == ["X-Token": "secret"])
        }
    }

    @Test func savingAgainReplacesTheHeaders() {
        TemporaryServerConfigStore.with { store in
            store.saveHeaders(baseUrl: "https://ntfy.example.com", headers: ["X-A": "1", "X-B": "2"])
            store.saveHeaders(baseUrl: "https://ntfy.example.com", headers: ["X-B": "3"])
            #expect(store.getHeaders(baseUrl: "https://ntfy.example.com") == ["X-B": "3"])
        }
    }

    @Test func baseUrlsAreNormalized() {
        TemporaryServerConfigStore.with { store in
            store.saveHeaders(baseUrl: "https://ntfy.example.com/", headers: ["X-Token": "secret"])
            #expect(store.getHeaders(baseUrl: " https://ntfy.example.com ") == ["X-Token": "secret"])
            #expect(store.allConfiguredBaseUrls() == ["https://ntfy.example.com"])
        }
    }

    @Test func headersAreKeptPerServer() {
        TemporaryServerConfigStore.with { store in
            store.saveHeaders(baseUrl: "https://b.example.com", headers: ["X-Token": "b"])
            store.saveHeaders(baseUrl: "https://a.example.com", headers: ["X-Token": "a"])
            #expect(store.allConfiguredBaseUrls() == ["https://a.example.com", "https://b.example.com"])
            #expect(store.getHeaders(baseUrl: "https://a.example.com") == ["X-Token": "a"])
        }
    }

    @Test func savingNoHeadersRemovesTheServer() {
        TemporaryServerConfigStore.with { store in
            store.saveHeaders(baseUrl: "https://ntfy.example.com", headers: ["X-Token": "secret"])
            store.saveHeaders(baseUrl: "https://ntfy.example.com", headers: [:])
            #expect(store.allConfiguredBaseUrls().isEmpty)
        }
    }

    @Test func deletingRemovesOnlyThatServer() {
        TemporaryServerConfigStore.with { store in
            store.saveHeaders(baseUrl: "https://a.example.com", headers: ["X-Token": "a"])
            store.saveHeaders(baseUrl: "https://b.example.com", headers: ["X-Token": "b"])
            store.deleteHeaders(baseUrl: "https://a.example.com")
            #expect(store.allConfiguredBaseUrls() == ["https://b.example.com"])
        }
    }

    @Test(arguments: [
        ("https://ntfy.example.com", "https://ntfy.example.com/alerts/json?poll=1", true),
        ("https://ntfy.example.com", "https://NTFY.example.com:443/file/abc.jpg", true),
        ("https://ntfy.example.com:443", "https://ntfy.example.com/alerts", true),
        ("http://ntfy.example.com", "http://ntfy.example.com:80/alerts", true),
        ("https://ntfy.example.com:8443", "https://ntfy.example.com:8443/alerts", true),
        ("https://example.com/ntfy", "https://example.com/ntfy/alerts/json", true),
        ("https://example.com/ntfy/", "https://example.com/ntfy/file/abc.jpg", true),
        ("https://ntfy.example.com", "http://ntfy.example.com/alerts", false),
        ("https://ntfy.example.com", "https://ntfy.example.com:8443/alerts", false),
        ("https://ntfy.example.com", "https://attachments.example.com/file.jpg", false),
        ("https://ntfy.example.com", "https://ntfy.example.com.evil.test/alerts", false),
        ("https://example.com/ntfy", "https://example.com/alerts", false),
        ("https://example.com/ntfy", "https://example.com/ntfy-other/alerts", false)
    ])
    func requestsBelongToTheServerTheyAddress(baseUrl: String, requestUrl: String, matches: Bool) {
        let found = ServerConfigStore.baseUrl(for: URL(string: requestUrl)!, among: [baseUrl])
        #expect((found == baseUrl) == matches)
    }

    @Test func theMostSpecificServerWins() {
        let servers = ["https://example.com", "https://example.com/ntfy", "https://example.com/ntfy/sub"]
        #expect(ServerConfigStore.baseUrl(for: URL(string: "https://example.com/ntfy/alerts")!, among: servers) == "https://example.com/ntfy")
        #expect(ServerConfigStore.baseUrl(for: URL(string: "https://example.com/ntfy/sub/alerts")!, among: servers) == "https://example.com/ntfy/sub")
        #expect(ServerConfigStore.baseUrl(for: URL(string: "https://example.com/alerts")!, among: servers) == "https://example.com")
    }

    @Test(arguments: [
        ("https://ntfy.example.com", "https://ntfy.example.com", true),
        ("https://ntfy.example.com", "https://ntfy.example.com:443", true),
        ("https://ntfy.example.com:443", "https://NTFY.example.com/", true),
        ("https://example.com", "https://example.com/ntfy", true),
        ("https://example.com/ntfy", "https://example.com", true),
        ("https://ntfy.example.com", "https://other.example.com", false),
        ("https://ntfy.example.com", "http://ntfy.example.com", false),
        ("https://ntfy.example.com", "https://ntfy.example.com:8443", false),
        ("https://example.com/ntfy", "https://example.com/ntfy-other", false)
    ])
    func headersReachTheUsersWhoseRequestsCarryThem(headerBaseUrl: String, userBaseUrl: String, reaches: Bool) {
        #expect(ServerConfigStore.headers(of: headerBaseUrl, reachUserOf: userBaseUrl, among: [headerBaseUrl]) == reaches)
    }

    @Test func moreSpecificHeadersKeepOthersFromAUser() {
        let servers = ["https://example.com", "https://example.com/ntfy"]
        #expect(!ServerConfigStore.headers(of: "https://example.com", reachUserOf: "https://example.com/ntfy", among: servers))
        #expect(ServerConfigStore.headers(of: "https://example.com/ntfy", reachUserOf: "https://example.com/ntfy", among: servers))
        // Headers being added are not saved yet, so they count without being in the list.
        #expect(ServerConfigStore.headers(of: "https://example.com/ntfy", reachUserOf: "https://example.com:443/ntfy", among: ["https://example.com"]))
    }

    @Test func savedHeadersAreFoundForAUser() {
        TemporaryServerConfigStore.with { store in
            store.saveHeaders(baseUrl: "https://example.com:443", headers: ["Authorization": "Bearer x"])
            store.saveHeaders(baseUrl: "https://example.com/ntfy/alerts", headers: ["X-Token": "a"])
            store.saveHeaders(baseUrl: "https://other.example.com", headers: ["X-Token": "b"])
            #expect(store.headerBaseUrls(reachingUserOf: "https://example.com/ntfy")
                    == ["https://example.com/ntfy/alerts", "https://example.com:443"])
        }
    }
}
