import Foundation
import Security
import Testing

@testable import LuxAnalytics

#if canImport(UIKit)
import UIKit
#endif

extension GlobalStateTests {
    /// Saves are batched only while the app is active: in the background, at a launch into it
    /// and from terminate on, every change is written at once. And `saveNow()` settles races.
    @Suite(.serialized)
    struct AppActivitySaveTests {
        private static let suite = "LuxAnalyticsTests.appActivitySave"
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

        /// The names in a saved blob, decrypted with the current key; nil if nothing is saved.
        private static func savedNames(_ defaults: UserDefaults) -> [String]? {
            guard let blob = defaults.data(forKey: queueKey) else { return nil }
            guard let plain = QueueEncryption.decrypt(blob),
                let events = JSONCoders.decode([QueuedEvent].self, from: plain)
            else { return ["<unreadable>"] }
            return events.map(\.event.name)
        }

        /// A pending save that has woken (past its sleep, waiting for the actor) races saveNow and
        /// a change made right after it. Whatever the interleaving, once things settle the disk
        /// holds exactly the queue.
        @Test func wokenSaveRacingSaveNowAndANewChangeSettlesOnTheQueue() async throws {
            try emptySuite()
            defer { try? emptySuite() }
            QueueEncryption.useKeychain(.inMemory())
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .milliseconds(5), isAppActive: { true })
            var expected: [String] = []
            for round in 0..<60 {
                await queue.enqueue(event("a\(round)"))
                expected.append("a\(round)")
                // Land near the wake-up of the pending save.
                try await Task.sleep(for: .microseconds(4_000 + (round % 5) * 500))
                await queue.saveNow()
                await queue.enqueue(event("b\(round)"))
                expected.append("b\(round)")
                if round.isMultiple(of: 7) {
                    let batch = await queue.dequeue(limit: 1)
                    await queue.finish(batch)
                    expected.removeAll { $0 == batch.first?.event.name }
                }
            }
            try await Task.sleep(for: .milliseconds(100))
            let saved = Self.savedNames(try defaults())
            let matches = saved == expected
            #expect(matches, "disk \(saved?.count ?? -1) events, queue \(expected.count)")
            await queue.saveNow()
            let afterSaveNow = Self.savedNames(try defaults()) == expected
            #expect(afterSaveNow)
        }

