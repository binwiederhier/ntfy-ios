import Foundation

/// Per-subscription override of the global critical alerts setting. Raw values match Android's
/// INSISTENT_MAX_PRIORITY_* constants and are stored in Subscription.criticalAlerts.
enum CriticalAlertsSetting: Int16 {
    case useGlobal = -1
    case off = 0
    case on = 1
}

extension Subscription {
    var criticalAlertsSetting: CriticalAlertsSetting {
        CriticalAlertsSetting(rawValue: criticalAlerts) ?? .useGlobal
    }

    func urlString() -> String {
        return topicUrl(baseUrl: baseUrl ?? "?", topic: topic ?? "?")
    }
    
    /// The custom display name if set, otherwise server/topic, or only the topic when `showServer` is false.
    func displayName(showServer: Bool = true) -> String {
        if let customDisplayName = customDisplayName, !customDisplayName.isEmpty {
            return customDisplayName
        }
        return showServer ? topicShortUrl(baseUrl: baseUrl ?? "?", topic: topic ?? "?") : topicName()
    }
    
    func topicName() -> String {
        return topic ?? "?"
    }
    
    func urlHash() -> String {
        return topicHash(baseUrl: baseUrl ?? "?", topic: topic ?? "?")
    }
    
    func notificationCount() -> Int {
        return notifications?.count ?? 0
    }
    
    func lastNotification() -> Notification? {
        guard let notifications else {
            return nil
        }
        return notifications
            .sortedArray(using: [NSSortDescriptor(keyPath: \Notification.time, ascending: false)])
            .first as? Notification
    }
}
