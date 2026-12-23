import Foundation
import Testing
@testable import ntfy

/// The app against a local ntfy server, run by scripts/integration/run.sh (see docs/dev/testing.md). The app is built
/// with APP_BASE_URL pointing at the server, and NTFY_INTEGRATION names the scenario the server was started for.
/// Without it, every test here is skipped.
private let scenario = ProcessInfo.processInfo.environment["NTFY_INTEGRATION"] ?? ""

@MainActor
@Suite(.serialized)
struct DeviceDeliveryIntegrationTests {
    private let store = Store(inMemory: true)
    private let client = RecordingClient()
    private let fcm = RecordingTopicClient()
    /// The rollout scenarios are one phone's life across app launches, so they keep the id and state between runs
    private let rolloutIdStore = KeychainDeviceIdStore(service: "io.heckel.ntfy.integration")

    private func registrar(suite: String, idStore: DeviceIdStore = MemoryIdStore()) throws -> DeviceRegistrar {
        let defaults = try #require(UserDefaults(suiteName: suite))
        return DeviceRegistrar(store: store, defaults: defaults, idStore: idStore, client: client, fcm: fcm)
    }

    /// The rollout's state crosses launches in a file: xcodebuild reinstalls the app before each launch, and the new
    /// container can miss a UserDefaults write that cfprefsd hasn't saved yet
    private func handOff(suite: String) throws {
        let domain = UserDefaults(suiteName: suite)?.persistentDomain(forName: suite) ?? [:]
        try PropertyListSerialization.data(fromPropertyList: domain, format: .binary, options: 0).write(to: try handOffFile())
    }

    private func pickUp(suite: String) throws {
        let data = try Data(contentsOf: try handOffFile())
        let domain = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        UserDefaults(suiteName: suite)?.setPersistentDomain(domain, forName: suite)
    }

