import Testing
import UserNotifications
@testable import ntfy

struct NotificationContentTests {
    private func content(priority: Int16?, title: String? = "Title", tags: [String]? = nil) -> UNMutableNotificationContent {
        let message = Message(id: "id1", time: 1, event: "message", topic: "alerts",
                              message: "Body", title: title, priority: priority, tags: tags)
        let content = UNMutableNotificationContent()
        content.modify(message: message, baseUrl: "https://ntfy.sh")
        return content
    }

    @Test(arguments: [
        (Int16(1), UNNotificationInterruptionLevel.passive),
        (2, .passive),
        (3, .active),
        (4, .timeSensitive),
        (5, .timeSensitive)
    ])
    func priorityMapsToInterruptionLevel(priority: Int16, expected: UNNotificationInterruptionLevel) {
        #expect(content(priority: priority).interruptionLevel == expected)
    }

    @Test func missingPriorityIsActive() {
        #expect(content(priority: nil).interruptionLevel == .active)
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
}
