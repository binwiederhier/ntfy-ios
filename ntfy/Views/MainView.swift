import Foundation
import SwiftUI

struct MainView: View {
    @EnvironmentObject private var delegate: AppDelegate

    var body: some View {
        TabView {
            SubscriptionListView()
                .tabItem {
                    Image(systemName: "message.fill")
                    Text("Notifications")
                }
            SettingsView()
                .tabItem {
                    Image(systemName: "gearshape.fill")
                    Text("Settings")
                }
        }
        .alert("Enable Critical Alerts", isPresented: $delegate.showingCriticalAlertsWarning) {
            Button("Open Notification Settings") {
                delegate.openNotificationSettings()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Critical alerts are on, but iOS is not allowing them. You can enable them in the iOS notification settings for ntfy.")
        }
    }
}

struct MainView_Previews: PreviewProvider {
    static var previews: some View {
        let store = Store.preview // Store.previewEmpty
        MainView()
            .environment(\.managedObjectContext, store.context)
            .environmentObject(store)
            .environmentObject(AppDelegate())
    }
}