        /// clear() while closed (before first unlock) with events waiting in memory and a pending
        /// save refused; the device unlocks; saveNow: neither the cleared events nor the earlier
        /// launch's come back.
        @Test func clearWhileLockedThenUnlockAndSaveNowKeepsNothing() async throws {
            try emptySuite()
            defer { try? emptySuite() }
            let keychain = QueueEncryption.KeychainCalls.inMemory()
            QueueEncryption.useKeychain(keychain)
            let earlier = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .zero)
            await earlier.enqueue(event("earlier"))
            let lockable = FirstUnlockTests.LockableKeychain(inner: keychain)
            QueueEncryption.useKeychain(lockable.calls)
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .milliseconds(20), isAppActive: { true })
            await queue.enqueue(event("locked"))
            try await Task.sleep(for: .milliseconds(60))  // the pending save fires and is refused
            await queue.clear()
            try await Task.sleep(for: .milliseconds(60))
            lockable.unlock()
            await queue.saveNow()
            try await Task.sleep(for: .milliseconds(60))
            QueueEncryption.useKeychain(keychain)
            let saved = Self.savedNames(try defaults())
            #expect(saved?.isEmpty ?? true)
            let next = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .zero)
            #expect(await next.dequeue(limit: 100).isEmpty)
        }

        /// Configure (with a short TTL) while locked, with an earlier launch's expired event
        /// saved; unlock; saveNow opens the queue, drops the expired event, and the disk no
        /// longer holds it.
        @Test func saveNowThatOpensAndExpiresSavedEventsWritesTheDrop() async throws {
            try emptySuite()
            defer { try? emptySuite() }
            let keychain = QueueEncryption.KeychainCalls.inMemory()
            QueueEncryption.useKeychain(keychain)
            let earlier = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .zero)
            await earlier.enqueue(event("old"))
            let lockable = FirstUnlockTests.LockableKeychain(inner: keychain)
            QueueEncryption.useKeychain(lockable.calls)
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .seconds(60), isAppActive: { true })
            try await Task.sleep(for: .milliseconds(50))
            await queue.configure(maxSizeHard: 100, overflowStrategy: .dropOldest, eventTTL: 0.01)
            lockable.unlock()
            await queue.saveNow()
            QueueEncryption.useKeychain(keychain)
            #expect(Self.savedNames(try defaults())?.isEmpty == true)
        }

        // MARK: - Lifecycle (shared queue, UserDefaults.standard)

        #if canImport(UIKit)
        private func startSDK(saveDelay: Duration) async throws {
            await LuxAnalyticsTestHelper.reset()
            let config = try LuxAnalyticsConfiguration(
                dsn: "https://adv3-test@127.0.0.1:9/api/v1/events/adv3", autoFlushInterval: 3_600, maxRetryAttempts: 3)
            try await LuxAnalytics.initialize(with: config)
            await LuxAnalyticsQueue.shared.relaunchForTesting(saveDelay: saveDelay)
            // Let the @MainActor observer registration run, then put the app in the foreground.
            try await Task.sleep(for: .milliseconds(300))
            await MainActor.run {
                NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            }
            UserDefaults.standard.removeObject(forKey: Self.queueKey)
        }

        private func stopSDK() async {
            await LuxAnalyticsTestHelper.reset()
            UserDefaults.standard.removeObject(forKey: Self.queueKey)
        }

        /// While the app is active, a change waits for the batched save; from terminate on, every
        /// change is written at once.
        @Test func fromTerminateOnEveryChangeIsWrittenAtOnce() async throws {
            try await startSDK(saveDelay: .seconds(60))
            await LuxAnalyticsQueue.shared.enqueue(event("while-active"))
            let waitedWhileActive = UserDefaults.standard.data(forKey: Self.queueKey) == nil
            await MainActor.run {
                NotificationCenter.default.post(name: UIApplication.willTerminateNotification, object: nil)
            }
            await LuxAnalyticsQueue.shared.enqueue(event("while-terminating"))
            let saved = Self.savedNames(.standard) ?? []
            await stopSDK()
            #expect(waitedWhileActive)
            #expect(saved == ["while-active", "while-terminating"], "disk: \(saved)")
        }

        /// A launch straight into the background posts no lifecycle notification: until the
        /// SDK has seen the app active, every change is written at once.
        @Test func aLaunchIntoTheBackgroundWritesEveryChangeAtOnce() async throws {
            try emptySuite()
            defer { try? emptySuite() }
            QueueEncryption.useKeychain(.inMemory())
            AppActivity.set(false)
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .seconds(60))
            await queue.enqueue(event("in-background"))
            #expect(Self.savedNames(try defaults()) == ["in-background"])
        }

        /// The app comes back to the foreground after the SDK started in the background: from
        /// then on, changes wait for the batched save.
        @Test func becomingActiveBatchesTheSavesAgain() async throws {
            try await startSDK(saveDelay: .seconds(60))
            AppActivity.set(false)
            await LuxAnalyticsQueue.shared.enqueue(event("in-background"))
            await MainActor.run {
                NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            }
            await LuxAnalyticsQueue.shared.enqueue(event("in-foreground"))
            let saved = Self.savedNames(.standard) ?? []
            await stopSDK()
            #expect(saved == ["in-background"], "disk: \(saved)")
        }

        /// The app resigns active (a call, the app switcher, the step before a foreground
        /// terminate): the waiting save is written, and every change after it at once.
        @Test func resigningActiveWritesTheWaitingSaveAndEveryChangeAfter() async throws {
            try await startSDK(saveDelay: .seconds(60))
            await LuxAnalyticsQueue.shared.enqueue(event("while-active"))
            let waitedWhileActive = UserDefaults.standard.data(forKey: Self.queueKey) == nil
            await MainActor.run {
                NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
            }
            var written = false
            for _ in 0..<30 where !written {
                try await Task.sleep(for: .milliseconds(100))
                written = Self.savedNames(.standard) == ["while-active"]
            }
            await LuxAnalyticsQueue.shared.enqueue(event("after-resign"))
            let saved = Self.savedNames(.standard) ?? []
            await stopSDK()
            #expect(waitedWhileActive)
            #expect(written, "resigning active didn't write the waiting save")
            #expect(saved == ["while-active", "after-resign"], "disk: \(saved)")
        }

        /// The app enters the background, then tracks an event there (a push, a location update,
        /// a background fetch) and is suspended moments later: the event is already written.
        @Test func anEventTrackedInTheBackgroundIsWrittenBeforeSuspension() async throws {
            try await startSDK(saveDelay: .seconds(1))
            await LuxAnalyticsQueue.shared.enqueue(event("foreground"))
            await MainActor.run {
                NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            }
            var written = false
            for _ in 0..<30 where !written {
                try await Task.sleep(for: .milliseconds(100))
                written = Self.savedNames(.standard)?.contains("foreground") == true
            }
            // Let the background flush (to the closed port) finish and its last saveNow run.
            try await Task.sleep(for: .milliseconds(500))
            await LuxAnalyticsQueue.shared.enqueue(event("tracked-in-background"))
            // The app's background work ends; it is suspended well inside the 1 s delay.
            try await Task.sleep(for: .milliseconds(100))
            let saved = Self.savedNames(.standard) ?? []
            await stopSDK()
            #expect(written, "the background handler didn't write the foreground event")
            #expect(
                saved.contains("tracked-in-background"),
                "event tracked in the background not written before suspension; disk: \(saved)")
        }

        /// An event tracked before didEnterBackground is written by the background handler.
        @Test func anEventTrackedBeforeBackgroundIsWritten() async throws {
            try await startSDK(saveDelay: .seconds(1))
            await LuxAnalyticsQueue.shared.enqueue(event("foreground"))
            await MainActor.run {
                NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            }
            try await Task.sleep(for: .milliseconds(500))
            let saved = Self.savedNames(.standard) ?? []
            await stopSDK()
            #expect(saved.contains("foreground"), "disk: \(saved)")
        }
        #endif
    }
}
