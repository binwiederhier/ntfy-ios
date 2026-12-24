import Foundation
import FirebaseMessaging

/// Manager to combine persisting a subscription to the data store and subscribing to Firebase.
/// This is to centralize the logic in one place. Once the app is on device delivery, subscribing no longer
/// touches FCM topics; the device registration carries the new state instead.
struct SubscriptionManager {
    private let tag = "SubscriptionManager"
    var store: Store
    
    func subscribe(baseUrl: String, topic: String) {
        let normalizedBaseUrl = normalizeBaseUrl(baseUrl)
        let firebaseTopicName = firebaseTopic(baseUrl: normalizedBaseUrl, topic: topic)
        Log.d(tag, "Subscribing to \(topicUrl(baseUrl: normalizedBaseUrl, topic: topic))")
        if DeviceRegistrar.shared.usesFcmTopics {
            Messaging.messaging().subscribe(toTopic: firebaseTopicName) { error in
                if let error {
                    Log.e(tag, "Firebase subscribe failed for \(firebaseTopicName)", error)
                } else {
                    Log.d(tag, "Firebase subscribe succeeded for \(firebaseTopicName)")
                }
            }
        }
        let subscription = store.saveSubscription(baseUrl: normalizedBaseUrl, topic: topic)
        DeviceRegistrar.shared.stateChanged()
        // subscribe() runs on a background queue; a Subscription can only be read on its context's (main) queue.
        store.context.perform { poll(subscription) }
    }
    
    func unsubscribe(_ subscription: Subscription) {
        Log.d(tag, "Unsubscribing from \(subscription.urlString())")
        DispatchQueue.main.async {
            // Unsubscribe from the FCM topic even on device delivery: if leaving all FCM topics failed earlier,
            // the retry on launch only sees the remaining subscriptions and would leave this one behind.
            if let baseUrl = subscription.baseUrl, let topic = subscription.topic {
                let firebaseTopicName = firebaseTopic(baseUrl: baseUrl, topic: topic)
                Messaging.messaging().unsubscribe(fromTopic: firebaseTopicName) { error in
                    if let error {
                        Log.e(tag, "Firebase unsubscribe failed for \(firebaseTopicName)", error)
                    } else {
                        Log.d(tag, "Firebase unsubscribe succeeded for \(firebaseTopicName)")
                    }
                }
            }
            store.delete(subscription: subscription)
            DeviceRegistrar.shared.stateChanged()
        }
    }
    
    func poll(_ subscription: Subscription) {
        poll(subscription) { _ in }
    }
    
    func poll(_ subscription: Subscription, completionHandler: @escaping ([Message]) -> Void) {
        // This is a bit of a hack but it prevents us from polling dead subscriptions
        if (subscription.baseUrl == nil) {
            Log.d(tag, "Attempting to poll dead subscription failed")
            completionHandler([])
            return
        }
        
        let user = store.getUser(baseUrl: subscription.baseUrl!)?.toBasicUser()
        Log.d(tag, "Polling from \(subscription.urlString()) with user \(user?.username ?? "anonymous")")
        ApiService.shared.poll(subscription: subscription, user: user) { messages, error in
            guard let messages = messages else {
                Log.e(tag, "Polling failed", error)
                completionHandler([])
                return
            }
            // A push may have stored some of these already (pushes don't move the poll cursor), so only
            // the newly stored ones are handed on to be shown.
            let newMessages = store.save(polledMessages: messages, withSubscription: subscription)
            Log.d(tag, "Polling success, \(messages.count) message(s), \(newMessages.count) new", newMessages)
            completionHandler(newMessages)
        }
    }
}
