import Foundation
import CryptoKit
import FirebaseMessaging
import Security
import UIKit

/// A subscription as the registration sees it, detached from Core Data.
struct DeviceSubscription: Equatable {
    let baseUrl: String
    let topic: String
}

/// What the registrar remembers between launches. The id lives in the Keychain, the rest in UserDefaults (app only;
/// the NSE doesn't need it).
struct DeviceState: Codable, Equatable {
    /// Server-generated device id; a secret, sent with every registration once known
    var id: String?
    /// What the app does now, and reports as `delivery`
    var delivery: FcmDelivery = .topic
    /// On device delivery, leaving all FCM topics has not fully worked yet; retried on the next start
    var needsFcmUnsubscribe = false
    var lastRegisteredAt: Date?
    /// Hash of the last registered state (topics, FID, delivery, version, credentials), to skip unchanged registrations
    var fingerprint: String?

    var usesFcmTopics: Bool {
        delivery == .topic
    }

    // The id is not encoded: it goes to the Keychain
    enum CodingKeys: String, CodingKey {
        case delivery
        case needsFcmUnsubscribe
        case lastRegisteredAt
        case fingerprint
    }

    init() {
        // All defaults; needed because the custom decoder below hides the synthesized init
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        delivery = (try? container.decodeIfPresent(FcmDelivery.self, forKey: .delivery)) ?? .topic
        needsFcmUnsubscribe = (try? container.decodeIfPresent(Bool.self, forKey: .needsFcmUnsubscribe)) ?? false
        lastRegisteredAt = try? container.decodeIfPresent(Date.self, forKey: .lastRegisteredAt)
        fingerprint = try? container.decodeIfPresent(String.self, forKey: .fingerprint)
    }
}

struct DeviceInfo: Equatable {
    let delivery: FcmDelivery
    let id: String?
    let fid: String?

    /// The first 8 characters of the device id (`d_` and 6 more), as the server logs it: enough to find the device in
    /// the logs, not to change its registration. The full id is a secret.
    var supportId: String? {
        id.map { String($0.prefix(8)) }
    }
}

/// The "Firebase delivery" setting, stored as on Android: `auto` follows the server, the others override it.
enum FirebaseDeliverySetting: String, CaseIterable {
    case auto
    case topic
    case device

    func wanted(serverRequested: FcmDelivery) -> FcmDelivery {
        switch self {
        case .auto:
            return serverRequested
        case .topic:
            return .topic
        case .device:
            return .device
        }
    }
}

enum RegistrationPlan: Equatable {
    case skip
    case register
    case delete(id: String)
}

/// Side effects of a registration result. The app is on at least one path (FCM topics or device) at all times.
struct SwitchActions: Equatable {
    /// Register again right away, reporting this delivery: the second step of a switch to device, only ever chained once
    var report: FcmDelivery?
    /// Back to topic: subscribe all FCM topics, then report `topic` only if every subscribe worked
    var subscribeFcmTopics = false
    var unsubscribeFcmTopics = false
    /// Covers messages that fell between the two paths (replica lag), see "Switching" in ntfy#2251
    var pollAllLater = false
    var retry = false
    var retryAfter: TimeInterval?
}

/// Where the device id is kept. The Keychain in the app, in memory in tests.
protocol DeviceIdStore: AnyObject {
    /// nil if there is none; throws if it can't be read now (e.g. the Keychain before the first unlock)
    func load() throws -> String?
    func save(_ id: String?)
}

/// The device id in the Keychain, this device only: a backup restored to another phone must not reuse it.
final class KeychainDeviceIdStore: DeviceIdStore {
    private let tag = "KeychainDeviceIdStore"
    private let service: String
    private let account = "id"

    init(service: String = "io.heckel.ntfy.device") {
        self.service = service
    }

    struct UnreadableError: Error {
        let status: OSStatus
    }

    func load() throws -> String? {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = result as? Data else {
            Log.e(tag, "Cannot read device id from Keychain, status \(status)")
            throw UnreadableError(status: status)
        }
        return String(data: data, encoding: .utf8)
    }

