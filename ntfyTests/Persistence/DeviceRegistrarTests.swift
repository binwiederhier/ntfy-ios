import Foundation
import Testing
@testable import ntfy

struct DeviceRegistrarTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let selfHosted = "https://ntfy.example.com"

    private func request(topics: [String] = ["alerts"], token: String = "tok1", id: String? = nil) -> DeviceRegistrationRequest {
        DeviceRegistrar.makeRequest(
            subscriptions: topics.map { DeviceSubscription(baseUrl: Config.appBaseUrl, topic: $0) },
            id: id,
            fcmToken: token,
            version: "1.10.0"
        )
    }

    private func response(id: String = "d_new", fcmTopics: Bool, refreshInterval: Int = 86400) -> DeviceRegistrationResponse {
        DeviceRegistrationResponse(success: true, id: id, fcmTopics: fcmTopics, rejected: [], refreshInterval: refreshInterval)
    }

    // MARK: Request state

    @Test func requestUsesTopicNameForAppServerAndHashForSelfHosted() {
        let req = DeviceRegistrar.makeRequest(
            subscriptions: [
                DeviceSubscription(baseUrl: Config.appBaseUrl + "/", topic: "alerts"),
                DeviceSubscription(baseUrl: selfHosted, topic: "backups")
            ],
            id: "d_abc",
            fcmToken: "tok1",
            version: "1.10.0"
        )
        #expect(req.id == "d_abc")
        #expect(req.fcmToken == "tok1")
        #expect(req.platform == "ios")
        #expect(req.version == "1.10.0")
        #expect(req.mutedUntil == 0)
        #expect(Set(req.topics.map(\.topic)) == ["alerts", topicHash(baseUrl: selfHosted, topic: "backups")])
        #expect(req.topics.allSatisfy { $0.mutedUntil == 0 && $0.minPriority == 1 })
    }

    @Test func requestTopicsAreSortedAndDeduplicated() {
        let req = request(topics: ["b", "a", "b"])
        #expect(req.topics.map(\.topic) == ["a", "b"])
    }

    @Test func requestEncodesContractFieldsAndOmitsMissingId() throws {
        let json = try #require(String(data: try JSONEncoder().encode(request()), encoding: .utf8))
        #expect(!json.contains("\"id\""))
        #expect(json.contains("\"fcm_token\":\"tok1\""))
        #expect(json.contains("\"platform\":\"ios\""))
        #expect(json.contains("\"muted_until\":0"))
        #expect(json.contains("\"min_priority\":1"))

        let withId = try #require(String(data: try JSONEncoder().encode(request(id: "d_x")), encoding: .utf8))
        #expect(withId.contains("\"id\":\"d_x\""))
    }

    @Test func responseDecodesContractFields() throws {
        let json = #"{"success": true, "id": "d_8fJ2", "fcm_topics": false, "rejected": [{"topic": "x", "code": 40301}], "refresh_interval": 3600}"#
        let resp = try JSONDecoder().decode(DeviceRegistrationResponse.self, from: Data(json.utf8))
        #expect(resp.id == "d_8fJ2")
        #expect(resp.fcmTopics == false)
        #expect(resp.rejected.count == 1)
        #expect(resp.rejected.first?.topic == "x")
        #expect(resp.rejected.first?.code == 40301)
        #expect(resp.refreshInterval == 3600)
    }

    /// A response without fcm_topics must not take the app off FCM topics.
    @Test func responseWithoutFcmTopicsStaysOnFcmTopics() throws {
        let resp = try JSONDecoder().decode(DeviceRegistrationResponse.self, from: Data(#"{"success": true, "id": "d_1"}"#.utf8))
        #expect(resp.fcmTopics == true)
        #expect(resp.rejected.isEmpty)
    }

    // MARK: Fingerprint and plan

    @Test func fingerprintIgnoresIdButNotTopicsTokenOrUser() {
        let base = DeviceRegistrar.fingerprint(request(), authorization: nil)
        #expect(base == DeviceRegistrar.fingerprint(request(id: "d_x"), authorization: nil))
        #expect(base != DeviceRegistrar.fingerprint(request(topics: ["other"]), authorization: nil))
        #expect(base != DeviceRegistrar.fingerprint(request(token: "tok2"), authorization: nil))
        #expect(base != DeviceRegistrar.fingerprint(request(), authorization: "Basic abc"))
    }

    @Test func planRegistersWhenNeverRegistered() {
        let req = request()
        let fp = DeviceRegistrar.fingerprint(req, authorization: nil)
        #expect(DeviceRegistrar.plan(request: req, state: DeviceState(), fingerprint: fp, now: now, force: false) == .register)
    }

    @Test func planSkipsUnchangedStateWithinRefreshInterval() {
        let req = request()
        let fp = DeviceRegistrar.fingerprint(req, authorization: nil)
        var state = DeviceState()
        state.id = "d_x"
        state.fingerprint = fp
        state.lastRegisteredAt = now.addingTimeInterval(-3600)
        state.refreshInterval = 86400
        #expect(DeviceRegistrar.plan(request: req, state: state, fingerprint: fp, now: now, force: false) == .none)
        #expect(DeviceRegistrar.plan(request: req, state: state, fingerprint: fp, now: now, force: true) == .register)
        #expect(DeviceRegistrar.plan(request: req, state: state, fingerprint: "changed", now: now, force: false) == .register)
    }

    @Test func planRefreshesAfterRefreshInterval() {
        let req = request()
        let fp = DeviceRegistrar.fingerprint(req, authorization: nil)
        var state = DeviceState()
        state.fingerprint = fp
        state.refreshInterval = 3600
        state.lastRegisteredAt = now.addingTimeInterval(-3600)
        #expect(DeviceRegistrar.plan(request: req, state: state, fingerprint: fp, now: now, force: false) == .register)
    }

    @Test func planDeletesWhenNoSubscriptionsAreLeft() {
        let req = request(topics: [])
        let fp = DeviceRegistrar.fingerprint(req, authorization: nil)
        var state = DeviceState()
        #expect(DeviceRegistrar.plan(request: req, state: state, fingerprint: fp, now: now, force: true) == .none)
        state.id = "d_x"
        #expect(DeviceRegistrar.plan(request: req, state: state, fingerprint: fp, now: now, force: false) == .delete(id: "d_x"))
    }

    // MARK: Switching

    @Test func firstFcmTopicsFalseLeavesFcmTopicsAndPollsLater() {
        let (state, actions) = DeviceRegistrar.decide(.registered(response(fcmTopics: false)), state: DeviceState(), fingerprint: "fp", now: now)
        #expect(state.id == "d_new")
        #expect(state.tokenDelivery)
        #expect(!state.leftFcmTopics) // set only once the unsubscribe succeeded
        #expect(state.fingerprint == "fp")
        #expect(state.lastRegisteredAt == now)
        #expect(actions == SwitchActions(unsubscribeFcmTopics: true, subscribeFcmTopics: false, pollAllLater: true, retry: false))
    }

    @Test func fcmTopicsFalseAfterSwitchDoesNothingMore() {
        var before = DeviceState()
        before.id = "d_old"
        before.tokenDelivery = true
        before.leftFcmTopics = true
        let (state, actions) = DeviceRegistrar.decide(.registered(response(id: "d_old", fcmTopics: false)), state: before, fingerprint: "fp", now: now)
        #expect(state.tokenDelivery)
        #expect(state.leftFcmTopics)
        #expect(actions == SwitchActions())
    }

    @Test func fcmTopicsFalseRetriesFailedUnsubscribe() {
        var before = DeviceState()
        before.tokenDelivery = true
        before.leftFcmTopics = false
        let (_, actions) = DeviceRegistrar.decide(.registered(response(fcmTopics: false)), state: before, fingerprint: "fp", now: now)
        #expect(actions.unsubscribeFcmTopics)
    }

    @Test func alwaysStoresReturnedId() {
        var before = DeviceState()
        before.id = "d_expired"
        let (state, _) = DeviceRegistrar.decide(.registered(response(id: "d_fresh", fcmTopics: false)), state: before, fingerprint: "fp", now: now)
        #expect(state.id == "d_fresh")
    }

    @Test func refreshIntervalFromServerWithDefaultFallback() {
        let (custom, _) = DeviceRegistrar.decide(.registered(response(fcmTopics: false, refreshInterval: 600)), state: DeviceState(), fingerprint: "fp", now: now)
        #expect(custom.refreshInterval == 600)
        let (fallback, _) = DeviceRegistrar.decide(.registered(response(fcmTopics: false, refreshInterval: 0)), state: DeviceState(), fingerprint: "fp", now: now)
        #expect(fallback.refreshInterval == DeviceRegistrar.defaultRefreshInterval)
    }

    @Test func fcmTopicsTrueWhileOnFcmTopicsStays() {
        let (state, actions) = DeviceRegistrar.decide(.registered(response(fcmTopics: true)), state: DeviceState(), fingerprint: "fp", now: now)
        #expect(state.id == "d_new")
        #expect(!state.tokenDelivery)
        #expect(actions == SwitchActions())
    }

    /// Emergency hatch: a switched app rejoins its FCM topics and polls a minute later.
    @Test func fcmTopicsTrueAfterSwitchRejoinsFcmTopics() {
        var before = DeviceState()
        before.id = "d_x"
        before.tokenDelivery = true
        before.leftFcmTopics = true
        let (state, actions) = DeviceRegistrar.decide(.registered(response(id: "d_x", fcmTopics: true)), state: before, fingerprint: "fp", now: now)
        #expect(!state.tokenDelivery)
        #expect(!state.leftFcmTopics)
        #expect(actions == SwitchActions(unsubscribeFcmTopics: false, subscribeFcmTopics: true, pollAllLater: true, retry: false))
    }

    @Test func notFoundStaysOnFcmTopicsAndWaitsForRefresh() {
        let (state, actions) = DeviceRegistrar.decide(.notFound, state: DeviceState(), fingerprint: "fp", now: now)
        #expect(!state.tokenDelivery)
        #expect(state.id == nil)
        #expect(state.lastRegisteredAt == now)
        #expect(state.fingerprint == "fp")
        #expect(actions == SwitchActions())
    }

    @Test func notFoundAfterSwitchRejoinsFcmTopics() {
        var before = DeviceState()
        before.tokenDelivery = true
        before.leftFcmTopics = true
        let (state, actions) = DeviceRegistrar.decide(.notFound, state: before, fingerprint: "fp", now: now)
        #expect(!state.tokenDelivery)
        #expect(actions.subscribeFcmTopics)
        #expect(actions.pollAllLater)
    }

    @Test func failureChangesNothingAndRetries() {
        var before = DeviceState()
        before.id = "d_x"
        before.tokenDelivery = true
        before.fingerprint = "old"
        let (state, actions) = DeviceRegistrar.decide(.failed("HTTP 503"), state: before, fingerprint: "fp", now: now)
        #expect(state == before)
        #expect(actions == SwitchActions(unsubscribeFcmTopics: false, subscribeFcmTopics: false, pollAllLater: false, retry: true))
    }

    @Test func deleteSuccessForgetsDevice() {
        var before = DeviceState()
        before.id = "d_x"
        before.tokenDelivery = true
        before.leftFcmTopics = true
        for outcome in [DeviceRegistrationOutcome.deleted, .notFound] {
            let (state, actions) = DeviceRegistrar.decideAfterDelete(outcome, state: before, fingerprint: "fp", now: now)
            #expect(state.id == nil)
            #expect(state.fingerprint == "fp")
            // Still off FCM topics: the next subscription registers again.
            #expect(state.tokenDelivery)
            #expect(actions == SwitchActions())
        }
        let (failed, actions) = DeviceRegistrar.decideAfterDelete(.failed("offline"), state: before, fingerprint: "fp", now: now)
        #expect(failed == before)
        #expect(actions.retry)
    }

    @Test func fcmTopicsFollowState() {
        var state = DeviceState()
        #expect(state.usesFcmTopics)
        #expect(!state.needsFcmUnsubscribe)
        state.tokenDelivery = true
        #expect(!state.usesFcmTopics)
        #expect(state.needsFcmUnsubscribe)
        state.leftFcmTopics = true
        #expect(!state.needsFcmUnsubscribe)
    }

    @Test func stateSurvivesEncoding() throws {
        var state = DeviceState()
        state.id = "d_x"
        state.tokenDelivery = true
        state.leftFcmTopics = true
        state.lastRegisteredAt = now
        state.refreshInterval = 600
        state.fingerprint = "fp"
        let decoded = try JSONDecoder().decode(DeviceState.self, from: try JSONEncoder().encode(state))
        #expect(decoded == state)
    }

    // MARK: Retry

    @Test(arguments: [0, 1, 2, 5, 20, 1000])
    func retryDelayHasJitterAroundCappedBackoff(attempt: Int) {
        let low = DeviceRegistrar.retryDelay(attempt: attempt, random: 0)
        let high = DeviceRegistrar.retryDelay(attempt: attempt, random: 0.999)
        let base = min(DeviceRegistrar.retryBaseDelay * pow(2, Double(min(attempt, 20))), DeviceRegistrar.retryMaxDelay)
        #expect(low == base * 0.5)
        #expect(high < base * 1.5)
        #expect(high > low)
    }
}
