import Foundation
import Security
import Synchronization
import Testing

@testable import LuxAnalytics

extension GlobalStateTests {
    /// A launch before the device's first unlock (a background launch after a reboot): the saved
    /// queue can't be read until the Keychain opens, and nothing of it may be lost meanwhile.
    @Suite(.serialized)
    struct FirstUnlockTests {
        private func event(_ name: String) -> AnalyticsEvent {
            AnalyticsEvent(name: name, timestamp: "2026-01-01T00:00:00Z", userId: nil, sessionId: nil, metadata: [:])
        }

        /// One UserDefaults domain for these tests, emptied before and after each.
        private func freshSuite() throws -> String {
            let suite = "LuxAnalyticsTests.firstUnlock"
            try defaults(suite).removePersistentDomain(forName: suite)
            return suite
        }

        private func defaults(_ suite: String) throws -> UserDefaults {
            try #require(UserDefaults(suiteName: suite))
        }

        /// The names of the events the next launch loads from `suite`, in queue order.
        private func nextLaunchLoads(_ suite: String) async throws -> [String] {
            let next = LuxAnalyticsQueue(userDefaults: try defaults(suite), saveDelay: .zero)
            return await next.dequeue(limit: 100, now: Date().addingTimeInterval(600)).map(\.event.name)
        }

        /// A Keychain that refuses every call, as one does before first unlock, until `unlock()`;
        /// then it answers as `inner`, which holds the key an earlier launch stored.
        final class LockableKeychain: Sendable {
            private let locked = Mutex(true)
            private let inner: QueueEncryption.KeychainCalls

            init(inner: QueueEncryption.KeychainCalls) {
                self.inner = inner
            }

            func unlock() {
                locked.withLock { $0 = false }
            }

            var calls: QueueEncryption.KeychainCalls {
                QueueEncryption.KeychainCalls(
                    copyKey: { [self] in
                        locked.withLock { $0 } ? (errSecInteractionNotAllowed, nil) : inner.copyKey()
                    },
                    addKey: { [self] data in
                        locked.withLock { $0 } ? errSecInteractionNotAllowed : inner.addKey(data)
                    },
                    deleteKey: {}
                )
            }
        }

        /// A launch dies with a batch in flight. The next starts before first unlock (a background
        /// launch after a reboot) and tracks an event; once the device unlocks, it loads the saved
        /// queue and saves it with its own events behind, and the launch after loads them all.
        @Test func aLaunchBeforeFirstUnlockKeepsTheSavedQueue() async throws {
            let suite = try freshSuite()
            defer { try? defaults(suite).removePersistentDomain(forName: suite) }
            let keychain = QueueEncryption.KeychainCalls.inMemory()
            QueueEncryption.useKeychain(keychain)
            let first = LuxAnalyticsQueue(userDefaults: try defaults(suite), saveDelay: .zero)
            await first.enqueue(event("a"))
            await first.enqueue(event("b"))
            _ = await first.dequeue(limit: 10)

            let lockable = LockableKeychain(inner: keychain)
            QueueEncryption.useKeychain(lockable.calls)
            let second = LuxAnalyticsQueue(userDefaults: try defaults(suite), saveDelay: .zero)
            await second.enqueue(event("c"))
            lockable.unlock()
            await second.enqueue(event("d"))

            QueueEncryption.useKeychain(keychain)
            #expect(try await nextLaunchLoads(suite) == ["a", "b", "c", "d"])
        }

        /// An earlier launch saved `names` under `limit`; returns its Keychain, locked.
        private func lockedAfterSaving(
            _ suite: String, _ names: [String], limit: Int = 10_000
        ) async throws
            -> (keychain: QueueEncryption.KeychainCalls, lockable: LockableKeychain)
        {
            let keychain = QueueEncryption.KeychainCalls.inMemory()
            QueueEncryption.useKeychain(keychain)
            let earlier = LuxAnalyticsQueue(userDefaults: try defaults(suite), saveDelay: .zero)
            await earlier.configure(maxSizeHard: limit, overflowStrategy: .dropNewest, eventTTL: 86_400)
            for name in names {
                await earlier.enqueue(event(name))
            }
            let lockable = LockableKeychain(inner: keychain)
            QueueEncryption.useKeychain(lockable.calls)
            return (keychain, lockable)
        }

        /// The app clears the queue (opt-out, "delete my data") before first unlock: the saved
        /// events are deleted unread and don't come back once the device unlocks.
        @Test func aQueueClearedBeforeFirstUnlockStaysCleared() async throws {
            let suite = try freshSuite()
            defer { try? defaults(suite).removePersistentDomain(forName: suite) }
            let (keychain, lockable) = try await lockedAfterSaving(suite, ["a", "b"])
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(suite), saveDelay: .zero)
            await queue.enqueue(event("c"))
            await queue.clear()
            lockable.unlock()
            await queue.enqueue(event("d"))

            #expect(await queue.queueSize == 1)
            QueueEncryption.useKeychain(keychain)
            #expect(try await nextLaunchLoads(suite) == ["d"])
        }

