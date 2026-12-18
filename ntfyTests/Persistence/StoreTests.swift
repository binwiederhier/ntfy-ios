import Testing
@testable import ntfy

/// Each test gets its own in-memory Core Data store. `Store.context` is a main-queue context,
/// so tests run on the main actor to avoid racing the store's main-thread refreshes.
@MainActor
struct StoreTests {
    let store = Store(inMemory: true)

    private func message(_ id: String, time: Int64 = 1) -> Message {
        Message(id: id, time: time, event: "message", topic: "alerts", message: "m-\(id)")
    }

    @Test func savesSubscriptionWithNormalizedBaseUrl() throws {
        _ = store.saveSubscription(baseUrl: "https://example.com/", topic: "alerts")
        let subscription = try #require(store.getSubscription(baseUrl: "https://example.com", topic: "alerts"))
        #expect(subscription.baseUrl == "https://example.com")
        #expect(store.getSubscriptions()?.count == 1)
    }

    /// Mirrors SubscriptionAddView, which saves the user and subscription from a background queue.
    @Test func savesUserAndSubscriptionFromBackgroundQueue() async throws {
        let store = self.store
        await Task.detached {
            store.saveUser(baseUrl: "https://example.com/", username: "user", password: "secret")
            _ = store.saveSubscription(baseUrl: "https://example.com/", topic: "alerts")
        }.value

        #expect(store.getUser(baseUrl: "https://example.com")?.username == "user")
        #expect(store.getSubscription(baseUrl: "https://example.com", topic: "alerts") != nil)
    }

    @Test func savingSameMessageTwiceDoesNotDuplicate() throws {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        store.save(notificationFromMessage: message("a"), withSubscription: subscription)
        store.save(notificationsFromMessages: [message("a"), message("b")], withSubscription: subscription)

        #expect(subscription.notificationCount() == 2)
        #expect(subscription.lastNotificationId == "b")
    }

    @Test func saveByTopicRequiresExistingSubscription() {
        #expect(!store.save(notificationFromMessage: message("a"), baseUrl: "https://example.com", topic: "missing"))

        _ = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        #expect(store.save(notificationFromMessage: message("a"), baseUrl: "https://example.com/", topic: "alerts"))
    }

    @Test func pollRequestMatchesSelfHostedSubscriptionByHash() throws {
        _ = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        let hash = topicHash(baseUrl: "https://example.com", topic: "alerts")

        let match = try #require(store.findSubscriptionMatch(forPollRequestTopic: hash))
        #expect(match.baseUrl == "https://example.com")
        #expect(match.topic == "alerts")
    }

    @Test func pollRequestMatchesOnlyKeyedHashIfServerHasUpstreamTopicKey() throws {
        let baseUrl = "https://keyed-poll-request.example.com"
        Store.saveUpstreamTopicKey(baseUrl: baseUrl, key: "0123456789abcdef")
        defer { Store.saveUpstreamTopicKey(baseUrl: baseUrl, key: nil) }
        _ = store.saveSubscription(baseUrl: baseUrl, topic: "alerts")

        let keyed = topicHash(baseUrl: baseUrl, topic: "alerts", key: "0123456789abcdef")
        let match = try #require(store.findSubscriptionMatch(forPollRequestTopic: keyed))
        #expect(match.baseUrl == baseUrl)

        // Another server with the same base URL and topic, but without the key, must not match
        let unkeyed = topicHash(baseUrl: baseUrl, topic: "alerts", key: nil)
        #expect(store.findSubscriptionMatch(forPollRequestTopic: unkeyed) == nil)
    }

    @Test func pollRequestPrefersRequestedBaseUrl() throws {
        _ = store.saveSubscription(baseUrl: Config.appBaseUrl, topic: "alerts")
        _ = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")

        let preferred = try #require(store.findSubscriptionMatch(forPollRequestTopic: "alerts", preferredBaseUrl: "https://example.com/"))
        #expect(preferred.baseUrl == "https://example.com")

        // Without a preference, a plain topic name resolves to the default server.
        let fallback = try #require(store.findSubscriptionMatch(forPollRequestTopic: "alerts"))
        #expect(fallback.baseUrl == normalizeBaseUrl(Config.appBaseUrl))
    }

