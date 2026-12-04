import Foundation

/// Statistics about the event queue
public struct QueueStats: Sendable, Codable {
    public let totalEvents: Int
    public let totalSizeBytes: Int
    public let oldestEventAge: TimeInterval?
    public let newestEventAge: TimeInterval?
    /// Queued events that have failed at least once and are waiting to be retried.
    public let retryingEvents: Int
}

/// Actor-based queue for thread-safe event management with retry logic
actor LuxAnalyticsQueue {
    static let shared = LuxAnalyticsQueue()
    private let queueKey = "com.luxardolabs.LuxAnalytics.eventQueue.v2"
    private let userDefaults: UserDefaults

    /// The pending events, in queue order. While the queue is closed they are only this
    /// launch's, held in memory.
    private var events: [QueuedEvent] = []

    /// Whether the queue is open (see `open()`). Until then nothing is saved and nothing is sent.
    private var isOpen = false

    /// Whether this process may save the queue: only once it has read what was saved (or found
    /// nothing), so it never writes over saved events it hasn't read. A queue that opened
    /// without a key (the Keychain fails for good) runs from memory and saves nothing.
    private var canSave = false

    /// Whether `configure` has set the limits. Until then `eventTTL` is the default, not the
    /// app's, so opening the queue doesn't clean expired events: `configure` does.
    private var isConfigured = false

    /// Events a flush has taken and the server hasn't answered for yet. They stay in the saved
    /// queue, ahead of `events`, until `finish`, `returnToFront` or `retry` settles them: a
    /// process that dies mid-send (terminate, an expired background task) loads them again at
    /// the next launch and resends them. The server dedupes on the event id.
    private var inFlight: [QueuedEvent] = []

    /// Ids of in-flight events that `clear()` removed. The server's answer for them may still
    /// come; when it does, they are settled without coming back into the queue.
    private var clearedInFlight: Set<String> = []

    /// Limits from the active configuration (see `configure(maxSizeHard:overflowStrategy:eventTTL:)`).
    private var maxSizeHard = LuxAnalyticsDefaults.maxQueueSizeHard
    private var overflowStrategy = LuxAnalyticsDefaults.overflowStrategy
    private var eventTTL = LuxAnalyticsDefaults.eventTTL

    /// How long a change waits before the queue is written, so a burst of changes is written
    /// once. `saveNow()` writes at once.
    private var saveDelay: Duration

    /// The write a change scheduled, until it runs.
    private var pendingSave: Task<Void, Never>?

    /// Whether the app is active in the foreground: only then are saves batched.
    private let isAppActive: @Sendable () -> Bool

    /// The SDK uses `shared`. Tests build their own, on their own UserDefaults, to check how a
    /// queue saved by an earlier launch is loaded.
    init(
        userDefaults: UserDefaults = .standard,
        saveDelay: Duration = .seconds(1),
        isAppActive: @escaping @Sendable () -> Bool = { AppActivity.isActive }
    ) {
        self.userDefaults = userDefaults
        self.saveDelay = saveDelay
        self.isAppActive = isAppActive
    }

    /// Read the saved queue, once, before the first operation that needs it. Every operation
    /// calls this first, so an enqueue can never save over the previous launch's events.
    ///
    /// While the saved queue can't be read yet (no key: the Keychain is locked before first
    /// unlock), the queue stays closed: events tracked meanwhile wait in memory under the hard
    /// limit, a flush takes nothing, and nothing is saved. The first operation that finds a key
    /// opens it: the saved events load first, and the waiting ones follow as new enqueues.
    /// - Returns: whether the queue is open.
    @discardableResult
    private func open() -> Bool {
        guard !isOpen else { return true }
        guard let found = loadQueue() else { return false }
        isOpen = true
        var saved: [QueuedEvent] = []
        if case .read(let events) = found {
            saved = events
            canSave = true
        }
        // Versions before queue encryption kept the queue here in plaintext. It isn't
        // migrated; delete it so unencrypted events don't stay on disk.
        userDefaults.removeObject(forKey: Self.plaintextQueueKey)
        let waiting = events
        events = saved
        // configure() may have run while the queue was closed: drop saved events past their TTL
        // before the waiting ones join, so expired events never crowd out fresh ones.
        if isConfigured {
            cleanExpiredEvents()
            applyHardLimit()
        }
        for queuedEvent in waiting {
            append(queuedEvent)
        }
        if !waiting.isEmpty {
            saveQueue()
        }
        return true
    }

    /// Apply the configuration's queue limits, and drop anything already past its TTL.
    func configure(maxSizeHard: Int, overflowStrategy: QueueOverflowStrategy, eventTTL: TimeInterval) {
        batchSizeCap = Int.max
        self.maxSizeHard = max(1, maxSizeHard)
        self.overflowStrategy = overflowStrategy
        self.eventTTL = eventTTL
        isConfigured = true
        open()
        cleanExpiredEvents()
        applyHardLimit()
    }

    /// Bring the pending events under the hard limit by the overflow strategy: a saved queue
    /// written under a higher limit (an earlier version of the app) loads over it.
    private func applyHardLimit() {
        let excess = min(savedCount - maxSizeHard, events.count)
        guard excess > 0 else { return }
        switch overflowStrategy {
        case .dropOldest:
            events.removeFirst(excess)
            notifyDropped(excess, reason: .dropOldest)
        case .dropNewest:
            events.removeLast(excess)
            notifyDropped(excess, reason: .dropNewest)
        case .dropAll:
            let count = events.count
            events.removeAll()
            notifyDropped(count, reason: .dropAll)
        }
        saveQueue()
    }

    var queueSize: Int {
        open()
        return events.count
    }

    /// Add an event and save the queue.
    /// - Returns: false when the hard limit dropped the event instead (`.dropNewest`).
    @discardableResult
    func enqueue(_ event: AnalyticsEvent) -> Bool {
        open()
        let kept = append(QueuedEvent(event: event))
        saveQueue()
        return kept
    }

    /// Append an event, applying the overflow strategy when the queue is at its hard limit.
    /// - Returns: false when the strategy dropped the event itself.
    @discardableResult
    private func append(_ queuedEvent: QueuedEvent) -> Bool {
        guard makeRoom() else {
            notifyDropped(1, reason: .dropNewest)
            return false
        }
        events.append(queuedEvent)
        return true
    }

    /// Take up to `limit` events that are ready to send, in queue order, and hold them in flight
    /// until the server's answer settles them. Events still inside their retry backoff stay queued.
    func dequeue(limit: Int) -> [QueuedEvent] {
        dequeue(limit: limit, now: Date())
    }

    func dequeue(limit: Int, now: Date) -> [QueuedEvent] {
        guard open() else { return [] }
        cleanExpiredEvents(now: now)
        var eventsToSend: [QueuedEvent] = []
        var remaining: [QueuedEvent] = []
        for queuedEvent in events {
            if eventsToSend.count < limit && queuedEvent.isReady(at: now) {
                eventsToSend.append(queuedEvent)
            } else {
                remaining.append(queuedEvent)
            }
        }
        if !eventsToSend.isEmpty {
            events = remaining
            inFlight += eventsToSend
            saveQueue()
        }
        return eventsToSend
    }

    // MARK: - Queue Management

    /// Drop events older than the configured TTL and report them as expired.
    private func cleanExpiredEvents(now: Date = Date()) {
        let expired = events.filter { now.timeIntervalSince($0.queuedAt) > eventTTL }
        guard !expired.isEmpty else { return }
        events.removeAll { now.timeIntervalSince($0.queuedAt) > eventTTL }
        saveQueue()
        SecureLogger.log("Dropped \(expired.count) expired events from the queue", category: .queue, level: .info)
        let expiredEvents = expired.map(\.event)
        Task { await LuxAnalytics.notifyEventsExpired(expiredEvents) }
    }

    /// The events the saved queue holds: pending and in flight. The hard limit applies to it.
    private var savedCount: Int {
        inFlight.count + events.count
    }

    /// Make room for one more event under the hard limit. In-flight events are the oldest; one
    /// dropped here leaves the saved queue and doesn't come back whatever the server answers
    /// (its send, already on its way, may still deliver it).
    /// - Returns: false when the strategy is `.dropNewest` and the new event should be dropped.
    private func makeRoom() -> Bool {
        guard savedCount >= maxSizeHard else { return true }
        SecureLogger.log(
            "Queue at its limit (\(maxSizeHard) events), applying \(overflowStrategy)", category: .queue, level: .warning)
        switch overflowStrategy {
        case .dropNewest:
            return false
        case .dropOldest:
            let toRemove = savedCount - maxSizeHard + 1
            let fromFlight = min(toRemove, inFlight.count)
            dropInFlight(fromFlight)
            events.removeFirst(toRemove - fromFlight)
            notifyDropped(toRemove, reason: .dropOldest)
        case .dropAll:
            let toRemove = savedCount
            dropInFlight(inFlight.count)
            events.removeAll()
            notifyDropped(toRemove, reason: .dropAll)
        }
        return true
    }

    /// Drop the oldest `count` in-flight events from the saved queue, for good.
    private func dropInFlight(_ count: Int) {
        clearedInFlight.formUnion(inFlight.prefix(count).map(\.event.id))
        inFlight.removeFirst(count)
    }

    private func notifyDropped(_ count: Int, reason: QueueOverflowStrategy) {
        Task { await LuxAnalytics.notifyEventsDropped(count: count, reason: reason) }
    }

    // MARK: - Persistence

    /// Where versions before queue encryption kept the queue, unencrypted.
    static let plaintextQueueKey = "com.luxardolabs.LuxAnalytics.eventQueue"

    /// What loading found.
    private enum SavedQueue {
        /// The saved events: none if nothing was saved, or if what was saved can never be read
        /// (the key that sealed it is gone).
        case read([QueuedEvent])
        /// The Keychain fails for good, so whatever is saved stays unread.
        case unread
    }

    /// The persisted queue. Nil while the Keychain is locked before first unlock: UserDefaults,
    /// protected the same way, may read as empty then, so the key is asked for before an empty
    /// read is believed.
    private func loadQueue() -> SavedQueue? {
        switch QueueEncryption.lookUpKey() {
        case .locked: return nil
        case .unavailable: return .unread
        case .key: break
        }
        guard let encryptedData = userDefaults.data(forKey: queueKey) else { return .read([]) }
        guard let decrypted = QueueEncryption.decrypt(encryptedData),
            let events = JSONCoders.decode([QueuedEvent].self, from: decrypted)
        else { return .read([]) }
        return .read(events)
    }

    /// While the app is active, save the queue after `saveDelay`, once for every change made
    /// meanwhile. Writing the whole encrypted queue on every change costs as much as the queue is
    /// long; a crash before the write loses only what changed since the last one (tracked events;
    /// a batch whose send or answer wasn't written is sent again, and the server drops what it
    /// already has). While the app isn't active (in the background, launched into it, or
    /// terminating) it can be suspended and ended without notice, so every change is written
    /// at once.
    private func saveQueue() {
        guard saveDelay > .zero, isAppActive() else {
            pendingSave?.cancel()
            pendingSave = nil
            writeQueue()
            return
        }
        guard pendingSave == nil else { return }
        let delay = saveDelay
        pendingSave = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            await self?.writePendingSave()
        }
    }

    /// Write the waiting save now, if there is one. The SDK calls it when the app enters the
    /// background, gets a memory warning or terminates: the process may not live out the delay.
    func saveNow() {
        // Events tracked before first unlock wait in memory until the queue opens; open it now
        // (if the device has unlocked since): their merge schedules a save, written below.
        open()
        // Nothing waiting means nothing changed since the last write.
        guard let pendingSave else { return }
        pendingSave.cancel()
        self.pendingSave = nil
        writeQueue()
    }

    private func writePendingSave() {
        guard pendingSave != nil else { return }
        pendingSave = nil
        writeQueue()
    }

    /// Persist the queue, encrypted. Returns false if it couldn't be saved: the queue is closed,
    /// it opened without reading what was saved, or there is no Keychain key.
    @discardableResult
    private func writeQueue() -> Bool {
        guard isOpen, canSave else { return false }
        do {
            let data = try JSONCoders.encoder.encode(inFlight + events)
            guard let encrypted = QueueEncryption.encrypt(data) else { return false }
            userDefaults.set(encrypted, forKey: queueKey)
            return true
        } catch {
            SecureLogger.log("Failed to save queue: \(error)", category: .queue, level: .error)
            return false
        }
    }

    /// The most events one flush may take, lowered after a 413 so batches fit the server's
    /// body size limit. Lasts until the SDK is configured again.
    private(set) var batchSizeCap = Int.max

    func capBatchSize(at limit: Int) {
        batchSizeCap = max(1, min(batchSizeCap, limit))
    }

    /// After a batch is accepted, double the cap back toward no limit, so one oversized batch
    /// doesn't throttle the rest of the session.
    func relaxBatchSizeCap() {
        let (doubled, overflow) = batchSizeCap.multipliedReportingOverflow(by: 2)
        batchSizeCap = overflow ? Int.max : doubled
    }

    func resetBatchSizeCap() {
        batchSizeCap = Int.max
    }

    /// The server has answered for these events and they leave the queue: sent, or refused for
    /// good. Returns the ones that were still queued: an event the overflow strategy or
    /// `clear()` already removed while it was in flight has been reported, and is left out.
    @discardableResult
    func finish(_ settled: [QueuedEvent]) -> [QueuedEvent] {
        let kept = land(settled)
        saveQueue()
        return kept
    }

    /// Requeue events after a failed attempt (`recordFailedAttempt` already applied), at the
    /// back, under the hard limit, as a new enqueue would be.
    func retry(_ failed: [QueuedEvent]) {
        for queuedEvent in land(failed) {
            append(queuedEvent)
        }
        saveQueue()
    }

    /// The events of a batch in flight that are still queued: not removed by the overflow
    /// strategy or `clear()` while they were in flight, which reported them then.
    func stillQueued(_ batch: [QueuedEvent]) -> [QueuedEvent] {
        batch.filter { !clearedInFlight.contains($0.event.id) }
    }

    /// Take these events out of flight. Returns the ones that may come back into the queue:
    /// all of them, less any that `clear()` removed while they were in flight.
    @discardableResult
    private func land(_ settled: [QueuedEvent]) -> [QueuedEvent] {
        let ids = Set(settled.map(\.event.id))
        inFlight.removeAll { ids.contains($0.event.id) }
        let kept = settled.filter { !clearedInFlight.contains($0.event.id) }
        clearedInFlight.subtract(ids)
        return kept
    }

    /// Put events back at the head of the queue, unchanged (a batch that was split or rate
    /// limited, not failed), then apply the hard limit: events tracked while the batch was out
    /// may have filled the queue.
    func returnToFront(_ returned: [QueuedEvent]) {
        events.insert(contentsOf: land(returned), at: 0)
        let excess = min(savedCount - maxSizeHard, events.count)
        if excess > 0 {
            switch overflowStrategy {
            case .dropOldest:
                events.removeFirst(excess)
                notifyDropped(excess, reason: .dropOldest)
            case .dropNewest:
                events.removeLast(excess)
                notifyDropped(excess, reason: .dropNewest)
            case .dropAll:
                let count = events.count
                events.removeAll()
                notifyDropped(count, reason: .dropAll)
            }
        }
        saveQueue()
    }

    /// Close the queue and forget this process's state, as a new launch finds it. For tests:
    /// `shared` lives as long as the test process, and each test starts as a launch would,
    /// saving after `saveDelay` (at once by default, so a test can read what was saved).
    func relaunchForTesting(saveDelay: Duration = .zero) {
        pendingSave?.cancel()
        pendingSave = nil
        self.saveDelay = saveDelay
        events = []
        inFlight = []
        clearedInFlight = []
        isOpen = false
        canSave = false
        isConfigured = false
        maxSizeHard = LuxAnalyticsDefaults.maxQueueSizeHard
        overflowStrategy = LuxAnalyticsDefaults.overflowStrategy
        eventTTL = LuxAnalyticsDefaults.eventTTL
        batchSizeCap = Int.max
    }

    func clear() {
        // Delete the saved queue directly: it may be unreadable now (no key yet, or the Keychain
        // fails for good) and so can't be rewritten, and it must not come back later.
        userDefaults.removeObject(forKey: queueKey)
        open()
        events.removeAll()
        clearedInFlight.formUnion(inFlight.map(\.event.id))
        inFlight.removeAll()
        saveQueue()
        SecureLogger.log("Queue cleared", category: .queue, level: .info)
    }
}

// MARK: - Stats

extension LuxAnalyticsQueue {
    /// Stats over the saved queue: pending events and any batch on its way, as the hard limit
    /// counts them.
    func getQueueStats() -> QueueStats {
        open()
        let now = Date()
        let queued = inFlight + events
        // Queue order isn't age order: a batch in flight can be newer than events held back by
        // their retry backoff, and a retried event goes to the back.
        let queuedTimes = queued.map(\.queuedAt)
        let oldestEventAge = queuedTimes.min().map { now.timeIntervalSince($0) }
        let newestEventAge = queuedTimes.max().map { now.timeIntervalSince($0) }

        // Calculate total size
        let totalSizeBytes = queued.reduce(0) { total, event in
            total + (JSONCoders.encode(event)?.count ?? 0)
        }

        return QueueStats(
            totalEvents: queued.count,
            totalSizeBytes: totalSizeBytes,
            oldestEventAge: oldestEventAge,
            newestEventAge: newestEventAge,
            retryingEvents: queued.filter { $0.retryCount > 0 }.count
        )
    }
}
