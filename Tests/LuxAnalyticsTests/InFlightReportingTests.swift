import Foundation
import Security
import Synchronization
import Testing

@testable import LuxAnalytics

extension GlobalStateTests {
    /// What is reported for a batch in flight: failures only for events still queued, and
    /// queue stats counting the batch, as the hard limit does.
    @Suite(.serialized)
    struct InFlightReportingTests {
        private static let suite = "LuxAnalyticsTests.inFlightReporting"

        private func defaults() throws -> UserDefaults {
            try #require(UserDefaults(suiteName: Self.suite))
        }

        private func emptySuite() throws {
            try defaults().removePersistentDomain(forName: Self.suite)
        }

        private func event(_ name: String) -> AnalyticsEvent {
            AnalyticsEvent(name: name, timestamp: "2026-01-01T00:00:00Z", userId: nil, sessionId: nil, metadata: [:])
        }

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

        private func failedNames(_ notifications: [AnalyticsEventNotification]) -> [String] {
            notifications.flatMap { notification -> [String] in
                if case .eventsFailed(let events, _) = notification { return events.map(\.name) }
                return []
            }
        }

        private func droppedCount(_ notifications: [AnalyticsEventNotification]) -> Int {
            notifications.reduce(0) { total, notification in
                if case .eventsDropped(let count, _) = notification { return total + count }
                return total
            }
        }

        /// Hard limit 2, `.dropOldest`, a batch [a, b] in flight. Either c is tracked (a is
        /// dropped for room and reported dropped) or the app clears the queue (a and b leave
        /// it). Whatever the server then answers, an event that already left the queue isn't
        /// also reported failed, nor counted in `totalEventsFailed`.
        @Test(arguments: [400, 500, 429], ["overflow", "clear"])
        func anEventThatLeftTheQueueInFlightIsNotAlsoReportedFailed(status: Int, removedBy: String) async throws {
            let config = try LuxAnalyticsConfiguration(
                dsn: "https://adv@test.example.com/api/v1/events/adv", autoFlushInterval: 3_600,
                maxQueueSizeHard: 2, maxRetryAttempts: 3, overflowStrategy: .dropOldest)
            try await LuxAnalytics.initialize(with: config)
            let analytics = await LuxAnalytics.shared
            await LuxAnalyticsQueue.shared.enqueue(event("a"))
            await LuxAnalyticsQueue.shared.enqueue(event("b"))
            let batch = await LuxAnalyticsQueue.shared.dequeue(limit: 10)
            #expect(batch.map(\.event.name) == ["a", "b"])
            let recording = record()
            defer { recording.stop() }
            if removedBy == "overflow" {
                await LuxAnalyticsQueue.shared.enqueue(event("c"))
            } else {
                await LuxAnalyticsQueue.shared.clear()
            }
            await analytics.handleResponse(statusCode: status, body: Data(), events: batch, config: config)
            try await Task.sleep(for: .milliseconds(200))
            let seen = recording.read()
            let metrics = await LuxAnalyticsDiagnostics.shared.getMetrics()

            let stillQueued = removedBy == "overflow" ? ["b"] : []
            #expect(droppedCount(seen) == (removedBy == "overflow" ? 1 : 0))
            #expect(failedNames(seen) == stillQueued, "status \(status), \(removedBy)")
            #expect(
                metrics.networkStats.totalEventsFailed == stillQueued.count,
                "status \(status), \(removedBy): totalEventsFailed \(metrics.networkStats.totalEventsFailed)")
        }

        /// The queue stats count a batch in flight, as the hard limit does: [a] in flight and [b]
        /// queued is two events, before the flush and after it.
        @Test(arguments: [false, true])
        func queueStatsCountWhatTheHardLimitCounts(inFlight: Bool) async throws {
            try emptySuite()
            defer { try? emptySuite() }
            QueueEncryption.useKeychain(.inMemory())
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .zero)
            await queue.configure(maxSizeHard: 2, overflowStrategy: .dropNewest, eventTTL: 86_400)
            await queue.enqueue(event("a"))
            await queue.enqueue(event("b"))
            if inFlight {
                _ = await queue.dequeue(limit: 1)
            }
            let stats = await queue.getQueueStats()
            #expect(stats.totalEvents == 2, "in flight: \(inFlight), totalEvents \(stats.totalEvents)")
        }
    }
}
