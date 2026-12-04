import Foundation
import Synchronization
import Testing

@testable import LuxAnalytics

extension GlobalStateTests {
    /// Queue stats ages and the queued notification around a batch in flight.
    @Suite(.serialized)
    struct QueueStatsAndQueuedTests {
        private static let suite = "LuxAnalyticsTests.queueStatsAndQueued"

        private func defaults() throws -> UserDefaults {
            try #require(UserDefaults(suiteName: Self.suite))
        }

        private func emptySuite() throws {
            try defaults().removePersistentDomain(forName: Self.suite)
        }

        private func event(_ name: String) -> AnalyticsEvent {
            AnalyticsEvent(name: name, timestamp: "2026-01-01T00:00:00Z", userId: nil, sessionId: nil, metadata: [:])
        }

        final class Box: Sendable {
            private let items = Mutex<[AnalyticsEventNotification]>([])
            func append(_ item: AnalyticsEventNotification) { items.withLock { $0.append(item) } }
            var all: [AnalyticsEventNotification] { items.withLock { $0 } }
        }

        private func record() -> (read: @Sendable () -> [AnalyticsEventNotification], stop: @Sendable () -> Void) {
            let box = Box()
            let observer = EventObserver { box.append($0) }
            EventManager.shared.addObserver(observer)
            return ({ box.all }, { EventManager.shared.removeObserver(observer) })
        }

        /// a is tracked, and b 300 ms later. Whatever the queue's order (b queued behind a; b in
        /// flight while a waits out its backoff; a failed and requeued behind b), the oldest
        /// event is a, so `oldestEventAge` is at least `newestEventAge`.
        @Test(arguments: ["bQueuedBehind", "bInFlight", "aRetriedBehind"])
        func oldestEventAgeIsTheOldestEvent(layout: String) async throws {
            try emptySuite()
            defer { try? emptySuite() }
            QueueEncryption.useKeychain(.inMemory())
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .zero)
            await queue.configure(maxSizeHard: 100, overflowStrategy: .dropOldest, eventTTL: 86_400)

            await queue.enqueue(event("a"))
            var taken = await queue.dequeue(limit: 10)
            #expect(taken.map(\.event.name) == ["a"])
            var failed = taken[0]
            failed.recordFailedAttempt()
            if layout != "aRetriedBehind" {
                await queue.retry([failed])
            }
            try await Task.sleep(for: .milliseconds(300))
            await queue.enqueue(event("b"))
            if layout == "aRetriedBehind" {
                await queue.retry([failed])
            }
            if layout == "bInFlight" {
                taken = await queue.dequeue(limit: 10)
                #expect(taken.map(\.event.name) == ["b"], "a should still be in backoff")
            }

            let stats = await queue.getQueueStats()
            #expect(stats.totalEvents == 2)
            let oldest = try #require(stats.oldestEventAge)
            let newest = try #require(stats.newestEventAge)
            #expect(
                oldest >= newest,
                "\(layout): oldestEventAge \(oldest) < newestEventAge \(newest); a is the oldest event")
            #expect(oldest >= 0.3, "\(layout): oldestEventAge \(oldest) is b's age, not a's")
        }

        /// `.dropNewest` with a batch [a] in flight: at hard limit 1 the queue is full (the batch
        /// counts), so b is dropped and reported dropped, not queued; at 2 it fits and is queued.
        @Test(arguments: [1, 2])
        func aRejectedEventIsNotReportedQueued(hardLimit: Int) async throws {
            let config = try LuxAnalyticsConfiguration(
                dsn: "https://adv@test.example.com/api/v1/events/adv", autoFlushInterval: 3_600,
                maxQueueSizeHard: hardLimit, overflowStrategy: .dropNewest)
            try await LuxAnalytics.initialize(with: config)
            let analytics = await LuxAnalytics.shared
            await LuxAnalyticsQueue.shared.enqueue(event("a"))
            let batch = await LuxAnalyticsQueue.shared.dequeue(limit: 10)
            #expect(batch.map(\.event.name) == ["a"])

            let recording = record()
            defer { recording.stop() }
            try await analytics.track("b")
            try await Task.sleep(for: .milliseconds(200))
            let seen = recording.read()

            let dropped = seen.reduce(0) { total, notification in
                if case .eventsDropped(let count, _) = notification { return total + count }
                return total
            }
            let queuedNames = seen.compactMap { notification -> String? in
                if case .eventQueued(let event) = notification { return event.name }
                return nil
            }
            let stats = await LuxAnalyticsQueue.shared.getQueueStats()
            // b is in the queue exactly when it was not dropped.
            let bQueued = stats.totalEvents == 2
            #expect(dropped == (hardLimit == 1 ? 1 : 0), "hard limit \(hardLimit)")
            #expect(
                queuedNames == (bQueued ? ["b"] : []),
                "hard limit \(hardLimit): eventQueued \(queuedNames), dropped \(dropped), totalEvents \(stats.totalEvents)")
        }
    }
}
