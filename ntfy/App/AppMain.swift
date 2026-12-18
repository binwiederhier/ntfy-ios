import SwiftUI
import Firebase

// TODO: Errors are not shown to the user, but instead just logged

@main
struct AppMain: App {
    private let tag = "AppMain"
    
    @UIApplicationDelegateAdaptor(AppDelegate.self) var delegate: AppDelegate
    @StateObject private var store = Store.shared

    init() {
        Log.d(tag, "Launching ntfy 🥳. Welcome!")
        Log.d(tag, "Base URL is \(Config.appBaseUrl), user agent is \(ApiService.userAgent)")
    }
    
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .environmentObject(delegate)
                .environment(\.managedObjectContext, store.context)
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                    // Use this hook instead of applicationDidBecomeActive, see https://stackoverflow.com/a/68888509/1440785
                    // That post also explains how to start SwiftUI from AppDelegate if that's ever needed.
                    
                    Log.d(tag, "App became active, refreshing objects")
                    store.hardRefresh()
                    delegate.refreshNotificationSettings()
                    updateBadge()
                }
                .onReceive(
                    NotificationCenter.default
                        .publisher(for: .NSManagedObjectContextDidSave, object: store.context)
                        .receive(on: DispatchQueue.main)
                ) { _ in
                    // Every read, delete, poll and unsubscribe saves this context, so the badge is updated here only.
                    // The NSE saves in another process and sets the badge itself.
                    updateBadge()
                }
        }
    }

    /// Sets the app icon badge to the total unread count.
    private func updateBadge() {
        let count = store.totalUnreadNotificationCount()
        if #available(iOS 16.0, *) {
            UNUserNotificationCenter.current().setBadgeCount(count)
        } else {
            UIApplication.shared.applicationIconBadgeNumber = count
        }
    }
}
