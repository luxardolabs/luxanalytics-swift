import Foundation
import Security
import Testing

@testable import LuxAnalytics

extension GlobalStateTests {
    /// What `saveNow()` writes: once, only what changed, and never over a saved queue it can't read.
    /// AES-GCM seals with a random nonce, so every write changes the saved bytes: two reads that
    /// differ mean the queue was written between them.
    @Suite(.serialized)
    struct SaveNowTests {
        private static let suite = "LuxAnalyticsTests.saveNow"
        private static let queueKey = "com.luxardolabs.LuxAnalytics.eventQueue.v2"
        private static let day: TimeInterval = 86_400

        private func defaults() throws -> UserDefaults {
            try #require(UserDefaults(suiteName: Self.suite))
        }

        private func emptySuite() throws {
            try defaults().removePersistentDomain(forName: Self.suite)
        }

        private func blob() throws -> Data? {
            try defaults().data(forKey: Self.queueKey)
        }

        private func event(_ name: String) -> AnalyticsEvent {
            AnalyticsEvent(name: name, timestamp: "2026-01-01T00:00:00Z", userId: nil, sessionId: nil, metadata: [:])
        }

        private func queued(_ name: String, age: TimeInterval) throws -> QueuedEvent {
            let fresh = try JSONCoders.encoder.encode(QueuedEvent(event: event(name)))
            var object = try #require(try JSONSerialization.jsonObject(with: fresh) as? [String: Any])
            object["queuedAt"] = Date().addingTimeInterval(-age).timeIntervalSinceReferenceDate
            let aged = try JSONSerialization.data(withJSONObject: object)
            return try JSONCoders.decoder.decode(QueuedEvent.self, from: aged)
        }

        private func saveAsEarlierLaunch(_ saved: [QueuedEvent]) throws {
            let data = try JSONCoders.encoder.encode(saved)
            let sealed = try #require(QueueEncryption.encrypt(data))
            try defaults().set(sealed, forKey: Self.queueKey)
        }

        private func nextLaunchLoads() async throws -> [String] {
            let next = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .zero)
            return await next.dequeue(limit: 10_000, now: Date().addingTimeInterval(600)).map(\.event.name)
        }

        // MARK: - F1: saveNow() that opens the queue leaves a second, redundant save scheduled

