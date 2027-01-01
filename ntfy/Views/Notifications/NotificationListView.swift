import SwiftUI
import UniformTypeIdentifiers
import UIKit

enum ActiveAlert {
    case clear, unsubscribe, selected
}


struct NotificationListView: View {
    private let tag = "NotificationListView"
    
    @EnvironmentObject private var delegate: AppDelegate
    @EnvironmentObject private var store: Store
    
    @ObservedObject var subscription: Subscription
    @ObservedObject var notificationsModel: NotificationsObservable
    @ObservedObject private var pollErrors = PollErrors.shared
    
    @State private var editMode = EditMode.inactive
    @State private var selection = Set<Notification>()
    
    @State private var showAlert = false
    @State private var activeAlert: ActiveAlert = .clear
    @State private var showCopiedConfirmation = false
    @State private var showingRenameSheet = false
    @State private var newDisplayName = ""
    @State private var showingCriticalAlertsDenied = false
    @State private var testNotificationError: String?
    
    private var subscriptionManager: SubscriptionManager {
        return SubscriptionManager(store: store)
    }
    
    init(subscription: Subscription) {
        self.subscription = subscription
        self.notificationsModel = NotificationsObservable(subscriptionID: subscription.objectID)
    }

    var body: some View {
        notificationList
            .refreshable {
                await subscriptionManager.refresh([subscription])
            }
            .safeAreaInset(edge: .top) {
                pollErrorBanner
            }
    }