    func save(_ id: String?) {
        SecItemDelete(baseQuery() as CFDictionary)
        guard let id else {
            return
        }
        var query = baseQuery()
        query[kSecValueData as String] = Data(id.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(query as CFDictionary, nil)
        if status != errSecSuccess {
            Log.e(tag, "Cannot write device id to Keychain, status \(status)")
        }
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}

/// The server calls the registrar makes: ApiService in the app, a fake in tests.
protocol DeviceRegistrationClient {
    func registerDevice(_ registration: DeviceRegistrationRequest, user: BasicUser?, completionHandler: @escaping (DeviceRegistrationOutcome) -> Void)
    func deleteDevice(id: String, user: BasicUser?, completionHandler: @escaping (DeviceRegistrationOutcome) -> Void)
}

extension ApiService: DeviceRegistrationClient {}

/// FCM topic subscribes: Firebase Messaging in the app, a fake in tests.
protocol FcmTopicClient {
    func subscribe(toTopic topic: String, completion: @escaping (Error?) -> Void)
    func unsubscribe(fromTopic topic: String, completion: @escaping (Error?) -> Void)
}

/// Delayed work on the main queue (debounce, retry, refresh, timeouts): the main queue in the app, run by hand in tests.
protocol RegistrarScheduler {
    func schedule(after delay: TimeInterval, _ item: DispatchWorkItem)
}

struct MainQueueScheduler: RegistrarScheduler {
    func schedule(after delay: TimeInterval, _ item: DispatchWorkItem) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
}

struct FirebaseTopicClient: FcmTopicClient {
    func subscribe(toTopic topic: String, completion: @escaping (Error?) -> Void) {
        Messaging.messaging().subscribe(toTopic: topic, completion: completion)
    }

    func unsubscribe(fromTopic topic: String, completion: @escaping (Error?) -> Void) {
        Messaging.messaging().unsubscribe(fromTopic: topic, completion: completion)
    }
}

/// Loads and saves the DeviceState: the id in the DeviceIdStore, the rest as JSON in UserDefaults.
final class DeviceStateStore {
    private static let stateKey = "deviceRegistration"
    private let tag = "DeviceStateStore"
    private let defaults: UserDefaults
    private let idStore: DeviceIdStore

    init(defaults: UserDefaults, idStore: DeviceIdStore) {
        self.defaults = defaults
        self.idStore = idStore
    }

    func load() -> DeviceState {
        let data = defaults.data(forKey: DeviceStateStore.stateKey)
        var state = data.flatMap { try? JSONDecoder().decode(DeviceState.self, from: $0) } ?? DeviceState()
        do {
            state.id = try idStore.load()
        } catch {
            return state // Unreadable: keep the delivery; registering without the id finds the row by FID
        }
        if state.id == nil && state.delivery == .device {
            // No server row to send to: restored from a backup (the id is this device only), or deleted with the
            // last subscription. Back on FCM topics until a registration switches again.
            state.delivery = .topic
            state.needsFcmUnsubscribe = false
        }
        return state
    }

    func save(_ state: DeviceState) {
        if (try? idStore.load()) != state.id {
            idStore.save(state.id)
        }
        guard let data = try? JSONEncoder().encode(state) else {
            Log.w(tag, "Cannot encode device state")
            return
        }
        defaults.set(data, forKey: DeviceStateStore.stateKey)
    }
}

/// Registers this device's Firebase installation ID (FID) and subscriptions with the app server (POST /v1/devices) and switches
/// between FCM topic delivery and device delivery as the server says. All mutable state lives on the main queue.
///
/// Design: https://github.com/binwiederhier/ntfy/issues/2251 ("Registration API", "Switching", "App work (iOS)").
final class DeviceRegistrar {
    static let shared = DeviceRegistrar(store: Store.shared)

    static let pollTopic = "~poll" // See ntfy server if ever changed
    static let prefKeyFirebaseDelivery = "firebaseDelivery"
    private static let legacyPrefKeyAlwaysDeviceDelivery = "alwaysDeviceDelivery" // The 1.10.0 (12) TestFlight toggle
    static let refreshInterval: TimeInterval = 3 * 3600
    static let retryBaseDelay: TimeInterval = 30
    static let retryMaxDelay: TimeInterval = 3600

    /// 4xx worth retrying as is; any other 4xx with an ntfy error code (e.g. 40070, too many topics) fails the same way every time
    static let retryableClientStatuses: Set<Int> = [408, 409, 429]
    /// Firebase holds back the completion of a topic call that fails with a URL error until the network changes
    static let fcmTopicTimeout: TimeInterval = 60
    /// The server's limit per device; the registration carries the first ones (sorted)
    static let maxTopics = 100
    /// Rounds of re-reading the subscription list during one FCM topic pass, in case it keeps changing
    static let maxTopicRounds = 10

    private static let platform = "ios"
    private static let debounceDelay: TimeInterval = 2
    private static let pollAllDelay: TimeInterval = 60
    private static let maxRetryExponent = 20
    private static let retryAfterJitter = 0.1

    private let tag = "DeviceRegistrar"
    private let store: Store
    private let defaults: UserDefaults
    private let stateStore: DeviceStateStore
    private let client: DeviceRegistrationClient
    private let fcm: FcmTopicClient
    private let scheduler: RegistrarScheduler

    /// Set by AppDelegate: polls all subscriptions since their lastNotificationId and shows what's new
    var pollAllHandler: (() -> Void)?

    // Main queue only
    private var fid: String?
    private var inFlight = false
    private var rerunPending = false
    private var rerunForce = false
    private var debounceItem: DispatchWorkItem?
    private var retryItem: DispatchWorkItem?
    private var retryAttempt = 0

    init(
        store: Store,
        defaults: UserDefaults = .standard,
        idStore: DeviceIdStore = KeychainDeviceIdStore(),
        client: DeviceRegistrationClient = ApiService.shared,
        fcm: FcmTopicClient = FirebaseTopicClient(),
        scheduler: RegistrarScheduler = MainQueueScheduler()
    ) {
        self.store = store
        self.defaults = defaults
        self.stateStore = DeviceStateStore(defaults: defaults, idStore: idStore)
        self.client = client
        self.fcm = fcm
        self.scheduler = scheduler
        DeviceRegistrar.migrateLegacySetting(defaults)
    }

    // MARK: Triggers

    /// True while FCM topics carry the messages. SubscriptionManager subscribes new topics to FCM only then.
    var usesFcmTopics: Bool {
        stateStore.load().usesFcmTopics
    }

    /// For troubleshooting in Settings (main queue): the delivery, device id and FID the app has now
    var info: DeviceInfo {
        dispatchPrecondition(condition: .onQueue(.main))
        let state = stateStore.load()
        return DeviceInfo(delivery: state.delivery, id: state.id, fid: fid)
    }

    /// Settings > Firebase delivery. An unknown value reads as automatic.
    var deliverySetting: FirebaseDeliverySetting {
        defaults.string(forKey: DeviceRegistrar.prefKeyFirebaseDelivery).flatMap(FirebaseDeliverySetting.init(rawValue:)) ?? .auto
    }

    /// The 1.10.0 (12) toggle becomes `device`; the old key is dropped either way.
    static func migrateLegacySetting(_ defaults: UserDefaults) {
        guard defaults.object(forKey: legacyPrefKeyAlwaysDeviceDelivery) != nil else {
            return
        }
        if defaults.bool(forKey: legacyPrefKeyAlwaysDeviceDelivery) && defaults.object(forKey: prefKeyFirebaseDelivery) == nil {
            defaults.set(FirebaseDeliverySetting.device.rawValue, forKey: prefKeyFirebaseDelivery)
        }
        defaults.removeObject(forKey: legacyPrefKeyAlwaysDeviceDelivery)
    }

    /// Called from didReceiveRegistration, which Firebase calls on every launch and when the FID changes. FCM
    /// topic subscriptions are not carried over to a new FID, so syncFcmTopics
    /// re-subscribes them while the app is on FCM topics.
    func fidReceived(_ fid: String) {
        DispatchQueue.main.async {
            self.fid = fid
            self.syncFcmTopics()
            self.run(force: false)
        }
    }

    /// Subscriptions or credentials changed. Debounced, since subscribe/unsubscribe often come in bursts.
    func stateChanged() {
        DispatchQueue.main.async {
            self.debounceItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.run(force: false)
            }
            self.debounceItem = item
            self.scheduler.schedule(after: DeviceRegistrar.debounceDelay, item)
        }
    }

    /// The "Firebase delivery" setting changed: apply it right away.
    func settingsChanged() {
        DispatchQueue.main.async {
            self.run(force: true)
        }
    }

    /// App became active: register if the last registration is older than refreshInterval (or the state changed).
    func appBecameActive() {
        DispatchQueue.main.async {
            self.run(force: false)
        }
    }

    // MARK: Registration

    /// `report` overrides the reported delivery once, for the first step of a switch to device.
    private func run(force: Bool, report: FcmDelivery? = nil) {
        dispatchPrecondition(condition: .onQueue(.main))
        if inFlight {
            rerunPending = true
            rerunForce = rerunForce || force
            return
        }
        guard let fid = fid, !fid.isEmpty else {
            Log.d(tag, "No Firebase installation ID yet, not registering")
            return
        }
        let state = stateStore.load()
        let reported = report ?? state.delivery
        let request = DeviceRegistrar.makeRequest(subscriptions: currentSubscriptions(), id: state.id, fid: fid, version: Config.version, delivery: reported)
        let user = store.getBasicUser(baseUrl: Config.appBaseUrl)
        let fingerprint = DeviceRegistrar.fingerprint(request, authorization: user?.toHeader())
        switch DeviceRegistrar.plan(request: request, state: state, fingerprint: fingerprint, now: Date(), force: force || report != nil) {
        case .skip:
            break
        case .register:
            inFlight = true
            client.registerDevice(request, user: user) { outcome in
                DispatchQueue.main.async {
                    if case .registered(let response) = outcome, !response.rejected.isEmpty {
                        // Only logged for now: a rejected topic gets no device pushes, but the poll on open still fetches
                        // its messages. A warning in the subscription list ("no permission for push") is a follow-up.
                        // Topic names are read secrets on ntfy.sh, so only the codes are logged.
                        Log.w(self.tag, "Server rejected \(response.rejected.count) topic(s) for push, codes \(response.rejected.map(\.code))")
                    }
                    let (newState, actions) = DeviceRegistrar.decide(
                        outcome,
                        state: self.stateStore.load(),
                        reported: reported,
                        setting: self.deliverySetting,
                        fingerprint: fingerprint,
                        now: Date()
                    )
                    self.completed(outcome: outcome, newState: newState, actions: actions)
                }
            }
        case .delete(let id):
            inFlight = true
            client.deleteDevice(id: id, user: user) { outcome in
                DispatchQueue.main.async {
                    let (newState, actions) = DeviceRegistrar.decideAfterDelete(outcome, state: self.stateStore.load(), fingerprint: fingerprint, now: Date())
                    self.completed(outcome: outcome, newState: newState, actions: actions)
                }
            }
        }
    }

    private func completed(outcome: DeviceRegistrationOutcome, newState: DeviceState, actions: SwitchActions) {
        // The device id is a secret, so the outcome is not logged as a whole
        Log.d(tag, "Registration done: \(DeviceRegistrar.describe(outcome)), delivery \(newState.delivery.rawValue), actions \(actions)")
        stateStore.save(newState)
        if actions.unsubscribeFcmTopics {
            unsubscribeFcmTopics()
        }
        if actions.pollAllLater {
            scheduler.schedule(after: DeviceRegistrar.pollAllDelay, DispatchWorkItem { [weak self] in
                self?.pollAllHandler?()
            })
        }
        if actions.retry {
            scheduleRetry(retryAfter: actions.retryAfter)
        } else if actions.report == nil && !actions.subscribeFcmTopics {
            // Only a finished switch resets the backoff: with a rate limit that lets the first step through and
            // refuses the second, resetting after the first step would retry at the base delay forever
            retryAttempt = 0
            retryItem?.cancel()
            retryItem = nil
        }
        if let report = actions.report {
            Log.d(tag, "Switching to \(report.rawValue) delivery: registering again, reporting \(report.rawValue)")
        }
        if actions.subscribeFcmTopics {
            Log.d(tag, "Back to topic delivery: subscribing all FCM topics first")
            // Stays in flight until the subscribes are done, so nothing reports a delivery in between
            subscribeFcmTopics { succeeded in
                let (state, reportTopic) = DeviceRegistrar.afterFcmSubscribe(succeeded: succeeded, state: self.stateStore.load())
                self.stateStore.save(state)
                self.inFlight = false
                if reportTopic {
                    self.run(force: true)
                } else {
                    self.runPending()
                }
            }
            return
        }
        inFlight = false
        if let report = actions.report {
            run(force: true, report: report)
        } else {
            runPending()
        }
    }

    private func runPending() {
        guard rerunPending else {
            return
        }
        let force = rerunForce
        rerunPending = false
        rerunForce = false
        run(force: force)
    }

    private func scheduleRetry(retryAfter: TimeInterval?) {
        let delay = DeviceRegistrar.retryDelay(attempt: retryAttempt, random: Double.random(in: 0..<1), retryAfter: retryAfter)
        retryAttempt += 1
        Log.d(tag, "Retrying registration in \(Int(delay))s")
        retryItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.run(force: true)
        }
        retryItem = item
        scheduler.schedule(after: delay, item)
    }

