import Foundation
import Security
import Synchronization
import Testing

@testable import LuxAnalytics

extension GlobalStateTests {
    /// Seeded random sequences of what a real app does to the queue (track, flush, every server
    /// answer, the clock, clear, a relaunch with batches in flight, locked or with a Keychain that
    /// fails for good, the unlock): every kept event is accounted for exactly once, nothing is
    /// sent twice in one process, and the saved queue never passes the hard limit.
    @Suite(.serialized)
    struct QueueAccountingTests {
        static let suite = "LuxAnalyticsTests.queueAccounting"

        static func defaults() throws -> UserDefaults {
            try #require(UserDefaults(suiteName: suite))
        }

        private func emptySuite() throws {
            try Self.defaults().removePersistentDomain(forName: Self.suite)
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

        struct SplitMix: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return z ^ (z >> 31)
            }
        }

        /// A Keychain that can be locked (before first unlock) or broken (failing for good).
        final class Lockable: Sendable {
            private let locked = Mutex(false)
            private let broken = Mutex(false)
            private let inner = QueueEncryption.KeychainCalls.inMemory()
            func set(_ value: Bool) { locked.withLock { $0 = value } }
            func setBroken(_ value: Bool) { broken.withLock { $0 = value } }
            var isLocked: Bool { locked.withLock { $0 } }
            var isBroken: Bool { broken.withLock { $0 } }
            var isClosedOrUnsaved: Bool { isLocked || isBroken }
            var calls: QueueEncryption.KeychainCalls {
                QueueEncryption.KeychainCalls(
                    copyKey: { [self] in
                        if isBroken { return (errSecMissingEntitlement, nil) }
                        return isLocked ? (errSecInteractionNotAllowed, nil) : inner.copyKey()
                    },
                    addKey: { [self] data in
                        if isBroken { return errSecMissingEntitlement }
                        return isLocked ? errSecInteractionNotAllowed : inner.addKey(data)
                    },
                    deleteKey: {})
            }
        }

        /// Where the kept events went, by what the test saw.
        struct Tally {
            var kept = 0
            var rejected = 0
            var sent = 0
            var refused = 0
            var abandoned = 0
            var cleared = 0
            /// Held only in memory by a process that couldn't save, then gone with it.
            var lost = 0
            /// In the saved queue of an earlier launch, unread while the Keychain is locked.
            var carried = 0
        }

        /// One seeded run of app actions against a queue.
        struct Simulation {
            let seed: Int
            let strategy: QueueOverflowStrategy
            let hardLimit: Int
            let keychain = Lockable()
            var rng: SplitMix
            var queue: LuxAnalyticsQueue
            var now = Date()
            var tally = Tally()
            var inFlight: [[QueuedEvent]] = []
            /// Ids that left the queue in this process: they must never be sent again.
            var gone = Set<String>()
            var log: [String] = []
            var counter = 0

            static let maxRetries = 2

            init(seed: Int) async throws {
                self.seed = seed
                strategy = [QueueOverflowStrategy.dropOldest, .dropNewest, .dropAll][seed % 3]
                hardLimit = 1 + (seed / 3) % 6
                rng = SplitMix(state: UInt64(seed) &* 7919 &+ 17)
                QueueEncryption.useKeychain(keychain.calls)
                queue = try await Self.launch(hardLimit: hardLimit, strategy: strategy)
            }

            static func launch(hardLimit: Int, strategy: QueueOverflowStrategy) async throws -> LuxAnalyticsQueue {
                let queue = LuxAnalyticsQueue(userDefaults: try QueueAccountingTests.defaults(), saveDelay: .zero)
                await queue.configure(maxSizeHard: hardLimit, overflowStrategy: strategy, eventTTL: 40)
                return queue
            }

            var context: String {
                "seed \(seed) \(strategy) limit \(hardLimit): \(log)"
            }

            mutating func step() async throws {
                switch Int(rng.next() % 20) {
                case 0..<7: await track()
                case 7..<10: await flush()
                case 10..<15: await answer()
                case 15..<17: now = now.addingTimeInterval(Double(rng.next() % 25))
                case 17: await clear()
                case 18: try await relaunch()
                default: unlock()
                }
                let saved = await queue.getQueueStats().totalEvents
                #expect(saved <= hardLimit, "\(saved) saved: \(context)")
            }

            mutating func track() async {
                counter += 1
                let kept = await queue.enqueue(
                    AnalyticsEvent(
                        name: "e\(counter)", timestamp: "2026-01-01T00:00:00Z", userId: nil, sessionId: nil, metadata: [:]))
                if kept { tally.kept += 1 } else { tally.rejected += 1 }
                log.append("track e\(counter) \(kept ? "kept" : "rejected")")
            }

            mutating func flush() async {
                let batch = await queue.dequeue(limit: 1 + Int(rng.next() % 4), now: now)
                let ids = batch.map(\.event.id)
                let flying = Set(inFlight.flatMap { $0.map(\.event.id) })
                log.append("flush \(batch.map(\.event.name))")
                #expect(Set(ids).count == ids.count, "batch has duplicates: \(context)")
                #expect(Set(ids).isDisjoint(with: flying), "sent while already in flight: \(context)")
                #expect(Set(ids).isDisjoint(with: gone), "an event that left the queue came back: \(context)")
                if !batch.isEmpty { inFlight.append(batch) }
            }