        /// Events tracked before first unlock join the saved queue as new enqueues when it opens,
        /// so the hard limit and the overflow strategy hold across the unlock.
        @Test(arguments: [
            (QueueOverflowStrategy.dropNewest, ["a", "b", "c"]),
            (.dropOldest, ["d", "e", "f"]),
        ])
        func theHardLimitHoldsWhenTheSavedQueueOpens(strategy: QueueOverflowStrategy, saved: [String]) async throws {
            let suite = try freshSuite()
            defer { try? defaults(suite).removePersistentDomain(forName: suite) }
            let (keychain, lockable) = try await lockedAfterSaving(suite, ["a", "b", "c"], limit: 3)
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(suite), saveDelay: .zero)
            await queue.configure(maxSizeHard: 3, overflowStrategy: strategy, eventTTL: 86_400)
            for name in ["d", "e", "f"] {
                await queue.enqueue(event(name))
            }
            lockable.unlock()
            #expect(await queue.queueSize == 3)

            QueueEncryption.useKeychain(keychain)
            #expect(try await nextLaunchLoads(suite) == saved)
        }

        /// Before first unlock a flush takes nothing, so the earlier launch's events still go
        /// first once the device unlocks.
        @Test func aFlushBeforeFirstUnlockTakesNothing() async throws {
            let suite = try freshSuite()
            defer { try? defaults(suite).removePersistentDomain(forName: suite) }
            let (keychain, lockable) = try await lockedAfterSaving(suite, ["a", "b"])
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(suite), saveDelay: .zero)
            await queue.enqueue(event("c"))
            #expect(await queue.dequeue(limit: 10).isEmpty)
            lockable.unlock()
            await queue.enqueue(event("d"))

            QueueEncryption.useKeychain(keychain)
            #expect(try await nextLaunchLoads(suite) == ["a", "b", "c", "d"])
        }

        /// Before first unlock, each operation asks the Keychain for the key once, to try to open
        /// the saved queue, and saves nothing.
        @Test func beforeFirstUnlockEachOperationAsksTheKeychainOnce() async throws {
            let suite = try freshSuite()
            defer { try? defaults(suite).removePersistentDomain(forName: suite) }
            _ = try await lockedAfterSaving(suite, ["a"])
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(suite), saveDelay: .zero)
            let before = QueueEncryption.keychainAttempts
            for index in 0..<10 {
                await queue.enqueue(event("e\(index)"))
            }
            _ = await queue.dequeue(limit: 10)
            #expect(QueueEncryption.keychainAttempts - before == 11)
        }

        /// Whether the device has been unlocked since boot, shared by the locked stand-ins.
        final class FirstUnlock: Sendable {
            private let locked = Mutex(true)

            var isLocked: Bool {
                locked.withLock { $0 }
            }

            func unlock() {
                locked.withLock { $0 = false }
            }
        }

        /// UserDefaults as a launch before first unlock may read it: its file is protected until
        /// first unlock too, so reads come back empty until then.
        final class LockableDefaults: UserDefaults, @unchecked Sendable {
            private let device: FirstUnlock

            init?(suiteName: String, device: FirstUnlock) {
                self.device = device
                super.init(suiteName: suiteName)
            }

            override func data(forKey defaultName: String) -> Data? {
                device.isLocked ? nil : super.data(forKey: defaultName)
            }

            override func object(forKey defaultName: String) -> Any? {
                device.isLocked ? nil : super.object(forKey: defaultName)
            }
        }

        /// Before first unlock, UserDefaults reads empty as well as the Keychain being locked:
        /// the queue doesn't take the empty read for "nothing saved", and loses nothing.
        @Test func aSavedQueueUserDefaultsCantReadYetIsKept() async throws {
            let suite = try freshSuite()
            defer { try? defaults(suite).removePersistentDomain(forName: suite) }
            let (keychain, lockable) = try await lockedAfterSaving(suite, ["a", "b"])
            let device = FirstUnlock()
            let queue = LuxAnalyticsQueue(userDefaults: try #require(LockableDefaults(suiteName: suite, device: device)), saveDelay: .zero)
            await queue.enqueue(event("c"))
            lockable.unlock()
            device.unlock()
            await queue.enqueue(event("d"))

            QueueEncryption.useKeychain(keychain)
            #expect(try await nextLaunchLoads(suite) == ["a", "b", "c", "d"])
        }

        /// configure() runs before first unlock, and the saved queue has expired since: when the
        /// queue opens, the expired events are dropped before the waiting ones join, so they
        /// can't take the room fresh events need.
        @Test func savedEventsPastTheirTTLAreDroppedWhenTheQueueOpens() async throws {
            let suite = try freshSuite()
            defer { try? defaults(suite).removePersistentDomain(forName: suite) }
            let (_, lockable) = try await lockedAfterSaving(suite, ["a", "b", "c"], limit: 3)
            try await Task.sleep(for: .milliseconds(200))
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(suite), saveDelay: .zero)
            await queue.configure(maxSizeHard: 3, overflowStrategy: .dropNewest, eventTTL: 0.1)
            await queue.enqueue(event("d"))
            lockable.unlock()
            await queue.enqueue(event("e"))
            #expect(await queue.dequeue(limit: 100).map(\.event.name) == ["d", "e"])
        }
    }
}