    // MARK: FCM topics

    /// On launch: re-subscribe all FCM topics while on them (as the app always did), or finish a failed unsubscribe.
    private func syncFcmTopics() {
        let state = stateStore.load()
        if state.usesFcmTopics {
            subscribeFcmTopics { _ in }
        } else if state.needsFcmUnsubscribe {
            unsubscribeFcmTopics()
        }
    }

    /// Subscribes all FCM topics (incl. ~poll); the completion runs on the main queue with true if every subscribe worked.
    private func subscribeFcmTopics(completion: @escaping (Bool) -> Void) {
        forEachFcmTopic(subscribe: true, completion: completion)
    }

    /// Leaves all FCM topics. needsFcmUnsubscribe is cleared only if every unsubscribe worked; else the next start retries.
    private func unsubscribeFcmTopics() {
        forEachFcmTopic(subscribe: false) { succeeded in
            var state = self.stateStore.load()
            // A switch back to topic may have happened meanwhile
            guard succeeded, state.delivery == .device else {
                return
            }
            state.needsFcmUnsubscribe = false
            self.stateStore.save(state)
            Log.d(self.tag, "Left all FCM topics")
        }
    }

    /// Runs the call for every FCM topic, then again for topics subscribed meanwhile (the list is read per round), so a
    /// subscription added during a switch isn't left on the wrong path. After maxTopicRounds it counts as failed.
    private func forEachFcmTopic(subscribe: Bool, handled: Set<String> = [], round: Int = 0, completion: @escaping (Bool) -> Void) {
        let topics = Set(fcmTopics()).subtracting(handled)
        guard !topics.isEmpty else {
            completion(true)
            return
        }
        guard round < DeviceRegistrar.maxTopicRounds else {
            Log.w(tag, "Subscriptions kept changing during the Firebase \(subscribe ? "subscribe" : "unsubscribe") pass, giving up")
            completion(false)
            return
        }
        fcmTopicRound(subscribe: subscribe, topics: topics.sorted()) { succeeded in
            guard succeeded else {
                completion(false)
                return
            }
            self.forEachFcmTopic(subscribe: subscribe, handled: handled.union(topics), round: round + 1, completion: completion)
        }
    }