    private func handOffFile() throws -> URL {
        URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["NTFY_INTEGRATION_STATE"]))
    }

    /// Runs main-queue work until the condition holds; the deadline only bounds real HTTP calls to the server
    private func waitUntil(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        let deadline = Date().addingTimeInterval(30)
        while !condition() && Date() < deadline {
            await mainQueueHop()
        }
        #expect(condition(), "Never happened", sourceLocation: sourceLocation)
    }

    /// Runs all queued main-queue work, to check that nothing more happens
    private func settle() async {
        for _ in 0..<100 {
            await mainQueueHop()
        }
    }

    private func mainQueueHop() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func publish(topic: String, message: String) async throws -> String {
        var request = URLRequest(url: try #require(URL(string: topicUrl(baseUrl: Config.appBaseUrl, topic: topic))))
        request.httpMethod = "POST"
        request.httpBody = Data(message.utf8)
        let (data, _) = try await URLSession.shared.data(for: request)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try #require(json["id"] as? String)
    }

    private func poll(_ subscription: Subscription) async throws -> [Message] {
        try await withCheckedThrowingContinuation { continuation in
            ApiService.shared.poll(subscription: subscription, user: nil) { messages, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: messages ?? [])
                }
            }
        }
    }

    /// Server wants topic (default): the app registers, stays on FCM topics, and the server stores delivery=topic
    @Test(.enabled(if: scenario == "topic"))
    func topicServerKeepsTheAppOnTopics() async throws {
        _ = store.saveSubscription(baseUrl: Config.appBaseUrl, topic: "it-topic")
        let registrar = try registrar(suite: "Integration.topic.\(UUID().uuidString)")

        registrar.fidReceived("fidTopic")
        await waitUntil { client.outcomes.count == 1 && fcm.subscribed.contains("it-topic") }
        await settle()

        #expect(client.requests.map(\.delivery) == [.topic])
        #expect(client.requests.first?.topics.map(\.topic) == ["it-topic"])
        #expect(client.responses.map(\.requestedDelivery) == [.topic])
        #expect(client.responses.first?.id?.hasPrefix("d_") == true)
        #expect(registrar.usesFcmTopics)
        #expect(fcm.subscribed.contains("it-topic"))
        #expect(fcm.unsubscribed.isEmpty)
    }

    /// Server wants device: the app reports device first, then leaves its FCM topics. A publish after that
    /// goes to the device (run.sh checks the server log for the device send).
    @Test(.enabled(if: scenario == "device"))
    func deviceServerSwitchesTheAppAfterReporting() async throws {
        _ = store.saveSubscription(baseUrl: Config.appBaseUrl, topic: "it-device")
        let registrar = try registrar(suite: "Integration.device.\(UUID().uuidString)")

        registrar.fidReceived("fidDevice")
        await waitUntil { !registrar.usesFcmTopics }
        await settle()

        #expect(client.requests.map(\.delivery) == [.topic, .device])
        #expect(client.responses.map(\.requestedDelivery) == [.device, .device])
        #expect(Set(client.responses.map(\.id)).count == 1)
        #expect(fcm.unsubscribed.contains("it-device"))
        #expect(fcm.unsubscribed.contains(DeviceRegistrar.pollTopic))
        #expect(!registrar.usesFcmTopics)

        _ = try await publish(topic: "it-device", message: "device send")
    }

    /// Gradual rollout: the first registration is on a topic server, then run.sh sets requested_delivery to device
    /// in the server's database, and the next (forced) registration switches the app.
    @Test(.enabled(if: scenario == "rollout-1"))
    func rolloutStartsOnTopic() async throws {
        rolloutIdStore.save(nil) // A fresh phone, even after an earlier run
        UserDefaults(suiteName: "Integration.rollout")?.removePersistentDomain(forName: "Integration.rollout")
        _ = store.saveSubscription(baseUrl: Config.appBaseUrl, topic: "it-rollout")
        let registrar = try registrar(suite: "Integration.rollout", idStore: rolloutIdStore)
        registrar.fidReceived("fidRollout")
        await waitUntil { client.outcomes.count == 1 && fcm.subscribed.contains("it-rollout") }
        await settle()

        #expect(client.requests.map(\.delivery) == [.topic])
        #expect(registrar.usesFcmTopics)
        try handOff(suite: "Integration.rollout")
    }

    @Test(.enabled(if: scenario == "rollout-2"))
    func rolloutFlipSwitchesToDevice() async throws {
        try pickUp(suite: "Integration.rollout")
        _ = store.saveSubscription(baseUrl: Config.appBaseUrl, topic: "it-rollout")
        let idStore = rolloutIdStore
        let registrar = try registrar(suite: "Integration.rollout", idStore: idStore)
        #expect(registrar.usesFcmTopics)

        registrar.fidReceived("fidRollout") // Every launch; unchanged state within 3h, so nothing is sent
        await settle()
        #expect(client.requests.isEmpty)
        registrar.settingsChanged() // Stands in for the 3h refresh, which also forces a registration
        await waitUntil { !registrar.usesFcmTopics }
        await settle()

        #expect(client.requests.first?.id == (try idStore.load()))
        #expect(client.requests.map(\.delivery) == [.topic, .device])
        #expect(!registrar.usesFcmTopics)

        _ = try await publish(topic: "it-rollout", message: "rollout send")
        try handOff(suite: "Integration.rollout")
    }

    /// The server rolls the device back: the app subscribes its FCM topics again, then reports topic
    @Test(.enabled(if: scenario == "rollout-3"))
    func rollbackSwitchesTheAppBackToTopics() async throws {
        try pickUp(suite: "Integration.rollout")
        _ = store.saveSubscription(baseUrl: Config.appBaseUrl, topic: "it-rollout")
        let registrar = try registrar(suite: "Integration.rollout", idStore: rolloutIdStore)
        #expect(!registrar.usesFcmTopics)

        registrar.fidReceived("fidRollout")
        registrar.settingsChanged()
        await waitUntil { registrar.usesFcmTopics && client.outcomes.count == 2 }
        await settle()

        #expect(client.requests.map(\.delivery) == [.device, .topic])
        #expect(fcm.subscribed.contains("it-rollout"))
        #expect(fcm.subscribed.contains(DeviceRegistrar.pollTopic))
        try handOff(suite: "Integration.rollout")
    }

    /// The server lost the row (deleted, or a restored database): the app's next registration makes a new one, and
    /// the app keeps the id it gets back
    @Test(.enabled(if: scenario == "rollout-4"))
    func lostRowIsRegisteredAgain() async throws {
        try pickUp(suite: "Integration.rollout")
        _ = store.saveSubscription(baseUrl: Config.appBaseUrl, topic: "it-rollout")
        let registrar = try registrar(suite: "Integration.rollout", idStore: rolloutIdStore)
        let oldId = try rolloutIdStore.load()

        registrar.fidReceived("fidRollout")
        registrar.settingsChanged()
        await waitUntil { client.outcomes.count == 1 }
        await settle()

        let response = try #require(client.responses.first)
        #expect(client.requests.first?.id == oldId)
        #expect(response.id != nil)
        #expect(try rolloutIdStore.load() == response.id)
        #expect(registrar.usesFcmTopics)
        try handOff(suite: "Integration.rollout")
    }

    /// The last subscription is removed: the app deletes its registration and forgets the id
    @Test(.enabled(if: scenario == "rollout-5"))
    func removingTheLastSubscriptionDeletesTheRegistration() async throws {
        try pickUp(suite: "Integration.rollout")
        let subscription = store.saveSubscription(baseUrl: Config.appBaseUrl, topic: "it-rollout")
        let registrar = try registrar(suite: "Integration.rollout", idStore: rolloutIdStore)
        let id = try #require(try rolloutIdStore.load())
        registrar.fidReceived("fidRollout")
        await settle()

        store.delete(subscription: subscription)
        registrar.stateChanged()
        await waitUntil { !client.deleted.isEmpty && (try? rolloutIdStore.load()) == nil }

        #expect(client.deleted == [id])
        rolloutIdStore.save(nil)
        UserDefaults(suiteName: "Integration.rollout")?.removePersistentDomain(forName: "Integration.rollout")
    }

    /// On device delivery, a new subscription is registered with the server and not subscribed in FCM
    @Test(.enabled(if: scenario == "added"))
    func subscriptionAddedOnDeviceIsRegistered() async throws {
        _ = store.saveSubscription(baseUrl: Config.appBaseUrl, topic: "it-added-1")
        let registrar = try registrar(suite: "Integration.added.\(UUID().uuidString)")
        registrar.fidReceived("fidAdded")
        await waitUntil { !registrar.usesFcmTopics }

        _ = store.saveSubscription(baseUrl: Config.appBaseUrl, topic: "it-added-2")
        registrar.stateChanged()
        await waitUntil { client.requests.last?.topics.count == 2 && client.outcomes.count == client.requests.count }
        await settle()

        #expect(client.requests.last?.delivery == .device)
        #expect(!fcm.subscribed.contains("it-added-2"))
    }

    /// Over the server's 100 topics per device (400, code 40070): permanent, so the app stays on FCM topics
    @Test(.enabled(if: scenario == "many"))
    func tooManyTopicsStaysOnTopics() async throws {
        for i in 0...100 {
            _ = store.saveSubscription(baseUrl: Config.appBaseUrl, topic: "it-many-\(i)")
        }
        let registrar = try registrar(suite: "Integration.many.\(UUID().uuidString)")

        registrar.fidReceived("fidMany")
        await waitUntil { client.outcomes.count == 1 }
        await settle()

        guard case .failed(let error) = try #require(client.outcomes.first) else {
            Issue.record("expected a failure, got \(String(describing: client.outcomes.first))")
            return
        }
        #expect(error.status == 400)
        #expect(error.code == 40070)
        #expect(DeviceRegistrar.isPermanent(error))
        #expect(registrar.usesFcmTopics)
        #expect(fcm.subscribed.contains("it-many-100"))
    }

    /// A topic the (anonymous) user can't read is rejected, and the rest of the registration still succeeds
    @Test(.enabled(if: scenario == "rejected"))
    func unreadableTopicIsRejected() async throws {
        _ = store.saveSubscription(baseUrl: Config.appBaseUrl, topic: "it-private")
        let registrar = try registrar(suite: "Integration.rejected.\(UUID().uuidString)")

        registrar.fidReceived("fidRejected")
        await waitUntil { client.outcomes.count == 1 }
        await settle()

        let response = try #require(client.responses.first)
        #expect(response.rejected.map(\.code) == [40301])
        #expect(response.id != nil)
        #expect(registrar.usesFcmTopics)
    }

    /// A truncated push carries truncated=1, and the NSE's fetch by id returns the full message from the server
    @Test(.enabled(if: scenario == "truncated"))
    func truncatedPushFetchesTheFullMessage() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["NTFY_INTEGRATION_PUSH"]).replacingOccurrences(of: ".json", with: "-truncated.json")
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any])
        let userInfo = try #require((json["apns"] as? [String: Any])?["payload"] as? [AnyHashable: Any])
        let cut = try #require(Message.from(userInfo: userInfo))
        #expect(Message.isTruncated(userInfo: userInfo))
        #expect((cut.message ?? "").count < String(repeating: "long body ", count: 400).count)

        let topic = "it-truncated-\(UUID().uuidString.prefix(8))"
        let body = String(repeating: "long body ", count: 400) + "end" // The server trims trailing whitespace
        let id = try await publish(topic: topic, message: body)
        let full: Message? = try await withCheckedThrowingContinuation { continuation in
            ApiService.shared.poll(baseUrl: Config.appBaseUrl, topic: topic, messageId: id, user: nil) { message, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: message)
                }
            }
        }
        #expect(full?.id == id)
        #expect(full?.message == body)
    }

    /// Released server without /v1/devices (v2.38.4 answers 400, code 40010): the app stays on topics, does
    /// not retry, and the experimental toggle falls back to topics too
    @Test(.enabled(if: scenario == "old"))
    func oldServerKeepsTopicsEvenWithTheToggle() async throws {
        _ = store.saveSubscription(baseUrl: Config.appBaseUrl, topic: "it-old")
        let suite = "Integration.old.\(UUID().uuidString)"
        let registrar = try registrar(suite: suite)

        registrar.fidReceived("fidOld")
        await waitUntil { client.outcomes.count == 1 }
        await settle()
        guard case .notFound = try #require(client.outcomes.first) else {
            Issue.record("expected notFound, got \(String(describing: client.outcomes.first))")
            return
        }
        #expect(registrar.usesFcmTopics)

        UserDefaults(suiteName: suite)?.set(true, forKey: DeviceRegistrar.prefKeyAlwaysDeviceDelivery)
        registrar.settingsChanged()
        await waitUntil { client.outcomes.count >= 2 }
        await settle()
        #expect(registrar.usesFcmTopics)
        #expect(fcm.unsubscribed.isEmpty)
        #expect(client.outcomes.count <= 3)
    }

    /// Poll, delete, publish, poll: the deleted message stays deleted, against a real server's since= cursor
    @Test(.enabled(if: scenario == "poll"))
    func deletedMessageStaysDeletedAcrossPolls() async throws {
        let topic = "it-poll-\(UUID().uuidString.prefix(8))"
        let subscription = store.saveSubscription(baseUrl: Config.appBaseUrl, topic: topic)
        let first = try await publish(topic: topic, message: "one")
        let second = try await publish(topic: topic, message: "two")

        _ = store.save(polledMessages: try await poll(subscription), withSubscription: subscription)
        #expect(subscription.lastNotificationId == second)

        let pushed = try await publish(topic: topic, message: "three, pushed")
        let pushedMessage = try #require(try await poll(subscription).first { $0.id == pushed })
        store.save(notificationFromMessage: pushedMessage, withSubscription: subscription)
        let row = try #require(subscription.notifications?.compactMap { $0 as? ntfy.Notification }.first { $0.id == pushed })
        store.delete(notification: row)

        _ = try await publish(topic: topic, message: "four")
        let saved = store.save(polledMessages: try await poll(subscription), withSubscription: subscription)

        let ids = Set(subscription.notifications?.compactMap { ($0 as? ntfy.Notification)?.id } ?? [])
        #expect(ids.contains(first) && ids.contains(second))
        #expect(!ids.contains(pushed))
        #expect(saved.map(\.message) == ["four"])
    }

    /// since=<id> also returns the messages of the cursor's second (the server's replay rule), so a deleted message
    /// published in the same second as the cursor comes back from a real server on every poll
    @Test(.enabled(if: scenario == "replay"))
    func deletedMessageInTheCursorsSecondStaysDeleted() async throws {
        let topic = "it-replay-\(UUID().uuidString.prefix(8))"
        let subscription = store.saveSubscription(baseUrl: Config.appBaseUrl, topic: topic)
        var a = "", b = ""
        var polled: [Message] = []
        for _ in 0..<5 { // Retry until both land in one second
            a = try await publish(topic: topic, message: "a")
            b = try await publish(topic: topic, message: "b")
            polled = try await poll(subscription)
            let times = polled.filter { $0.id == a || $0.id == b }.map(\.time)
            if times.count == 2 && times[0] == times[1] { break }
        }
        let pushed = try #require(polled.first { $0.id == a })
        store.save(notificationFromMessage: pushed, withSubscription: subscription)
        let row = try #require(subscription.notifications?.compactMap { $0 as? ntfy.Notification }.first { $0.id == a })
        store.delete(notification: row)

        _ = store.save(polledMessages: polled, withSubscription: subscription) // Cursor moves to b
        #expect(subscription.lastNotificationId == polled.last?.id)
        let replay = try await poll(subscription) // since=b: the server returns a again
        #expect(replay.contains { $0.id == a })
        let saved = store.save(polledMessages: replay, withSubscription: subscription)
        let again = store.save(polledMessages: try await poll(subscription), withSubscription: subscription)

        let ids = Set(subscription.notifications?.compactMap { ($0 as? ntfy.Notification)?.id } ?? [])
        #expect(!ids.contains(a))
        #expect(saved.isEmpty && again.isEmpty)
    }

    /// The iOS device push the server builds (build-server.sh dumps it from firebase.toDeviceMessage), as the NSE
    /// gets it in userInfo: title and body only in aps.alert
    @Test(.enabled(if: scenario == "payload"))
    func devicePushPayloadParses() throws {
        let path = try #require(ProcessInfo.processInfo.environment["NTFY_INTEGRATION_PUSH"])
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any])
        let apns = try #require(json["apns"] as? [String: Any])
        let userInfo = try #require(apns["payload"] as? [AnyHashable: Any])

        let message = try #require(Message.from(userInfo: userInfo))
        #expect(message.event == "message")
        #expect(message.title == "Hello title")
        #expect(message.message == "Hello body")
        #expect(message.priority == 4)
    }
}

