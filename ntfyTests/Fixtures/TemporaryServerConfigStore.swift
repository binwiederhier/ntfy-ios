import Foundation
@testable import ntfy

/// A keychain-backed store under a service name of its own, so a test never sees or changes the
/// headers configured in the app, and tests running in parallel never see each other's.
enum TemporaryServerConfigStore {
    static func with<T>(_ body: (ServerConfigStore) throws -> T) rethrows -> T {
        let store = ServerConfigStore(service: "io.heckel.ntfy.tests.\(UUID().uuidString)")
        defer { removeEverything(from: store) }
        return try body(store)
    }

    static func with<T>(_ body: (ServerConfigStore) async throws -> T) async rethrows -> T {
        let store = ServerConfigStore(service: "io.heckel.ntfy.tests.\(UUID().uuidString)")
        defer { removeEverything(from: store) }
        return try await body(store)
    }

    private static func removeEverything(from store: ServerConfigStore) {
        for baseUrl in store.allConfiguredBaseUrls() {
            store.deleteHeaders(baseUrl: baseUrl)
        }
        for baseUrl in store.allClientCertificateBaseUrls() {
            store.deleteClientCertificate(baseUrl: baseUrl)
        }
    }
}
