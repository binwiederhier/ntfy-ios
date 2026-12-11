import Foundation
import Testing
@testable import ntfy

struct ApiServiceTests {
    @Test func requestsCarryTheUserAgentAndUser() {
        TemporaryServerConfigStore.with { store in
            let request = ApiService(serverConfigStore: store).newRequest(
                url: URL(string: "https://ntfy.example.com/alerts/json")!,
                user: BasicUser(username: "phil", password: "secret")
            )
            #expect(request.value(forHTTPHeaderField: "User-Agent") == ApiService.userAgent)
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic cGhpbDpzZWNyZXQ=")
        }
    }

    @Test func requestsToAServerCarryItsCustomHeaders() {
        TemporaryServerConfigStore.with { store in
            store.saveHeaders(baseUrl: "https://ntfy.example.com", headers: ["CF-Access-Client-Id": "id", "X-Token": "secret"])
            let request = ApiService(serverConfigStore: store).newRequest(url: URL(string: "https://ntfy.example.com/alerts/json")!, user: nil)
            #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Id") == "id")
            #expect(request.value(forHTTPHeaderField: "X-Token") == "secret")
        }
    }

    @Test func requestsToOtherServersDoNot() {
        TemporaryServerConfigStore.with { store in
            store.saveHeaders(baseUrl: "https://ntfy.example.com", headers: ["X-Token": "secret"])
            let api = ApiService(serverConfigStore: store)
            for other in ["https://other.example.com/alerts", "http://ntfy.example.com/alerts", "https://ntfy.example.com:8443/alerts"] {
                #expect(api.newRequest(url: URL(string: other)!, user: nil).value(forHTTPHeaderField: "X-Token") == nil)
            }
        }
    }

    @Test func serversOnASubpathOrAnExplicitPortReceiveTheirHeaders() {
        TemporaryServerConfigStore.with { store in
            store.saveHeaders(baseUrl: "https://example.com/ntfy", headers: ["X-Token": "subpath"])
            store.saveHeaders(baseUrl: "https://ntfy.example.com:443", headers: ["X-Token": "port"])
            let api = ApiService(serverConfigStore: store)
            #expect(api.newRequest(url: URL(string: "https://example.com/ntfy/alerts/json")!, user: nil).value(forHTTPHeaderField: "X-Token") == "subpath")
            #expect(api.newRequest(url: URL(string: "https://ntfy.example.com/alerts/json")!, user: nil).value(forHTTPHeaderField: "X-Token") == "port")
        }
    }

    @Test func storedHeadersThatBreakTheRulesAreNotSent() {
        TemporaryServerConfigStore.with { store in
            store.saveHeaders(baseUrl: "https://ntfy.example.com", headers: ["Host": "evil.test", "X-Bad": "a\r\nInjected: 1", "X-Good": "ok"])
            let request = ApiService(serverConfigStore: store).newRequest(url: URL(string: "https://ntfy.example.com/alerts")!, user: nil)
            #expect(request.value(forHTTPHeaderField: "Host") == nil)
            #expect(request.value(forHTTPHeaderField: "X-Bad") == nil)
            #expect(request.value(forHTTPHeaderField: "Injected") == nil)
            #expect(request.value(forHTTPHeaderField: "X-Good") == "ok")
        }
    }

    @Test func theNtfyUserWinsOverACustomAuthorizationHeader() {
        TemporaryServerConfigStore.with { store in
            store.saveHeaders(baseUrl: "https://ntfy.example.com", headers: ["Authorization": "Bearer custom"])
            let api = ApiService(serverConfigStore: store)
            let url = URL(string: "https://ntfy.example.com/alerts")!
            #expect(api.newRequest(url: url, user: nil).value(forHTTPHeaderField: "Authorization") == "Bearer custom")
            let withUser = api.newRequest(url: url, user: BasicUser(username: "phil", password: "secret"))
            #expect(withUser.value(forHTTPHeaderField: "Authorization") == "Basic cGhpbDpzZWNyZXQ=")
        }
    }
}
