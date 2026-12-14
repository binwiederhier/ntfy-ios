import Foundation
import FirebaseMessaging

/// Manager to combine persisting a subscription to the data store and subscribing to Firebase.
/// This is to centralize the logic in one place.
struct SubscriptionManager {
    private let tag = "SubscriptionManager"
    var store: Store
    
    func subscribe(baseUrl: String, topic: String) {
        let normalizedBaseUrl = normalizeBaseUrl(baseUrl)
        let firebaseTopicName = firebaseTopic(baseUrl: normalizedBaseUrl, topic: topic)
        Log.d(tag, "Subscribing to \(topicUrl(baseUrl: normalizedBaseUrl, topic: topic))")
        Messaging.messaging().subscribe(toTopic: firebaseTopicName) { error in
            if let error {
                Log.e(tag, "Firebase subscribe failed for \(firebaseTopicName)", error)
            } else {
                Log.d(tag, "Firebase subscribe succeeded for \(firebaseTopicName)")
            }
        }
        let subscription = store.saveSubscription(baseUrl: normalizedBaseUrl, topic: topic)
        // subscribe() runs on a background queue; a Subscription can only be read on its context's (main) queue.
        store.context.perform { poll(subscription) }
        refreshUpstreamTopicKey(baseUrl: normalizedBaseUrl)
    }

    /// Fetches the upstream topic key of a server and, if it changed, moves all subscriptions of that
    /// server from the old Firebase topic to the new one. Servers with the same base URL and topic share
    /// the upstream topic unless they set upstream-topic-key (see ntfy#2275).
    func refreshUpstreamTopicKey(baseUrl: String) {
        let normalizedBaseUrl = normalizeBaseUrl(baseUrl)
        if normalizedBaseUrl == normalizeBaseUrl(Config.appBaseUrl) {
            return
        }
        let user = store.getBasicUser(baseUrl: normalizedBaseUrl)
        ApiService.shared.fetchUpstreamTopicKey(baseUrl: normalizedBaseUrl, user: user) { key, error in
            guard let key else {
                Log.w(tag, "Cannot fetch upstream topic key of \(normalizedBaseUrl), keeping the cached one", error)
                return
            }
            let oldKey = Store.getUpstreamTopicKey(baseUrl: normalizedBaseUrl) ?? ""
            if key == oldKey {
                return
            }
            Log.d(tag, "Upstream topic key of \(normalizedBaseUrl) changed, moving its Firebase topics")
            Store.saveUpstreamTopicKey(baseUrl: normalizedBaseUrl, key: key)
            store.context.perform {
                let topics = (store.getSubscriptions() ?? [])
                    .filter { $0.baseUrl.map(normalizeBaseUrl) == normalizedBaseUrl }
                    .compactMap { $0.topic }
                for topic in topics {
                    let oldTopicName = firebaseTopic(baseUrl: normalizedBaseUrl, topic: topic, key: oldKey)
                    let newTopicName = firebaseTopic(baseUrl: normalizedBaseUrl, topic: topic, key: key)
                    Messaging.messaging().unsubscribe(fromTopic: oldTopicName) { error in
                        if let error {
                            Log.e(tag, "Firebase unsubscribe failed for \(oldTopicName)", error)
                        }
                    }
                    Messaging.messaging().subscribe(toTopic: newTopicName) { error in
                        if let error {
                            Log.e(tag, "Firebase subscribe failed for \(newTopicName)", error)
                        } else {
                            Log.d(tag, "Firebase subscribe succeeded for \(newTopicName)")
                        }
                    }
                }
            }
        }
    }
    
    func unsubscribe(_ subscription: Subscription) {
        Log.d(tag, "Unsubscribing from \(subscription.urlString())")
        DispatchQueue.main.async {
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
            Log.d(tag, "Polling success, \(messages.count) new message(s)", messages)
            if !messages.isEmpty {
                store.save(notificationsFromMessages: messages, withSubscription: subscription)
            }
            completionHandler(messages)
        }
    }
}
