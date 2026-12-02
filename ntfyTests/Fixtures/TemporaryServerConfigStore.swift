import Foundation
@testable import ntfy

/// A keychain-backed store under a service name of its own, so a test never sees or changes the
/// headers configured in the app, and tests running in parallel never see each other's.
enum TemporaryServerConfigStore {
    static func with<T>(_ body: (ServerConfigStore) throws -> T) rethrows -> T {
        let store = ServerConfigStore(service: "io.heckel.ntfy.tests.\(UUID().uuidString)")
        defer {
            for baseUrl in store.allConfiguredBaseUrls() {
                store.deleteHeaders(baseUrl: baseUrl)
            }
            for baseUrl in store.allClientCertificateBaseUrls() {
                store.deleteClientCertificate(baseUrl: baseUrl)
            }
        }
        return try body(store)
    }
}
