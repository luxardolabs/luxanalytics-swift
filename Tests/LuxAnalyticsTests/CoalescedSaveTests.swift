import Foundation
import Testing

@testable import LuxAnalytics

extension GlobalStateTests {
    /// The coalesced save under the queue's other states: before first unlock, around clear(),
    /// and racing changes at the actor's reentrancy point.
    @Suite(.serialized)
    struct CoalescedSaveTests {
        private static let suite = "LuxAnalyticsTests.coalescedSave"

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
            return await next.dequeue(limit: 10_000, now: Date().addingTimeInterval(600)).map(\.event.name)
        }

        // MARK: - saveNow on a queue that hasn't opened yet

        /// Events tracked before first unlock wait in memory. The device unlocks, then the app
        /// enters the background (or gets a memory warning): `saveNow()` opens the queue and
        /// writes them.
        @Test func saveNowAfterUnlockWritesEventsTrackedWhileLocked() async throws {
            try emptySuite()
            defer { try? emptySuite() }
            let keychain = QueueEncryption.KeychainCalls.inMemory()
            let lockable = FirstUnlockTests.LockableKeychain(inner: keychain)
            QueueEncryption.useKeychain(lockable.calls)
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .seconds(60), isAppActive: { true })
            await queue.enqueue(event("tracked-while-locked"))
            lockable.unlock()
            await queue.saveNow()
            QueueEncryption.useKeychain(keychain)
            #expect(try await nextLaunchLoads() == ["tracked-while-locked"])
        }

        /// The memory-warning handler's order, `saveNow()` then `getQueueStats()`: the events
        /// tracked while locked are on disk before the delay runs out.
        @Test func memoryWarningSequenceAfterUnlockWritesEventsTrackedWhileLocked() async throws {
            try emptySuite()
            defer { try? emptySuite() }
            let keychain = QueueEncryption.KeychainCalls.inMemory()
            let lockable = FirstUnlockTests.LockableKeychain(inner: keychain)
            QueueEncryption.useKeychain(lockable.calls)
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .seconds(60), isAppActive: { true })
            await queue.enqueue(event("tracked-while-locked"))
            lockable.unlock()
            await queue.saveNow()
            #expect(await queue.getQueueStats().totalEvents == 1)
            QueueEncryption.useKeychain(keychain)
            #expect(try await nextLaunchLoads() == ["tracked-while-locked"])
        }

        /// An event tracked after the unlock (the enqueue opens the queue): `saveNow()` writes it.
        @Test func saveNowWritesEventsTrackedAfterUnlock() async throws {
            try emptySuite()
            defer { try? emptySuite() }
            let keychain = QueueEncryption.KeychainCalls.inMemory()
            let lockable = FirstUnlockTests.LockableKeychain(inner: keychain)
            QueueEncryption.useKeychain(lockable.calls)
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .seconds(60), isAppActive: { true })
            lockable.unlock()
            await queue.enqueue(event("tracked-after-unlock"))
            await queue.saveNow()
            QueueEncryption.useKeychain(keychain)
            #expect(try await nextLaunchLoads() == ["tracked-after-unlock"])
        }

        // MARK: - clear() with a save pending

        /// clear() with a save pending, then the delay runs out: nothing cleared comes back.
        @Test func clearWithASavePendingStaysCleared() async throws {
            try emptySuite()
            defer { try? emptySuite() }
            QueueEncryption.useKeychain(.inMemory())
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .milliseconds(100), isAppActive: { true })
            await queue.enqueue(event("a"))
            await queue.saveNow()
            await queue.enqueue(event("b"))
            _ = await queue.dequeue(limit: 1)
            await queue.clear()
            #expect(try defaults().data(forKey: "com.luxardolabs.LuxAnalytics.eventQueue.v2") == nil)
            try await Task.sleep(for: .milliseconds(400))
            #expect(try await nextLaunchLoads().isEmpty)
            await queue.saveNow()
            #expect(try await nextLaunchLoads().isEmpty)
        }

        /// clear() then the app is backgrounded at once (saveNow): nothing cleared comes back, and
        /// an event tracked after the clear is written.
        @Test func clearThenBackgroundWritesOnlyWhatFollows() async throws {
            try emptySuite()
            defer { try? emptySuite() }
            QueueEncryption.useKeychain(.inMemory())
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .seconds(60), isAppActive: { true })
            await queue.enqueue(event("a"))
            await queue.saveNow()
            await queue.enqueue(event("b"))
            await queue.clear()
            await queue.enqueue(event("c"))
            await queue.saveNow()
            #expect(try await nextLaunchLoads() == ["c"])
        }

        // MARK: - the pending save is never lost

        /// A tiny delay so wake-ups race saveNow() and changes at the actor's reentrancy point;
        /// after the dust settles, what is saved is what the queue holds, every round.
        @Test func racingSavesEndWithTheQueueOnDisk() async throws {
            try emptySuite()
            defer { try? emptySuite() }
            QueueEncryption.useKeychain(.inMemory())
            for round in 0..<40 {
                try emptySuite()
                let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .microseconds(50))
                var expected: [String] = []
                var inFlight: [QueuedEvent] = []
                for step in 0..<60 {
                    switch (round + step) % 7 {
                    case 0, 1, 2:
                        let name = "r\(round)s\(step)"
                        await queue.enqueue(event(name))
                        expected.append(name)
                    case 3:
                        await queue.saveNow()
                    case 4:
                        inFlight += await queue.dequeue(limit: 2, now: Date().addingTimeInterval(600))
                    case 5:
                        if !inFlight.isEmpty {
                            let settled = inFlight.removeFirst()
                            await queue.finish([settled])
                            expected.removeAll { $0 == settled.event.name }
                        }
                    default:
                        await Task.yield()
                    }
                }
                try await Task.sleep(for: .milliseconds(30))
                let saved = Set(try await nextLaunchLoads())
                #expect(saved == Set(expected), "round \(round)")
            }
        }

        /// A change made after saveNow() replaced a save is still written when its delay ends:
        /// pendingSave is never left set with nothing to run it.
        @Test func aChangeAfterSaveNowIsStillWritten() async throws {
            try emptySuite()
            defer { try? emptySuite() }
            QueueEncryption.useKeychain(.inMemory())
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .milliseconds(50), isAppActive: { true })
            await queue.enqueue(event("a"))
            try await Task.sleep(for: .milliseconds(50))
            await queue.saveNow()
            await queue.enqueue(event("b"))
            try await Task.sleep(for: .milliseconds(300))
            #expect(try await nextLaunchLoads() == ["a", "b"])
        }

        /// A save scheduled while the queue is closed (before first unlock) is refused; once the
        /// device unlocks, the next change opens the queue and its save writes everything.
        @Test func aSaveRefusedWhileClosedDoesNotBlockLaterSaves() async throws {
            try emptySuite()
            defer { try? emptySuite() }
            let keychain = QueueEncryption.KeychainCalls.inMemory()
            let lockable = FirstUnlockTests.LockableKeychain(inner: keychain)
            QueueEncryption.useKeychain(lockable.calls)
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(), saveDelay: .milliseconds(50), isAppActive: { true })
            await queue.enqueue(event("a"))
            try await Task.sleep(for: .milliseconds(200))
            lockable.unlock()
            await queue.enqueue(event("b"))
            try await Task.sleep(for: .milliseconds(300))
            QueueEncryption.useKeychain(keychain)
            #expect(try await nextLaunchLoads() == ["a", "b"])
        }
    }
}
