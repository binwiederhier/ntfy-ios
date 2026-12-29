import Foundation

/// FCM messages that arrived in the last 72 hours, by the path Firebase used. Sent with the device registration so the
/// server can see whether device delivery works (ntfy#2394). Temporary: the server drops the columns after a release.
struct DeviceReceivedCounts: Codable, Equatable {
    var topic = 0
    var device = 0
}

/// One count per hour for 72 hours, kept in the shared defaults: the notification extension counts the alert pushes,
/// the app the silent ones. The two processes can overwrite each other's update, so the counts are approximate.
final class ReceivedCounter {
    static let shared = ReceivedCounter(defaults: UserDefaults(suiteName: Store.appGroup) ?? .standard)

    static let windowHours = 72
    private static let countsKey = "receivedCounts"
    private static let pathKey = "receivedPath"

    private let tag = "ReceivedCounter"
    private let defaults: UserDefaults
    private let lock = NSLock()

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// The delivery the app is on, which the extension can't see itself. It decides which count an arrival goes to, so
    /// a message that was already on its way when the app switched can land in the other count.
    var currentPath: FcmDelivery {
        get {
            defaults.string(forKey: ReceivedCounter.pathKey).flatMap(FcmDelivery.init(rawValue:)) ?? .topic
        }
        set {
            defaults.set(newValue.rawValue, forKey: ReceivedCounter.pathKey)
        }
    }

    func recordArrival(at date: Date = Date()) {
        record(currentPath, at: date)
    }

    func record(_ path: FcmDelivery, at date: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        let hour = ReceivedCounter.hour(of: date)
        var buckets = load(keeping: hour)
        var counts = buckets[String(hour)] ?? DeviceReceivedCounts()
        switch path {
        case .topic:
            counts.topic += 1
        case .device:
            counts.device += 1
        }
        buckets[String(hour)] = counts
        save(buckets)
    }

    func sums(now: Date = Date()) -> DeviceReceivedCounts {
        lock.lock()
        defer { lock.unlock() }
        return load(keeping: ReceivedCounter.hour(of: now)).values.reduce(into: DeviceReceivedCounts()) { total, counts in
            total.topic += counts.topic
            total.device += counts.device
        }
    }

    private static func hour(of date: Date) -> Int {
        Int(date.timeIntervalSince1970 / 3600)
    }

    /// The buckets of the 72 hours up to and including `hour`
    private func load(keeping hour: Int) -> [String: DeviceReceivedCounts] {
        guard let data = defaults.data(forKey: ReceivedCounter.countsKey),
              let buckets = try? JSONDecoder().decode([String: DeviceReceivedCounts].self, from: data) else {
            return [:]
        }
        return buckets.filter { key, _ in
            guard let bucketHour = Int(key) else { return false }
            return bucketHour > hour - ReceivedCounter.windowHours && bucketHour <= hour
        }
    }

    private func save(_ buckets: [String: DeviceReceivedCounts]) {
        guard let data = try? JSONEncoder().encode(buckets) else {
            Log.w(tag, "Cannot encode received counts")
            return
        }
        defaults.set(data, forKey: ReceivedCounter.countsKey)
    }
}
