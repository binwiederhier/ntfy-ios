import Combine
import Foundation
import FirebaseMessaging

/// Manager to combine persisting a subscription to the data store and subscribing to Firebase.
/// This is to centralize the logic in one place. Once the app is on device delivery, subscribing no longer
/// touches FCM topics; the device registration carries the new state instead.
struct SubscriptionManager {
    private let tag = "SubscriptionManager"
    var store: Store
    var pollErrors: PollErrors = .shared
    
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
            pollErrors.set(nil, for: subscription.urlString())
            store.delete(subscription: subscription)
            DeviceRegistrar.shared.stateChanged()
        }
    }
    
    func poll(_ subscription: Subscription) {
        poll(subscription) { _ in }
    }
    
    /// Polls and returns once every poll has finished and its result is recorded, so pull to refresh
    /// keeps its spinner until there is something to show.
    @MainActor
    func refresh(_ subscriptions: [Subscription]) async {
        await withCheckedContinuation { continuation in
            let group = DispatchGroup()
            for subscription in subscriptions {
                group.enter()
                poll(subscription) { _ in group.leave() }
            }
            // On the main queue, after the blocks that poll() queued there to record each result
            group.notify(queue: .main) {
                continuation.resume()
            }
        }
    }
    
    func poll(_ subscription: Subscription, completionHandler: @escaping ([Message]) -> Void) {
        // This is a bit of a hack but it prevents us from polling dead subscriptions
        if (subscription.baseUrl == nil) {
            Log.d(tag, "Attempting to poll dead subscription failed")
            completionHandler([])
            return
        }
        
        let user = store.getUser(baseUrl: subscription.baseUrl!)?.toBasicUser()
        let subscriptionUrl = subscription.urlString()
        Log.d(tag, "Polling from \(subscriptionUrl) with user \(user?.username ?? "anonymous")")
        ApiService.shared.poll(subscription: subscription, user: user) { messages, error in
            // Background polls record their result too, so the list shows a failure nobody pulled to refresh for
            DispatchQueue.main.async {
                pollErrors.set(error, for: subscriptionUrl)
            }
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

/// Why the last poll of each subscription failed and when, so the list views can show it. A newer
/// failure replaces it and the next successful poll clears it. Kept in memory only: the list polls
/// every subscription when it first appears after launch, so a stored error would start out stale.
/// Returning to the foreground does not poll, which is why the time is kept: an old failure can
/// then read as old.
final class PollErrors: ObservableObject {
    static let shared = PollErrors()

    /// One failed poll.
    struct Failure {
        let error: Error
        /// When the poll failed. A Date is an absolute instant, so it does not depend on the time zone.
        let date: Date
    }

    /// Keyed by subscription URL. Only changed on the main queue, since views observe it.
    @Published private(set) var failures: [String: Failure] = [:]

    func failure(for subscription: Subscription) -> Failure? {
        failures[subscription.urlString()]
    }

    func error(for subscription: Subscription) -> Error? {
        failure(for: subscription)?.error
    }

    /// Records the result of a poll that finished at `date`: an error replaces any earlier one,
    /// nil (success) clears it.
    func set(_ error: Error?, for subscriptionUrl: String, at date: Date = Date()) {
        failures[subscriptionUrl] = error.map { Failure(error: $0, date: date) }
    }

    /// One line for the user. A rejected user gets its own text, since that is the failure people
    /// can fix themselves. Anything else uses the system's description, which already says whether
    /// the server could not be found, refused the connection, timed out or failed the TLS handshake.
    static func message(for error: Error) -> String {
        if (error as? URLError)?.code == .userAuthenticationRequired {
            return "Access denied. Check the user for this server in Settings."
        }
        return error.localizedDescription
    }

    /// How long ago a poll failed, e.g. "3 hr. ago" or "now", so an old error reads as old. Takes
    /// `now` and `locale` so tests can pin them; the views pass the time they draw at. A failure
    /// time ahead of `now` (the clock moved back) reads as "now" rather than "in 2 min.".
    static func age(of date: Date, relativeTo now: Date = Date(), locale: Locale = .current) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        formatter.dateTimeStyle = .named
        formatter.locale = locale
        return formatter.localizedString(for: min(date, now), relativeTo: now)
    }

    /// The line the views show: the message and how old it is, e.g.
    /// "Couldn't connect to the server · 3 hr. ago".
    static func summary(of failure: Failure, relativeTo now: Date = Date(), locale: Locale = .current) -> String {
        "\(message(for: failure.error)) · \(age(of: failure.date, relativeTo: now, locale: locale))"
    }
}