    /// One call at a time: Firebase works through them one by one anyway, and a burst of calls runs into the timeout.
    /// The completion runs once on the main queue, with false if any call failed. A call that doesn't finish within
    /// fcmTopicTimeout ends the round, since the network is probably down and the rest would hang as well.
    private func fcmTopicRound(subscribe: Bool, topics: [String], index: Int = 0, anyFailed: Bool = false, completion: @escaping (Bool) -> Void) {
        guard index < topics.count else {
            completion(!anyFailed)
            return
        }
        let topic = topics[index]
        let verb = subscribe ? "subscribe" : "unsubscribe"
        var settled = false // Main queue only
        let timeout = DispatchWorkItem { [weak self] in
            guard !settled else { return }
            settled = true
            Log.w(self?.tag ?? "", "Firebase \(verb) did not finish within \(Int(DeviceRegistrar.fcmTopicTimeout))s")
            completion(false)
        }
        let done: (Error?) -> Void = { error in
            DispatchQueue.main.async {
                guard !settled else { return }
                settled = true
                timeout.cancel()
                if let error {
                    Log.e(self.tag, "Firebase \(verb) failed for \(topic)", error)
                }
                self.fcmTopicRound(subscribe: subscribe, topics: topics, index: index + 1, anyFailed: anyFailed || error != nil, completion: completion)
            }
        }
        scheduler.schedule(after: DeviceRegistrar.fcmTopicTimeout, timeout)
        if subscribe {
            fcm.subscribe(toTopic: topic, completion: done)
        } else {
            fcm.unsubscribe(fromTopic: topic, completion: done)
        }
    }

