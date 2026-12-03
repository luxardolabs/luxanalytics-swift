import Foundation
import Security
import Synchronization
import Testing

@testable import LuxAnalytics

extension GlobalStateTests {
    /// How the queue reaches the disk and comes back: always encrypted, never in plaintext, and
    /// a saved queue this launch can't read is left where it is.
    @Suite(.serialized)
    struct QueuePersistenceTests {
        static let queueKey = "com.luxardolabs.LuxAnalytics.eventQueue.v2"

        private func event(_ name: String) -> AnalyticsEvent {
            AnalyticsEvent(name: name, timestamp: "2026-01-01T00:00:00Z", userId: nil, sessionId: nil, metadata: [:])
        }

        /// A Keychain that refuses every call, as one does before first unlock.
        private static let locked = QueueEncryption.KeychainCalls(
            copyKey: { (errSecInteractionNotAllowed, nil) },
            addKey: { _ in errSecInteractionNotAllowed },
            deleteKey: {}
        )

        /// One UserDefaults domain for these tests, emptied before and after each, as a launch
        /// finds it. A name per test would leave an empty plist on the Simulator every run.
        /// Each use opens a new instance: one handed to a queue (an actor) can't be used here too.
        private func freshSuite() throws -> String {
            let suite = "LuxAnalyticsTests.queuePersistence"
            try defaults(suite).removePersistentDomain(forName: suite)
            return suite
        }

        private func defaults(_ suite: String) throws -> UserDefaults {
            try #require(UserDefaults(suiteName: suite))
        }

        /// With no key, an enqueue writes nothing to disk in plaintext.
        @Test func noKeyMeansNothingWrittenInPlaintext() async throws {
            UserDefaults.standard.removeObject(forKey: Self.queueKey)
            QueueEncryption.useKeychain(Self.locked)
            await LuxAnalyticsQueue.shared.enqueue(event("secret-event-name"))
            let blob = UserDefaults.standard.data(forKey: Self.queueKey) ?? Data()
            #expect(!blob.contains(Data("secret-event-name".utf8)), "queue saved in plaintext: \(blob.count) bytes")
        }

        /// With a key, the saved queue exists and is sealed.
        @Test func withAKeyTheQueueIsSavedSealed() async throws {
            UserDefaults.standard.removeObject(forKey: Self.queueKey)
            await LuxAnalyticsQueue.shared.enqueue(event("secret-event-name"))
            let blob = try #require(UserDefaults.standard.data(forKey: Self.queueKey))
            #expect(!blob.contains(Data("secret-event-name".utf8)))
            #expect(QueueEncryption.decrypt(blob) != nil)
        }

        /// A queue saved by an earlier launch loads with that launch's key.
        @Test func aSavedQueueLoadsWithItsKey() async throws {
            let suite = try freshSuite()
            defer { try? defaults(suite).removePersistentDomain(forName: suite) }
            let keychain = QueueEncryption.KeychainCalls.inMemory()
            QueueEncryption.useKeychain(keychain)
            let earlier = LuxAnalyticsQueue(userDefaults: try defaults(suite))
            await earlier.enqueue(event("saved-1"))
            await earlier.enqueue(event("saved-2"))

            QueueEncryption.useKeychain(keychain)  // the next launch: same Keychain, nothing cached
            let next = LuxAnalyticsQueue(userDefaults: try defaults(suite))
            #expect(await next.queueSize == 2)
        }

        /// A saved queue this launch can't decrypt (the Keychain is locked, or the key is gone)
        /// is not deleted at load: loading leaves the saved bytes exactly as they were.
        @Test(arguments: ["locked", "other key"])
        func anUnreadableSavedQueueIsLeftOnDiskAtLoad(_ why: String) async throws {
            let suite = try freshSuite()
            defer { try? defaults(suite).removePersistentDomain(forName: suite) }
            QueueEncryption.useKeychain(.inMemory())
            let earlier = LuxAnalyticsQueue(userDefaults: try defaults(suite))
            await earlier.enqueue(event("saved"))
            let saved = try #require(try defaults(suite).data(forKey: Self.queueKey))

            QueueEncryption.useKeychain(why == "locked" ? Self.locked : .inMemory())
            let next = LuxAnalyticsQueue(userDefaults: try defaults(suite))
            #expect(await next.queueSize == 0)
            #expect(try defaults(suite).data(forKey: Self.queueKey) == saved)
        }

        // MARK: A batch in flight

        /// The names of the events the next launch loads from `suite`, in queue order.
        private func nextLaunchLoads(_ suite: String) async throws -> [String] {
            let next = LuxAnalyticsQueue(userDefaults: try defaults(suite))
            // Ten minutes on: past any retry backoff, well inside the TTL.
            return await next.dequeue(limit: 100, now: Date().addingTimeInterval(600)).map(\.event.name)
        }

