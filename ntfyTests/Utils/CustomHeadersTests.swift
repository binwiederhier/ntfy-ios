import Testing
@testable import ntfy

struct CustomHeadersTests {
    @Test(arguments: ["X-Token", "CF-Access-Client-Id", "Authorization", "a", "X1"])
    func acceptsTokenStyleNames(name: String) {
        #expect(CustomHeaders.isValidKey(name))
    }

    @Test(arguments: ["", "X Token", "X_Token", "X-Tökén", "X-Token:", "X-Token\r\nInjected: 1"])
    func rejectsNamesThatAreNotHeaderTokens(name: String) {
        #expect(!CustomHeaders.isValidKey(name))
    }

    @Test func encodingRoundTrips() {
        let headers = ["X-Token": "secret", "CF-Access-Client-Id": "id.access"]
        #expect(CustomHeaders.decode(CustomHeaders.encode(headers)) == headers)
    }

    @Test(arguments: [nil, "", "not json", "[\"a\"]"])
    func decodingSomethingElseGivesNoHeaders(raw: String?) {
        #expect(CustomHeaders.decode(raw).isEmpty)
    }
}
