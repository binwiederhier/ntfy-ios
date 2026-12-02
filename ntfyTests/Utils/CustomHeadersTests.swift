import Testing
@testable import ntfy

struct CustomHeadersTests {
    // MARK: Names: an RFC 9110 token

    @Test(arguments: ["X-Token", "CF-Access-Client-Id", "Authorization", "a", "X1", "X_Api_Key", "X.Token", "~!#$%&'*+.^_`|-"])
    func acceptsEveryTokenName(name: String) {
        #expect(CustomHeaders.isValidKey(name))
    }

    @Test(arguments: ["", "X Token", "X-Tökén", "X-Token:", "X-Token\r\nInjected: 1", "(X)", "X\"Token", "X/Token", "X@Token", "X\tToken"])
    func rejectsNamesThatAreNotTokens(name: String) {
        #expect(!CustomHeaders.isValidKey(name))
    }

    // MARK: Reserved names

    @Test(arguments: [
        "Connection", "Keep-Alive", "Proxy-Connection", "TE", "Transfer-Encoding", "UPGRADE",
        "host", "Content-Length", "Proxy-Authenticate", "Proxy-Authorization", "WWW-Authenticate",
        "User-Agent", "Accept-Encoding", "Sec-WebSocket-Key", "sec-websocket-protocol"
    ])
    func headersTheAppOrTheConnectionOwnAreReserved(name: String) {
        #expect(CustomHeaders.isReservedKey(name))
        #expect(!CustomHeaders.isSendable(key: name, value: "x"))
    }

    @Test(arguments: ["Authorization", "Accept", "Cookie", "CF-Access-Client-Secret"])
    func ordinaryRequestHeadersAreNotReserved(name: String) {
        #expect(!CustomHeaders.isReservedKey(name))
    }

    // MARK: Values: visible ASCII, spaces and tabs

    @Test(arguments: ["Bearer tk_abc", "a b", "a\tb", "!~", "\"quoted\""])
    func acceptsVisibleAsciiValues(value: String) {
        #expect(CustomHeaders.isSendable(key: "X-Token", value: value))
    }

    @Test(arguments: ["", "a\nb", "a\r\nb", "a\rb", "a\u{0}b", "a\u{7F}b", "a\u{1B}b", "tökén", "emoji 🙂"])
    func rejectsEmptyControlAndNonAsciiValues(value: String) {
        #expect(!CustomHeaders.isSendable(key: "X-Token", value: value))
    }

    // MARK: Storage

    @Test func encodingRoundTrips() {
        let headers = ["X-Token": "secret", "CF-Access-Client-Id": "id.access"]
        #expect(CustomHeaders.decode(CustomHeaders.encode(headers)) == headers)
    }

    @Test(arguments: [nil, "", "not json", "[\"a\"]"])
    func decodingSomethingElseGivesNoHeaders(raw: String?) {
        #expect(CustomHeaders.decode(raw).isEmpty)
    }

    // MARK: The editor

    @Test(arguments: [
        ([("", "")], CustomHeaders.Validation.valid),
        ([("X-Token", "secret"), ("", "")], .valid),
        ([("  X-Token\t", " secret ")], .valid),
        ([("X-Token", "")], .incomplete),
        ([("", "secret")], .incomplete),
        ([("", "a"), ("", "b")], .incomplete),
        ([("X Token", "secret")], .invalid("Header names can only contain letters, digits and !#$%&'*+-.^_`|~")),
        ([("Host", "example.com")], .invalid("Host is set by the app or the connection and cannot be changed")),
        ([("X-Token", "a"), ("x-token", "b")], .invalid("A header with this name already exists for this server")),
        ([("X-Token", "a\nInjected: 1")], .invalid("Header values can only contain printable ASCII characters, spaces and tabs")),
        ([("X-Token", "tökén")], .invalid("Header values can only contain printable ASCII characters, spaces and tabs"))
    ])
    func editorRowsAreValidated(rows: [(String, String)], expected: CustomHeaders.Validation) {
        #expect(CustomHeaders.validate(rows.map { (key: $0.0, value: $0.1) }) == expected)
    }

    @Test func aServerWithAUserCannotHaveAnAuthorizationHeader() {
        let rows = [(key: "authorization", value: "Bearer tk_abc")]
        #expect(CustomHeaders.validate(rows, serverHasUser: true) == .invalid(
            "This server has a user, which is sent as the Authorization header. Remove the user to set your own Authorization header."
        ))
        #expect(CustomHeaders.validate(rows, serverHasUser: false) == .valid)
        #expect(CustomHeaders.hasAuthorization(["AUTHORIZATION": "Bearer tk_abc"]))
        #expect(!CustomHeaders.hasAuthorization(["X-Authorization": "x"]))
    }
}
