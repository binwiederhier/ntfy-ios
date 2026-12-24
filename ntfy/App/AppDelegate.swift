import UIKit
import SafariServices
import UserNotifications
import Firebase
import FirebaseCore
import FirebaseMessaging
import CoreData

/// Decides when to tell the user that critical alerts are on but iOS won't allow them: once per app run, and again
/// if the permission was restored in between.
struct CriticalAlertsWarning {
    private var hasWarned = false

    mutating func shouldWarn(
        isEnabled: Bool, status: UNAuthorizationStatus, isAuthorized: Bool, isPresenting: Bool
    ) -> Bool {
        // With all notifications off, iOS still reports critical alerts as enabled
        if isAuthorized && status != .denied {
            hasWarned = false
            return false
        }
        // While the status is undetermined, the iOS permission prompt is still on screen
        guard isEnabled, status != .notDetermined, !isPresenting, !hasWarned else {
            return false
        }
        hasWarned = true
        return true
    }
}

class AppDelegate: UIResponder, UIApplicationDelegate, ObservableObject {
    private let tag = "AppDelegate"
    // Main queue only
    private var pollAllWaiters: [(Bool) -> Void] = []

    // Implements navigation from notifications, see https://stackoverflow.com/a/70731861/1440785
    @Published var selectedBaseUrl: String? = nil
    @Published private(set) var criticalAlertSetting: UNNotificationSetting = .notSupported
    @Published var showingCriticalAlertsWarning = false
    private var criticalAlertsWarning = CriticalAlertsWarning()

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        Log.d(tag, "Launching AppDelegate")

        FirebaseApp.configure()
        FirebaseConfiguration.shared.setLoggerLevel(.max)

        // Register app permissions for push notifications
        UNUserNotificationCenter.current().delegate = self
        Messaging.messaging().delegate = self
        DeviceRegistrar.shared.pollAllHandler = { [weak self] in
            self?.pollAll { _ in }
        }
        requestNotificationAuthorization()
        
        // Register too receive remote notifications
        application.registerForRemoteNotifications()
                