    private func fcmTopics() -> [String] {
        let topics = currentSubscriptions().map { firebaseTopic(baseUrl: $0.baseUrl, topic: $0.topic) }
        return Array(Set(topics + [DeviceRegistrar.pollTopic])).sorted()
    }

    private func currentSubscriptions() -> [DeviceSubscription] {
        store.context.performAndWait {
            (store.getSubscriptions() ?? []).compactMap { subscription -> DeviceSubscription? in
                guard let baseUrl = subscription.baseUrl, let topic = subscription.topic else {
                    return nil
                }
                return DeviceSubscription(baseUrl: baseUrl, topic: topic)
            }
        }
    }
}

// MARK: Pure logic (unit tested)

extension DeviceRegistrar {
    /// Full state, every time: the server replaces what it has. App server topics by name, others as hash.
    static func makeRequest(subscriptions: [DeviceSubscription], id: String?, fid: String, version: String, delivery: FcmDelivery) -> DeviceRegistrationRequest {
        let topics = Set(subscriptions.map { firebaseTopic(baseUrl: $0.baseUrl, topic: $0.topic) })
            .sorted()
            .prefix(maxTopics)
            .map { DeviceTopic(topic: $0) }
        return DeviceRegistrationRequest(id: id, fid: fid, platform: platform, version: version, delivery: delivery, topics: topics)
    }

