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

    @Test(arguments: [(0, ""), (1, "ntfyActions"), (5, "ntfyActions")])
    func actionsSetTheCategory(count: Int, category: String) {
        let actions = (0..<count).map { Action(id: "a\($0)", action: "view", label: "Open \($0)", url: "https://example.com") }
        let content = UNMutableNotificationContent()
        content.modify(message: Message(id: "id1", time: 1, event: "message", topic: "alerts", message: "Body", actions: actions), baseUrl: "https://ntfy.sh")
        #expect(content.categoryIdentifier == category)
    }

    /// iOS opens a URL only from the foreground. A request needs no app on screen, but still an unlocked phone.
    @Test(arguments: [("view", UNNotificationActionOptions.foreground), ("http", .authenticationRequired)])
    func onlyHttpActionsRunInTheBackground(type: String, options: UNNotificationActionOptions) {
        let action = Action(id: "a1", action: type, label: "Turn off", url: "https://example.com")
        #expect(action.notificationAction.options == options)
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