        return true
    }

    /// Showing an alert from MainView closes any open sheet, losing what the user typed.
    private var isPresentingScreen: Bool {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .contains { $0.rootViewController?.presentedViewController != nil }
    }

    func refreshNotificationSettings(completion: (() -> Void)? = nil) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let isAuthorized = settings.criticalAlertSetting == .enabled
            DispatchQueue.main.async {
                self.criticalAlertSetting = settings.criticalAlertSetting
                Store.saveCriticalAlertsAuthorized(isAuthorized)
                if self.criticalAlertsWarning.shouldWarn(
                    isEnabled: Store.shared.hasCriticalAlertsEnabled(),
                    status: settings.authorizationStatus,
                    isAuthorized: isAuthorized,
                    isPresenting: self.isPresentingScreen
                ) {
                    self.showingCriticalAlertsWarning = true
                }
                completion?()
            }
        }
    }

    func requestCriticalAlertsAuthorization(completion: @escaping (Bool) -> Void) {
        if criticalAlertSetting == .enabled {
            completion(true)
            return
        }

        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound, .criticalAlert]) { success, error in
            if let error {
                Log.e(self.tag, "Failed to register for critical alerts", error)
            } else if success {
                Log.d(self.tag, "Successfully requested critical alerts")
            }

            self.refreshNotificationSettings {
                completion(self.criticalAlertSetting == .enabled)
            }
        }
    }

    // TODO: Needs to be tested on multiple devices/iOS versions
    func openNotificationSettings() {
        let settingsURLString: String
        #if targetEnvironment(simulator)
        settingsURLString = UIApplication.openSettingsURLString
        #else
        if #available(iOS 16.0, *) {
            settingsURLString = UIApplication.openNotificationSettingsURLString
        } else if #available(iOS 15.4, *) {
            settingsURLString = UIApplicationOpenNotificationSettingsURLString
        } else {
            settingsURLString = UIApplication.openSettingsURLString
        }
        #endif
        guard let url = URL(string: settingsURLString) else {
            return
        }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    /// Asking for critical alert permission up front only lets ntfy use them; nothing is critical until the user
    /// turns the setting on, globally or per topic.
    private func requestNotificationAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound, .criticalAlert]) { success, error in
            if success {
                Log.d(self.tag, "Successfully registered for local push notifications")
            } else {
                Log.e(self.tag, "Failed to register for local push notifications", error)
            }
            self.refreshNotificationSettings()
        }
    }
    
    /// Executed when a background notification arrives on the "~poll" topic. This is used to trigger polling of local topics.
    /// See https://developer.apple.com/documentation/usernotifications/setting_up_a_remote_notification_server/pushing_background_updates_to_your_app
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable : Any], fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        Log.d(tag, "Background notification received", userInfo)
        
        // Exit out early if this message is not expected
        let topic = userInfo["topic"] as? String ?? ""
        if topic != DeviceRegistrar.pollTopic {
            completionHandler(.noData)
            return
        }
        pollAll { didReceiveNewData in
            completionHandler(didReceiveNewData ? .newData : .noData)
        }
    }

    /// Polls all subscriptions since their lastNotificationId. New messages are shown as notifications unless
    /// the app is active (the user sees them in the list). Calls during a running poll share its result.
    func pollAll(completionHandler: @escaping (Bool) -> Void) {
        DispatchQueue.main.async {
            self.pollAllWaiters.append(completionHandler)
            guard self.pollAllWaiters.count == 1 else {
                return
            }
            let notify = UIApplication.shared.applicationState != .active
            self.pollAllSubscriptions(notify: notify) { didReceiveNewData in
                let waiters = self.pollAllWaiters
                self.pollAllWaiters = []
                waiters.forEach { $0(didReceiveNewData) }
            }
        }
    }

    private func pollAllSubscriptions(notify: Bool, completionHandler: @escaping (Bool) -> Void) {
        let store = Store.shared
        let subscriptionManager = SubscriptionManager(store: store)
        let subscriptions = store.getSubscriptions() ?? []
        guard !subscriptions.isEmpty else {
            completionHandler(false)
            return
        }

        let group = DispatchGroup()
        let resultQueue = DispatchQueue(label: "io.heckel.ntfy.background-poll-result")
        var didReceiveNewData = false
        subscriptions.forEach { subscription in
            group.enter()
            guard let baseUrl = subscription.baseUrl else {
                Log.w(tag, "Skipping background poll notification for subscription with missing baseUrl")
                group.leave()
                return
            }
            subscriptionManager.poll(subscription) { messages in
                if !messages.isEmpty {
                    resultQueue.sync {
                        didReceiveNewData = true
                    }
                }
                guard notify else {
                    group.leave()
                    return
                }
                self.showNotificationsSequentially(baseUrl: baseUrl, messages: messages) {
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) {
            completionHandler(resultQueue.sync { didReceiveNewData })
        }
    }
    
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { data in String(format: "%02.2hhx", data) }.joined()
        Messaging.messaging().apnsToken = deviceToken
        Log.d(tag, "Registered for remote notifications. Passing APNs token \(token.prefix(12))... to Firebase")
    }
    
    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Log.e(tag, "Failed to register for remote notifications", error)
    }
    
    /// Create a local notification manually (as opposed to a remote notification being generated by Firebase). We need to make the
    /// local notification look exactly like the remote one (same userInfo), so that when we tap it, the userNotificationCenter(didReceive) function
    /// has the same information available.
    private func showNotification(_ subscription: Subscription, _ message: Message, completionHandler: (() -> Void)? = nil) {
        guard let baseUrl = subscription.baseUrl else {
            Log.w(tag, "Skipping notification for subscription with missing baseUrl")
            completionHandler?()
            return
        }
        showNotification(baseUrl: baseUrl, message, completionHandler: completionHandler)
    }

    private func showNotification(baseUrl: String, _ message: Message, completionHandler: (() -> Void)? = nil) {
        let user = Store.shared.getUser(baseUrl: baseUrl)?.toBasicUser()
        let content = UNMutableNotificationContent()
        content.modify(message: message, baseUrl: baseUrl)
        content.attachImageIfNeeded(message: message, user: user) {
            let request = UNNotificationRequest(identifier: message.id, content: content, trigger: nil /* now */)
            UNUserNotificationCenter.current().add(request) { error in
                if let error = error {
                    Log.e(self.tag, "Unable to create notification", error)
                }
                completionHandler?()
            }
        }
    }

    private func showNotificationsSequentially(baseUrl: String, messages: [Message], completionHandler: @escaping () -> Void) {
        guard let firstMessage = messages.first else {
            completionHandler()
            return
        }

        showNotification(baseUrl: baseUrl, firstMessage) {
            self.showNotificationsSequentially(
                baseUrl: baseUrl,
                messages: Array(messages.dropFirst()),
                completionHandler: completionHandler
            )
        }
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    /// Executed when the app is in the foreground. Nothing has to be done here, except call the completionHandler.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let userInfo = notification.request.content.userInfo
        Log.d(tag, "Notification received via userNotificationCenter(willPresent)", userInfo)
        completionHandler([[.banner, .sound]])
    }
    
    /// Executed when the user clicks on the notification.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        Log.d(tag, "Notification received via userNotificationCenter(didReceive)", userInfo)
        guard let message = Message.from(userInfo: userInfo) else {
            Log.w(tag, "Cannot convert userInfo to message", userInfo)
            completionHandler()
            return
        }
        
        let baseUrl = userInfo["base_url"] as? String ?? Config.appBaseUrl
        let action = message.actions?.first { $0.id == response.actionIdentifier }
        
        // Show current topic
        if message.topic != "" {
            selectedBaseUrl = topicUrl(baseUrl: baseUrl, topic: message.topic)
        }
        
        // Execute user action or click action (if any). The notification identifier
        // is forwarded so ActionExecutor can clear the delivered notification when
        // the action has `clear: true` set.
        if let action = action {
            ActionExecutor.execute(action, notificationId: response.notification.request.identifier)
        } else if let click = message.click, click != "", let url = URL(string: click) {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    
        completionHandler()
    }
}

extension AppDelegate: MessagingDelegate {
    /// Firebase calls this on every launch and whenever the Firebase installation ID (FID) changes, since
    /// FirebaseMessagingInstallationIdEnabled is on (Info.plist). The registrar re-subscribes FCM topics while the
    /// app is still on them (the new FID has none), and registers the FID if needed.
    func messaging(_ messaging: Messaging, didReceiveRegistration installationId: String?) {
        guard let fid = installationId, !fid.isEmpty else {
            Log.w(tag, "Firebase installation ID missing")
            return
        }
        Log.d(tag, "Firebase installation ID received: \(fid.prefix(8))...")
        DeviceRegistrar.shared.fidReceived(fid)
    }
}
