import Foundation
import Testing
@testable import ntfy

struct ReceivedCounterTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func counter() throws -> (ReceivedCounter, () -> Void) {
        let suite = "ReceivedCounterTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        return (ReceivedCounter(defaults: defaults), { defaults.removePersistentDomain(forName: suite) })
    }

    @Test func countsArrivalsByPath() throws {
        let (counter, cleanup) = try counter()
        defer { cleanup() }
        counter.record(.topic, at: t0)
        counter.record(.topic, at: t0)
        counter.record(.device, at: t0)
        #expect(counter.sums(now: t0) == DeviceReceivedCounts(topic: 2, device: 1))
    }

    @Test func startsAtZero() throws {
        let (counter, cleanup) = try counter()
        defer { cleanup() }
        #expect(counter.sums(now: t0) == DeviceReceivedCounts())
    }

    /// Hourly buckets: an arrival counts for 24 hours, then drops out
    @Test(arguments: [(23, 1), (24, 0), (30, 0)])
    func arrivalsDropOutAfterTwentyFourHours(hoursLater: Int, expectedTopic: Int) throws {
        let (counter, cleanup) = try counter()
        defer { cleanup() }
        counter.record(.topic, at: t0)
        let later = t0.addingTimeInterval(Double(hoursLater) * 3600)
        #expect(counter.sums(now: later).topic == expectedTopic)
    }

    @Test func oldBucketsAreDroppedWhenRecording() throws {
        let (counter, cleanup) = try counter()
        defer { cleanup() }
        counter.record(.device, at: t0)
        let later = t0.addingTimeInterval(25 * 3600)
        counter.record(.topic, at: later)
        #expect(counter.sums(now: later) == DeviceReceivedCounts(topic: 1, device: 0))
    }

    @Test func arrivalsInDifferentHoursAddUp() throws {
        let (counter, cleanup) = try counter()
        defer { cleanup() }
        counter.record(.topic, at: t0)
        counter.record(.topic, at: t0.addingTimeInterval(3 * 3600))
        counter.record(.device, at: t0.addingTimeInterval(10 * 3600))
        #expect(counter.sums(now: t0.addingTimeInterval(12 * 3600)) == DeviceReceivedCounts(topic: 2, device: 1))
    }

    @Test func arrivalGoesToTheCurrentPath() throws {
        let (counter, cleanup) = try counter()
        defer { cleanup() }
        #expect(counter.currentPath == .topic)
        counter.recordArrival(at: t0)
        counter.currentPath = .device
        counter.recordArrival(at: t0)
        counter.recordArrival(at: t0)
        #expect(counter.sums(now: t0) == DeviceReceivedCounts(topic: 1, device: 2))
    }

    @Test func corruptStoredCountsStartOver() throws {
        let suite = "ReceivedCounterTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("not json".utf8), forKey: "receivedCounts")
        let counter = ReceivedCounter(defaults: defaults)
        #expect(counter.sums(now: t0) == DeviceReceivedCounts())
        counter.record(.device, at: t0)
        #expect(counter.sums(now: t0).device == 1)
    }
}
