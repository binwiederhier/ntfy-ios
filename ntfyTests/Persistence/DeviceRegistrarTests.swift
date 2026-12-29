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

    private func decide(_ outcome: DeviceRegistrationOutcome, state: DeviceState = DeviceState(), reported: FcmDelivery? = nil, setting: FirebaseDeliverySetting = .auto) -> (DeviceState, SwitchActions) {
        DeviceRegistrar.decide(outcome, state: state, reported: reported ?? state.delivery, setting: setting, fingerprint: "fp", now: now)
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

    /// The server takes at most 100 topics per device; more would fail the registration for good (40070)
    @Test func requestCarriesAtMostTheFirstHundredTopicsSorted() {
        let subscriptions = (0..<120).map { DeviceSubscription(baseUrl: Config.appBaseUrl, topic: "t\(String(format: "%03d", $0))") }
        let req = DeviceRegistrar.makeRequest(subscriptions: subscriptions.reversed(), id: nil, fid: "fid1", version: "1.10.0", delivery: .topic)
        #expect(req.topics.count == DeviceRegistrar.maxTopics)
        #expect(req.topics.map(\.topic) == (0..<100).map { "t\(String(format: "%03d", $0))" })
    }

    @Test func requestEncodesContractFieldsAndOmitsMissingId() throws {
        let json = try #require(String(data: try JSONEncoder().encode(request()), encoding: .utf8))
        #expect(!json.contains("\"id\""))
        #expect(json.contains("\"fid\":\"fid1\""))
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

    @Test func requestCarriesReceivedCountsWhenGiven() throws {
        var withCounts = request()
        withCounts.received = DeviceReceivedCounts(topic: 3, device: 5)
        let json = try #require(String(data: try JSONEncoder().encode(withCounts), encoding: .utf8))
        #expect(json.contains("\"received\":{"))
        #expect(json.contains("\"topic\":3"))
        #expect(json.contains("\"device\":5"))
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

    /// Counts change with every message; on their own they must not make the app register again
    @Test func fingerprintIgnoresReceivedCounts() {
        var counted = request()
        counted.received = DeviceReceivedCounts(topic: 9, device: 9)
        #expect(DeviceRegistrar.fingerprint(request(), authorization: nil) == DeviceRegistrar.fingerprint(counted, authorization: nil))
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

    /// A server that flips its answer between the two steps gets a delayed retry, not an immediate third request
    @Test func deviceReportAnsweredWithTopicBacksOffAndReportsTopicWithTheRetry() {
        let (state, actions) = decide(registered(wants: .topic), reported: .device)
        #expect(state.delivery == .topic)
        #expect(actions == SwitchActions(retry: true))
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

    /// An error never switches the delivery, in either direction; only a valid answer does
    @Test(arguments: [(401, 40101, false), (400, 40070, false), (403, 40301, false), (429, 42912, true), (507, 50702, true), (503, nil, true), (403, nil, true), (404, nil, true)] as [(Int, Int?, Bool)])
    func errorOnDeviceNeverSwitches(status: Int, code: Int?, retries: Bool) {
        let (state, actions) = decide(failed(status: status, code: code), state: onDevice())
        #expect(state.delivery == .device)
        #expect(actions == SwitchActions(retry: retries))
    }

    /// An error never switches the delivery: a 404 on device stays there and asks again later, as Android does
    @Test func notFoundOnDeviceStaysAndWaits() {
        let (state, actions) = decide(.notFound, state: onDevice())
        #expect(state.delivery == .device)
        #expect(state.lastRegisteredAt == now)
        #expect(state.fingerprint == "fp")
        #expect(actions == SwitchActions())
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

    @Test(arguments: [(400, 40070), (401, 40101)])
    func permanentClientErrorOnTopicIsNotRetried(status: Int, code: Int) {
        let (state, actions) = decide(failed(status: status, code: code))
        #expect(state.delivery == .topic)
        #expect(actions == SwitchActions())
    }

    @Test(arguments: [408, 409])
    func retryableClientErrorIsRetried(status: Int) {
        let (_, actions) = decide(failed(status: status), state: onDevice())
        #expect(actions == SwitchActions(retry: true))
    }

    @Test(arguments: ["../account", "d_1?x=1", "", String(repeating: "a", count: 65)])
    func unusableIdIsNotStored(id: String) {
        let (state, _) = decide(registered(id: id, wants: .topic))
        #expect(state.id == nil)
    }

    // MARK: Firebase delivery setting

    @Test func deviceSettingSwitchesWhateverTheServerSays() {
        let (_, step1) = decide(registered(wants: .topic), setting: .device)
        #expect(step1 == SwitchActions(report: .device))
        let (state, step2) = decide(registered(wants: .topic), reported: .device, setting: .device)
        #expect(state.delivery == .device)
        #expect(step2 == SwitchActions(unsubscribeFcmTopics: true, pollAllLater: true))
        let (_, stays) = decide(registered(id: "d_x", wants: .topic), state: onDevice(), setting: .device)
        #expect(stays == SwitchActions())
    }

    @Test func topicSettingStaysOnTopicsWhateverTheServerSays() {
        let (state, actions) = decide(registered(wants: .device), setting: .topic)
        #expect(state.delivery == .topic)
        #expect(actions == SwitchActions())
    }

    @Test func topicSettingGoesBackToTopicsFromDevice() {
        let (_, actions) = decide(registered(id: "d_x", wants: .device), state: onDevice(), setting: .topic)
        #expect(actions == SwitchActions(subscribeFcmTopics: true))
    }

    @Test func automaticSettingFollowsServerAgain() {
        let (_, actions) = decide(registered(id: "d_x", wants: .topic), state: onDevice(), setting: .auto)
        #expect(actions == SwitchActions(subscribeFcmTopics: true))
    }

    @Test(arguments: [(nil, FirebaseDeliverySetting.auto), ("auto", .auto), ("topic", .topic), ("device", .device), ("both", .auto), ("", .auto)] as [(String?, FirebaseDeliverySetting)])
    func settingReadsTheStoredValueAndDefaultsToAutomatic(stored: String?, expected: FirebaseDeliverySetting) throws {
        let (defaults, suite) = try freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        if let stored {
            defaults.set(stored, forKey: DeviceRegistrar.prefKeyFirebaseDelivery)
        }
        let registrar = DeviceRegistrar(store: Store(inMemory: true), defaults: defaults, idStore: MemoryDeviceIdStore())
        #expect(registrar.deliverySetting == expected)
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

    /// `d_` and 6 more, the prefix the server logs; never the full id, which is a secret
    @Test(arguments: [("d_bo3uR8XMcaPRMpOz3VR2p96N", "d_bo3uR8"), ("short", "short"), ("12345678", "12345678")])
    func supportIdIsThePrefixTheServerLogs(value: String, expected: String) {
        #expect(DeviceInfo(delivery: .topic, id: value, fid: nil).supportId == expected)
        #expect(DeviceInfo(delivery: .topic, id: nil, fid: nil).supportId == nil)
    }

    // MARK: State persistence

    /// A backup restored to another phone keeps UserDefaults but not the this-device-only id: no server row, so topics
    @Test func deviceStateWithoutIdLoadsAsTopic() throws {
        let (defaults, suite) = try freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let idStore = MemoryDeviceIdStore()
        let stateStore = DeviceStateStore(defaults: defaults, idStore: idStore)
        var state = onDevice(needsFcmUnsubscribe: true)
        state.id = nil
        stateStore.save(state)

        let loaded = stateStore.load()
        #expect(loaded.delivery == .topic)
        #expect(!loaded.needsFcmUnsubscribe)
    }

    /// Before the first unlock the Keychain can't be read: that's not a missing id, so device delivery stays
    @Test func unreadableIdKeepsDeviceDelivery() throws {
        let (defaults, suite) = try freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let idStore = MemoryDeviceIdStore()
        let stateStore = DeviceStateStore(defaults: defaults, idStore: idStore)
        stateStore.save(onDevice())
        idStore.unreadable = true

        let loaded = stateStore.load()
        #expect(loaded.delivery == .device)
        stateStore.save(loaded)
        idStore.unreadable = false
        #expect(idStore.id == "d_x", "Saving an unreadable state must not delete the id")
    }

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

    @Test func keychainIdStoreRoundTrip() throws {
        let store = KeychainDeviceIdStore(service: "io.heckel.ntfy.test.\(UUID().uuidString)")
        defer { store.save(nil) }
        #expect(try store.load() == nil)
        store.save("d_one")
        #expect(try store.load() == "d_one")
        store.save("d_two")
        #expect(try store.load() == "d_two")
        store.save(nil)
        #expect(try store.load() == nil)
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

    private func freshDefaults() throws -> (UserDefaults, String) {
        let suite = "DeviceRegistrarTests.\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: suite)), suite)
    }
}

private final class MemoryDeviceIdStore: DeviceIdStore {
    var id: String?
    var unreadable = false

    func load() throws -> String? {
        if unreadable {
            throw KeychainDeviceIdStore.UnreadableError(status: errSecInteractionNotAllowed)
        }
        return id
    }

    func save(_ id: String?) {
        self.id = id
    }
}

/// Server responses mapped to outcomes, without the network.
struct DeviceRegistrationResponseMappingTests {
    private func response(_ status: Int, headers: [String: String] = [:]) throws -> HTTPURLResponse {
        try #require(HTTPURLResponse(url: URL(string: "https://ntfy.sh/v1/devices")!, statusCode: status, httpVersion: nil, headerFields: headers))
    }

    private func errorBody(_ code: Int) -> Data {
        Data("{\"code\":\(code),\"http\":400,\"error\":\"test\"}".utf8)
    }

    @Test func registerOkDecodesResponse() throws {
        let body = Data("{\"success\":true,\"id\":\"d_x\",\"requested_delivery\":\"device\",\"rejected\":[]}".utf8)
        let outcome = DeviceRegistrationOutcome.fromRegisterResponse(try response(200), data: body)
        #expect(outcome == .registered(DeviceRegistrationResponse(success: true, id: "d_x", requestedDelivery: .device, rejected: [])))
    }

    /// Released servers without /v1/devices (v2.38.4) treat "v1" as a disallowed topic: 400 with code 40010
    @Test func missingEndpointIsNotFound() throws {
        #expect(DeviceRegistrationOutcome.fromRegisterResponse(try response(404), data: nil) == .notFound)
        #expect(DeviceRegistrationOutcome.fromRegisterResponse(try response(400), data: errorBody(40010)) == .notFound)
        #expect(DeviceRegistrationOutcome.fromDeleteResponse(try response(400), data: errorBody(40010)) == .notFound)
        #expect(DeviceRegistrationOutcome.fromDeleteResponse(try response(404), data: nil) == .notFound)
    }

    @Test func otherBadRequestIsAFailureWithItsCode() throws {
        let outcome = DeviceRegistrationOutcome.fromRegisterResponse(try response(400), data: errorBody(40072))
        #expect(outcome == .failed(DeviceRegistrationError(status: 400, code: 40072, reason: "HTTP 400")))
    }

    @Test func tooManyRequestsCarriesRetryAfter() throws {
        let outcome = DeviceRegistrationOutcome.fromRegisterResponse(try response(429, headers: ["Retry-After": "120"]), data: errorBody(42901))
        #expect(outcome == .failed(DeviceRegistrationError(status: 429, code: 42901, retryAfter: 120, reason: "HTTP 429")))
    }

    @Test func deleteOkIsDeleted() throws {
        #expect(DeviceRegistrationOutcome.fromDeleteResponse(try response(200), data: nil) == .deleted)
    }

    /// Anything that isn't a clear "no endpoint" must stay a failure, or the registrar would leave device delivery
    @Test func unusableResponsesAreFailures() throws {
        let cases: [DeviceRegistrationOutcome] = [
            .fromRegisterResponse(try response(200), data: nil),
            .fromRegisterResponse(try response(200), data: Data("not json".utf8)),
            .fromRegisterResponse(try response(400), data: nil),
            .fromRegisterResponse(try response(400), data: Data("<html>".utf8)),
            .fromDeleteResponse(try response(500), data: nil)
        ]
        for outcome in cases {
            guard case .failed = outcome else {
                Issue.record("expected .failed, got \(outcome)")
                continue
            }
        }
    }
}

/// The registrar end to end on the main queue, with fake server and FCM clients.
@MainActor
struct DeviceRegistrarFlowTests {
    private let store = Store(inMemory: true)
    private let client = FakeRegistrationClient()
    private let fcm = FakeTopicClient()
    private let idStore = MemoryDeviceIdStore()
    private let scheduler = FakeScheduler()
    private let suite = "DeviceRegistrarFlowTests.\(UUID().uuidString)"
    private let receivedCounter = ReceivedCounter(defaults: UserDefaults(suiteName: "DeviceRegistrarFlowTests.counts.\(UUID().uuidString)")!)

    private func registrar(state: DeviceState? = nil) throws -> DeviceRegistrar {
        let defaults = try #require(UserDefaults(suiteName: suite))
        if let state {
            DeviceStateStore(defaults: defaults, idStore: idStore).save(state)
        }
        return DeviceRegistrar(
            store: store, defaults: defaults, idStore: idStore, client: client, fcm: fcm, scheduler: scheduler,
            receivedCounter: receivedCounter
        )
    }

    private func onDevice() -> DeviceState {
        var state = DeviceState()
        state.id = "d_x"
        state.delivery = .device
        return state
    }

    private func savedState() throws -> DeviceState {
        DeviceStateStore(defaults: try #require(UserDefaults(suiteName: suite)), idStore: idStore).load()
    }

    private func subscribe(_ topic: String = "alerts") {
        _ = store.saveSubscription(baseUrl: Config.appBaseUrl, topic: topic)
    }

    /// The registrar works in main-queue hops and the fakes answer at once, so draining the main queue runs it to
    /// completion however slow the machine is (a wall-clock wait flaked on CI)
    private func drainMainQueue(hops: Int = 1000, until condition: () -> Bool = { false }) async {
        for _ in 0..<hops where !condition() {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    private func waitUntil(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        await drainMainQueue(until: condition)
        #expect(condition(), "Never happened", sourceLocation: sourceLocation)
    }

    /// Runs all queued main-queue work, to check the end state or that nothing more happens
    private func settle() async {
        await drainMainQueue(hops: 100)
    }

    @Test func registersOnceTheFidArrives() async throws {
        subscribe()
        let registrar = try registrar()
        client.reply = { _ in .registered(DeviceRegistrationResponse(success: true, id: "d_x", requestedDelivery: .topic, rejected: [])) }

        registrar.fidReceived("fid1")
        await waitUntil { client.registered.count == 1 }
        await settle()

        #expect(client.registered.map(\.fid) == ["fid1"])
        #expect(client.registered.map(\.delivery) == [.topic])
        #expect(fcm.subscribed.contains(DeviceRegistrar.pollTopic))
        #expect(registrar.usesFcmTopics)
        #expect(idStore.id == "d_x")
    }

    @Test func registrationCarriesTheReceivedCountsAndTracksTheDelivery() async throws {
        subscribe()
        let registrar = try registrar()
        receivedCounter.record(.topic)
        receivedCounter.record(.topic)
        receivedCounter.record(.device)
        client.reply = { _ in .registered(DeviceRegistrationResponse(success: true, id: "d_x", requestedDelivery: .device, rejected: [])) }

        registrar.fidReceived("fid1")
        await waitUntil { !fcm.unsubscribed.isEmpty }
        await settle()

        #expect(client.registered.first?.received == DeviceReceivedCounts(topic: 2, device: 1))
        #expect(receivedCounter.currentPath == .device, "The extension counts by the delivery the app is on")
    }

    @Test func triggersDuringARegistrationRunOnceAfterIt() async throws {
        subscribe()
        let registrar = try registrar()
        registrar.fidReceived("fid1")
        await waitUntil { client.pending.count == 1 }

        registrar.settingsChanged()
        registrar.settingsChanged()
        await settle()
        #expect(client.registered.count == 1)

        client.reply = { _ in .registered(DeviceRegistrationResponse(success: true, id: "d_x", requestedDelivery: .topic, rejected: [])) }
        client.pending.removeFirst()(.registered(DeviceRegistrationResponse(success: true, id: "d_x", requestedDelivery: .topic, rejected: [])))
        await waitUntil { client.registered.count == 2 }
        await settle()
        #expect(client.registered.count == 2)
    }

    @Test func switchesToDeviceReportingFirstThenLeavingTopics() async throws {
        subscribe()
        let registrar = try registrar()
        client.reply = { _ in .registered(DeviceRegistrationResponse(success: true, id: "d_x", requestedDelivery: .device, rejected: [])) }

        registrar.fidReceived("fid1")
        await waitUntil { !fcm.unsubscribed.isEmpty }
        await settle()

        #expect(client.registered.map(\.delivery) == [.topic, .device])
        #expect(fcm.unsubscribed.contains(DeviceRegistrar.pollTopic))
        #expect(!registrar.usesFcmTopics)
    }

    /// The server wants topic again: back to FCM topics first, then report topic
    @Test func serverAnsweringTopicSwitchesBackToTopics() async throws {
        subscribe()
        let registrar = try registrar(state: onDevice())
        client.reply = { _ in .registered(DeviceRegistrationResponse(success: true, id: "d_x", requestedDelivery: .topic, rejected: [])) }

        registrar.fidReceived("fid1")
        await waitUntil { client.registered.count == 2 }
        await settle()

        #expect(!fcm.subscribed.isEmpty)
        #expect(client.registered.map(\.delivery) == [.device, .topic])
        #expect(registrar.usesFcmTopics)
    }

    /// A 404 on device delivery doesn't switch to topics and isn't retried until the next open, change or refresh
    @Test func notFoundOnDeviceStaysOnDeviceWithoutRetrying() async throws {
        subscribe()
        let registrar = try registrar(state: onDevice())
        client.reply = { _ in .notFound }

        registrar.fidReceived("fid1")
        await waitUntil { client.registered.count == 1 }
        await settle()

        #expect(client.registered.count == 1)
        #expect(fcm.subscribed.isEmpty)
        #expect(!registrar.usesFcmTopics)
    }

    @Test func notFoundOnTopicDoesNotRetry() async throws {
        subscribe()
        let registrar = try registrar()
        client.reply = { _ in .notFound }

        registrar.fidReceived("fid1")
        await waitUntil { client.registered.count == 1 }
        await settle()

        #expect(client.registered.count == 1)
        #expect(registrar.usesFcmTopics)
    }

    @Test func stateChangesAreDebouncedIntoOneRegistration() async throws {
        subscribe()
        let registrar = try registrar()
        registrar.fidReceived("fid1")
        client.reply = { _ in .registered(DeviceRegistrationResponse(success: true, id: "d_x", requestedDelivery: .topic, rejected: [])) }
        await waitUntil { client.registered.count == 1 }

        subscribe("more")
        registrar.stateChanged()
        registrar.stateChanged()
        registrar.stateChanged()
        await settle()
        #expect(client.registered.count == 1)
        #expect(scheduler.pending(after: 2).count == 1)

        scheduler.fire(after: 2)
        await waitUntil { client.registered.count == 2 }
        #expect(client.registered.last?.topics.map(\.topic) == ["alerts", "more"])
    }

    @Test func failureSchedulesARetryThatRegistersAgain() async throws {
        subscribe()
        let registrar = try registrar()
        client.reply = { _ in .failed(DeviceRegistrationError(status: 503, reason: "down")) }
        registrar.fidReceived("fid1")
        await waitUntil { client.registered.count == 1 }
        await settle()
        let retry = try #require(scheduler.pending.first { $0.delay >= 15 && $0.delay <= 45 })

        client.reply = { _ in .registered(DeviceRegistrationResponse(success: true, id: "d_x", requestedDelivery: .topic, rejected: [])) }
        retry.item.perform()
        await waitUntil { client.registered.count == 2 }
        await settle()
        #expect(scheduler.pending.allSatisfy { $0.delay <= 3600 }, "No refresh timer is left")
    }

    @Test func noRefreshTimerIsScheduledAfterARegistration() async throws {
        subscribe()
        client.reply = { _ in .registered(DeviceRegistrationResponse(success: true, id: "d_x", requestedDelivery: .topic, rejected: [])) }
        let registrar = try registrar()
        registrar.fidReceived("fid1")
        await waitUntil { client.registered.count == 1 }
        registrar.appBecameActive()
        await settle()

        #expect(scheduler.pending.allSatisfy { $0.delay <= 3600 })
        #expect(client.registered.count == 1, "Opening the app within 3h of the last registration does nothing")
    }

    /// A server that answers `device` to the first request and `topic` to the report must not make the app loop
    @Test func flippingServerGetsOneDelayedRetryNotALoop() async throws {
        subscribe()
        let registrar = try registrar()
        client.reply = { request in
            .registered(DeviceRegistrationResponse(success: true, id: "d_x", requestedDelivery: request.delivery == .device ? .topic : .device, rejected: []))
        }

        registrar.fidReceived("fid1")
        await waitUntil { client.registered.count == 2 }
        await settle()
        #expect(client.registered.map(\.delivery) == [.topic, .device])
        let retry = try #require(scheduler.pending.last { $0.delay >= 15 })

        retry.item.perform()
        await waitUntil { client.registered.count >= 3 }
        #expect(client.registered[2].delivery == .topic, "The retry corrects what the server was told")
        #expect(registrar.usesFcmTopics, "Never left the FCM topics")
    }

    /// The first step getting through must not reset the backoff of a second step that keeps being refused
    @Test func refusedSecondStepKeepsBackingOffExponentially() async throws {
        subscribe()
        let registrar = try registrar()
        client.reply = { request in
            request.delivery == .device
                ? .failed(DeviceRegistrationError(status: 429, code: 42901, reason: "slow down"))
                : .registered(DeviceRegistrationResponse(success: true, id: "d_x", requestedDelivery: .device, rejected: []))
        }
        registrar.fidReceived("fid1")
        var delays: [TimeInterval] = []
        for round in 1...3 {
            await waitUntil { client.registered.count == round * 2 }
            await settle()
            let retry = try #require(scheduler.pending.last { $0.delay >= 15 })
            delays.append(retry.delay)
            retry.item.perform()
        }
        // Attempt 0, 1, 2 wait 30s, 60s, 120s with +-50% jitter; a reset after every first step would keep them at 30s
        #expect(delays[2] >= 60, "Third retry was \(delays[2])s")
    }

    @Test func failedSubscribeOnTheWayBackStaysOnDevice() async throws {
        subscribe()
        let registrar = try registrar(state: onDevice())
        client.reply = { _ in .registered(DeviceRegistrationResponse(success: true, id: "d_x", requestedDelivery: .topic, rejected: [])) }
        fcm.failTopics = [firebaseTopic(baseUrl: Config.appBaseUrl, topic: "alerts")]

        registrar.fidReceived("fid1")
        await waitUntil { !fcm.subscribed.isEmpty }
        await settle()

        #expect(client.registered.map(\.delivery) == [.device])
        #expect(!registrar.usesFcmTopics)
    }

    @Test func failedUnsubscribeKeepsItPendingForTheNextStart() async throws {
        subscribe()
        let registrar = try registrar()
        client.reply = { _ in .registered(DeviceRegistrationResponse(success: true, id: "d_x", requestedDelivery: .device, rejected: [])) }
        fcm.failTopics = [DeviceRegistrar.pollTopic]

        registrar.fidReceived("fid1")
        await waitUntil { !fcm.unsubscribed.isEmpty }
        await settle()

        #expect(!registrar.usesFcmTopics)
        #expect(try savedState().needsFcmUnsubscribe)
    }

    /// Firebase holds back the completion on a URL error; the timeout ends the step so registrations go on
    @Test func topicCallThatNeverCompletesTimesOut() async throws {
        subscribe()
        let registrar = try registrar(state: onDevice())
        client.reply = { _ in .registered(DeviceRegistrationResponse(success: true, id: "d_x", requestedDelivery: .topic, rejected: [])) }
        fcm.holdCompletions = true

        registrar.fidReceived("fid1")
        await waitUntil { client.registered.count == 1 && !fcm.held.isEmpty }
        await settle()
        scheduler.fire(after: DeviceRegistrar.fcmTopicTimeout)
        await settle()
        #expect(!registrar.usesFcmTopics)

        fcm.holdCompletions = false
        registrar.settingsChanged()
        await waitUntil { client.registered.count == 3 }
        #expect(client.registered.map(\.delivery) == [.device, .device, .topic])
    }

    @Test func subscriptionAddedDuringTheWayBackIsSubscribedToo() async throws {
        subscribe()
        let registrar = try registrar(state: onDevice())
        client.reply = { _ in .registered(DeviceRegistrationResponse(success: true, id: "d_x", requestedDelivery: .topic, rejected: [])) }
        fcm.holdCompletions = true

        registrar.fidReceived("fid1")
        await waitUntil { !fcm.held.isEmpty }
        subscribe("late")
        fcm.holdCompletions = false
        fcm.releaseHeld()
        await waitUntil { registrar.usesFcmTopics }
        await settle()

        #expect(fcm.subscribed.contains(firebaseTopic(baseUrl: Config.appBaseUrl, topic: "late")))
    }

    @Test func topicCallsRunOneAtATime() async throws {
        subscribe("b")
        subscribe("c")
        let registrar = try registrar()
        fcm.holdCompletions = true

        registrar.fidReceived("fid1")
        for _ in 0..<5 {
            await settle()
            #expect(fcm.held.count <= 1, "More than one Firebase call in flight")
            fcm.releaseHeld()
        }
        #expect(fcm.subscribed.count == 3, "Two topics and the poll topic")
    }

    @Test func subscriptionsThatKeepChangingEndThePassAfterTenRounds() async throws {
        subscribe()
        let registrar = try registrar(state: onDevice())
        client.reply = { _ in .registered(DeviceRegistrationResponse(success: true, id: "d_x", requestedDelivery: .topic, rejected: [])) }
        var added = 0
        fcm.onCall = { [store] _ in
            added += 1
            _ = store.saveSubscription(baseUrl: Config.appBaseUrl, topic: "x\(added)")
        }

        registrar.fidReceived("fid1")
        await waitUntil { fcm.subscribed.count >= 2 }
        await settle()

        #expect(fcm.subscribed.count <= 2 * DeviceRegistrar.maxTopicRounds + 2)
        #expect(!registrar.usesFcmTopics, "A pass that gave up leaves the app on device delivery")
    }

    @Test func infoShowsDeliveryIdAndFid() async throws {
        subscribe()
        let registrar = try registrar()
        #expect(registrar.info == DeviceInfo(delivery: .topic, id: nil, fid: nil))
        client.reply = { _ in .registered(DeviceRegistrationResponse(success: true, id: "d_x", requestedDelivery: .device, rejected: [])) }

        registrar.fidReceived("fid1")
        await waitUntil { !fcm.unsubscribed.isEmpty }
        await settle()
        #expect(registrar.info == DeviceInfo(delivery: .device, id: "d_x", fid: "fid1"))
    }

    @Test func deletesTheRegistrationWhenNoSubscriptionsAreLeft() async throws {
        var state = DeviceState()
        state.id = "d_x"
        let registrar = try registrar(state: state)

        registrar.fidReceived("fid1")
        await waitUntil { client.deleted.count == 1 }

        #expect(client.deleted == ["d_x"])
        #expect(client.registered.isEmpty)
    }
}

private final class FakeRegistrationClient: DeviceRegistrationClient {
    var registered: [DeviceRegistrationRequest] = []
    var deleted: [String] = []
    /// Completions held back while `reply` is nil
    var pending: [(DeviceRegistrationOutcome) -> Void] = []
    var reply: ((DeviceRegistrationRequest) -> DeviceRegistrationOutcome)?

    func registerDevice(_ registration: DeviceRegistrationRequest, user: BasicUser?, completionHandler: @escaping (DeviceRegistrationOutcome) -> Void) {
        registered.append(registration)
        if let reply {
            completionHandler(reply(registration))
        } else {
            pending.append(completionHandler)
        }
    }

    func deleteDevice(id: String, user: BasicUser?, completionHandler: @escaping (DeviceRegistrationOutcome) -> Void) {
        deleted.append(id)
        completionHandler(.deleted)
    }
}

private final class FakeTopicClient: FcmTopicClient {
    var subscribed: [String] = []
    var unsubscribed: [String] = []
    var failTopics: Set<String> = []
    /// Like Firebase on a URL error: the completion doesn't come until released
    var holdCompletions = false
    var held: [() -> Void] = []
    var onCall: ((String) -> Void)?

    func subscribe(toTopic topic: String, completion: @escaping (Error?) -> Void) {
        subscribed.append(topic)
        onCall?(topic)
        finish(topic, completion)
    }

    func unsubscribe(fromTopic topic: String, completion: @escaping (Error?) -> Void) {
        unsubscribed.append(topic)
        finish(topic, completion)
    }

    func releaseHeld() {
        let calls = held
        held = []
        calls.forEach { $0() }
    }

    private func finish(_ topic: String, _ completion: @escaping (Error?) -> Void) {
        let error: Error? = failTopics.contains(topic) ? URLError(.timedOut) : nil
        if holdCompletions {
            held.append { completion(error) }
        } else {
            completion(error)
        }
    }
}

/// Collects delayed work; tests run it by hand instead of waiting
private final class FakeScheduler: RegistrarScheduler {
    private(set) var scheduled: [(delay: TimeInterval, item: DispatchWorkItem)] = []

    var pending: [(delay: TimeInterval, item: DispatchWorkItem)] {
        scheduled.filter { !$0.item.isCancelled }
    }

    func pending(after delay: TimeInterval) -> [DispatchWorkItem] {
        pending.filter { $0.delay == delay }.map(\.item)
    }

    func schedule(after delay: TimeInterval, _ item: DispatchWorkItem) {
        scheduled.append((delay, item))
    }

    func fire(after delay: TimeInterval) {
        pending(after: delay).forEach { $0.perform() }
    }
}