    /// The id is left out: the first response assigns it, which must not count as a change.
    static func fingerprint(_ request: DeviceRegistrationRequest, authorization: String?) -> String {
        var withoutId = request
        withoutId.id = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var data = (try? encoder.encode(withoutId)) ?? Data()
        data.append(Data("\n\(authorization ?? "")".utf8))
        return SHA256.hash(data: data).compactMap { String(format: "%02x", $0) }.joined()
    }

    static func plan(request: DeviceRegistrationRequest, state: DeviceState, fingerprint: String, now: Date, force: Bool) -> RegistrationPlan {
        if request.topics.isEmpty {
            if let id = state.id {
                return .delete(id: id)
            }
            return .skip
        }
        if force || state.fingerprint != fingerprint {
            return .register
        }
        guard let lastRegisteredAt = state.lastRegisteredAt else {
            return .register
        }
        return now.timeIntervalSince(lastRegisteredAt) >= refreshInterval ? .register : .skip
    }

    /// The switching rules ("Switching" in ntfy#2251). `reported` is the delivery the request carried, `setting`
    /// the user's Firebase delivery choice, which overrides the server's value unless it is automatic.
    static func decide(_ outcome: DeviceRegistrationOutcome, state: DeviceState, reported: FcmDelivery, setting: FirebaseDeliverySetting, fingerprint: String, now: Date) -> (DeviceState, SwitchActions) {
        var next = state
        var actions = SwitchActions()
        switch outcome {
        case .registered(let response):
            if let id = response.id, isUsableId(id) {
                next.id = id
            }
            next.lastRegisteredAt = now
            next.fingerprint = fingerprint
            let wanted = setting.wanted(serverRequested: response.requestedDelivery)
            switch (state.delivery, wanted) {
            case (.topic, .device) where reported == .device:
                // The server knows we're on device delivery now; only then leave the FCM topics
                next.delivery = .device
                next.needsFcmUnsubscribe = true
                actions.unsubscribeFcmTopics = true
                actions.pollAllLater = true
            case (.topic, .device):
                actions.report = .device
            case (.topic, .topic) where reported == .device:
                // The server changed its mind between the two steps; we never left the FCM topics. The retry
                // reports topic again after a delay, so a server that flips on every request can't loop us.
                actions.retry = true
            case (.device, .topic):
                actions.subscribeFcmTopics = true
            case (.device, .device):
                actions.unsubscribeFcmTopics = state.needsFcmUnsubscribe
            case (.topic, .topic):
                break
            }
        case .notFound:
            if state.delivery == .device {
                // Could be a proxy's bare 404: an error never switches the delivery, so keep trying
                actions.retry = true
            } else {
                // Old server: stay on FCM topics, ask again after refreshInterval or when the state changes
                next.lastRegisteredAt = now
                next.fingerprint = fingerprint
            }
        case .failed(let error):
            // An error never switches the delivery, in either direction: only a valid answer does
            if !isPermanent(error) {
                actions.retry = true
                actions.retryAfter = error.retryAfter
            }
            // A permanent failure isn't retried: the next open or change registers again
        case .deleted:
            actions.retry = true
        }
        return (next, actions)
    }

