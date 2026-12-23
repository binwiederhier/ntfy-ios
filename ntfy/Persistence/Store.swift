import Foundation
import CoreData
import Combine

/// Handles all persistence in the app by storing/loading subscriptions and notifications using Core Data.
/// There are sadly a lot of hacks in here, because I don't quite understand this fully.
class Store: ObservableObject {
    private enum Constants {
        static let kilobyte: Int64 = 1024
        static let megabyte = kilobyte * 1024

        static let autoDownloadNever: Int64 = 0
        static let autoDownloadAlways: Int64 = 1
        static let autoDownload100KB = 100 * kilobyte
        static let autoDownload500KB = 500 * kilobyte
        static let autoDownloadDefault = megabyte
        static let autoDownload5MB = 5 * megabyte
        static let autoDownload10MB = 10 * megabyte
        static let autoDownload50MB = 50 * megabyte
    }

    static let shared = Store()
    static let tag = "Store"
    static let appGroup = "group.io.heckel.ntfy" // Must match app group of ntfy = ntfyNSE targets
    static let modelName = "ntfy" // Must match .xdatamodeld folder
    /// How far the poll cursor must be past a deleted message before a poll can't return it (docs/dev/delivery.md)
    static let deletedIdWindow: Int64 = 3600
    static let prefKeyDefaultBaseUrl = "defaultBaseUrl"
    static let prefKeyAttachmentAutoDownloadMaxSize = "attachmentAutoDownloadMaxSize"
    static let prefKeyCriticalAlertsEnabled = "criticalAlertsEnabled"
    static let autoDownloadNever = Constants.autoDownloadNever
    static let autoDownloadAlways = Constants.autoDownloadAlways
    static let autoDownload100KB = Constants.autoDownload100KB
    static let autoDownload500KB = Constants.autoDownload500KB
    static let autoDownloadDefault = Constants.autoDownloadDefault
    static let autoDownload5MB = Constants.autoDownload5MB
    static let autoDownload10MB = Constants.autoDownload10MB
    static let autoDownload50MB = Constants.autoDownload50MB
    private static let sharedDefaults = UserDefaults(suiteName: Store.appGroup)!
    private static let sharedDefaultsKeyCriticalAlertsAuthorized = "criticalAlertsAuthorized"
    // Loaded once and shared, so multiple stores (e.g. in-memory ones for previews and tests)
    // don't register duplicate entity descriptions for the same managed object subclasses.
    static let model: NSManagedObjectModel = {
        guard let url = Bundle.main.url(forResource: Store.modelName, withExtension: "momd"),
              let model = NSManagedObjectModel(contentsOf: url) else {
            fatalError("Cannot load Core Data model \(Store.modelName)")
        }
        return model
    }()
    private let container: NSPersistentContainer
    var context: NSManagedObjectContext {
        return container.viewContext
    }
    private var cancellables: Set<AnyCancellable> = []

    init(inMemory: Bool = false) {
        let storeUrl = (inMemory) ? URL(fileURLWithPath: "/dev/null") : FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: Store.appGroup)!
            .appendingPathComponent("ntfy.sqlite")
        let description = NSPersistentStoreDescription(url: storeUrl)
        description.setOption(true as NSNumber, forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey)
        description.shouldMigrateStoreAutomatically = true
        description.shouldInferMappingModelAutomatically = true

        // Set up container and observe changes from app extension
        container = NSPersistentContainer(name: Store.modelName, managedObjectModel: Store.model)
        container.persistentStoreDescriptions = [description]
        container.loadPersistentStores { description, error in
            if let error = error {
                Log.e(Store.tag, "Core Data failed to load: \(error.localizedDescription)", error)
            }
        }
        
        // Shortcut for context
        context.automaticallyMergesChangesFromParent = true
        context.mergePolicy = NSMergePolicy(merge: .mergeByPropertyStoreTrumpMergePolicyType) // https://stackoverflow.com/a/60362945/1440785
        context.transactionAuthor = Bundle.main.bundlePath.hasSuffix(".appex") ? "ntfy.appex" : "ntfy"
        