        /// A queue on `suite` holding `names`, on an in-memory Keychain.
        private func queue(_ suite: String, holding names: [String]) async throws -> LuxAnalyticsQueue {
            QueueEncryption.useKeychain(.inMemory())
            let queue = LuxAnalyticsQueue(userDefaults: try defaults(suite))
            for name in names {
                await queue.enqueue(event(name))
            }
            return queue
        }

        /// A flush takes a batch, and the process dies before the server answers (it was
        /// terminated, or its background time ran out): the next launch still has the batch,
        /// ahead of the events tracked after it was taken.
        @Test func aBatchInFlightWhenTheProcessDiesLoadsAtTheNextLaunch() async throws {
            let suite = try freshSuite()
            defer { try? defaults(suite).removePersistentDomain(forName: suite) }
            let queue = try await queue(suite, holding: ["a", "b"])
            _ = await queue.dequeue(limit: 10)
            await queue.enqueue(event("c"))
            #expect(try await nextLaunchLoads(suite) == ["a", "b", "c"])
        }

        /// A batch the server answered for (sent, or refused for good) is gone from disk.
        @Test func aFinishedBatchLeavesTheSavedQueue() async throws {
            let suite = try freshSuite()
            defer { try? defaults(suite).removePersistentDomain(forName: suite) }
            let queue = try await queue(suite, holding: ["a", "b", "c"])
            let batch = await queue.dequeue(limit: 2)
            await queue.finish(batch)
            #expect(try await nextLaunchLoads(suite) == ["c"])
        }

        /// A batch put back (split or rate limited) is saved once, where it was.
        @Test func aReturnedBatchIsSavedOnceInItsPlace() async throws {
            let suite = try freshSuite()
            defer { try? defaults(suite).removePersistentDomain(forName: suite) }
            let queue = try await queue(suite, holding: ["a", "b", "c"])
            let batch = await queue.dequeue(limit: 2)
            await queue.returnToFront(batch)
            #expect(try await nextLaunchLoads(suite) == ["a", "b", "c"])
        }

        /// A failed batch requeued for retry is saved once, with its attempt counted.
        @Test func aRetriedBatchIsSavedOnceWithItsAttempt() async throws {
            let suite = try freshSuite()
            defer { try? defaults(suite).removePersistentDomain(forName: suite) }
            let queue = try await queue(suite, holding: ["a", "b"])
            var failed = await queue.dequeue(limit: 1)
            failed[0].recordFailedAttempt()
            await queue.retry(failed)
            let next = LuxAnalyticsQueue(userDefaults: try defaults(suite))
            let loaded = await next.dequeue(limit: 100, now: Date().addingTimeInterval(600))
            #expect(loaded.map(\.event.name) == ["b", "a"])
            #expect(loaded.map(\.retryCount) == [0, 1])
        }

        /// The server's answer to a one-event batch, and what the next launch then loads:
        /// delivered or refused for good, nothing; rate limited, the event as it was; a server
        /// error, the event with its attempt counted. Never two copies.
        @Test(arguments: [
            (200, [Int]()), (400, []), (413, []), (429, [0]), (500, [1]),
        ])
        func theServersAnswerSettlesTheSavedBatch(status: Int, nextLaunchRetryCounts: [Int]) async throws {
            let config = try LuxAnalyticsConfiguration(
                dsn: "https://settle@test.example.com/api/v1/events/settle", autoFlushInterval: 3_600)
            try await LuxAnalytics.initialize(with: config)
            let analytics = await LuxAnalytics.shared
            await LuxAnalyticsQueue.shared.clear()
            await LuxAnalyticsQueue.shared.enqueue(event("answered"))
            let batch = await LuxAnalyticsQueue.shared.dequeue(limit: 10)

            await analytics.handleResponse(statusCode: status, body: Data(), events: batch, config: config)

            let next = LuxAnalyticsQueue(userDefaults: .standard)
            let loaded = await next.dequeue(limit: 100, now: Date().addingTimeInterval(600))
            #expect(loaded.map(\.retryCount) == nextLaunchRetryCounts)
            await LuxAnalyticsQueue.shared.clear()
        }

