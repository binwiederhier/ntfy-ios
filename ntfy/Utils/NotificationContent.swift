import Foundation
import UserNotifications

/// Registering a category means reading the app's list of categories and writing it back, so this is done for one
/// message at a time. Otherwise, messages that arrive together would drop each other's action buttons.
private let actionCategoryQueue = DispatchQueue(label: "io.heckel.ntfy.action-categories")

/// Above 100 categories, iOS ignores changes to the list (seen on iOS 27.3, not documented), so stay well below that
private let maxActionCategories = 64

extension UNMutableNotificationContent {
    func modify(message: Message, baseUrl: String) {
        // Body and title
        if let body = message.message {
            self.body = body
        }
        
        // Set notification title to short URL if there is no title. The title is always set
        // by the server, but it may be empty.
        if let title = message.title, title != "" {
            self.title = title
        } else {
            self.title = topicShortUrl(baseUrl: baseUrl, topic: message.topic)
        }
        
        // Emojify title or message
        let emojiTags = parseEmojiTags(message.tags)
        if !emojiTags.isEmpty {
            if let title = message.title, title != "" {
                self.title = emojiTags.joined(separator: "") + " " + self.title
            } else {
                self.body = emojiTags.joined(separator: "") + " " + self.body
            }
        }
        
        // Add custom actions
        //
        // We define a category for every message here, which is weird, but it works. When tapped, the action sets the
        // actionIdentifier in the application(didReceive) callback. This logic is handled in the AppDelegate. This approach
        // is described in a comment in https://stackoverflow.com/questions/30103867/changing-action-titles-in-interactive-notifications-at-run-time#comment122812568_30107065
        //
        // We also must set the .foreground flag, which brings the notification to the foreground and avoids an error about
        // permissions. This is described in https://stackoverflow.com/a/44580916/1440785
        configureNotificationActions(message: message)
        
        // Group by topic, and only elevate priority 5 alerts to critical when the user opted in
        // (for this topic, or globally) and iOS has granted critical alert permission.
        self.threadIdentifier = topicUrl(baseUrl: baseUrl, topic: message.topic)
        
        // Map priorities to interruption level (light up screen, ...) and relevance (order)
        switch message.priority {
        case 1:
            self.sound = .default
            self.interruptionLevel = .passive
            self.relevanceScore = 0
        case 2:
            self.sound = .default
            self.interruptionLevel = .passive
            self.relevanceScore = 0.25
        case 4:
            self.sound = .default
            self.interruptionLevel = .timeSensitive
            self.relevanceScore = 0.75
        case 5:
            if Store.shared.criticalAlertsEnabled(baseUrl: baseUrl, topic: message.topic) && Store.getCriticalAlertsAuthorized() {
                self.sound = .defaultCritical
                self.interruptionLevel = .critical
            } else {
                self.sound = .default
                self.interruptionLevel = .timeSensitive
            }
            self.relevanceScore = 1
        default:
            self.sound = .default
            self.interruptionLevel = .active
            self.relevanceScore = 0.5
        }
        
        // Make sure the userInfo matches, so that when the notification is tapped, the AppDelegate
        // can properly navigate to the right topic and re-assemble the message.
        self.userInfo = message.toUserInfo()
        self.userInfo["base_url"] = baseUrl
    }

