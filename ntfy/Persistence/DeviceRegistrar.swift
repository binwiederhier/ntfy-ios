import Foundation
import CryptoKit
import FirebaseMessaging

/// A subscription as the registration sees it, detached from Core Data.
struct DeviceSubscription: Equatable {
    let baseUrl: String
    let topic: String
}

/// What the registrar remembers between launches (UserDefaults, app only; the NSE doesn't need it).
struct DeviceState: Codable, Equatable {
    /// Server-generated device id; a secret, sent with every registration once known
    var id: String?
    /// The last answer was `fcm_topics: false`: the server sends to our token, we stay off FCM topics
    var tokenDelivery = false
    /// The one-time unsubscribe from all FCM topics completed; retried on launch until it did
    var leftFcmTopics = false
    var lastRegisteredAt: Date?
    var refreshInterval: TimeInterval = DeviceRegistrar.defaultRefreshInterval
    /// Hash of the last registered state (topics, token, version, credentials), to skip unchanged registrations
    var fingerprint: String?

    /// Before the first `fcm_topics: false` (and after the emergency hatch), FCM topics carry the messages
    var usesFcmTopics: Bool {
        !tokenDelivery
    }

    var needsFcmUnsubscribe: Bool {
        tokenDelivery && !leftFcmTopics
    }
}

enum RegistrationPlan: Equatable {
    case skip
    case register
    case delete(id: String)
}

/// Side effects of a registration result. Register first, leave FCM topics after: the app is never without a path.
struct SwitchActions: Equatable {
    var unsubscribeFcmTopics = false
    var subscribeFcmTopics = false
    /// Covers messages that fell between the two paths (replica lag), see the plan's "Switching"
    var pollAllLater = false
    var retry = false
}

/// Registers this device's FCM token and subscriptions with the app server (POST /v1/devices) and switches
/// between FCM topic delivery and token delivery as the server says. All mutable state lives on the main queue.
///
/// Design: ~/Code/plans/261127-device-token-delivery.md ("Registration API", "Switching", "Emergency hatch").
final class DeviceRegistrar {
    static let shared = DeviceRegistrar(store: Store.shared)

    static let pollTopic = "~poll" // See ntfy server if ever changed
    static let registerRequestEvent = "register_request"
    static let pollRequestEvent = "poll_request"
    static let pollScopeKey = "poll_scope"
    static let pollScopeAll = "all"
    static let defaultRefreshInterval: TimeInterval = 86400
    static let retryBaseDelay: TimeInterval = 30
    static let retryMaxDelay: TimeInterval = 3600

    private static let platform = "ios"
    private static let defaultMinPriority = 1
    private static let stateKey = "deviceRegistration"
    private static let debounceDelay: TimeInterval = 2
    private static let pollAllDelay: TimeInterval = 60
    private static let maxRetryExponent = 20

    private let tag = "DeviceRegistrar"
    private let store: Store
    private let defaults: UserDefaults

    /// Set by AppDelegate: polls all subscriptions since their lastNotificationId and shows what's new
    var pollAllHandler: (() -> Void)?

    // Main queue only
    private var fcmToken: String?
    private var inFlight = false
    private var rerunPending = false
    private var rerunForce = false
    private var waiters: [() -> Void] = []
    private var debounceItem: DispatchWorkItem?
    private var retryItem: DispatchWorkItem?
    private var retryAttempt = 0

    init(store: Store, defaults: UserDefaults = .standard) {
        self.store = store
        self.defaults = defaults
    }

    // MARK: Triggers

    /// True while FCM topics carry the messages. SubscriptionManager subscribes new topics to FCM only then.
    var usesFcmTopics: Bool {
        loadState().usesFcmTopics
    }

    /// Called from didReceiveRegistrationToken, which Firebase calls on every launch and on token changes.
    func tokenReceived(_ token: String) {
        DispatchQueue.main.async {
            self.fcmToken = token
            self.syncFcmTopics()
            self.run(force: false, completion: nil)
        }
    }