    /// A 4xx with an ntfy error code is one the same request gets again, so retrying it as is can't help. A 4xx
    /// without a code (a proxy or load balancer in between) may pass.
    static func isPermanent(_ error: DeviceRegistrationError) -> Bool {
        guard let status = error.status, error.code != nil else {
            return false
        }
        return (400..<500).contains(status) && !retryableClientStatuses.contains(status)
    }

    /// The id goes into the DELETE path; the server's ids are d_ and 24 alphanumerics
    static func isUsableId(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    /// After subscribing all FCM topics on the way back to topic. Only if every subscribe worked is the app on topic
    /// and reports it; else it stays on device delivery and the next registration (open, change, refresh) tries again.
    static func afterFcmSubscribe(succeeded: Bool, state: DeviceState) -> (DeviceState, reportTopic: Bool) {
        var next = state
        next.fingerprint = nil
        guard succeeded else {
            return (next, false)
        }
        next.delivery = .topic
        next.needsFcmUnsubscribe = false
        return (next, true)
    }

    /// After DELETE /v1/devices/<id> (no subscriptions left). 404 means the server forgot us already.
    /// The delivery stays: the next subscription registers again and the server's answer decides.
    static func decideAfterDelete(_ outcome: DeviceRegistrationOutcome, state: DeviceState, fingerprint: String, now: Date) -> (DeviceState, SwitchActions) {
        var next = state
        var actions = SwitchActions()
        switch outcome {
        case .deleted, .notFound:
            next.id = nil
            next.lastRegisteredAt = now
            next.fingerprint = fingerprint
        case .registered:
            actions.retry = true
        case .failed(let error):
            actions.retry = true
            actions.retryAfter = error.retryAfter
        }
        return (next, actions)
    }

    /// Exponential backoff from retryBaseDelay, capped at retryMaxDelay, with +-50% jitter so a server outage
    /// doesn't end in a synchronized retry storm. A Retry-After (429) is the minimum. `random` is in [0, 1).
    static func retryDelay(attempt: Int, random: Double, retryAfter: TimeInterval? = nil) -> TimeInterval {
        let exponent = Double(min(max(attempt, 0), maxRetryExponent))
        let base = min(retryBaseDelay * pow(2, exponent), retryMaxDelay)
        let backoff = base * (0.5 + random)
        guard let retryAfter, retryAfter > 0 else {
            return backoff
        }
        return max(backoff, retryAfter * (1 + random * retryAfterJitter))
    }

    private static func describe(_ outcome: DeviceRegistrationOutcome) -> String {
        switch outcome {
        case .registered(let response):
            return "registered (requested_delivery \(response.requestedDelivery.rawValue), \(response.rejected.count) rejected)"
        case .deleted:
            return "deleted"
        case .notFound:
            return "not found"
        case .failed(let error):
            return "failed (\(error.reason), code \(error.code.map { String($0) } ?? "-"))"
        }
    }
}