        // When a remote change comes in (= the app extension updated entities in Core Data),
        // we force refresh the view with horrible means. Please help me make this better!
        NotificationCenter.default
          .publisher(for: .NSPersistentStoreRemoteChange)
          .sink { value in
              // TODO: this could probably broadcast the name of the channel
              // so that only relevant views can update.
              Log.d(Store.tag, "Remote change detected, refreshing views", value)

              DispatchQueue.main.async {
                  self.hardRefresh()
              }
          }
          .store(in: &cancellables)
    }
    
    func rollbackAndRefresh() {
        // Hack: We refresh all objects, since failing to store a notification usually means
        // that the app extension stored the notification first. This is a way to update the
        // UI properly when it is in the foreground and the app extension stores a notification.
        
        context.rollback()
        hardRefresh()
    }

    func hardRefresh() {
        // `refreshAllObjects` only refreshes objects from which the cache is invalid. With a staleness intervall of -1 the cache never invalidates.
        // We set the `stalenessInterval` to 0 to make sure that changes in the app extension get processed correctly.
        // From: https://www.avanderlee.com/swift/core-data-app-extension-data-sharing/
        
        context.stalenessInterval = 0
        context.refreshAllObjects()
        context.stalenessInterval = -1
    }

    // MARK: Subscriptions
    
    func saveSubscription(baseUrl: String, topic: String) -> Subscription {
        // Callers may be on a background queue. Only touch the returned object on the main queue.
        context.performAndWait {
            let subscription = Subscription(context: context)
            subscription.baseUrl = normalizeBaseUrl(baseUrl)
            subscription.topic = topic
            Log.d(Store.tag, "Storing subscription baseUrl=\(subscription.baseUrl ?? "?"), topic=\(topic)")
            try? context.save()
            return subscription
        }
    }
    
    func getSubscription(baseUrl: String, topic: String) -> Subscription? {
        try? fetchSubscription(baseUrl: baseUrl, topic: topic)
    }
    
    func getSubscriptions() -> [Subscription]? {
        return try? context.fetch(Subscription.fetchRequest())
    }

    func updateSubscription(subscription: Subscription, displayName: String?) {
        let name = displayName.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64)) }
        context.performAndWait {
            do {
                if let name = name, !name.isEmpty, name != String(subscription.defaultDisplayName().prefix(64)) {
                    subscription.customDisplayName = name
                } else {
                    subscription.customDisplayName = nil
                }
                try context.save()
            } catch let error {
                Log.w(Store.tag, "Cannot save display name", error)
                rollbackAndRefresh()
            }
        }
    }

    func updateSubscription(subscription: Subscription, criticalAlerts: CriticalAlertsSetting) {
        context.performAndWait {
            do {
                subscription.criticalAlerts = criticalAlerts.rawValue
                try context.save()
            } catch let error {
                Log.w(Store.tag, "Cannot save critical alerts setting", error)
                rollbackAndRefresh()
            }
        }
    }

    func completeAttachmentDownload(notificationID: String, localPath: String, resolvedType: String?, resolvedSize: Int64) {
        context.performAndWait {
            let request = Notification.fetchRequest()
            request.predicate = NSPredicate(format: "id = %@", notificationID)
            guard let notification = try? context.fetch(request).first else {
                return
            }

            notification.attachmentLocalPath = localPath
            notification.attachmentProgress = AttachmentProgressState.done.persistedValue
            if resolvedSize > 0 {
                notification.attachmentSize = resolvedSize
            }
            if let resolvedType, !resolvedType.isEmpty {
                notification.attachmentType = resolvedType
            }
            try? context.save()
        }
    }

    func delete(subscription: Subscription) {
        context.performAndWait {
            if let notifications = subscription.notifications {
                notifications.forEach { notification in
                    guard let notification = notification as? Notification else { return }
                    deleteAttachmentLocalFile(for: notification)
                }
            }
            context.delete(subscription)
            try? context.save()
        }
    }
    
    // MARK: Notifications
    
    /// Saves a pushed message. Pushes never move `lastNotificationId` (the poll's `since`): a push for B
    /// must not make the next poll skip an A whose push was dropped. Only polls move it.
    func save(notificationFromMessage message: Message, withSubscription subscription: Subscription) {
        context.performAndWait {
            do {
                _ = try saveNotifications([message], withSubscription: subscription, source: .push)
            } catch let error {
                Log.w(Store.tag, "Cannot store notification (fromMessage)", error)
                rollbackAndRefresh()
            }
        }
    }

    func save(notificationFromMessage message: Message, baseUrl: String, topic: String) -> Bool {
        var didSave = false
        context.performAndWait {
            do {
                guard let subscription = try fetchSubscription(baseUrl: baseUrl, topic: topic) else {
                    return
                }
                _ = try saveNotifications([message], withSubscription: subscription, source: .push)
                didSave = true
            } catch let error {
                Log.w(Store.tag, "Cannot store notifications (fromMessages)", error)
                rollbackAndRefresh()
            }
        }
        return didSave
    }

    /// Saves the result of a poll and moves `lastNotificationId` to its last message. Returns only the
    /// messages that were not stored yet (e.g. by a push) and not deleted, so callers notify for those alone.
    @discardableResult
    func save(polledMessages messages: [Message], withSubscription subscription: Subscription) -> [Message] {
        var saved: [Message] = []
        context.performAndWait {
            do {
                saved = try saveNotifications(messages, withSubscription: subscription, source: .poll)
            } catch let error {
                Log.w(Store.tag, "Cannot store notifications (fromMessages)", error)
                rollbackAndRefresh()
            }
        }
        return saved
    }
    
    func delete(notification: Notification) {
        context.performAndWait {
            Log.d(Store.tag, "Deleting notification \(notification.id ?? "")")
            deleteAttachmentLocalFile(for: notification)
            rememberDeleted(notification, cursorTime: cursorTime(of: notification.subscription))
            context.delete(notification)
            try? context.save()
        }
    }
    
    func delete(notifications: Set<Notification>) {
        context.performAndWait {
            Log.d(Store.tag, "Deleting \(notifications.count) notification(s)")
            do {
                let cursorTimes = Dictionary(Set(notifications.compactMap(\.subscription)).map { ($0.objectID, cursorTime(of: $0)) }) { first, _ in first }
                notifications.forEach { notification in
                    deleteAttachmentLocalFile(for: notification)
                    rememberDeleted(notification, cursorTime: notification.subscription.flatMap { cursorTimes[$0.objectID] } ?? nil)
                    context.delete(notification)
                }
                try context.save()
            } catch let error {
                Log.w(Store.tag, "Cannot delete notification(s)", error)
                rollbackAndRefresh()
            }
        }
    }
    
    func delete(allNotificationsFor subscription: Subscription) {
        context.performAndWait {
            guard let notifications = subscription.notifications else { return }
            Log.d(Store.tag, "Deleting all \(notifications.count) notification(s) for subscription \(subscription.urlString())")
            do {
                let cursorTime = cursorTime(of: subscription)
                notifications.forEach { notification in
                    guard let notification = notification as? Notification else { return }
                    deleteAttachmentLocalFile(for: notification)
                    rememberDeleted(notification, cursorTime: cursorTime)
                    context.delete(notification)
                }
                try context.save()
            } catch let error {
                Log.w(Store.tag, "Cannot delete notification(s)", error)
                rollbackAndRefresh()
            }
        }
    }
    
    // MARK: Read / unread status
    
    func markAsRead(allNotificationsFor subscription: Subscription) {
        context.performAndWait {
            // Called when leaving a topic, which may just have been unsubscribed (deleted).
            guard subscription.managedObjectContext != nil, let notifications = subscription.notifications else { return }
            let unread = notifications.compactMap { $0 as? Notification }.filter(\.unread)
            guard !unread.isEmpty else { return }
            Log.d(Store.tag, "Marking \(unread.count) notification(s) for subscription \(subscription.urlString()) as read")
            do {
                unread.forEach { $0.unread = false }
                try context.save()
            } catch let error {
                Log.w(Store.tag, "Cannot mark notifications as read", error)
                rollbackAndRefresh()
            }
        }
    }
    
    func totalUnreadNotificationCount() -> Int {
        // A count query, so the NSE (tight memory limit) doesn't load every notification.
        let request = Notification.fetchRequest()
        request.predicate = NSPredicate(format: "unread == YES")
        return context.performAndWait { (try? context.count(for: request)) ?? 0 }
    }
    
    // MARK: Users
    
    func saveUser(baseUrl: String, username: String, password: String) {
        // Called from a background queue when subscribing with a login.
        context.performAndWait {
            do {
                let user = getUser(baseUrl: baseUrl) ?? User(context: context)
                user.baseUrl = normalizeBaseUrl(baseUrl)
                user.username = username
                user.password = password
                try context.save()
            } catch let error {
                Log.w(Store.tag, "Cannot store user", error)
                rollbackAndRefresh()
            }
        }
    }
    
    func getUser(baseUrl: String) -> User? {
        try? fetchUser(baseUrl: baseUrl)
    }

    func getBasicUser(baseUrl: String) -> BasicUser? {
        var basicUser: BasicUser?
        context.performAndWait {
            basicUser = try? fetchUser(baseUrl: baseUrl)?.toBasicUser()
        }
        return basicUser
    }

    func findSubscriptionMatch(forPollRequestTopic topic: String, preferredBaseUrl: String? = nil) -> (baseUrl: String, topic: String)? {
        var match: (baseUrl: String, topic: String)?
        context.performAndWait {
            guard let subscriptions = try? context.fetch(Subscription.fetchRequest()) else {
                Log.w(Store.tag, "\(#function): Can't find subscriptions with topic=\(topic)")
                return
            }
            let normalizedPreferredBaseUrl = preferredBaseUrl.map(normalizeBaseUrl)
            let normalizedDefaultBaseUrl = normalizeBaseUrl(Config.appBaseUrl)
            let matchingSubscriptions = subscriptions.filter {
                $0.urlHash() == topic || $0.topic == topic
            }
            Log.d(
                Store.tag,
                "\(#function) topic=\(topic) matched \(matchingSubscriptions.count) subscription(s)",
                matchingSubscriptions.compactMap { subscription -> String? in
                    guard let baseUrl = subscription.baseUrl, let topic = subscription.topic else {
                        return nil
                    }
                    return topicUrl(baseUrl: baseUrl, topic: topic)
                }
            )

            let prioritizedMatch = matchingSubscriptions.first {
                guard let baseUrl = $0.baseUrl else {
                    return false
                }
                if let normalizedPreferredBaseUrl {
                    return normalizeBaseUrl(baseUrl) == normalizedPreferredBaseUrl
                }
                return false
            } ?? matchingSubscriptions.first {
                guard let baseUrl = $0.baseUrl, let subscriptionTopic = $0.topic else {
                    return false
                }
                return subscriptionTopic == topic && normalizeBaseUrl(baseUrl) == normalizedDefaultBaseUrl
            } ?? matchingSubscriptions.first

            match = prioritizedMatch.flatMap { subscription in
                guard let baseUrl = subscription.baseUrl, let topic = subscription.topic else {
                    return nil
                }
                return (baseUrl, topic)
            }
            if match == nil {
                Log.w(
                    Store.tag,
                    "\(#function) No poll request subscription match topic=\(topic) and preferredBaseUrl=\(normalizedPreferredBaseUrl ?? "<nil>")"
                )
            }
        }
        return match
    }
    
    func delete(user: User) {
        context.delete(user)
        try? context.save()
    }
    
    // MARK: Preferences
    
    func saveDefaultBaseUrl(baseUrl: String?) {
        do {
            let pref = getPreference(key: Store.prefKeyDefaultBaseUrl) ?? Preference(context: context)
            pref.key = Store.prefKeyDefaultBaseUrl
            pref.value = baseUrl.map(normalizeBaseUrl) ?? Config.appBaseUrl
            try context.save()
        } catch let error {
            Log.w(Store.tag, "Cannot store preference", error)
            rollbackAndRefresh()
        }
    }
    
    func getDefaultBaseUrl() -> String {
        let baseUrl = getPreference(key: Store.prefKeyDefaultBaseUrl)?.value
        if baseUrl == nil || baseUrl?.isEmpty == true {
            return Config.appBaseUrl
        }
        return normalizeBaseUrl(baseUrl!)
    }

    func getAttachmentAutoDownloadMaxSize() -> Int64 {
        guard
            let rawValue = getPreference(key: Store.prefKeyAttachmentAutoDownloadMaxSize)?.value,
            let maxSize = Int64(rawValue)
        else {
            return Store.autoDownloadDefault
        }
        return maxSize
    }

    func saveAttachmentAutoDownloadMaxSize(_ maxSize: Int64) {
        do {
            let pref = getPreference(key: Store.prefKeyAttachmentAutoDownloadMaxSize) ?? Preference(context: context)
            pref.key = Store.prefKeyAttachmentAutoDownloadMaxSize
            pref.value = String(maxSize)
            try context.save()
        } catch let error {
            Log.w(Store.tag, "Cannot store attachment auto-download preference", error)
            rollbackAndRefresh()
        }
    }

    func getCriticalAlertsEnabled() -> Bool {
        getPreference(key: Store.prefKeyCriticalAlertsEnabled)?.value == "true"
    }

    func saveCriticalAlertsEnabled(_ enabled: Bool) {
        do {
            let pref = getPreference(key: Store.prefKeyCriticalAlertsEnabled) ?? Preference(context: context)
            pref.key = Store.prefKeyCriticalAlertsEnabled
            pref.value = String(enabled)
            try context.save()
        } catch let error {
            Log.w(Store.tag, "Cannot store critical alerts preference", error)
            rollbackAndRefresh()
        }
    }

    /// The subscription's own setting wins. Without one (or for an unknown topic), the global toggle applies.
    /// Called from the NSE's background thread, so all reads stay on the context queue.
    func criticalAlertsEnabled(baseUrl: String, topic: String) -> Bool {
        context.performAndWait {
            switch getSubscription(baseUrl: baseUrl, topic: topic)?.criticalAlertsSetting ?? .useGlobal {
            case .on:
                return true
            case .off:
                return false
            case .useGlobal:
                return getCriticalAlertsEnabled()
            }
        }
    }

    /// True if critical alerts are on globally or for at least one topic.
    func hasCriticalAlertsEnabled() -> Bool {
        getCriticalAlertsEnabled() || (getSubscriptions() ?? []).contains { $0.criticalAlertsSetting == .on }
    }

    static func getCriticalAlertsAuthorized() -> Bool {
        sharedDefaults.bool(forKey: sharedDefaultsKeyCriticalAlertsAuthorized)
    }

    static func saveCriticalAlertsAuthorized(_ enabled: Bool) {
        sharedDefaults.set(enabled, forKey: sharedDefaultsKeyCriticalAlertsAuthorized)
    }

    func shouldAutoDownloadAttachment(_ attachment: MessageAttachment) -> Bool {
        if attachment.isExpired() {
            return false
        }

        let maxSize = getAttachmentAutoDownloadMaxSize()
        if maxSize == Store.autoDownloadNever {
            return false
        }
        if maxSize == Store.autoDownloadAlways {
            return true
        }
        guard let size = attachment.size else {
            return true
        }
        return size <= maxSize
    }

    func resolvedAttachmentAutoDownloadMaxSize() -> Int64? {
        let maxSize = getAttachmentAutoDownloadMaxSize()
        if maxSize == Store.autoDownloadAlways {
            return nil
        }
        return maxSize
    }
    
    private func getPreference(key: String) -> Preference? {
        let request = Preference.fetchRequest()
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [NSPredicate(format: "key = %@", key)])
        return try? context.fetch(request).first
    }

    private func fetchSubscription(baseUrl: String, topic: String) throws -> Subscription? {
        let fetchRequest = Subscription.fetchRequest()
        let baseUrlPredicate = NSPredicate(format: "baseUrl = %@", normalizeBaseUrl(baseUrl))
        let topicPredicate = NSPredicate(format: "topic = %@", topic)
        fetchRequest.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [baseUrlPredicate, topicPredicate])
        return try context.fetch(fetchRequest).first
    }

    private func fetchUser(baseUrl: String) throws -> User? {
        let request = User.fetchRequest()
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [NSPredicate(format: "baseUrl = %@", normalizeBaseUrl(baseUrl))])
        return try context.fetch(request).first
    }

    private func saveNotifications(_ messages: [Message], withSubscription subscription: Subscription, source: SaveSource) throws -> [Message] {
        let ids = messages.map(\.id)
        let existingRequest = Notification.fetchRequest()
        existingRequest.predicate = NSPredicate(format: "id IN %@", ids)
        let existingNotifications = try context.fetch(existingRequest)
        let skippedIDs = Set(existingNotifications.compactMap(\.id)).union(try deletedIds(among: ids))
        let newMessages = messages.filter { !skippedIDs.contains($0.id) }

        if source == .poll {
            movePollCursor(of: subscription, to: messages)
            if let cursor = messages.last {
                try forgetDeletedIds(of: subscription, passedBy: cursor.time)
            }
        }
        guard !newMessages.isEmpty else {
            try context.save()
            return []
        }

        for message in newMessages {
            let notification = Notification(context: context)
            notification.id = message.id
            notification.time = message.time
            notification.message = message.message ?? ""
            notification.title = message.title ?? ""
            notification.priority = (message.priority != nil && message.priority != 0) ? message.priority! : 3
            notification.tags = message.tags?.joined(separator: ",") ?? ""
            notification.actions = Actions.shared.encode(message.actions)
            notification.click = message.click ?? ""
            notification.unread = true
            notification.attachmentName = message.attachment?.name
            notification.attachmentType = message.attachment?.type
            notification.attachmentSize = message.attachment?.size ?? 0
            notification.attachmentExpires = message.attachment?.expires ?? 0
            notification.attachmentUrl = message.attachment?.url
            if
                let attachment = message.attachment,
                let remoteUrl = URL(string: attachment.url),
                let localFileUrl = AttachmentFileStore.existingLocalFileUrl(
                    notificationID: message.id,
                    remoteUrl: remoteUrl,
                    attachment: attachment,
                    mimeType: attachment.type
                )
            {
                notification.attachmentLocalPath = localFileUrl.path
                notification.attachmentProgress = AttachmentProgressState.done.persistedValue
            } else {
                notification.attachmentProgress = message.attachment == nil ? 0 : AttachmentProgressState.none.persistedValue
            }
            notification.subscription = subscription
            subscription.addToNotifications(notification)
            Log.d(Store.tag, "Storing notification with ID \(notification.id ?? "<unknown>")")
        }
        try context.save()
        return newMessages
    }

    private func movePollCursor(of subscription: Subscription, to messages: [Message]) {
        guard let last = messages.last else { return }
        subscription.lastNotificationId = last.id
    }

    /// Only polls move the cursor, so the next poll would store a deleted message again (docs/dev/delivery.md)
    private func rememberDeleted(_ notification: Notification, cursorTime: Int64?) {
        guard let id = notification.id, let subscription = notification.subscription else { return }
        if let cursorTime, notification.time < cursorTime - Store.deletedIdWindow {
            return
        }
        let deleted = DeletedNotification(context: context)
        deleted.id = id
        deleted.time = notification.time
        deleted.subscription = subscription
    }

    private func cursorTime(of subscription: Subscription?) -> Int64? {
        guard let subscription, let cursor = subscription.lastNotificationId else { return nil }
        let request = Notification.fetchRequest()
        request.predicate = NSPredicate(format: "id = %@ AND subscription = %@", cursor, subscription)
        return (try? context.fetch(request).first)?.time
    }

    private func forgetDeletedIds(of subscription: Subscription, passedBy cursorTime: Int64) throws {
        let passed = DeletedNotification.fetchRequest()
        passed.predicate = NSPredicate(format: "subscription = %@ AND time < %lld", subscription, cursorTime - Store.deletedIdWindow)
        try context.fetch(passed).forEach(context.delete)
    }

    private func deletedIds(among ids: [String]) throws -> Set<String> {
        let request = DeletedNotification.fetchRequest()
        request.predicate = NSPredicate(format: "id IN %@", ids)
        return Set(try context.fetch(request).compactMap(\.id))
    }

    private func deleteAttachmentLocalFile(for notification: Notification) {
        if let localPath = notification.attachmentLocalPath, !localPath.isEmpty {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: localPath))
            notification.attachmentLocalPath = nil
        }
    }
}

