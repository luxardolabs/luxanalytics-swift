import Foundation
import Security
import Synchronization
import Testing

@testable import LuxAnalytics

extension GlobalStateTests {
    /// How events leave the queue: each reported once, under the hard limit in force, and a
    /// launch that couldn't read the saved queue leaving it as it was.
    @Suite(.serialized)
    struct QueueSettlingTests {
        private static let suite = "LuxAnalyticsTests.queueSettling"
        private static let queueKey = "com.luxardolabs.LuxAnalytics.eventQueue.v2"

        private func defaults() throws -> UserDefaults {
            try #require(UserDefaults(suiteName: Self.suite))
        }

        private func emptySuite() throws {
            try defaults().removePersistentDomain(forName: Self.suite)
        }

        private func event(_ name: String) -> AnalyticsEvent {
            AnalyticsEvent(name: name, timestamp: "2026-01-01T00:00:00Z", userId: nil, sessionId: nil, metadata: [:])
        }

        private func nextLaunchLoads(_ keychain: QueueEncryption.KeychainCalls) async throws -> [String] {
            QueueEncryption.useKeychain(keychain)
            let next = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .zero)
            return await next.dequeue(limit: 100, now: Date().addingTimeInterval(600)).map(\.event.name)
        }

        /// Start recording notifications; returns a reader and a stop function.
        private func record() -> (read: @Sendable () -> [AnalyticsEventNotification], stop: @Sendable () -> Void) {
            let box = Box()
            let observer = EventObserver { box.append($0) }
            EventManager.shared.addObserver(observer)
            return ({ box.all }, { EventManager.shared.removeObserver(observer) })
        }

        final class Box: Sendable {
            private let items = Mutex<[AnalyticsEventNotification]>([])
            func append(_ item: AnalyticsEventNotification) { items.withLock { $0.append(item) } }
            var all: [AnalyticsEventNotification] { items.withLock { $0 } }
        }

        private func abandonedNames(_ notifications: [AnalyticsEventNotification]) -> [String] {
            notifications.flatMap { notification -> [String] in
                if case .eventsAbandoned(let events, _) = notification { return events.map(\.name) }
                return []
            }
        }

        private func droppedCount(_ notifications: [AnalyticsEventNotification]) -> Int {
            notifications.reduce(0) { total, notification in
                if case .eventsDropped(let count, _) = notification { return total + count }
                return total
            }
        }

        /// Hard limit 2, `.dropOldest`, no retries, a batch [a, b] in flight whose send fails
        /// (500). With c tracked meanwhile, a is dropped for room and reported dropped, and only
        /// b is reported abandoned; without it, both are abandoned. Each event is reported once.
        @Test(arguments: [false, true])
        func anEventDroppedInFlightIsReportedOnce(overflow: Bool) async throws {
            let config = try LuxAnalyticsConfiguration(
                dsn: "https://adv@test.example.com/api/v1/events/adv", autoFlushInterval: 3_600,
                maxQueueSizeHard: 2, maxRetryAttempts: 0, overflowStrategy: .dropOldest)
            try await LuxAnalytics.initialize(with: config)
            let analytics = await LuxAnalytics.shared
            await LuxAnalyticsQueue.shared.enqueue(event("a"))
            await LuxAnalyticsQueue.shared.enqueue(event("b"))
            let batch = await LuxAnalyticsQueue.shared.dequeue(limit: 10)
            let recording = record()
            defer { recording.stop() }
            if overflow {
                await LuxAnalyticsQueue.shared.enqueue(event("c"))
            }
            await analytics.handleResponse(statusCode: 500, body: Data(), events: batch, config: config)
            try await Task.sleep(for: .milliseconds(200))
            let seen = recording.read()

            let dropped = droppedCount(seen)
            let abandoned = abandonedNames(seen)
            #expect(dropped == (overflow ? 1 : 0))
            // Each of a and b leaves the queue once, so it is reported once: dropped or abandoned.
            #expect(dropped + abandoned.count == 2, "dropped \(dropped), abandoned \(abandoned)")
        }