    func attachImageIfNeeded(message: Message, user: BasicUser?, completionHandler: @escaping () -> Void) {
        guard let attachment = message.attachment else {
            completeAttachmentHandling(message: message, didAttachImage: false, completionHandler: completionHandler)
            return
        }
        guard attachment.isImageAttachment(), let url = URL(string: attachment.url) else {
            completeAttachmentHandling(message: message, didAttachImage: false, completionHandler: completionHandler)
            return
        }

        if let localFileUrl = AttachmentFileStore.existingLocalFileUrl(
            notificationID: message.id,
            remoteUrl: url,
            attachment: attachment,
            mimeType: attachment.type
        ) {
            DispatchQueue.main.async {
                let didAttachImage = self.attachLocalImage(from: localFileUrl)
                self.completeAttachmentHandling(message: message, didAttachImage: didAttachImage, completionHandler: completionHandler)
            }
            return
        }

        var request = URLRequest(url: url)
        request.setValue(ApiService.userAgent, forHTTPHeaderField: "User-Agent")
        if let user = user {
            request.setValue(user.toHeader(), forHTTPHeaderField: "Authorization")
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 20

        URLSession(configuration: config).downloadTask(with: request) { tempUrl, response, _ in
            guard
                let tempUrl,
                let httpResponse = response as? HTTPURLResponse,
                (200..<300).contains(httpResponse.statusCode)
            else {
                self.completeAttachmentHandling(message: message, didAttachImage: false, completionHandler: completionHandler)
                return
            }

            let mimeType = attachment.type ?? httpResponse.mimeType
            guard mimeType?.lowercased().hasPrefix("image/") == true || attachment.isImageAttachment() else {
                self.completeAttachmentHandling(message: message, didAttachImage: false, completionHandler: completionHandler)
                return
            }

            do {
                let downloaded = try AttachmentFileStore.storeDownloadedTemporaryFile(
                    notificationID: message.id,
                    remoteUrl: url,
                    attachment: attachment,
                    temporaryFileUrl: tempUrl,
                    mimeType: mimeType
                )
                Store.shared.completeAttachmentDownload(
                    notificationID: message.id,
                    localPath: downloaded.localFileUrl.path,
                    resolvedType: downloaded.mimeType,
                    resolvedSize: downloaded.size
                )
                DispatchQueue.main.async {
                    let didAttachImage = self.attachLocalImage(from: downloaded.localFileUrl)
                    self.completeAttachmentHandling(message: message, didAttachImage: didAttachImage, completionHandler: completionHandler)
                }
            } catch {
                Log.w("NotificationContent", "Failed to create notification attachment", error)
                self.completeAttachmentHandling(message: message, didAttachImage: false, completionHandler: completionHandler)
            }
        }.resume()
    }

    private func attachLocalImage(from localFileUrl: URL) -> Bool {
        do {
            let notificationAttachment = try UNNotificationAttachment(identifier: "attachment", url: localFileUrl)
            attachments = attachments + [notificationAttachment]
            return true
        } catch {
            Log.w("NotificationContent", "Failed to attach local image", error)
            return false
        }
    }

    private func configureNotificationActions(message: Message) {
        let userActions = message.actions ?? []
        let actions = userActions.prefix(4).map {
            UNNotificationAction(identifier: $0.id, title: $0.label, options: [.foreground])
        }

        guard !actions.isEmpty else {
            categoryIdentifier = ""
            return
        }

        // iOS looks up the buttons by category when it shows them, so messages can't share one. The time makes the
        // identifiers sort by age: only the newest categories are kept, see maxActionCategories.
        let category = UNNotificationCategory(
            identifier: "ntfyActions.\(message.time).\(message.id)", actions: actions, intentIdentifiers: []
        )
        categoryIdentifier = category.identifier

        actionCategoryQueue.async {
            let center = UNUserNotificationCenter.current()
            let registered = DispatchSemaphore(value: 0)
            center.getNotificationCategories { existingCategories in
                let newestCategories = existingCategories
                    .filter { $0.identifier != category.identifier }
                    .sorted { $0.identifier > $1.identifier }
                    .prefix(maxActionCategories - 1)
                center.setNotificationCategories(Set(newestCategories).union([category]))
                // Setting has no completion handler, so read the list back to wait until iOS has handled it
                center.getNotificationCategories { _ in registered.signal() }
            }
            // Rather show a message without buttons than not at all
            _ = registered.wait(timeout: .now() + 5)
        }
    }

    private func completeAttachmentHandling(message: Message, didAttachImage: Bool, completionHandler: @escaping () -> Void) {
        // The message can be shown after this, so wait until its action buttons are registered
        actionCategoryQueue.async {
            DispatchQueue.main.async {
                self.appendAttachmentSummaryIfNeeded(message: message, didAttachImage: didAttachImage)
                completionHandler()
            }
        }
    }

    private func appendAttachmentSummaryIfNeeded(message: Message, didAttachImage: Bool) {
        guard let attachment = message.attachment else {
            return
        }
        if attachment.isImageAttachment(), didAttachImage {
            return
        }

        let summary = fallbackAttachmentSummary(attachment: attachment)
        guard !summary.isEmpty else {
            return
        }

        if body.isEmpty {
            body = summary
        } else {
            body = body + "\n\n" + summary
        }
    }
}

private func fallbackAttachmentSummary(attachment: MessageAttachment) -> String {
    var parts = [attachment.displayName()]
    if let size = attachment.size, size > 0 {
        parts.append(formatBytes(size))
    }
    if attachment.isExpired() {
        parts.append("expired")
    }
    return "Attachment: " + parts.joined(separator: ", ")
}
