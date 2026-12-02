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
}
