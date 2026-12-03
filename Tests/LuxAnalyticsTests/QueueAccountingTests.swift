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
        private static let suite = "LuxAnalyticsTests.queueAccounting"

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

        /// Every event `enqueue` kept ends in exactly one place: sent (a 2xx it was still queued
        /// for), refused (4xx, 413 alone), abandoned, dropped by the hard limit, expired, cleared,
        /// still in the queue, or lost with a process that couldn't save it. Two seeds for each
        /// strategy and hard limit (1-6).
        @Test(arguments: 0..<36)
        func everyKeptEventIsAccountedForOnce(seed: Int) async throws {
            try emptySuite()
            defer { try? emptySuite() }
            let keychain = Lockable()
            QueueEncryption.useKeychain(keychain.calls)
            var rng = SplitMix(state: UInt64(seed) &* 7919 &+ 17)
            let strategies: [QueueOverflowStrategy] = [.dropOldest, .dropNewest, .dropAll]
            let strategy = strategies[seed % 3]
            let hardLimit = 1 + (seed / 3) % 6
            let ttl: TimeInterval = 40
            let maxRetries = 2

            func makeQueue() async throws -> LuxAnalyticsQueue {
                let queue = LuxAnalyticsQueue(userDefaults: try defaults())
                await queue.configure(maxSizeHard: hardLimit, overflowStrategy: strategy, eventTTL: ttl)
                return queue
            }

            let recording = record()
            defer { recording.stop() }
            var queue = try await makeQueue()
            var simNow = Date()
            var kept = 0
            var rejected = 0
            var sent = 0
            var refused = 0
            var abandoned = 0
            var cleared = 0
            var pending: [[QueuedEvent]] = []
            var gone = Set<String>()
            var log: [String] = []
            var counter = 0
            var lost = 0
            // Events in the saved queue of an earlier launch, unread while the Keychain is locked.
            var carried = 0

            for _ in 0..<80 {
                let op = Int(rng.next() % 20)
                switch op {
                case 0..<7:
                    counter += 1
                    if await queue.enqueue(event("e\(counter)")) {
                        kept += 1
                        log.append("track e\(counter) kept")
                    } else {
                        rejected += 1
                        log.append("track e\(counter) rejected")
                    }
                case 7..<10:
                    let limit = 1 + Int(rng.next() % 4)
                    let batch = await queue.dequeue(limit: limit, now: simNow)
                    let ids = batch.map(\.event.id)
                    let inFlightIds = Set(pending.flatMap { $0.map(\.event.id) })
                    log.append("flush \(batch.map(\.event.name))")
                    #expect(Set(ids).count == ids.count, "seed \(seed): batch has duplicates \(log)")
                    #expect(
                        Set(ids).isDisjoint(with: inFlightIds),
                        "seed \(seed): event sent while already in flight: \(log)")
                    #expect(Set(ids).isDisjoint(with: gone), "seed \(seed): event that left the queue came back: \(log)")
                    if !batch.isEmpty { pending.append(batch) }
                case 10..<15:
                    guard !pending.isEmpty else { continue }
                    let index = Int(rng.next() % UInt64(pending.count))
                    let batch = pending.remove(at: index)
                    let outcome = Int(rng.next() % 6)
                    let names = batch.map(\.event.name)
                    switch outcome {
                    case 0, 1:  // 2xx
                        let still = await queue.finish(batch)
                        sent += still.count
                        gone.formUnion(batch.map(\.event.id))
                        log.append("2xx \(names) kept \(still.count)")
                    case 2:  // 400
                        let still = await queue.finish(batch)
                        refused += still.count
                        gone.formUnion(batch.map(\.event.id))
                        log.append("400 \(names)")
                    case 3:  // 429, or 413 for more than one event
                        let still = Set(await queue.stillQueued(batch).map(\.event.id))
                        await queue.returnToFront(batch)
                        gone.formUnion(batch.map(\.event.id).filter { !still.contains($0) })
                        log.append("429 \(names)")
                    default:  // 5xx or a network error
                        let still = Set(await queue.stillQueued(batch).map(\.event.id))
                        var giveUp: [QueuedEvent] = []
                        var retries: [QueuedEvent] = []
                        for queuedEvent in batch {
                            guard queuedEvent.shouldRetry(maxRetries: maxRetries) else {
                                giveUp.append(queuedEvent)
                                continue
                            }
                            var retry = queuedEvent
                            retry.recordFailedAttempt(at: simNow)
                            retries.append(retry)
                        }
                        let left = await queue.finish(giveUp)
                        await queue.retry(retries)
                        abandoned += left.count
                        gone.formUnion(giveUp.map(\.event.id))
                        gone.formUnion(batch.map(\.event.id).filter { !still.contains($0) })
                        log.append("5xx \(names) abandoned \(left.count)")
                    }
                case 15..<17:
                    simNow = simNow.addingTimeInterval(Double(rng.next() % 25))
                    log.append("advance")
                case 17:
                    let before = await queue.getQueueStats().totalEvents
                    cleared += before
                    // A closed queue's stats don't see the saved queue; clear() deletes it unread.
                    if keychain.isLocked || keychain.isBroken {
                        cleared += carried
                        carried = 0
                    }
                    // Everything in flight now leaves the queue.
                    for batch in pending { gone.formUnion(batch.map(\.event.id)) }
                    await queue.clear()
                    log.append("clear \(before)")
                case 18:
                    // The process dies with its batches in flight; the next launch loads them.
                    // Events still waiting in memory for the first unlock are lost (documented).
                    if keychain.isLocked || keychain.isBroken {
                        lost += await queue.getQueueStats().totalEvents
                    } else {
                        carried = await queue.getQueueStats().totalEvents
                    }
                    pending.removeAll()
                    let mode = rng.next() % 5
                    let lockNext = mode < 2
                    keychain.set(lockNext)
                    keychain.setBroken(mode == 2)
                    // A new process: no key cached.
                    QueueEncryption.useKeychain(keychain.calls)
                    queue = try await makeQueue()
                    log.append(lockNext ? "relaunch locked" : mode == 2 ? "relaunch broken" : "relaunch")
                case 19:
                    if keychain.isLocked {
                        keychain.set(false)
                        log.append("unlock")
                    }
                default:
                    break
                }
                let stats = await queue.getQueueStats()
                #expect(
                    stats.totalEvents <= hardLimit,
                    "seed \(seed) \(strategy) limit \(hardLimit): \(stats.totalEvents) saved: \(log)")
            }

            if keychain.isBroken {
                // What this process held is memory only; the saved queue is the earlier one's.
                lost += await queue.getQueueStats().totalEvents
                pending.removeAll()
                keychain.setBroken(false)
                QueueEncryption.useKeychain(keychain.calls)
                queue = try await makeQueue()
            }
            keychain.set(false)
            // Settle what's still in flight with a 2xx.
            for batch in pending {
                sent += await queue.finish(batch).count
            }
            let remaining = await queue.getQueueStats().totalEvents
            try await Task.sleep(for: .milliseconds(150))
            let seen = recording.read()
            var dropped = 0
            var expired = 0
            for notification in seen {
                switch notification {
                case .eventsDropped(let count, _): dropped += count
                case .eventsExpired(let events): expired += events.count
                default: break
                }
            }
            let accounted = sent + refused + abandoned + (dropped - rejected) + expired + cleared + remaining + lost
            #expect(
                kept == accounted,
                """
                seed \(seed) \(strategy) limit \(hardLimit): kept \(kept) but accounted \(accounted) \
                (sent \(sent) refused \(refused) abandoned \(abandoned) dropped \(dropped) rejected \(rejected) \
                expired \(expired) cleared \(cleared) remaining \(remaining) lost \(lost)) \(log)
                """)
        }
    }
}
