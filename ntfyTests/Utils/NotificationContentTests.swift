import Testing
import UserNotifications
@testable import ntfy

/// `modify(message:baseUrl:)` reads the critical alert flags from `Store.shared` and the shared
/// app group defaults, so these tests mutate global state. They are serialized and restore it,
/// and run on the main actor because `Store.shared.context` is a main-queue context.
@MainActor
@Suite(.serialized)
struct NotificationContentTests {
    private func content(priority: Int16?, title: String? = "Title", tags: [String]? = nil,
                         topic: String = "alerts") -> UNMutableNotificationContent {
        let message = Message(id: "id1", time: 1, event: "message", topic: topic,
                              message: "Body", title: title, priority: priority, tags: tags)
        let content = UNMutableNotificationContent()
        content.modify(message: message, baseUrl: "https://ntfy.sh")
        return content
    }

    private func withCriticalAlerts(enabled: Bool, authorized: Bool, _ body: () -> Void) {
        let previousEnabled = Store.shared.getCriticalAlertsEnabled()
        let previousAuthorized = Store.getCriticalAlertsAuthorized()
        defer {
            Store.shared.saveCriticalAlertsEnabled(previousEnabled)
            Store.saveCriticalAlertsAuthorized(previousAuthorized)
        }
        Store.shared.saveCriticalAlertsEnabled(enabled)
        Store.saveCriticalAlertsAuthorized(authorized)
        body()
    }

    @Test(arguments: [
        (Int16(1), UNNotificationInterruptionLevel.passive),
        (2, .passive),
        (3, .active),
        (4, .timeSensitive)
    ])
    func priorityMapsToInterruptionLevel(priority: Int16, expected: UNNotificationInterruptionLevel) {
        #expect(content(priority: priority).interruptionLevel == expected)
    }

    @Test func missingPriorityIsActive() {
        #expect(content(priority: nil).interruptionLevel == .active)
    }

    @Test(arguments: [(true, true), (true, false), (false, true), (false, false)])
    func priorityFiveIsCriticalOnlyWhenEnabledAndAuthorized(enabled: Bool, authorized: Bool) {
        withCriticalAlerts(enabled: enabled, authorized: authorized) {
            let level = content(priority: 5).interruptionLevel
            #expect(level == (enabled && authorized ? .critical : .timeSensitive))
        }
    }

    /// A per-subscription setting overrides the global toggle, but never the iOS permission.
    @Test(arguments: [
        (false, CriticalAlertsSetting.on, true, UNNotificationInterruptionLevel.critical),
        (true, .off, true, .timeSensitive),
        (false, .on, false, .timeSensitive)
    ])
    func subscriptionSettingOverridesGlobal(
        global: Bool, setting: CriticalAlertsSetting, authorized: Bool, want: UNNotificationInterruptionLevel
    ) {
        let topic = "critical-\(UUID().uuidString.prefix(8))"
        let subscription = Store.shared.saveSubscription(baseUrl: "https://ntfy.sh", topic: topic)
        defer { Store.shared.delete(subscription: subscription) }
        Store.shared.updateSubscription(subscription: subscription, criticalAlerts: setting)

        withCriticalAlerts(enabled: global, authorized: authorized) {
            #expect(content(priority: 5, topic: topic).interruptionLevel == want)
        }
    }

    @Test func missingTitleFallsBackToShortTopicUrl() {
        #expect(content(priority: 3, title: "").title == "ntfy.sh/alerts")
    }

    @Test func emojiTagsArePrependedToTitle() {
        #expect(content(priority: 3, tags: ["tada"]).title == "🎉 Title")
    }

    @Test func userInfoCarriesBaseUrlForTapHandling() {
        let userInfo = content(priority: 3).userInfo
        #expect(userInfo["base_url"] as? String == "https://ntfy.sh")
        #expect(Message.from(userInfo: userInfo)?.id == "id1")
    }

    @Test(arguments: [(0, ""), (1, "ntfyActions.1.id1"), (5, "ntfyActions.1.id1")])
    func actionsSetTheCategory(count: Int, category: String) {
        let actions = (0..<count).map { Action(id: "a\($0)", action: "view", label: "Open \($0)", url: "https://example.com") }
        let content = UNMutableNotificationContent()
        content.modify(message: Message(id: "id1", time: 1, event: "message", topic: "alerts", message: "Body", actions: actions), baseUrl: "https://ntfy.sh")
        #expect(content.categoryIdentifier == category)
    }

    /// Prepares the messages like the app and the NSE do, all at once, and returns the button titles iOS has for each
    /// of them by the time the last one is ready to be shown. `nil` means that iOS doesn't know the category.
    private func buttonTitles(_ messages: [Message]) async -> [[String]?] {
        let center = UNUserNotificationCenter.current()
        let previous = await center.notificationCategories()
        center.setNotificationCategories([])
        defer { center.setNotificationCategories(previous) }

        let contents = messages.map { message in
            let content = UNMutableNotificationContent()
            content.modify(message: message, baseUrl: "https://ntfy.sh")
            return content
        }
        for (content, message) in zip(contents, messages) {
            await withCheckedContinuation { continuation in
                content.attachImageIfNeeded(message: message, user: nil) { continuation.resume() }
            }
        }
        let categories = await center.notificationCategories()
        return contents.map { content in
            categories.first { $0.identifier == content.categoryIdentifier }?.actions.map(\.title)
        }
    }

    private func message(_ number: Int, buttons: [String]) -> Message {
        let actions = buttons.map { Action(id: "id-\($0)", action: "view", label: $0, url: "https://example.com") }
        return Message(id: "id\(number)", time: 1_700_000_000 + Int64(number), event: "message", topic: "alerts", message: "Body", actions: actions)
    }

    @Test func eachMessageKeepsItsOwnButtons() async {
        let titles = await buttonTitles([message(1, buttons: ["A1", "A2"]), message(2, buttons: ["B1", "B2"])])
        #expect(titles == [["A1", "A2"], ["B1", "B2"]])
    }

    @Test func oldestButtonsAreDroppedAboveTheLimit() async {
        let titles = await buttonTitles((1...110).map { message($0, buttons: ["Open \($0)"]) })
        #expect(titles == Array(repeating: nil, count: 46) + (47...110).map { ["Open \($0)"] })
    }

    private func attachmentBody(_ attachment: MessageAttachment?, body: String = "Body") async -> String {
        let content = UNMutableNotificationContent()
        content.modify(message: Message(id: "id1", time: 1, event: "message", topic: "alerts", message: body, attachment: attachment), baseUrl: "https://ntfy.sh")
        await withCheckedContinuation { continuation in
            content.attachImageIfNeeded(message: Message(id: "id1", time: 1, event: "message", topic: "alerts", message: body, attachment: attachment), user: nil) {
                continuation.resume()
            }
        }
        return content.body
    }

    /// A file the NSE can't show as an image is named in the body instead
    @Test func fileAttachmentIsSummarizedInTheBody() async {
        let attachment = MessageAttachment(name: "report.pdf", type: "application/pdf", size: 2048, expires: nil, url: "https://example.com/report.pdf")
        #expect(await attachmentBody(attachment) == "Body\n\nAttachment: report.pdf, \(formatBytes(2048))")
    }

    @Test func expiredAttachmentSaysSo() async {
        let attachment = MessageAttachment(name: "old.zip", type: "application/zip", size: nil, expires: 1, url: "https://example.com/old.zip")
        #expect(await attachmentBody(attachment, body: "") == "Attachment: old.zip, expired")
    }

    @Test func noAttachmentLeavesTheBody() async {
        #expect(await attachmentBody(nil) == "Body")
    }
}