            /// The server answers one batch in flight, picked at random.
            mutating func answer() async {
                guard !inFlight.isEmpty else { return }
                let batch = inFlight.remove(at: Int(rng.next() % UInt64(inFlight.count)))
                let ids = batch.map(\.event.id)
                switch rng.next() % 6 {
                case 0, 1:  // 2xx
                    tally.sent += await queue.finish(batch).count
                    gone.formUnion(ids)
                case 2:  // 400, or 413 for one event
                    tally.refused += await queue.finish(batch).count
                    gone.formUnion(ids)
                case 3:  // 429, or 413 for more than one event
                    let still = Set(await queue.stillQueued(batch).map(\.event.id))
                    await queue.returnToFront(batch)
                    gone.formUnion(ids.filter { !still.contains($0) })
                default:  // 5xx or a network error
                    await failed(batch)
                }
                log.append("answer \(batch.map(\.event.name))")
            }

            /// As `handleRetryableFailure` settles a failed batch.
            mutating func failed(_ batch: [QueuedEvent]) async {
                let still = Set(await queue.stillQueued(batch).map(\.event.id))
                var giveUp: [QueuedEvent] = []
                var retries: [QueuedEvent] = []
                for queuedEvent in batch {
                    guard queuedEvent.shouldRetry(maxRetries: Self.maxRetries) else {
                        giveUp.append(queuedEvent)
                        continue
                    }
                    var retry = queuedEvent
                    retry.recordFailedAttempt(at: now)
                    retries.append(retry)
                }
                tally.abandoned += await queue.finish(giveUp).count
                await queue.retry(retries)
                gone.formUnion(giveUp.map(\.event.id))
                gone.formUnion(batch.map(\.event.id).filter { !still.contains($0) })
            }

            mutating func clear() async {
                tally.cleared += await queue.getQueueStats().totalEvents
                // A queue that hasn't read the saved queue doesn't count it; clear() deletes it.
                if keychain.isClosedOrUnsaved {
                    tally.cleared += tally.carried
                    tally.carried = 0
                }
                for batch in inFlight { gone.formUnion(batch.map(\.event.id)) }
                await queue.clear()
                log.append("clear")
            }

            /// The process dies with its batches in flight, and the next one starts: normally,
            /// before first unlock, or with a Keychain that fails for good.
            mutating func relaunch() async throws {
                let held = await queue.getQueueStats().totalEvents
                if keychain.isClosedOrUnsaved { tally.lost += held } else { tally.carried = held }
                inFlight.removeAll()
                let mode = rng.next() % 5
                keychain.set(mode < 2)
                keychain.setBroken(mode == 2)
                QueueEncryption.useKeychain(keychain.calls)  // a new process: no key cached
                queue = try await Self.launch(hardLimit: hardLimit, strategy: strategy)
                log.append("relaunch \(mode)")
            }

            mutating func unlock() {
                guard keychain.isLocked else { return }
                keychain.set(false)
                log.append("unlock")
            }

            /// End in a process that can read the saved queue, every batch in flight answered 2xx.
            /// Returns the events left in the queue.
            mutating func settle() async throws -> Int {
                if keychain.isBroken {
                    tally.lost += await queue.getQueueStats().totalEvents
                    inFlight.removeAll()
                    keychain.setBroken(false)
                    QueueEncryption.useKeychain(keychain.calls)
                    queue = try await Self.launch(hardLimit: hardLimit, strategy: strategy)
                }
                keychain.set(false)
                for batch in inFlight {
                    tally.sent += await queue.finish(batch).count
                }
                return await queue.getQueueStats().totalEvents
            }
        }

        /// Every event `enqueue` kept ends in exactly one place: sent (a 2xx it was still queued
        /// for), refused (4xx, 413 alone), abandoned, dropped by the hard limit, expired, cleared,
        /// still in the queue, or lost with a process that couldn't save it. Two seeds for each
        /// strategy and hard limit (1-6).
        @Test(arguments: 0..<36)
        func everyKeptEventIsAccountedForOnce(seed: Int) async throws {
            try emptySuite()
            defer { try? emptySuite() }
            let recording = record()
            defer { recording.stop() }
            var run = try await Simulation(seed: seed)
            for _ in 0..<80 {
                try await run.step()
            }
            let remaining = try await run.settle()
            try await Task.sleep(for: .milliseconds(150))

            var dropped = 0
            var expired = 0
            for notification in recording.read() {
                if case .eventsDropped(let count, _) = notification { dropped += count }
                if case .eventsExpired(let events) = notification { expired += events.count }
            }
            let tally = run.tally
            let accounted =
                tally.sent + tally.refused + tally.abandoned + (dropped - tally.rejected) + expired + tally.cleared
                + remaining + tally.lost
            #expect(
                tally.kept == accounted,
                "kept \(tally.kept), accounted \(accounted) (\(tally), dropped \(dropped), expired \(expired)): \(run.context)")
        }
    }
}