        /// Events tracked before first unlock; the device unlocks; the app is backgrounded
        /// (saveNow): the queue opens and is written once, and nothing writes it again later.
        @Test func saveNowThatOpensTheQueueWritesOnlyOnce() async throws {
            try emptySuite()
            defer { try? emptySuite() }
            let keychain = QueueEncryption.KeychainCalls.inMemory()
            let lockable = FirstUnlockTests.LockableKeychain(inner: keychain)
            QueueEncryption.useKeychain(lockable.calls)
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .milliseconds(200), isAppActive: { true })
            await queue.enqueue(event("tracked-while-locked"))
            lockable.unlock()
            await queue.saveNow()
            let afterSaveNow = try #require(try blob())
            try await Task.sleep(for: .milliseconds(600))
            let later = try #require(try blob())
            let unchanged = afterSaveNow == later
            #expect(unchanged, "the queue was written again after saveNow with nothing changed")
            QueueEncryption.useKeychain(keychain)
        }

        /// The queue already open, a change, then saveNow: written once, and not again after the
        /// delay.
        @Test func saveNowOnAnOpenQueueWritesOnlyOnce() async throws {
            try emptySuite()
            defer { try? emptySuite() }
            QueueEncryption.useKeychain(.inMemory())
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .milliseconds(200), isAppActive: { true })
            await queue.enqueue(event("a"))
            await queue.saveNow()
            let afterSaveNow = try #require(try blob())
            try await Task.sleep(for: .milliseconds(600))
            let later = try #require(try blob())
            let unchanged = afterSaveNow == later
            #expect(unchanged)
        }

        // MARK: - F2: saveNow() rewrites the whole queue when nothing changed

        /// saveNow, a flush that does nothing (offline, circuit open, backoff), saveNow again: the
        /// unchanged queue isn't rewritten.
        @Test func saveNowWithNothingChangedDoesNotRewrite() async throws {
            try emptySuite()
            defer { try? emptySuite() }
            QueueEncryption.useKeychain(.inMemory())
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .seconds(60), isAppActive: { true })
            for index in 0..<500 {
                await queue.enqueue(event("e\(index)"))
            }
            await queue.saveNow()
            let first = try #require(try blob())
            await queue.saveNow()
            let second = try #require(try blob())
            let unchanged = first == second
            #expect(unchanged, "an unchanged queue of 500 events was rewritten")
        }

        /// A change between two saveNow calls is written.
        @Test func saveNowAfterAChangeRewrites() async throws {
            try emptySuite()
            defer { try? emptySuite() }
            QueueEncryption.useKeychain(.inMemory())
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .seconds(60), isAppActive: { true })
            await queue.enqueue(event("a"))
            await queue.saveNow()
            let first = try #require(try blob())
            await queue.enqueue(event("b"))
            await queue.saveNow()
            let second = try #require(try blob())
            let rewritten = first != second
            #expect(rewritten)
            #expect(try await nextLaunchLoads() == ["a", "b"])
        }

        // MARK: - Probes expected to hold

        /// BGProcessingTask runs before the app's initialize: saveNow opens the queue before
        /// configure. configure still applies the app's TTL and hard limit to the saved queue,
        /// exactly as it does when it opens the queue itself.
        @Test(arguments: [false, true])
        func saveNowBeforeConfigureLeavesConfigureInCharge(saveNowFirst: Bool) async throws {
            try emptySuite()
            defer { try? emptySuite() }
            QueueEncryption.useKeychain(.inMemory())
            try saveAsEarlierLaunch([
                try queued("expired", age: 3 * Self.day),
                try queued("kept1", age: 60),
                try queued("kept2", age: 30),
                try queued("kept3", age: 10),
            ])
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .seconds(60), isAppActive: { true })
            if saveNowFirst {
                await queue.saveNow()
            }
            await queue.configure(maxSizeHard: 2, overflowStrategy: .dropOldest, eventTTL: Self.day)
            #expect(await queue.dequeue(limit: 100).map(\.event.name) == ["kept2", "kept3"])
        }

        /// saveNow while still locked: the saved queue of the earlier launch is not touched, and
        /// once the device unlocks, saveNow writes it with this launch's events behind it.
        @Test func saveNowWhileLockedLeavesTheSavedQueue() async throws {
            try emptySuite()
            defer { try? emptySuite() }
            let keychain = QueueEncryption.KeychainCalls.inMemory()
            QueueEncryption.useKeychain(keychain)
            let earlier = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .zero)
            await earlier.enqueue(event("old"))
            let saved = try #require(try blob())

            let lockable = FirstUnlockTests.LockableKeychain(inner: keychain)
            QueueEncryption.useKeychain(lockable.calls)
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .seconds(60), isAppActive: { true })
            await queue.enqueue(event("new"))
            await queue.saveNow()
            #expect(try blob() == saved)
            lockable.unlock()
            await queue.saveNow()
            QueueEncryption.useKeychain(keychain)
            #expect(try await nextLaunchLoads() == ["old", "new"])
        }

        /// A memory warning (saveNow) with a Keychain that fails for good: the queue opens
        /// memory-only and the earlier launch's saved queue stays untouched.
        @Test func saveNowOnAnUnavailableKeychainLeavesTheSavedQueue() async throws {
            try emptySuite()
            defer { try? emptySuite() }
            let keychain = QueueEncryption.KeychainCalls.inMemory()
            QueueEncryption.useKeychain(keychain)
            let earlier = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .zero)
            await earlier.enqueue(event("old"))
            let saved = try #require(try blob())

            QueueEncryption.useKeychain(
                QueueEncryption.KeychainCalls(
                    copyKey: { (errSecMissingEntitlement, nil) },
                    addKey: { _ in errSecMissingEntitlement },
                    deleteKey: {}))
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .milliseconds(50), isAppActive: { true })
            await queue.enqueue(event("new"))
            await queue.saveNow()
            try await Task.sleep(for: .milliseconds(200))
            #expect(try blob() == saved)
            QueueEncryption.useKeychain(keychain)
            #expect(try await nextLaunchLoads() == ["old"])
        }

        /// saveNow during an in-flight batch writes the batch ahead of the pending events; once
        /// the server answers, saveNow writes it gone. clear() during the send keeps it gone.
        @Test func saveNowDuringAnInFlightBatch() async throws {
            try emptySuite()
            defer { try? emptySuite() }
            QueueEncryption.useKeychain(.inMemory())
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .seconds(60), isAppActive: { true })
            await queue.enqueue(event("a"))
            await queue.enqueue(event("b"))
            let batch = await queue.dequeue(limit: 1)
            await queue.enqueue(event("c"))
            await queue.saveNow()
            #expect(try await nextLaunchLoads() == ["a", "b", "c"])
            await queue.finish(batch)
            await queue.saveNow()
            #expect(try await nextLaunchLoads() == ["b", "c"])
            let second = await queue.dequeue(limit: 1)
            await queue.clear()
            await queue.retry(second)
            await queue.saveNow()
            #expect(try await nextLaunchLoads().isEmpty)
        }
    }
}