    /// Subscriptions or credentials changed. Debounced, since subscribe/unsubscribe often come in bursts.
    func stateChanged() {
        DispatchQueue.main.async {
            self.debounceItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.run(force: false, completion: nil)
            }
            self.debounceItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + DeviceRegistrar.debounceDelay, execute: item)
        }
    }

    /// App became active: refresh if refresh_interval passed or the state changed while we weren't looking.
    func registerIfDue() {
        DispatchQueue.main.async {
            self.run(force: false, completion: nil)
        }
    }

    /// `register_request` push: the server lost or expires our row, register even if nothing changed.
    func registerRequested(completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async {
            self.run(force: true, completion: completionHandler)
        }
    }

    // MARK: Registration

    private func run(force: Bool, completion: (() -> Void)?) {
        dispatchPrecondition(condition: .onQueue(.main))
        if let completion {
            waiters.append(completion)
        }
        if inFlight {
            rerunPending = true
            rerunForce = rerunForce || force
            return
        }
        guard let token = fcmToken ?? Messaging.messaging().fcmToken, !token.isEmpty else {
            Log.d(tag, "No FCM token yet, not registering")
            finish()
            return
        }
        let state = loadState()
        let request = DeviceRegistrar.makeRequest(subscriptions: currentSubscriptions(), id: state.id, fcmToken: token, version: Config.version)
        let user = store.getBasicUser(baseUrl: Config.appBaseUrl)
        let fingerprint = DeviceRegistrar.fingerprint(request, authorization: user?.toHeader())
        switch DeviceRegistrar.plan(request: request, state: state, fingerprint: fingerprint, now: Date(), force: force) {
        case .skip:
            finish()
        case .register:
            inFlight = true
            ApiService.shared.registerDevice(request, user: user) { outcome in
                DispatchQueue.main.async {
                    if case .registered(let response) = outcome, !response.rejected.isEmpty {
                        // TODO: Show a warning on rejected subscriptions ("no permission for push notifications")
                        Log.w(self.tag, "Server rejected \(response.rejected.count) topic(s) for push", response.rejected.map { "\($0.topic) (\($0.code))" })
                    }
                    let (newState, actions) = DeviceRegistrar.decide(outcome, state: self.loadState(), fingerprint: fingerprint, now: Date())
                    self.completed(outcome: outcome, newState: newState, actions: actions, force: force)
                }
            }
        case .delete(let id):
            inFlight = true
            ApiService.shared.deleteDevice(id: id, user: user) { outcome in
                DispatchQueue.main.async {
                    let (newState, actions) = DeviceRegistrar.decideAfterDelete(outcome, state: self.loadState(), fingerprint: fingerprint, now: Date())
                    self.completed(outcome: outcome, newState: newState, actions: actions, force: force)
                }
            }
        }
    }

    private func completed(outcome: DeviceRegistrationOutcome, newState: DeviceState, actions: SwitchActions, force: Bool) {
        // The device id is a secret, so the outcome is not logged as a whole
        Log.d(tag, "Registration done: \(DeviceRegistrar.describe(outcome)), token delivery \(newState.tokenDelivery), actions \(actions)")
        saveState(newState)
        if actions.unsubscribeFcmTopics {
            unsubscribeFcmTopics()
        }
        if actions.subscribeFcmTopics {
            subscribeFcmTopics()
        }
        if actions.pollAllLater {
            DispatchQueue.main.asyncAfter(deadline: .now() + DeviceRegistrar.pollAllDelay) { [weak self] in
                self?.pollAllHandler?()
            }
        }
        if actions.retry {
            scheduleRetry(force: force)
        } else {
            retryAttempt = 0
            retryItem?.cancel()
            retryItem = nil
        }
        inFlight = false
        if rerunPending {
            let force = rerunForce
            rerunPending = false
            rerunForce = false
            run(force: force, completion: nil)
        } else {
            finish()
        }
    }

    private func finish() {
        let waiters = self.waiters
        self.waiters = []
        waiters.forEach { $0() }
    }

    private func scheduleRetry(force: Bool) {
        let delay = DeviceRegistrar.retryDelay(attempt: retryAttempt, random: Double.random(in: 0..<1))
        retryAttempt += 1
        Log.d(tag, "Retrying registration in \(Int(delay))s")
        retryItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.run(force: force, completion: nil)
        }
        retryItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // MARK: FCM topics

    /// On launch: re-subscribe all FCM topics while on them (as the app always did), or finish a failed unsubscribe.
    private func syncFcmTopics() {
        let state = loadState()
        if state.usesFcmTopics {
            subscribeFcmTopics()
        } else if state.needsFcmUnsubscribe {
            unsubscribeFcmTopics()
        }
    }

    private func subscribeFcmTopics() {
        fcmTopics().forEach { topic in
            Messaging.messaging().subscribe(toTopic: topic) { error in
                if let error {
                    Log.e(self.tag, "Firebase subscribe failed for \(topic)", error)
                } else {
                    Log.d(self.tag, "Firebase subscribe succeeded for \(topic)")
                }
            }
        }
    }

    /// Leaves all FCM topics. leftFcmTopics is set only if every unsubscribe worked; otherwise the next launch retries.
    private func unsubscribeFcmTopics() {
        let group = DispatchGroup()
        let resultQueue = DispatchQueue(label: "io.heckel.ntfy.fcm-unsubscribe-result")
        var anyFailed = false
        fcmTopics().forEach { topic in
            group.enter()
            Messaging.messaging().unsubscribe(fromTopic: topic) { error in
                if let error {
                    Log.e(self.tag, "Firebase unsubscribe failed for \(topic)", error)
                    resultQueue.sync {
                        anyFailed = true
                    }
                } else {
                    Log.d(self.tag, "Firebase unsubscribe succeeded for \(topic)")
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let didFail = resultQueue.sync { anyFailed }
            var state = self.loadState()
            // The emergency hatch may have sent us back to FCM topics meanwhile
            guard !didFail, state.tokenDelivery else {
                return
            }
            state.leftFcmTopics = true
            self.saveState(state)
            Log.d(self.tag, "Left all FCM topics")
        }
    }

    private func fcmTopics() -> [String] {
        let topics = currentSubscriptions().map { firebaseTopic(baseUrl: $0.baseUrl, topic: $0.topic) }
        return Array(Set(topics + [DeviceRegistrar.pollTopic])).sorted()
    }

    // MARK: Persistence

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

    private func loadState() -> DeviceState {
        guard let data = defaults.data(forKey: DeviceRegistrar.stateKey),
              let state = try? JSONDecoder().decode(DeviceState.self, from: data) else {
            return DeviceState()
        }
        return state
    }

    private func saveState(_ state: DeviceState) {
        guard let data = try? JSONEncoder().encode(state) else {
            Log.w(tag, "Cannot encode device state")
            return
        }
        defaults.set(data, forKey: DeviceRegistrar.stateKey)
    }
}

// MARK: Pure logic (unit tested)

extension DeviceRegistrar {
    /// Full state, every time: the server replaces what it has. App server topics by name, others as hash.
    static func makeRequest(subscriptions: [DeviceSubscription], id: String?, fcmToken: String, version: String) -> DeviceRegistrationRequest {
        let topics = Set(subscriptions.map { firebaseTopic(baseUrl: $0.baseUrl, topic: $0.topic) })
            .sorted()
            .map { DeviceTopic(topic: $0, mutedUntil: 0, minPriority: defaultMinPriority) }
        return DeviceRegistrationRequest(id: id, fcmToken: fcmToken, platform: platform, version: version, mutedUntil: 0, topics: topics)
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
        return now.timeIntervalSince(lastRegisteredAt) >= state.refreshInterval ? .register : .skip
    }

    /// The switching rules: 200 `fcm_topics: false` leaves FCM topics once; `true` or 404 stays on (or rejoins)
    /// them; anything else changes nothing and retries.
    static func decide(_ outcome: DeviceRegistrationOutcome, state: DeviceState, fingerprint: String, now: Date) -> (DeviceState, SwitchActions) {
        var next = state
        var actions = SwitchActions()
        switch outcome {
        case .registered(let response):
            if let id = response.id, !id.isEmpty {
                next.id = id
            }
            next.refreshInterval = response.refreshInterval > 0 ? TimeInterval(response.refreshInterval) : defaultRefreshInterval
            next.lastRegisteredAt = now
            next.fingerprint = fingerprint
            if response.fcmTopics {
                actions = rejoinFcmTopics(&next)
            } else {
                next.tokenDelivery = true
                actions.unsubscribeFcmTopics = !state.leftFcmTopics
                actions.pollAllLater = actions.unsubscribeFcmTopics
            }
        case .notFound:
            // Old server: no token delivery. Ask again after refreshInterval or when the state changes.
            next.lastRegisteredAt = now
            next.fingerprint = fingerprint
            actions = rejoinFcmTopics(&next)
        case .deleted, .failed:
            actions.retry = true
        }
        return (next, actions)
    }

    /// After DELETE /v1/devices/<id> (no subscriptions left). 404 means the server forgot us already.
    /// tokenDelivery stays: the next subscription registers again and doesn't rejoin FCM topics in between.
    static func decideAfterDelete(_ outcome: DeviceRegistrationOutcome, state: DeviceState, fingerprint: String, now: Date) -> (DeviceState, SwitchActions) {
        var next = state
        var actions = SwitchActions()
        switch outcome {
        case .deleted, .notFound:
            next.id = nil
            next.lastRegisteredAt = now
            next.fingerprint = fingerprint
        case .registered, .failed:
            actions.retry = true
        }
        return (next, actions)
    }

    /// Exponential backoff from retryBaseDelay, capped at retryMaxDelay, with +-50% jitter so a server
    /// outage doesn't end in a synchronized retry storm. `random` is in [0, 1).
    static func retryDelay(attempt: Int, random: Double) -> TimeInterval {
        let exponent = Double(min(max(attempt, 0), maxRetryExponent))
        let base = min(retryBaseDelay * pow(2, exponent), retryMaxDelay)
        return base * (0.5 + random)
    }

    private static func describe(_ outcome: DeviceRegistrationOutcome) -> String {
        switch outcome {
        case .registered(let response):
            return "registered (fcm_topics \(response.fcmTopics), \(response.rejected.count) rejected)"
        case .deleted:
            return "deleted"
        case .notFound:
            return "not found"
        case .failed(let reason):
            return "failed (\(reason))"
        }
    }

    private static func rejoinFcmTopics(_ state: inout DeviceState) -> SwitchActions {
        var actions = SwitchActions()
        if state.tokenDelivery || state.leftFcmTopics {
            actions.subscribeFcmTopics = true
            actions.pollAllLater = true
        }
        state.tokenDelivery = false
        state.leftFcmTopics = false
        return actions
    }
}
