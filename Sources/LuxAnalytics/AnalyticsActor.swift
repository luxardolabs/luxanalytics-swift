import CryptoKit
import Foundation

#if canImport(UIKit)
import UIKit
#endif

/// A NotificationCenter observer token that can cross into the actor.
///
/// `NSObjectProtocol` isn't `Sendable`, so the token can't be handed from the
/// main actor (where it's registered) to `AnalyticsActor` (which keeps it) without
/// a wrapper. `@unchecked` is sound here: the token is opaque, never mutated,
/// and only ever passed back to `NotificationCenter.removeObserver(_:)`, which
/// is thread-safe.
struct ObserverToken: @unchecked Sendable {
    let value: NSObjectProtocol
}

/// Actor that handles all analytics operations in a thread-safe manner
actor AnalyticsActor {
    private let configuration: LuxAnalyticsConfiguration
    private var currentUserId: String?
    private var currentSessionId: String?
    private var flushTask: Task<Void, Never>?
    private var notificationObservers: [ObserverToken] = []
    /// Set by `cleanup()`. Observer registration runs in a Task, so it can finish after a
    /// cleanup; a stopped actor removes such a late observer instead of keeping it.
    private var stopped = false

    init(configuration: LuxAnalyticsConfiguration) {
        self.configuration = configuration
    }

    func setUser(_ userId: String?) {
        self.currentUserId = userId
        SecureLogger.log(Self.identityLogMessage("User", userId), category: .general, level: .debug)
    }

    func setSession(_ sessionId: String?) {
        self.currentSessionId = sessionId
        SecureLogger.log(Self.identityLogMessage("Session", sessionId), category: .general, level: .debug)
    }

    /// What the debug log says about a user or session id: whether one is set, never the id.
    /// Redaction only catches pattern-shaped data (emails, UUIDs), not a plain user name.
    static func identityLogMessage(_ kind: String, _ id: String?) -> String {
        id == nil ? "\(kind) cleared" : "\(kind) set"
    }

    func getUserId() -> String? {
        return currentUserId
    }

    func getSessionId() -> String? {
        return currentSessionId
    }

    func setupAutoFlush() {
        flushTask?.cancel()
        flushTask = Task {
            for await _ in AsyncTimer.schedule(every: .seconds(configuration.autoFlushInterval)) {
                await LuxAnalytics.flush()
            }
        }
    }

    func setupAppLifecycleObservers() {
        #if canImport(UIKit)
        Task { @MainActor in
            await self.registerNotificationObservers()
        }
        #endif
    }

    #if canImport(UIKit)
    /// Every lifecycle observer is registered in this one main-actor step, with no suspension
    /// between them, and the app's state is read after: no notification can fall between the
    /// read and the observers that follow it. The tokens reach the actor after.
    @MainActor
    private func registerNotificationObservers() async {
        let tokens = activityObservers() + lifecycleObservers()
        AppActivity.set(UIApplication.shared.applicationState == .active)
        await addNotificationObservers(tokens)
    }

    /// Saves are batched only while the app is active (`AppActivity`): follow it.
    @MainActor
    private func activityObservers() -> [ObserverToken] {
        let activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: nil
        ) { _ in
            AppActivity.set(true)
        }
        let resignObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: nil
        ) { _ in
            AppActivity.set(false)
            Task {
                await LuxAnalyticsQueue.shared.saveNow()
            }
        }
        return [ObserverToken(value: activeObserver), ObserverToken(value: resignObserver)]
    }

    /// Entering the background, terminating and a memory warning each save, and flush.
    @MainActor
    private func lifecycleObservers() -> [ObserverToken] {
        let backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            AppActivity.set(false)
            Task { [weak self] in
                await self?.handleAppBackground()
            }
        }
        let terminateObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { _ in
            // From here every change is written at once. Best effort: the process may exit
            // before this Task ends. Save first, so events waiting for the batched save are
            // written; a batch in flight stays saved until the server answers, so the next
            // launch sends it.
            AppActivity.set(false)
            Task {
                await LuxAnalyticsQueue.shared.saveNow()
                await LuxAnalytics.flush()
            }
        }
        let memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { [weak self] in
                await self?.handleMemoryWarning()
            }
        }
        return [
            ObserverToken(value: backgroundObserver),
            ObserverToken(value: terminateObserver),
            ObserverToken(value: memoryObserver),
        ]
    }
    #endif

    func cleanup() {
        stopped = true
        flushTask?.cancel()
        flushTask = nil
        removeLifecycleObservers()
    }

    /// Whether the autoflush task or any lifecycle observer is still registered.
    var hasLiveResources: Bool {
        flushTask != nil || !notificationObservers.isEmpty
    }

    func debugLog(_ message: String) {
        SecureLogger.log(message, category: .general, level: .debug)
    }

    private func handleMemoryWarning() async {
        debugLog("Received memory warning")

        // A memory warning can precede the app being killed: write what the coalesced save
        // hasn't yet.
        await LuxAnalyticsQueue.shared.saveNow()

        // Get current queue stats
        let stats = await LuxAnalyticsQueue.shared.getQueueStats()

        // If queue is large, flush it
        if stats.totalEvents > (configuration.maxQueueSize / 2) {
            debugLog("Flushing \(stats.totalEvents) events due to memory warning")
            await LuxAnalytics.flush()
        }

        // Clear any cached data
        // Note: Our current implementation doesn't have much in-memory cache
        // but this is where you'd clear it if needed
    }

    private func removeLifecycleObservers() {
        #if canImport(UIKit)
        unregisterNotificationObservers()
        #endif
    }

    private func addNotificationObservers(_ observers: [ObserverToken]) {
        guard !stopped else {
            for observer in observers {
                NotificationCenter.default.removeObserver(observer.value)
            }
            return
        }
        notificationObservers += observers
    }

    private func unregisterNotificationObservers() {
        // NotificationCenter.removeObserver is thread-safe — no need to hop to MainActor
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer.value)
        }
        notificationObservers.removeAll()
    }

    private func handleAppBackground() async {
        debugLog("App entering background - triggering flush")

        #if canImport(UIKit)
        // Request background task
        await BackgroundTaskManager.shared.runBackgroundTask { [weak self] in
            guard let self = self else { return }

            // A suspended app can be killed without notice: write what the coalesced save
            // hasn't yet, before the flush.
            await LuxAnalyticsQueue.shared.saveNow()

            // Flush events, then write how the server answered before the app is suspended
            await LuxAnalytics.flush()
            await LuxAnalyticsQueue.shared.saveNow()
            await self.debugLog("Background flush completed")
        }
        #else
        // On non-iOS platforms, just flush immediately
        await LuxAnalyticsQueue.shared.saveNow()
        await LuxAnalytics.flush()
        await LuxAnalyticsQueue.shared.saveNow()
        #endif
    }

    deinit {
        // Ensure cleanup happens
        #if canImport(UIKit)
        let observers = notificationObservers
        observers.forEach { observer in
            NotificationCenter.default.removeObserver(observer.value)
        }
        #endif
        SecureLogger.log("AnalyticsActor deinit", category: .general, level: .debug)
    }
}