    @Test func pollRequestWithUnknownTopicHasNoMatch() {
        _ = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        #expect(store.findSubscriptionMatch(forPollRequestTopic: "nope") == nil)
    }

    @Test func criticalAlertsPreferenceDefaultsOffAndPersists() {
        #expect(!store.getCriticalAlertsEnabled())
        store.saveCriticalAlertsEnabled(true)
        #expect(store.getCriticalAlertsEnabled())
        store.saveCriticalAlertsEnabled(false)
        #expect(!store.getCriticalAlertsEnabled())
    }

    @Test(arguments: [
        ("  Garage  ", "Garage"),
        (String(repeating: "a", count: 70), String(repeating: "a", count: 64)),
        ("", nil),
        ("   ", nil),
        (nil, nil),
        ("example.com/garage", nil),
        (" example.com/garage ", nil),
        ("example.com/garage door", "example.com/garage door")
    ] as [(String?, String?)])
    func updateSubscriptionNormalizesDisplayName(input: String?, want: String?) {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "garage")
        subscription.customDisplayName = "old"
        store.updateSubscription(subscription: subscription, displayName: input)
        #expect(subscription.customDisplayName == want)
    }

    @Test func updateSubscriptionStoresNoNameForEditPastTheCapOfALongDefault() {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: String(repeating: "t", count: 60))
        store.updateSubscription(subscription: subscription, displayName: subscription.defaultDisplayName() + "x")
        #expect(subscription.customDisplayName == nil)
    }

    @Test func updateSubscriptionPersistsDisplayName() throws {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "garage")
        store.updateSubscription(subscription: subscription, displayName: "Garage door")
        store.context.refreshAllObjects()

        let fetched = try #require(store.getSubscription(baseUrl: "https://example.com", topic: "garage"))
        #expect(fetched.customDisplayName == "Garage door")
        #expect(!store.context.hasChanges)
    }

    @Test(arguments: [
        (false, CriticalAlertsSetting.useGlobal, false),
        (true, .useGlobal, true),
        (false, .on, true),
        (true, .on, true),
        (false, .off, false),
        (true, .off, false)
    ])
    func criticalAlertsEnabledPrefersSubscriptionSetting(global: Bool, setting: CriticalAlertsSetting, want: Bool) {
        store.saveCriticalAlertsEnabled(global)
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        store.updateSubscription(subscription: subscription, criticalAlerts: setting)
        #expect(store.criticalAlertsEnabled(baseUrl: "https://example.com/", topic: "alerts") == want)
    }

    @Test(arguments: [false, true])
    func criticalAlertsEnabledForUnknownTopicFollowsGlobal(global: Bool) {
        store.saveCriticalAlertsEnabled(global)
        #expect(store.criticalAlertsEnabled(baseUrl: "https://example.com", topic: "missing") == global)
    }

    @Test(arguments: [
        (false, [], false),
        (true, [], true),
        (false, [.useGlobal, .off], false),
        (false, [.off, .on], true),
        (true, [.off], true)
    ] as [(Bool, [CriticalAlertsSetting], Bool)])
    func hasCriticalAlertsEnabledChecksGlobalAndTopics(global: Bool, settings: [CriticalAlertsSetting], want: Bool) {
        store.saveCriticalAlertsEnabled(global)
        for (index, setting) in settings.enumerated() {
            let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "topic-\(index)")
            store.updateSubscription(subscription: subscription, criticalAlerts: setting)
        }
        #expect(store.hasCriticalAlertsEnabled() == want)
    }

    @Test func updateSubscriptionPersistsCriticalAlerts() throws {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        store.updateSubscription(subscription: subscription, criticalAlerts: .off)
        store.context.refreshAllObjects()

        let fetched = try #require(store.getSubscription(baseUrl: "https://example.com", topic: "alerts"))
        #expect(fetched.criticalAlertsSetting == .off)
        #expect(!store.context.hasChanges)
    }
}