        /// The user opts out and the queue is cleared while a batch is on its way. Whatever the
        /// server then answers, the cleared events stay gone, in memory and on disk.
        @Test(arguments: [200, 400, 413, 429, 500])
        func aBatchClearedInFlightStaysGoneWhateverTheAnswer(status: Int) async throws {
            let config = try LuxAnalyticsConfiguration(
                dsn: "https://cleared@test.example.com/api/v1/events/cleared", autoFlushInterval: 3_600)
            try await LuxAnalytics.initialize(with: config)
            let analytics = await LuxAnalytics.shared
            await LuxAnalyticsQueue.shared.clear()
            await LuxAnalyticsQueue.shared.enqueue(event("before-opt-out"))
            let batch = await LuxAnalyticsQueue.shared.dequeue(limit: 10)
            await AnalyticsSettings.shared.setEnabled(false)
            await LuxAnalytics.clearQueue()

            await analytics.handleResponse(statusCode: status, body: Data(), events: batch, config: config)

            #expect(await LuxAnalyticsQueue.shared.queueSize == 0)
            let next = LuxAnalyticsQueue(userDefaults: .standard)
            #expect(await next.queueSize == 0)
            await AnalyticsSettings.shared.setEnabled(true)
        }

        /// Batches in flight count toward the hard limit: three rounds of filling the queue and
        /// taking a batch leave at most the limit saved, chosen by the overflow strategy.
        @Test(arguments: [
            (QueueOverflowStrategy.dropNewest, ["r0e0", "r0e1", "r0e2"]),
            (.dropOldest, ["r2e0", "r2e1", "r2e2"]),
            (.dropAll, ["r2e0", "r2e1", "r2e2"]),
        ])
        func batchesInFlightCountTowardTheHardLimit(strategy: QueueOverflowStrategy, saved: [String]) async throws {
            let suite = try freshSuite()
            defer { try? defaults(suite).removePersistentDomain(forName: suite) }
            let queue = try await queue(suite, holding: [])
            await queue.configure(maxSizeHard: 3, overflowStrategy: strategy, eventTTL: 86_400)
            for round in 0..<3 {
                for index in 0..<3 {
                    await queue.enqueue(event("r\(round)e\(index)"))
                }
                _ = await queue.dequeue(limit: 3)
            }
            #expect(try await nextLaunchLoads(suite) == saved)
        }

        /// With a batch in flight filling the limit (a hard limit at or below batchSize), an event
        /// tracked during the send is kept by the configured strategy, which drops in-flight
        /// events from the saved queue and reports them with that strategy. A dropped event
        /// doesn't come back when its send fails.
        @Test(arguments: [
            (QueueOverflowStrategy.dropOldest, 200, 1, ["c"]),
            (.dropOldest, 500, 1, ["c", "b"]),
            (.dropAll, 200, 2, ["c"]),
            (.dropAll, 500, 2, ["c"]),
        ])
        func anEventTrackedWhileABatchFillsTheLimitFollowsTheStrategy(
            strategy: QueueOverflowStrategy, answer: Int, droppedCount: Int, saved: [String]
        ) async throws {
            let suite = try freshSuite()
            defer { try? defaults(suite).removePersistentDomain(forName: suite) }
            let queue = try await queue(suite, holding: [])
            await queue.configure(maxSizeHard: 2, overflowStrategy: strategy, eventTTL: 86_400)
            await queue.enqueue(event("a"))
            await queue.enqueue(event("b"))
            var batch = await queue.dequeue(limit: 2)
            let stream = LuxAnalyticsEvents.eventStream
            await queue.enqueue(event("c"))
            let dropped = await firstDrop(in: stream)
            if answer == 200 {
                await queue.finish(batch)
            } else {
                for index in batch.indices { batch[index].recordFailedAttempt() }
                await queue.retry(batch)
            }
            #expect(dropped?.reason == strategy)
            #expect(dropped?.count == droppedCount)
            #expect(try await nextLaunchLoads(suite) == saved)
        }

        private func firstDrop(
            in stream: AsyncStream<AnalyticsEventNotification>
        ) async -> (count: Int, reason: QueueOverflowStrategy)? {
            await withTaskGroup(of: (count: Int, reason: QueueOverflowStrategy)?.self) { group in
                group.addTask {
                    for await notification in stream {
                        if case .eventsDropped(let count, let reason) = notification {
                            return (count, reason)
                        }
                    }
                    return nil
                }
                group.addTask {
                    try? await Task.sleep(for: .seconds(1))
                    return nil
                }
                let first = await group.next().flatMap { $0 }
                group.cancelAll()
                return first
            }
        }

        // MARK: A launch before first unlock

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
            let first = LuxAnalyticsQueue(userDefaults: try defaults(suite))
            await first.enqueue(event("a"))
            await first.enqueue(event("b"))
            _ = await first.dequeue(limit: 10)

            let lockable = LockableKeychain(inner: keychain)
            QueueEncryption.useKeychain(lockable.calls)
            let second = LuxAnalyticsQueue(userDefaults: try defaults(suite))
            await second.enqueue(event("c"))
            lockable.unlock()
            await second.enqueue(event("d"))

            QueueEncryption.useKeychain(keychain)
            #expect(try await nextLaunchLoads(suite) == ["a", "b", "c", "d"])
        }
    }
}
