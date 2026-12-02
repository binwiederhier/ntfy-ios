import Foundation

/// Custom HTTP headers configured per server. The rules come from HTTP itself (RFC 9110), so
/// any valid header can be configured and nothing that would corrupt a request can.
enum CustomHeaders {
    /// A field name is a token (RFC 9110 sections 5.1 and 5.6.2): one or more of these characters.
    static let keyRegex = "^[!#$%&'*+.^_`|~0-9A-Za-z-]+$"

    /// Headers a custom header must not replace:
    /// - connection-specific fields, which describe one hop rather than the request (RFC 9110
    ///   section 7.6.1), and the framing fields Host and Content-Length;
    /// - the headers Apple's URL Loading System manages and may ignore, overwrite or drop
    ///   (NSURLRequest, "Reserved HTTP headers"), except Authorization: the app already sends the
    ///   ntfy user that way, and a token is the most common reason to configure a header at all;
    /// - User-Agent, which the app sets, and Accept-Encoding, since URLSession negotiates and
    ///   decodes compression itself;
    /// - WebSocket handshake headers, as in the ntfy Android app, which subscribes over
    ///   WebSockets, so one configuration means the same thing in both apps.
    static let reservedKeys: Set<String> = [
        "connection", "keep-alive", "proxy-connection", "te", "transfer-encoding", "upgrade",
        "host", "content-length",
        "proxy-authenticate", "proxy-authorization", "www-authenticate",
        "user-agent", "accept-encoding"
    ]

    static func isValidKey(_ key: String) -> Bool {
        return key.range(of: keyRegex, options: .regularExpression) != nil
    }

    static func isReservedKey(_ key: String) -> Bool {
        let lowercased = key.lowercased()
        return reservedKeys.contains(lowercased) || lowercased.hasPrefix("sec-websocket-")
    }

    /// Visible ASCII with spaces and tabs inside (RFC 9110 section 5.5). Control characters are
    /// never allowed, line breaks least of all since they would start a header line of their own,
    /// and the RFC asks new fields to stay within US-ASCII.
    static func isValidValue(_ value: String) -> Bool {
        return !value.isEmpty && value.unicodeScalars.allSatisfy { scalar in
            scalar == "\t" || (0x20...0x7E).contains(scalar.value)
        }
    }

    /// Checked again when a request is built, so a stored header that breaks the rules is skipped
    /// rather than sent.
    static func isSendable(key: String, value: String) -> Bool {
        return isValidKey(key) && !isReservedKey(key) && isValidValue(value)
    }

    /// The ntfy user is sent as an Authorization header, so a server has either a user or a
    /// custom Authorization header, never both. The ntfy Android app has the same rule.
    static func hasAuthorization(_ headers: [String: String]) -> Bool {
        return headers.keys.contains { $0.caseInsensitiveCompare("Authorization") == .orderedSame }
    }

    enum Validation: Equatable {
        case valid
        /// Something is missing; nothing to tell the user, the Save button stays disabled.
        case incomplete
        case invalid(String)
    }

    /// Validates the rows of the header editor, ignoring rows left completely empty. Spaces and
    /// tabs around a name or value are not part of it (RFC 9110 section 5.5), so they are trimmed.
    static func validate(_ rows: [(key: String, value: String)], serverHasUser: Bool = false) -> Validation {
        var seen: Set<String> = []
        var incomplete = false
        for row in rows {
            let key = row.key.trimmingCharacters(in: .whitespaces)
            let value = row.value.trimmingCharacters(in: .whitespaces)
            if key.isEmpty && value.isEmpty {
                continue
            }
            if !key.isEmpty && !isValidKey(key) {
                return .invalid("Header names can only contain letters, digits and !#$%&'*+-.^_`|~")
            }
            if isReservedKey(key) {
                return .invalid("\(key) is set by the app or the connection and cannot be changed")
            }
            if serverHasUser && key.caseInsensitiveCompare("Authorization") == .orderedSame {
                return .invalid("This server has a user, which is sent as the Authorization header. "
                                + "Remove the user to set your own Authorization header.")
            }
            if !key.isEmpty && !seen.insert(key.lowercased()).inserted {
                return .invalid("A header with this name already exists for this server")
            }
            if !value.isEmpty && !isValidValue(value) {
                return .invalid("Header values can only contain printable ASCII characters, spaces and tabs")
            }
            if key.isEmpty || value.isEmpty {
                incomplete = true
            }
        }
        return incomplete ? .incomplete : .valid
    }

    static func encode(_ headers: [String: String]) -> String {
        guard let data = try? JSONEncoder().encode(headers),
              let string = String(data: data, encoding: .utf8) else {
            return ""
        }
        return string
    }

    static func decode(_ raw: String?) -> [String: String] {
        guard let raw = raw,
              !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return decoded
    }
}