    @ViewBuilder
    private var pollErrorBanner: some View {
        if let failure = pollErrors.failure(for: subscription) {
            PollErrorLabel(failure: failure)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemBackground))
        }
    }
    
    private var notificationList: some View {
        Group {
            if editMode == .active {
                List(selection: $selection) {
                    notificationRows
                }
            } else {
                List {
                    notificationRows
                }
            }
        }
        .listStyle(PlainListStyle())
        .navigationBarTitleDisplayMode(.inline)
        .environment(\.editMode, self.$editMode)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text(subscription.displayName())
                    .font(.headline)
                    .lineLimit(1)
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                if (self.editMode == .active) {
                    editButton
                } else {
                    Menu {
                        if notificationsModel.notifications.count > 0 {
                            editButton
                        }
                        Button("Rename") {
                            self.newDisplayName = subscription.displayName()
                            self.showingRenameSheet = true
                        }
                        criticalAlertsMenu
                        Button("Send test notification") {
                            self.sendTestNotification()
                        }
                        if notificationsModel.notifications.count > 0 {
                            Button("Clear all notifications") {
                                self.showAlert = true
                                self.activeAlert = .clear
                            }
                        }
                        Button("Unsubscribe") {
                            self.showAlert = true
                            self.activeAlert = .unsubscribe
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .padding([.leading], 40)
                    }
                }
            }
            ToolbarItem(placement: .navigationBarLeading) {
                if (self.editMode == .active) {
                    Button(action: {
                        self.showAlert = true
                        self.activeAlert = .selected
                    }) {
                        Text("Delete")
                            .foregroundColor(.red)
                    }
                }
            }
        }
        .alert(isPresented: $showAlert) {
            switch activeAlert {
            case .clear:
                return Alert(
                    title: Text("Clear notifications"),
                    message: Text("Do you really want to delete all of the notifications in this topic?"),
                    primaryButton: .destructive(
                        Text("Permanently delete"),
                        action: deleteAll
                    ),
                    secondaryButton: .cancel())
            case .unsubscribe:
                return Alert(
                    title: Text("Unsubscribe"),
                    message: Text("Do you really want to unsubscribe from this topic and delete all of the notifications you received?"),
                    primaryButton: .destructive(
                        Text("Unsubscribe"),
                        action: unsubscribe
                    ),
                    secondaryButton: .cancel())
            case .selected:
                return Alert(
                    title: Text("Delete"),
                    message: Text("Do you really want to delete these selected notifications?"),
                    primaryButton: .destructive(
                        Text("Delete"),
                        action: deleteSelected
                    ),
                    secondaryButton: .cancel())
            }
        }
        .overlay(Group {
            if notificationsModel.notifications.count == 0 {
                VStack {
                    Text("You haven't received any notifications for this topic yet.")
                        .font(.title2)
                        .foregroundColor(.gray)
                        .multilineTextAlignment(.center)
                        .padding(.bottom)
                    
                    Text("To send notifications to this topic, simply PUT or POST to the topic URL.\n\nExample:\n`$ curl -d \"hi\" ntfy.sh/\(subscription.topicName())`\n\nDetailed instructions are available on [ntfy.sh](https://ntfy.sh) and [in the docs](https://ntfy.sh/docs).")
                        .foregroundColor(.gray)
                }
                .padding(40)
            }
        })
        .overlay(Group {
            if showCopiedConfirmation {
                Text("Copied to Clipboard")
                    .font(.body)
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.accentColor.cornerRadius(20))
                    .shadow(radius: 5)
                    .padding(.bottom, 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        })
        .onAppear {
            cancelSubscriptionNotifications()
        }
        .sheet(isPresented: $showingRenameSheet) {
            NavigationView {
                Form {
                    Section(
                        header: Text("Display name"),
                        footer: Text("Clear the name to show the default topic URL.")
                    ) {
                        ClearableTextField(
                            placeholder: subscription.defaultDisplayName(),
                            text: $newDisplayName
                        )
                    }
                }
                .navigationTitle("Rename")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("Cancel") {
                            showingRenameSheet = false
                        }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("Save") {
                            store.updateSubscription(subscription: subscription, displayName: newDisplayName)
                            showingRenameSheet = false
                        }
                    }
                }
            }
        }
        .alert("Enable Critical Alerts", isPresented: $showingCriticalAlertsDenied) {
            Button("Open Notification Settings") {
                delegate.openNotificationSettings()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Critical alerts were not allowed. You can enable them in the iOS notification settings for ntfy.")
        }
        .alert("Test notification not sent", isPresented: Binding(
            get: { testNotificationError != nil },
            set: { if !$0 { testNotificationError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(testNotificationError ?? "")
        }
        .onDisappear {
            if delegate.selectedBaseUrl == subscription.urlString() {
                delegate.selectedBaseUrl = nil
            }
        }
    }
    
    private var criticalAlertsMenu: some View {
        Menu("Critical alerts (max priority)") {
            Picker("Critical alerts (max priority)", selection: Binding(
                get: { subscription.criticalAlertsSetting },
                set: setCriticalAlerts
            )) {
                Text("Use global (\(store.getCriticalAlertsEnabled() ? "On" : "Off"))")
                    .tag(CriticalAlertsSetting.useGlobal)
                Text("On").tag(CriticalAlertsSetting.on)
                Text("Off").tag(CriticalAlertsSetting.off)
            }
        }
    }

    private func setCriticalAlerts(_ setting: CriticalAlertsSetting) {
        guard setting == .on else {
            store.updateSubscription(subscription: subscription, criticalAlerts: setting)
            return
        }
        delegate.requestCriticalAlertsAuthorization { isAuthorized in
            if isAuthorized {
                store.updateSubscription(subscription: subscription, criticalAlerts: .on)
            } else {
                showingCriticalAlertsDenied = true
            }
        }
    }

    @ViewBuilder
    private var notificationRows: some View {
        ForEach(notificationsModel.notifications, id: \.self) { notification in
            NotificationRowView(
                notification: notification,
                onCopyMessage: showCopyConfirmation
            )
        }
    }
    
    private var editButton: some View {
        if editMode == .inactive {
            return Button(action: {
                self.editMode = .active
                self.selection = Set<Notification>()
            }) {
                Text("Select messages")
            }
        } else {
            return Button(action: {
                self.editMode = .inactive
                self.selection = Set<Notification>()
            }) {
                Text("Done")
            }
        }
    }
    
    private func sendTestNotification() {
        guard let baseUrl = subscription.baseUrl else {
            Log.w(tag, "Cannot send test notification: subscription base URL is missing")
            return
        }

        let possibleTags: Array<String> = ["warning", "skull", "success", "triangular_flag_on_post", "de", "us", "dog", "cat", "rotating_light", "bike", "backup", "rsync", "this-s-a-tag", "ios"]
        let priority = Int.random(in: 1..<6)
        let tags = Array(possibleTags.shuffled().prefix(Int.random(in: 0..<4)))

        let user = store.getUser(baseUrl: baseUrl)?.toBasicUser()
        ApiService.shared.publish(
            subscription: subscription,
            user: user,
            message: "This is a test notification from the ntfy iOS app. It has a priority of \(priority). If you send another one, it may look different.",
            title: "Test: You can set a title if you like",
            priority: priority,
            tags: tags
        ) { error in
            DispatchQueue.main.async {
                if let error {
                    testNotificationError = error.localizedDescription
                } else {
                    subscriptionManager.poll(subscription)
                }
            }
        }
    }
    
    private func unsubscribe() {
        subscriptionManager.unsubscribe(subscription)
        delegate.selectedBaseUrl = nil
    }
    
    private func deleteAll() {
        store.delete(allNotificationsFor: subscription)
    }
    
    private func deleteSelected() {
        store.delete(notifications: selection)
        selection = Set<Notification>()
        editMode = .inactive
    }
    
    private func cancelSubscriptionNotifications() {
        let notificationCenter = UNUserNotificationCenter.current()
        notificationCenter.getDeliveredNotifications { notifications in
            let ids = notifications
                .filter { notification in
                    let userInfo = notification.request.content.userInfo
                    if let baseUrl = userInfo["base_url"] as? String, let topic = userInfo["topic"] as? String {
                        return baseUrl == subscription.baseUrl && topic == subscription.topic
                    }
                    return false
                }
                .map { notification in
                    notification.request.identifier
                }
            if !ids.isEmpty {
                Log.d(tag, "Cancelling \(ids.count) notification(s) from notification center")
                notificationCenter.removeDeliveredNotifications(withIdentifiers: ids)
            }
        }
    }
    
    private func showCopyConfirmation() {
        withAnimation(.easeInOut(duration: 0.25)) {
            showCopiedConfirmation = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation(.easeInOut(duration: 0.25)) {
                showCopiedConfirmation = false
            }
        }
    }
    
}

// SwiftUI's TextField has no clear button, so this mirrors UITextField's .whileEditing one
private struct ClearableTextField: View {
    let placeholder: String
    @Binding var text: String
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack {
            TextField(placeholder, text: $text)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .focused($isFocused)
            if isFocused && !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(Color(.tertiaryLabel))
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Clear text")
            }
        }
    }
}

struct NotificationListView_Previews: PreviewProvider {
    static var previews: some View {
        let store = Store.preview
        Group {
            let subscriptionWithNotifications = store.makeSubscription(store.context, "stats", Store.sampleMessages["stats"]!)
            let subscriptionWithoutNotifications = store.makeSubscription(store.context, "announcements", Store.sampleMessages["announcements"]!)
            NotificationListView(subscription: subscriptionWithNotifications)
                .environment(\.managedObjectContext, store.context)
                .environmentObject(store)
            NotificationListView(subscription: subscriptionWithoutNotifications)
                .environment(\.managedObjectContext, store.context)
                .environmentObject(store)
        }
    }
}
