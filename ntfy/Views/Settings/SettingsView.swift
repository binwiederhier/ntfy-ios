import Foundation
import SwiftUI
import StoreKit

struct SettingsView: View {
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var delegate: AppDelegate
    @State private var userDialog: UserDialog?
    @AppStorage(DeviceRegistrar.prefKeyFirebaseDelivery) private var firebaseDelivery = FirebaseDeliverySetting.auto.rawValue
    
    private var firebaseDeliveryFooter: String {
        switch FirebaseDeliverySetting(rawValue: firebaseDelivery) ?? .auto {
        case .auto:
            return "Let the server choose how Firebase delivers notifications to this device. "
                + "Long-press the support ID to copy it when you ask for help."
        case .topic:
            return "Receive notifications through Firebase topics, whatever the server says. Try this if notifications are missing."
        case .device:
            return "Receive notifications sent to this device directly instead of through Firebase topics, whatever the server says."
        }
    }

    var body: some View {
        NavigationView {
            Form {
                Section(
                    header: Text("General"),
                    footer: Text("When subscribing to new topics, this server will be used as a default.")
                ) {
                    DefaultServerView()
                }
                Section(
                    header: Text("Notifications"),
                    footer: Text("Automatically download attachments up to the selected size. Attachments larger than this limit must be downloaded manually.")
                ) {
                    NotificationSoundSettingView()
                    AttachmentAutoDownloadView()
                }
                Section(
                    footer: Text("Max priority notifications play a sound and show on the lock screen, even when your device is muted "
                        + "or a Focus is on. Override this per topic from the topic's ⋯ menu.")
                ) {
                    CriticalAlertsSettingView()
                }
                Section(
                    header: Text("Users"),
                    footer: Text("To access read-protected topics, you may add or edit users here. All topics for a given server will use the same user.")
                ) {
                    UserTableView(dialog: $userDialog)
                }
                Section(
                    header: Text("Firebase delivery"),
                    footer: Text(firebaseDeliveryFooter)
                ) {
                    Picker("Firebase delivery", selection: $firebaseDelivery) {
                        Text("Automatic (recommended)").tag(FirebaseDeliverySetting.auto.rawValue)
                        Text("Firebase topics").tag(FirebaseDeliverySetting.topic.rawValue)
                        Text("Directly to this device").tag(FirebaseDeliverySetting.device.rawValue)
                    }
                    .onChange(of: firebaseDelivery) { _ in
                        DeviceRegistrar.shared.settingsChanged()
                    }
                    DeviceDeliveryInfoView()
                }
                Section(header: Text("About")) {
                    AboutView()
                }
            }
            .navigationTitle("Settings")
        }
        .sheet(item: $userDialog) { dialog in
            UserEditorView(
                selectedUser: dialog.user,
                onSave: { baseUrl, username, password in
                    store.saveUser(baseUrl: baseUrl, username: username, password: password)
                    DeviceRegistrar.shared.stateChanged() // Credentials are part of the registration
                    userDialog = nil
                },
                onDelete: { user in
                    store.delete(user: user)
                    DeviceRegistrar.shared.stateChanged()
                    userDialog = nil
                },
                onCancel: {
                    userDialog = nil
                }
            )
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}

/// Delivery, the support id (the start of the device id, as the server logs it), and whether there is an FID
struct DeviceDeliveryInfoView: View {
    @State private var info: DeviceInfo?

    var body: some View {
        Group {
            row("Delivery", value: info.map { $0.delivery == .device ? "Device" : "Firebase topics" })
            supportIdRow(info?.supportId)
            row("Firebase", value: info.map { $0.fid == nil ? "Not received yet" : "Ready" }) // The FID is never shown: it leads to the device ID
        }
        .onAppear {
            info = DeviceRegistrar.shared.info
        }
    }

    private func row(_ label: String, value: String?) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value ?? "")
                .foregroundColor(.gray)
        }
    }

    private func supportIdRow(_ value: String?) -> some View {
        row("Support ID", value: value ?? "Not registered")
            .contextMenu {
                if let value {
                    Button {
                        UIPasteboard.general.string = value
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                }
            }
    }
}

struct SettingsView_Previews: PreviewProvider {
    static var previews: some View {
        let store = Store.preview // Store.previewEmpty
        SettingsView()
            .environment(\.managedObjectContext, store.context)
            .environmentObject(store)
            .environmentObject(AppDelegate())
    }
}


// The sound preference lives in Core Data, which is shared with the notification
// service extension. Reading it through a fetch request keeps this view updated.
private struct NotificationSoundSettingView: View {
    @EnvironmentObject private var store: Store
    @FetchRequest(sortDescriptors: []) private var prefs: FetchedResults<Preference>

    private var selectedSound: String {
        guard let sound = prefs.first(where: { $0.key == Store.prefKeyNotificationSound })?.value,
              Store.notificationSounds.contains(sound) else {
            return Store.notificationSoundDefault
        }
        return sound
    }

    var body: some View {
        Picker("Notification sound", selection: Binding(
            get: { selectedSound },
            set: { store.saveNotificationSound($0) }
        )) {
            Text("System default").tag(Store.notificationSoundDefault)
            Text("Ping").tag(Store.notificationSoundPing)
            Text("Chime").tag(Store.notificationSoundChime)
        }
    }
}
