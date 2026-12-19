import Testing
@testable import ntfy

@MainActor
struct PollAllCoordinatorTests {
    private final class FakePoll {
        var calls: [Bool] = []
        var pending: [(Bool) -> Void] = []

        func poll(notify: Bool, completion: @escaping (Bool) -> Void) {
            calls.append(notify)
            pending.append(completion)
        }

        func finish(_ didReceiveNewData: Bool) {
            pending.removeFirst()(didReceiveNewData)
        }
    }

    @Test func idleCallPollsRightAway() {
        let fake = FakePoll()
        let coordinator = PollAllCoordinator(poll: fake.poll)
        var results: [Bool] = []

        coordinator.pollAll(notify: true) { results.append($0) }
        #expect(fake.calls == [true])
        fake.finish(true)
        #expect(results == [true])
    }

    /// A ~poll during a running poll may be for a message published after that poll fetched, so it gets its own
    @Test func callsDuringARunGetOneMorePollAfterIt() {
        let fake = FakePoll()
        let coordinator = PollAllCoordinator(poll: fake.poll)
        var first: [Bool] = []
        var joined: [Bool] = []

        coordinator.pollAll(notify: false) { first.append($0) }
        coordinator.pollAll(notify: true) { joined.append($0) }
        coordinator.pollAll(notify: false) { joined.append($0) }
        #expect(fake.calls == [false])

        fake.finish(false)
        #expect(first == [false])
        #expect(joined.isEmpty)
        #expect(fake.calls == [false, true], "One more poll for both, notifying since one of them asked")

        fake.finish(true)
        #expect(joined == [true, true])
        #expect(fake.calls.count == 2)
    }
}
