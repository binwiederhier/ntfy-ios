import Foundation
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
        store.save(polledMessages: [message("a"), message("b")], withSubscription: subscription)

        #expect(subscription.notificationCount() == 2)
        #expect(subscription.lastNotificationId == "b")
    }

    /// A push for B must not move the poll cursor, or the next poll skips an A whose push was dropped.
    @Test func pushedMessagesDoNotMoveLastNotificationId() {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        store.save(polledMessages: [message("a")], withSubscription: subscription)
        #expect(subscription.lastNotificationId == "a")

        store.save(notificationFromMessage: message("c"), withSubscription: subscription)
        #expect(store.save(notificationFromMessage: message("d"), baseUrl: "https://example.com", topic: "alerts"))

        #expect(subscription.notificationCount() == 3)
        #expect(subscription.lastNotificationId == "a")
    }

    @Test func pushedMessageLeavesUnpolledSubscriptionWithoutLastNotificationId() {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        #expect(store.save(notificationFromMessage: message("a"), baseUrl: "https://example.com", topic: "alerts"))
        #expect(subscription.lastNotificationId == nil)
    }

    @Test func polledMessagesMoveLastNotificationIdEvenIfAlreadyStored() {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        store.save(notificationFromMessage: message("a"), withSubscription: subscription)
        store.save(notificationFromMessage: message("b"), withSubscription: subscription)

        let saved = store.save(polledMessages: [message("a"), message("b")], withSubscription: subscription)
        #expect(saved.isEmpty)
        #expect(subscription.lastNotificationId == "b")
    }

    /// Pushes no longer move the cursor, so polls return messages a push already stored. Only the new ones
    /// may be shown as notifications, or every poll after a push alerts twice.
    @Test func polledMessagesReturnOnlyNewlyStoredMessages() {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        store.save(notificationFromMessage: message("b"), withSubscription: subscription)

        let saved = store.save(polledMessages: [message("a"), message("b"), message("c")], withSubscription: subscription)
        #expect(saved.map(\.id) == ["a", "c"])
        #expect(subscription.notificationCount() == 3)
        #expect(subscription.lastNotificationId == "c")
    }

    private func deleteNotification(_ id: String, in subscription: Subscription) throws {
        let notifications = subscription.notifications?.compactMap { $0 as? ntfy.Notification } ?? []
        store.delete(notification: try #require(notifications.first { $0.id == id }))
    }

    /// Pushes don't move the cursor, so a pushed message deleted before the next poll must not come back from it.
    @Test func deletedPushedMessageIsNotRestoredByPoll() throws {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        store.save(notificationFromMessage: message("a"), withSubscription: subscription)
        try deleteNotification("a", in: subscription)

        let saved = store.save(polledMessages: [message("a"), message("b")], withSubscription: subscription)
        #expect(saved.map(\.id) == ["b"])
        #expect(subscription.notificationCount() == 1)
        #expect(subscription.lastNotificationId == "b")
    }

    /// since=<id> also returns the messages of the cursor's second, so a poll that returned the deleted message
    /// proves nothing: the next one (since=b) returns it again.
    @Test func deletedIdSurvivesTheServersSameSecondReplay() throws {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        store.save(notificationFromMessage: message("a", time: 5), withSubscription: subscription)
        try deleteNotification("a", in: subscription)

        #expect(store.save(polledMessages: [message("a", time: 5), message("b", time: 5)], withSubscription: subscription).map(\.id) == ["b"])
        #expect(store.save(polledMessages: [message("a", time: 5)], withSubscription: subscription).isEmpty)
        #expect(subscription.notificationCount() == 1)
    }

    /// A message written to the server late comes after the cursor although it is older than it
    @Test func deletedIdOlderThanTheCursorSurvivesALateWrite() throws {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        store.save(notificationFromMessage: message("b", time: 10), withSubscription: subscription)
        try deleteNotification("b", in: subscription)

        #expect(store.save(polledMessages: [message("l", time: 12)], withSubscription: subscription).map(\.id) == ["l"])
        #expect(store.save(polledMessages: [message("b", time: 10)], withSubscription: subscription).isEmpty)
    }

    @Test func deletedIdIsForgottenOnceTheCursorIsAWindowPastIt() throws {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        store.save(notificationFromMessage: message("a", time: 5), withSubscription: subscription)
        try deleteNotification("a", in: subscription)

        store.save(polledMessages: [message("b", time: 5 + Store.deletedIdWindow)], withSubscription: subscription)
        #expect(try store.context.fetch(DeletedNotification.fetchRequest()).count == 1, "Not past the window yet")
        store.save(polledMessages: [message("c", time: 6 + Store.deletedIdWindow)], withSubscription: subscription)
        #expect(try store.context.fetch(DeletedNotification.fetchRequest()).isEmpty)
    }

    @Test func anotherTopicsCursorDoesNotForgetADeletedId() throws {
        let alerts = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        let other = store.saveSubscription(baseUrl: "https://example.com", topic: "other")
        store.save(notificationFromMessage: message("a", time: 5), withSubscription: alerts)
        try deleteNotification("a", in: alerts)

        store.save(polledMessages: [message("o", time: 5 + 10 * Store.deletedIdWindow)], withSubscription: other)
        #expect(try store.context.fetch(DeletedNotification.fetchRequest()).count == 1)
    }

    /// Deleting old history (e.g. delete all) stores nothing: a poll can't return messages that far behind the cursor
    @Test func deletingMessagesFarBehindTheCursorRemembersNothing() throws {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        store.save(polledMessages: [message("old", time: 5), message("cur", time: 5 + 2 * Store.deletedIdWindow)], withSubscription: subscription)
        store.save(notificationFromMessage: message("new", time: 6 + 2 * Store.deletedIdWindow), withSubscription: subscription)

        store.delete(allNotificationsFor: subscription)
        let remembered = try store.context.fetch(DeletedNotification.fetchRequest()).compactMap(\.id)
        #expect(Set(remembered) == ["cur", "new"])
    }

    /// A poll that doesn't reach the deleted message (empty, or a lagging replica) keeps its id too.
    @Test func deletedIdOutlivesAPollThatDoesNotReachIt() throws {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        store.save(notificationFromMessage: message("a", time: 5), withSubscription: subscription)
        try deleteNotification("a", in: subscription)

        store.save(polledMessages: [], withSubscription: subscription)
        store.save(polledMessages: [message("b", time: 3)], withSubscription: subscription)
        #expect(store.save(polledMessages: [message("a", time: 5)], withSubscription: subscription).isEmpty)
        #expect(subscription.notificationCount() == 1)
    }

    @Test func pushOfDeletedMessageIsSkipped() throws {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        store.save(notificationFromMessage: message("a"), withSubscription: subscription)
        try deleteNotification("a", in: subscription)

        store.save(notificationFromMessage: message("a"), withSubscription: subscription)
        #expect(subscription.notificationCount() == 0)
    }

    @Test func deletingAllNotificationsRemembersEachId() {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        store.save(notificationFromMessage: message("a"), withSubscription: subscription)
        store.save(notificationFromMessage: message("b"), withSubscription: subscription)
        store.delete(allNotificationsFor: subscription)

        let saved = store.save(polledMessages: [message("a"), message("b"), message("c")], withSubscription: subscription)
        #expect(saved.map(\.id) == ["c"])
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

    @Test func newNotificationsAreUnread() throws {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        store.save(polledMessages: [message("a", time: 1), message("b", time: 2)], withSubscription: subscription)
        #expect(subscription.unreadNotificationCount() == 2)
        #expect(store.totalUnreadNotificationCount() == 2)
    }

    @Test func markAsReadClearsUnreadCount() throws {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        store.save(polledMessages: [message("a"), message("b"), message("c")], withSubscription: subscription)
        store.markAsRead(allNotificationsFor: subscription)
        #expect(subscription.unreadNotificationCount() == 0)
        #expect(store.totalUnreadNotificationCount() == 0)
    }

    @Test func unreadCountSpansSubscriptions() throws {
        let alerts = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        let stats = store.saveSubscription(baseUrl: "https://example.com", topic: "stats")
        store.save(polledMessages: [message("a", time: 1), message("b", time: 2)], withSubscription: alerts)
        store.save(polledMessages: [message("c", time: 1)], withSubscription: stats)
        #expect(store.totalUnreadNotificationCount() == 3)
        store.markAsRead(allNotificationsFor: alerts)
        #expect(alerts.unreadNotificationCount() == 0)
        #expect(stats.unreadNotificationCount() == 1)
        #expect(store.totalUnreadNotificationCount() == 1)
    }

    /// Leaving a topic marks it read; the topic may just have been unsubscribed.
    @Test func markAsReadIgnoresDeletedSubscription() throws {
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "alerts")
        store.save(polledMessages: [message("a")], withSubscription: subscription)
        store.delete(subscription: subscription)
        store.markAsRead(allNotificationsFor: subscription)
        #expect(store.totalUnreadNotificationCount() == 0)
    }
}