        /// An earlier launch saved four events under a limit of 10, and the app's next version
        /// ships a limit of 2: the saved queue is brought under it by the strategy, whether the
        /// queue opens in `configure`, before it (a stats read first), or after it (`configure`
        /// ran before first unlock).
        @Test(
            arguments: [
                (QueueOverflowStrategy.dropOldest, ["d", "e"]),
                (.dropNewest, ["a", "b"]),
                (.dropAll, ["e"]),
            ], ["inConfigure", "beforeConfigure", "afterUnlock"])
        func aHardLimitLoweredSinceTheLastLaunchHolds(
            strategy: (QueueOverflowStrategy, [String]), opens: String
        ) async throws {
            let (overflow, saved) = strategy
            try emptySuite()
            defer { try? emptySuite() }
            let keychain = QueueEncryption.KeychainCalls.inMemory()
            QueueEncryption.useKeychain(keychain)
            let earlier = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .zero)
            await earlier.configure(maxSizeHard: 10, overflowStrategy: overflow, eventTTL: 86_400)
            for name in ["a", "b", "c", "d"] {
                await earlier.enqueue(event(name))
            }

            let lockable = FirstUnlockTests.LockableKeychain(inner: keychain)
            QueueEncryption.useKeychain(opens == "afterUnlock" ? lockable.calls : keychain)
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .zero)
            if opens == "beforeConfigure" {
                _ = await queue.getQueueStats()
            }
            await queue.configure(maxSizeHard: 2, overflowStrategy: overflow, eventTTL: 86_400)
            lockable.unlock()
            await queue.enqueue(event("e"))
            #expect(try await nextLaunchLoads(keychain) == saved)
        }

        /// A Keychain whose every call fails with `status`.
        private func failingKeychain(_ status: OSStatus) -> QueueEncryption.KeychainCalls {
            QueueEncryption.KeychainCalls(
                copyKey: { (status, nil) },
                addKey: { _ in status },
                deleteKey: {}
            )
        }

        /// An `.unread` launch takes a batch, the app clears, and the send fails or is rate
        /// limited: the cleared events don't come back, and the earlier launch's saved queue is
        /// deleted (clear) rather than resurrected at the next launch.
        @Test(arguments: [false, true])
        func anUnreadLaunchClearedInFlightStaysCleared(rateLimited: Bool) async throws {
            try emptySuite()
            defer { try? emptySuite() }
            let keychain = QueueEncryption.KeychainCalls.inMemory()
            QueueEncryption.useKeychain(keychain)
            let earlier = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .zero)
            await earlier.enqueue(event("old"))

            QueueEncryption.useKeychain(failingKeychain(errSecNotAvailable))
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .zero)
            await queue.enqueue(event("a"))
            var batch = await queue.dequeue(limit: 10)
            #expect(batch.map(\.event.name) == ["a"])
            await queue.clear()
            if rateLimited {
                await queue.returnToFront(batch)
            } else {
                for index in batch.indices { batch[index].recordFailedAttempt() }
                await queue.retry(batch)
            }
            #expect(await queue.queueSize == 0)
            #expect(try await nextLaunchLoads(keychain).isEmpty)
        }

        /// An `.unread` launch neither sends nor writes over the earlier launch's batch in
        /// flight; the next launch that reads finds it, once, ahead of nothing of this launch's.
        @Test func anUnreadLaunchLeavesTheEarlierBatchForTheNextReadLaunch() async throws {
            try emptySuite()
            defer { try? emptySuite() }
            let keychain = QueueEncryption.KeychainCalls.inMemory()
            QueueEncryption.useKeychain(keychain)
            let earlier = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .zero)
            await earlier.enqueue(event("x"))
            await earlier.enqueue(event("y"))
            _ = await earlier.dequeue(limit: 1)

            QueueEncryption.useKeychain(failingKeychain(errSecNotAvailable))
            let unread = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .zero)
            await unread.enqueue(event("a"))
            let sent = await unread.dequeue(limit: 10)
            #expect(sent.map(\.event.name) == ["a"])
            await unread.finish(sent)
            #expect(try await nextLaunchLoads(keychain) == ["x", "y"])
        }
    }
}
