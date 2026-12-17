import Foundation
import Testing
@testable import ntfy

struct DeviceRegistrarTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let selfHosted = "https://ntfy.example.com"

    private func request(topics: [String] = ["alerts"], fid: String = "fid1", id: String? = nil, delivery: FcmDelivery = .topic) -> DeviceRegistrationRequest {
        DeviceRegistrar.makeRequest(
            subscriptions: topics.map { DeviceSubscription(baseUrl: Config.appBaseUrl, topic: $0) },
            id: id,
            fid: fid,
            version: "1.10.0",
            delivery: delivery
        )
    }

    private func registered(id: String = "d_new", wants: FcmDelivery) -> DeviceRegistrationOutcome {
        .registered(DeviceRegistrationResponse(success: true, id: id, requestedDelivery: wants, rejected: []))
    }

    private func failed(status: Int? = nil, code: Int? = nil, retryAfter: TimeInterval? = nil) -> DeviceRegistrationOutcome {
        .failed(DeviceRegistrationError(status: status, code: code, retryAfter: retryAfter, reason: "test"))
    }

    private func onDevice(needsFcmUnsubscribe: Bool = false) -> DeviceState {
        var state = DeviceState()
        state.id = "d_x"
        state.delivery = .device
        state.needsFcmUnsubscribe = needsFcmUnsubscribe
        return state
    }

    private func decide(_ outcome: DeviceRegistrationOutcome, state: DeviceState = DeviceState(), reported: FcmDelivery? = nil, alwaysDevice: Bool = false) -> (DeviceState, SwitchActions) {
        DeviceRegistrar.decide(outcome, state: state, reported: reported ?? state.delivery, alwaysDevice: alwaysDevice, fingerprint: "fp", now: now)
    }

    // MARK: Request and response

    @Test func requestUsesTopicNameForAppServerAndHashForSelfHosted() {
        let req = DeviceRegistrar.makeRequest(
            subscriptions: [
                DeviceSubscription(baseUrl: Config.appBaseUrl + "/", topic: "alerts"),
                DeviceSubscription(baseUrl: selfHosted, topic: "backups")
            ],
            id: "d_abc",
            fid: "fid1",
            version: "1.10.0",
            delivery: .device
        )
        #expect(req.id == "d_abc")
        #expect(req.fid == "fid1")
        #expect(req.platform == "ios")
        #expect(req.version == "1.10.0")
        #expect(req.delivery == .device)
        #expect(Set(req.topics.map(\.topic)) == ["alerts", topicHash(baseUrl: selfHosted, topic: "backups")])
    }

    @Test func requestTopicsAreSortedAndDeduplicated() {
        let req = request(topics: ["b", "a", "b"])
        #expect(req.topics.map(\.topic) == ["a", "b"])
    }

    @Test func requestEncodesContractFieldsAndOmitsMissingId() throws {
        let json = try #require(String(data: try JSONEncoder().encode(request()), encoding: .utf8))
        #expect(!json.contains("\"id\""))
        #expect(json.contains("\"fid\":\"fid1\""))
        #expect(!json.contains("fcm_token"))
        #expect(json.contains("\"platform\":\"ios\""))
        #expect(json.contains("\"delivery\":\"topic\""))
        #expect(json.contains("\"topics\":[{\"topic\":\"alerts\"}]"))
        #expect(!json.contains("muted_until"))
        #expect(!json.contains("min_priority"))
        #expect(!json.contains("fcm_topics"))

        let withId = try #require(String(data: try JSONEncoder().encode(request(id: "d_x", delivery: .device)), encoding: .utf8))
        #expect(withId.contains("\"id\":\"d_x\""))
        #expect(withId.contains("\"delivery\":\"device\""))
    }

    @Test func responseDecodesContractFields() throws {
        let json = #"{"success": true, "id": "d_8fJ2", "requested_delivery": "device", "rejected": [{"topic": "x", "code": 40301}]}"#
        let resp = try JSONDecoder().decode(DeviceRegistrationResponse.self, from: Data(json.utf8))
        #expect(resp.id == "d_8fJ2")
        #expect(resp.requestedDelivery == .device)
        #expect(resp.rejected == [DeviceRejectedTopic(topic: "x", code: 40301)])
    }

    /// A 200 without (or with an unknown) requested_delivery counts as topic.
    @Test(arguments: [#"{"success": true, "id": "d_1"}"#, #"{"success": true, "requested_delivery": "carrier-pigeon"}"#])
    func responseWithoutRequestedDeliveryMeansTopic(json: String) throws {
        let resp = try JSONDecoder().decode(DeviceRegistrationResponse.self, from: Data(json.utf8))
        #expect(resp.requestedDelivery == .topic)
        #expect(resp.rejected.isEmpty)
    }

    @Test func retryAfterParsesSecondsAndHttpDate() {
        #expect(DeviceRegistrationError.parseRetryAfter("120", now: now) == 120)
        #expect(DeviceRegistrationError.parseRetryAfter(nil, now: now) == nil)
        #expect(DeviceRegistrationError.parseRetryAfter("soon", now: now) == nil)
        let later = now.addingTimeInterval(90)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        #expect(DeviceRegistrationError.parseRetryAfter(formatter.string(from: later), now: now) == 90)
    }

    // MARK: Fingerprint and plan

    @Test func fingerprintIgnoresIdButNotTopicsFidDeliveryOrUser() {
        let base = DeviceRegistrar.fingerprint(request(), authorization: nil)
        #expect(base == DeviceRegistrar.fingerprint(request(id: "d_x"), authorization: nil))
        #expect(base != DeviceRegistrar.fingerprint(request(topics: ["other"]), authorization: nil))
        #expect(base != DeviceRegistrar.fingerprint(request(fid: "fid2"), authorization: nil))
        #expect(base != DeviceRegistrar.fingerprint(request(delivery: .device), authorization: nil))
        #expect(base != DeviceRegistrar.fingerprint(request(), authorization: "Basic abc"))
    }

    @Test func planRegistersWhenNeverRegistered() {
        let req = request()
        let fp = DeviceRegistrar.fingerprint(req, authorization: nil)
        #expect(DeviceRegistrar.plan(request: req, state: DeviceState(), fingerprint: fp, now: now, force: false) == .register)
    }

    @Test func planSkipsUnchangedStateWithinThreeHours() {
        let req = request()
        let fp = DeviceRegistrar.fingerprint(req, authorization: nil)
        var state = DeviceState()
        state.id = "d_x"
        state.fingerprint = fp
        state.lastRegisteredAt = now.addingTimeInterval(-2 * 3600)
        #expect(DeviceRegistrar.plan(request: req, state: state, fingerprint: fp, now: now, force: false) == .skip)
        #expect(DeviceRegistrar.plan(request: req, state: state, fingerprint: fp, now: now, force: true) == .register)
        #expect(DeviceRegistrar.plan(request: req, state: state, fingerprint: "changed", now: now, force: false) == .register)
    }

    @Test func planRefreshesAfterThreeHours() {
        let req = request()
        let fp = DeviceRegistrar.fingerprint(req, authorization: nil)
        var state = DeviceState()
        state.fingerprint = fp
        state.lastRegisteredAt = now.addingTimeInterval(-3 * 3600)
        #expect(DeviceRegistrar.refreshInterval == 3 * 3600)
        #expect(DeviceRegistrar.plan(request: req, state: state, fingerprint: fp, now: now, force: false) == .register)
    }

    @Test func planDeletesWhenNoSubscriptionsAreLeft() {
        let req = request(topics: [])
        let fp = DeviceRegistrar.fingerprint(req, authorization: nil)
        var state = DeviceState()
        #expect(DeviceRegistrar.plan(request: req, state: state, fingerprint: fp, now: now, force: true) == .skip)
        state.id = "d_x"
        #expect(DeviceRegistrar.plan(request: req, state: state, fingerprint: fp, now: now, force: false) == .delete(id: "d_x"))
    }

    // MARK: Staying put

    @Test func topicWhileOnTopicStays() {
        let (state, actions) = decide(registered(wants: .topic))
        #expect(state.id == "d_new")
        #expect(state.delivery == .topic)
        #expect(state.fingerprint == "fp")
        #expect(state.lastRegisteredAt == now)
        #expect(actions == SwitchActions())
    }

    @Test func deviceWhileOnDeviceDoesNothingMore() {
        let (state, actions) = decide(registered(id: "d_x", wants: .device), state: onDevice())
        #expect(state.delivery == .device)
        #expect(actions == SwitchActions())
    }

    @Test func deviceWhileOnDeviceRetriesFailedUnsubscribe() {
        let (state, actions) = decide(registered(id: "d_x", wants: .device), state: onDevice(needsFcmUnsubscribe: true))
        #expect(state.needsFcmUnsubscribe) // cleared only once the unsubscribe worked
        #expect(actions == SwitchActions(unsubscribeFcmTopics: true))
    }

    @Test func alwaysStoresReturnedId() {
        var before = DeviceState()
        before.id = "d_expired"
        let (state, _) = decide(registered(id: "d_fresh", wants: .topic), state: before)
        #expect(state.id == "d_fresh")
    }

    // MARK: Switch to device

    /// Step 1: the server wants device, the app reports device first and stays on its FCM topics meanwhile.
    @Test func deviceWhileOnTopicReportsDeviceFirst() {
        let (state, actions) = decide(registered(wants: .device))
        #expect(state.delivery == .topic)
        #expect(!state.needsFcmUnsubscribe)
        #expect(actions == SwitchActions(report: .device))
    }

    /// Step 2: only after the 200 for `device` does the app leave its FCM topics, and polls a minute later.
    @Test func deviceReportAcceptedLeavesFcmTopicsAndPollsLater() {
        let (state, actions) = decide(registered(wants: .device), reported: .device)
        #expect(state.delivery == .device)
        #expect(state.needsFcmUnsubscribe)
        #expect(actions == SwitchActions(unsubscribeFcmTopics: true, pollAllLater: true))
    }

    @Test func deviceReportFailedStaysOnTopicAndRetries() {
        let (state, actions) = decide(failed(status: 503), reported: .device)
        #expect(state == DeviceState())
        #expect(actions == SwitchActions(retry: true))
    }

    @Test func deviceReportAnsweredWithTopicReportsTopicAgain() {
        let (state, actions) = decide(registered(wants: .topic), reported: .device)
        #expect(state.delivery == .topic)
        #expect(actions == SwitchActions(report: .topic))
    }

    // MARK: Switch back to topic

    @Test func topicWhileOnDeviceSubscribesFirst() {
        let (state, actions) = decide(registered(id: "d_x", wants: .topic), state: onDevice())
        #expect(state.delivery == .device) // until every subscribe worked
        #expect(actions == SwitchActions(subscribeFcmTopics: true))
    }

    @Test func subscribeSucceededReportsTopic() {
        let (state, reportTopic) = DeviceRegistrar.afterFcmSubscribe(succeeded: true, state: onDevice(needsFcmUnsubscribe: true))
        #expect(reportTopic)
        #expect(state.delivery == .topic)
        #expect(!state.needsFcmUnsubscribe)
    }

    @Test func subscribeFailedStaysOnDeviceAndRetriesNextTime() {
        var before = onDevice()
        before.fingerprint = "fp"
        before.lastRegisteredAt = now
        let (state, reportTopic) = DeviceRegistrar.afterFcmSubscribe(succeeded: false, state: before)
        #expect(!reportTopic)
        #expect(state.delivery == .device)
        #expect(state.fingerprint == nil) // so the next open registers (and tries again) even within 3h
    }

    // MARK: Failures

    @Test(arguments: [404, 401])
    func failureStatusOnDeviceGoesBackToTopic(status: Int) {
        let outcome = status == 404 ? DeviceRegistrationOutcome.notFound : failed(status: status)
        let (state, actions) = decide(outcome, state: onDevice())
        #expect(state.delivery == .device)
        #expect(actions == SwitchActions(subscribeFcmTopics: true))
    }

    @Test(arguments: [(429, 42912), (507, 50702)])
    func failureCodeOnDeviceGoesBackToTopic(status: Int, code: Int) {
        let (_, actions) = decide(failed(status: status, code: code), state: onDevice())
        #expect(actions == SwitchActions(subscribeFcmTopics: true))
    }

    @Test func notFoundOnTopicStaysAndWaits() {
        let (state, actions) = decide(.notFound)
        #expect(state.delivery == .topic)
        #expect(state.lastRegisteredAt == now)
        #expect(state.fingerprint == "fp")
        #expect(actions == SwitchActions())
    }

    @Test func otherFailureChangesNothingAndRetries() {
        var before = onDevice()
        before.fingerprint = "old"
        let (state, actions) = decide(failed(status: 503), state: before)
        #expect(state == before)
        #expect(actions == SwitchActions(retry: true))
    }

    @Test func tooManyRequestsHonorsRetryAfter() {
        let (_, actions) = decide(failed(status: 429, code: 42901, retryAfter: 600), state: onDevice())
        #expect(actions == SwitchActions(retry: true, retryAfter: 600))
    }

    @Test func newDeviceLimitOnTopicRetries() {
        let (state, actions) = decide(failed(status: 429, code: 42912, retryAfter: 60))
        #expect(state.delivery == .topic)
        #expect(actions == SwitchActions(retry: true, retryAfter: 60))
    }

    // MARK: Dev toggle

    @Test func alwaysDeviceSwitchesWhateverTheServerSays() {
        let (_, step1) = decide(registered(wants: .topic), alwaysDevice: true)
        #expect(step1 == SwitchActions(report: .device))
        let (state, step2) = decide(registered(wants: .topic), reported: .device, alwaysDevice: true)
        #expect(state.delivery == .device)
        #expect(step2 == SwitchActions(unsubscribeFcmTopics: true, pollAllLater: true))
        let (_, stays) = decide(registered(id: "d_x", wants: .topic), state: onDevice(), alwaysDevice: true)
        #expect(stays == SwitchActions())
    }

    @Test func alwaysDeviceOffFollowsServerAgain() {
        let (_, actions) = decide(registered(id: "d_x", wants: .topic), state: onDevice(), alwaysDevice: false)
        #expect(actions == SwitchActions(subscribeFcmTopics: true))
    }

    // MARK: Delete

    @Test func deleteSuccessForgetsDevice() {
        let before = onDevice()
        for outcome in [DeviceRegistrationOutcome.deleted, .notFound] {
            let (state, actions) = DeviceRegistrar.decideAfterDelete(outcome, state: before, fingerprint: "fp", now: now)
            #expect(state.id == nil)
            #expect(state.fingerprint == "fp")
            #expect(state.delivery == .device)
            #expect(actions == SwitchActions())
        }
        let (failedState, actions) = DeviceRegistrar.decideAfterDelete(failed(), state: before, fingerprint: "fp", now: now)
        #expect(failedState == before)
        #expect(actions.retry)
    }

    // MARK: State persistence

    @Test func usesFcmTopicsFollowsDelivery() {
        var state = DeviceState()
        #expect(state.usesFcmTopics)
        state.delivery = .device
        #expect(!state.usesFcmTopics)
    }

    @Test func stateSurvivesStoreRoundTripWithIdInIdStore() throws {
        let (defaults, suite) = try freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let idStore = MemoryDeviceIdStore()
        let store = DeviceStateStore(defaults: defaults, idStore: idStore)
        var state = onDevice(needsFcmUnsubscribe: true)
        state.lastRegisteredAt = now
        state.fingerprint = "fp"
        store.save(state)

        #expect(idStore.id == "d_x")
        let json = try #require(defaults.data(forKey: "deviceRegistration").flatMap { String(data: $0, encoding: .utf8) })
        #expect(!json.contains("d_x"))
        #expect(DeviceStateStore(defaults: defaults, idStore: idStore).load() == state)
    }

    @Test func legacyIdMovesFromUserDefaultsToIdStoreOnce() throws {
        let (defaults, suite) = try freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy = #"{"id": "d_legacy", "tokenDelivery": false, "leftFcmTopics": false, "refreshInterval": 86400}"#
        defaults.set(Data(legacy.utf8), forKey: "deviceRegistration")
        let idStore = MemoryDeviceIdStore()

        let state = DeviceStateStore(defaults: defaults, idStore: idStore).load()
        #expect(state.id == "d_legacy")
        #expect(state.delivery == .topic)
        #expect(idStore.id == "d_legacy")
        let json = try #require(defaults.data(forKey: "deviceRegistration").flatMap { String(data: $0, encoding: .utf8) })
        #expect(!json.contains("d_legacy"))
    }

    @Test func keychainIdStoreRoundTrip() {
        let store = KeychainDeviceIdStore(service: "io.heckel.ntfy.test.\(UUID().uuidString)")
        defer { store.save(nil) }
        #expect(store.load() == nil)
        store.save("d_one")
        #expect(store.load() == "d_one")
        store.save("d_two")
        #expect(store.load() == "d_two")
        store.save(nil)
        #expect(store.load() == nil)
    }

    // MARK: Timing

    @Test(arguments: [0, 1, 2, 5, 20, 1000])
    func retryDelayHasJitterAroundCappedBackoff(attempt: Int) {
        let low = DeviceRegistrar.retryDelay(attempt: attempt, random: 0)
        let high = DeviceRegistrar.retryDelay(attempt: attempt, random: 0.999)
        let base = min(DeviceRegistrar.retryBaseDelay * pow(2, Double(min(attempt, 20))), DeviceRegistrar.retryMaxDelay)
        #expect(low == base * 0.5)
        #expect(high < base * 1.5)
        #expect(high > low)
    }

    @Test func retryDelayWaitsAtLeastRetryAfter() {
        #expect(DeviceRegistrar.retryDelay(attempt: 0, random: 0, retryAfter: 600) >= 600)
        #expect(DeviceRegistrar.retryDelay(attempt: 0, random: 0.999, retryAfter: 600) < 600 * 1.11)
        // A short Retry-After never undercuts the backoff
        #expect(DeviceRegistrar.retryDelay(attempt: 10, random: 0, retryAfter: 1) == DeviceRegistrar.retryDelay(attempt: 10, random: 0))
    }

    @Test func refreshDelayIsJitteredAroundThreeHours() {
        #expect(DeviceRegistrar.refreshDelay(random: 0) == 3 * 3600 * 0.9)
        #expect(DeviceRegistrar.refreshDelay(random: 0.5) == 3 * 3600)
        #expect(DeviceRegistrar.refreshDelay(random: 0.999) < 3 * 3600 * 1.1)
    }

    private func freshDefaults() throws -> (UserDefaults, String) {
        let suite = "DeviceRegistrarTests.\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: suite)), suite)
    }
}

private final class MemoryDeviceIdStore: DeviceIdStore {
    var id: String?

    func load() -> String? {
        id
    }

    func save(_ id: String?) {
        self.id = id
    }
}