private final class RecordingClient: DeviceRegistrationClient {
    var requests: [DeviceRegistrationRequest] = []
    var outcomes: [DeviceRegistrationOutcome] = []
    var deleted: [String] = []
    var responses: [DeviceRegistrationResponse] {
        outcomes.compactMap { if case .registered(let r) = $0 { return r } else { return nil } }
    }

    func registerDevice(_ registration: DeviceRegistrationRequest, user: BasicUser?, completionHandler: @escaping (DeviceRegistrationOutcome) -> Void) {
        requests.append(registration)
        ApiService.shared.registerDevice(registration, user: user) { outcome in
            DispatchQueue.main.async {
                self.outcomes.append(outcome)
                completionHandler(outcome)
            }
        }
    }

    func deleteDevice(id: String, user: BasicUser?, completionHandler: @escaping (DeviceRegistrationOutcome) -> Void) {
        ApiService.shared.deleteDevice(id: id, user: user) { outcome in
            DispatchQueue.main.async {
                self.deleted.append(id)
                completionHandler(outcome)
            }
        }
    }
}

private final class RecordingTopicClient: FcmTopicClient {
    var subscribed: [String] = []
    var unsubscribed: [String] = []

    func subscribe(toTopic topic: String, completion: @escaping (Error?) -> Void) {
        subscribed.append(topic)
        completion(nil)
    }

    func unsubscribe(fromTopic topic: String, completion: @escaping (Error?) -> Void) {
        unsubscribed.append(topic)
        completion(nil)
    }
}

private final class MemoryIdStore: DeviceIdStore {
    var id: String?
    func load() throws -> String? { id }
    func save(_ id: String?) { self.id = id }
}
