import Foundation
import Security

/// Per-server request config persisted in Keychain (shared with the NSE via the app's keychain access group).
/// Values may contain bearer tokens or API keys, so Core Data is intentionally not used.
class ServerConfigStore {
    static let shared = ServerConfigStore()
    private static let tag = "ServerConfigStore"
    static let defaultService = "io.heckel.ntfy.serverHeaders"
    /// Must be present in `keychain-access-groups` in both ntfy and ntfyNSE entitlements.
    static let accessGroup = "group.io.heckel.ntfy"

    /// The keychain service the items are stored under. Tests pass their own, so they never
    /// read or overwrite the headers configured in the app.
    private let service: String

    init(service: String = ServerConfigStore.defaultService) {
        self.service = service
    }

    func getHeaders(baseUrl: String) -> [String: String] {
        let account = normalizeBaseUrl(baseUrl)
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data, let json = String(data: data, encoding: .utf8) else {
            return [:]
        }
        return CustomHeaders.decode(json)
    }

    func saveHeaders(baseUrl: String, headers: [String: String]) {
        let account = normalizeBaseUrl(baseUrl)
        if headers.isEmpty {
            deleteHeaders(baseUrl: account)
            return
        }
        guard let data = CustomHeaders.encode(headers).data(using: .utf8) else { return }

        let query = baseQuery(account: account)
        let updateAttrs: [String: Any] = [
            kSecValueData as String: data,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttrs as CFDictionary)

        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            Log.w(ServerConfigStore.tag, "Failed to update keychain item for \(account), status \(updateStatus)")
            return
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus != errSecSuccess {
            Log.w(ServerConfigStore.tag, "Failed to add keychain item for \(account), status \(addStatus)")
        }
    }

    func deleteHeaders(baseUrl: String) {
        let query = baseQuery(account: normalizeBaseUrl(baseUrl))
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            Log.w(ServerConfigStore.tag, "Failed to delete keychain item, status \(status)")
        }
    }

    func allConfiguredBaseUrls() -> [String] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        #if !targetEnvironment(simulator)
        query[kSecAttrAccessGroup as String] = ServerConfigStore.accessGroup
        #endif

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            return []
        }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
    }

    /// The configured server a request URL belongs to, if any.
    func configuredBaseUrl(for url: URL) -> String? {
        ServerConfigStore.baseUrl(for: url, among: allConfiguredBaseUrls())
    }

    /// The servers whose headers requests made as the ntfy user saved for `userBaseUrl` can carry.
    func headerBaseUrls(reachingUserOf userBaseUrl: String) -> [String] {
        let baseUrls = allConfiguredBaseUrls()
        return baseUrls.filter { ServerConfigStore.headers(of: $0, reachUserOf: userBaseUrl, among: baseUrls) }
    }

    /// Whether requests made as the ntfy user saved for `userBaseUrl` can carry the headers saved
    /// for `headerBaseUrl`, matched the way requests match them, so `https://example.com:443` and
    /// `https://example.com` are the same server. The user is sent to its server and every topic
    /// below it. The headers reach it when they are the most specific headers for the user's
    /// server among `headerBaseUrls`, or when they are saved for a path below the user's server,
    /// which some of the user's topics then use.
    static func headers(of headerBaseUrl: String, reachUserOf userBaseUrl: String, among headerBaseUrls: [String]) -> Bool {
        guard let headers = ServerAddress(baseUrl: headerBaseUrl),
              let user = ServerAddress(baseUrl: userBaseUrl),
              let userUrl = URL(string: normalizeBaseUrl(userBaseUrl)) else {
            return false
        }
        if headers.contains(user) {
            let mostSpecific = baseUrl(for: userUrl, among: headerBaseUrls + [headerBaseUrl])
            return mostSpecific.flatMap { ServerAddress(baseUrl: $0) } == headers
        }
        return user.contains(headers)
    }

    /// A request belongs to a server when scheme, host and port match, with default ports
    /// filled in, and its path is the server's path or below it. Comparing whole addresses this
    /// way finds servers hosted under a subpath (`https://example.com/ntfy`) and servers saved
    /// with an explicit default port. When several servers share a host, the longest path wins.
    static func baseUrl(for url: URL, among baseUrls: [String]) -> String? {
        guard let request = ServerAddress(url: url) else {
            return nil
        }
        var best: (baseUrl: String, path: String)?
        for baseUrl in baseUrls {
            guard let server = ServerAddress(baseUrl: baseUrl), server.contains(request) else {
                continue
            }
            if server.path.count > best?.path.count ?? -1 {
                best = (baseUrl, server.path)
            }
        }
        return best?.baseUrl
    }

    private func baseQuery(account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        // The simulator keychain ignores access groups; setting one here makes lookups fail in dev.
        #if !targetEnvironment(simulator)
        query[kSecAttrAccessGroup as String] = ServerConfigStore.accessGroup
        #endif
        return query
    }
}

/// Scheme, lowercased host, port (the scheme's default when absent) and path without a
/// trailing slash.
private struct ServerAddress: Equatable {
    let scheme: String
    let host: String
    let port: Int
    let path: String

    init?(url: URL) {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else {
            return nil
        }
        self.scheme = scheme
        self.host = host
        self.port = url.port ?? (scheme == "https" ? 443 : 80)
        var path = url.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        self.path = path
    }

    init?(baseUrl: String) {
        guard let url = URL(string: normalizeBaseUrl(baseUrl)) else {
            return nil
        }
        self.init(url: url)
    }

    func contains(_ other: ServerAddress) -> Bool {
        guard scheme == other.scheme, host == other.host, port == other.port else {
            return false
        }
        // A plain prefix check would let `/ntfy` claim requests to `/ntfy-other`.
        return path.isEmpty || other.path == path || other.path.hasPrefix(path + "/")
    }
}