extension Store {
    static let sampleMessages = [
        "stats": [
            // TODO: Message with action
            Message(id: "1", time: 1653048956, event: "message", topic: "stats", message: "In the last 24 hours, hyou had 5,000 users across 13 countries visit your website", title: "Record visitor numbers", priority: 4, tags: ["smile", "server123", "de"], actions: nil),
            Message(id: "2", time: 1653058956, event: "message", topic: "stats", message: "201 users/h\n80 IPs", title: "This is a title", priority: 1, tags: [], actions: nil),
            Message(id: "3", time: 1643058956, event: "message", topic: "stats", message: "This message does not have a title, but is instead super long. Like really really long. It can't be any longer I think. I mean, there is s 4,000 byte limit of the message, so I guess I have to make this 4,000 bytes long. Or do I? 😁 I don't know. It's quite tedious to come up with something so long, so I'll stop now. Bye!", title: nil, priority: 5, tags: ["facepalm"], actions: nil)
        ],
        "backups": [],
        "announcements": [],
        "alerts": [],
        "playground": []
    ]
    
    static var preview: Store = {
        let store = Store(inMemory: true)
        store.context.perform {
            // Subscriptions and notifications
            sampleMessages.forEach { topic, messages in
                store.makeSubscription(store.context, topic, messages)
            }
            
            // Users
            store.saveUser(baseUrl: "https://ntfy.sh", username: "testuser", password: "testuser")
            store.saveUser(baseUrl: "https://ntfy.example.com", username: "phil", password: "phil12")
        }
        return store
    }()
    
    static var previewEmpty: Store = {
        return Store(inMemory: true)
    }()
    
    @discardableResult
    func makeSubscription(_ context: NSManagedObjectContext, _ topic: String, _ messages: [Message]) -> Subscription {
        let notifications = messages.map { message in
            let notification = Notification(context: context)
            notification.id = message.id
            notification.time = message.time
            notification.message = message.message
            notification.title = message.title
            notification.priority = message.priority ?? 3
            notification.tags = message.tags?.joined(separator: ",") ?? ""
            notification.attachmentName = message.attachment?.name
            notification.attachmentType = message.attachment?.type
            notification.attachmentSize = message.attachment?.size ?? 0
            notification.attachmentExpires = message.attachment?.expires ?? 0
            notification.attachmentUrl = message.attachment?.url
            notification.attachmentProgress = message.attachment == nil ? 0 : AttachmentProgressState.none.persistedValue
            return notification
        }
        let subscription = Subscription(context: context)
        subscription.baseUrl = Config.appBaseUrl
        subscription.topic = topic
        subscription.notifications = NSSet(array: notifications)
        return subscription
    }
}

/// Where saved messages come from: pushes never move the poll cursor, polls do.
private enum SaveSource {
    case push
    case poll
}
