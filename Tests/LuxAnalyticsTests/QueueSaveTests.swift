import Foundation
import Synchronization
import Testing

@testable import LuxAnalytics

#if canImport(UIKit)
import UIKit
#endif

extension GlobalStateTests {
    /// When the queue is written: once for a burst of changes, after the save delay, and at once
    /// when the app enters the background, gets a memory warning or terminates.
    @Suite(.serialized)
    struct QueueSaveTests {
        private static let suite = "LuxAnalyticsTests.queueSave"
        private static let queueKey = "com.luxardolabs.LuxAnalytics.eventQueue.v2"

        /// How many times the queue was written, shared with the defaults that count it.
        final class WriteCount: Sendable {
            private let count = Mutex(0)
            func add() { count.withLock { $0 += 1 } }
            var value: Int { count.withLock { $0 } }
        }

        /// UserDefaults that count the writes of the saved queue.
        final class CountingDefaults: UserDefaults, @unchecked Sendable {
            private let writes: WriteCount

            init?(suiteName: String, writes: WriteCount) {
                self.writes = writes
                super.init(suiteName: suiteName)
            }

            override func set(_ value: Any?, forKey defaultName: String) {
                if defaultName == QueueSaveTests.queueKey { writes.add() }
                super.set(value, forKey: defaultName)
            }
        }

        private func defaults() throws -> UserDefaults {
            try #require(UserDefaults(suiteName: Self.suite))
        }

        private func emptySuite() throws {
            try defaults().removePersistentDomain(forName: Self.suite)
        }

        private func event(_ name: String) -> AnalyticsEvent {
            AnalyticsEvent(name: name, timestamp: "2026-01-01T00:00:00Z", userId: nil, sessionId: nil, metadata: [:])
        }

        private func nextLaunchLoads() async throws -> [String] {
            let next = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .zero)
            return await next.dequeue(limit: 1_000, now: Date().addingTimeInterval(600)).map(\.event.name)
        }

        /// Fifty events tracked in a burst are written once, after the delay, all of them.
        @Test func aBurstOfChangesIsWrittenOnceAfterTheDelay() async throws {
            try emptySuite()
            defer { try? emptySuite() }
            QueueEncryption.useKeychain(.inMemory())
            let writes = WriteCount()
            let counting = try #require(CountingDefaults(suiteName: Self.suite, writes: writes))
            let queue = LuxAnalyticsQueue(userDefaults: counting, saveDelay: .milliseconds(200), isAppActive: { true })
            let names = (0..<50).map { "e\($0)" }
            for name in names {
                await queue.enqueue(event(name))
            }
            #expect(writes.value == 0)
            try await Task.sleep(for: .milliseconds(600))
            #expect(writes.value == 1)
            #expect(try await nextLaunchLoads() == names)
        }

        /// `saveNow()` writes at once, and the save it replaces doesn't write again.
        @Test func saveNowWritesAtOnceAndOnlyOnce() async throws {
            try emptySuite()
            defer { try? emptySuite() }
            QueueEncryption.useKeychain(.inMemory())
            let writes = WriteCount()
            let counting = try #require(CountingDefaults(suiteName: Self.suite, writes: writes))
            let queue = LuxAnalyticsQueue(userDefaults: counting, saveDelay: .milliseconds(200), isAppActive: { true })
            for name in ["a", "b", "c"] {
                await queue.enqueue(event(name))
            }
            await queue.saveNow()
            #expect(writes.value == 1)
            #expect(try await nextLaunchLoads() == ["a", "b", "c"])
            try await Task.sleep(for: .milliseconds(600))
            #expect(writes.value == 1)
        }

        #if canImport(UIKit)
        /// The app enters the background, gets a memory warning or terminates: the SDK writes
        /// the queue at once, without waiting out the save delay.
        @Test(arguments: [
            UIApplication.didEnterBackgroundNotification,
            UIApplication.didReceiveMemoryWarningNotification,
            UIApplication.willTerminateNotification,
        ])
        func aLifecycleEventWritesTheQueueAtOnce(_ name: Notification.Name) async throws {
            let config = try LuxAnalyticsConfiguration(
                dsn: "https://save-test@127.0.0.1:9/api/v1/events/save", autoFlushInterval: 3_600, maxRetryAttempts: 0)
            try await LuxAnalytics.initialize(with: config)
            await LuxAnalyticsQueue.shared.relaunchForTesting(saveDelay: .seconds(60))
            // Let the @MainActor observer registration run, then put the app in the foreground.
            try await Task.sleep(for: .milliseconds(300))
            await MainActor.run {
                NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            }
            // Compared, not deleted first: once a process has saved more than 4 MB (the dev-server
            // suites do), UserDefaults ignores a delete. Each write is sealed with a new nonce, so
            // any write changes the data.
            let before = UserDefaults.standard.data(forKey: Self.queueKey)
            await LuxAnalyticsQueue.shared.enqueue(event("waiting"))
            #expect(UserDefaults.standard.data(forKey: Self.queueKey) == before)

            await MainActor.run { NotificationCenter.default.post(name: name, object: nil) }
            var written = false
            for _ in 0..<30 where !written {
                try await Task.sleep(for: .milliseconds(100))
                written = UserDefaults.standard.data(forKey: Self.queueKey) != before
            }
            #expect(written, "\(name.rawValue) didn't write the queue")
        }
        #endif
    }
}
