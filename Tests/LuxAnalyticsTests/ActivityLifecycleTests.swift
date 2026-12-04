import Foundation
import Testing

@testable import LuxAnalytics

#if canImport(UIKit)
import UIKit
#endif

#if canImport(UIKit)
extension GlobalStateTests {
    /// The activity flag and the batched save through the app's lifecycle: before registration,
    /// a resign alone, a quick resign and return, a memory warning, clear(), off-main posts.
    @Suite(.serialized)
    struct ActivityLifecycleTests {
        private static let queueKey = "com.luxardolabs.LuxAnalytics.eventQueue.v2"

        private static func event(_ name: String) -> AnalyticsEvent {
            AnalyticsEvent(name: name, timestamp: "2026-01-01T00:00:00Z", userId: nil, sessionId: nil, metadata: [:])
        }

        private static func savedNames() -> [String] {
            guard let blob = UserDefaults.standard.data(forKey: queueKey) else { return [] }
            guard let plain = QueueEncryption.decrypt(blob),
                let events = JSONCoders.decode([QueuedEvent].self, from: plain)
            else { return ["<unreadable>"] }
            return events.map(\.event.name)
        }

        private static func config() throws -> LuxAnalyticsConfiguration {
            try LuxAnalyticsConfiguration(
                dsn: "https://activity-test@127.0.0.1:9/api/v1/events/activity", autoFlushInterval: 3_600, maxRetryAttempts: 3)
        }

        private static func block(on gate: DispatchSemaphore) -> DispatchTimeoutResult {
            gate.wait(timeout: .now() + 5)
        }

        private static func blockThread(seconds: TimeInterval) {
            Thread.sleep(forTimeInterval: seconds)
        }

        private func start() async {
            await LuxAnalyticsTestHelper.reset()
            UserDefaults.standard.removeObject(forKey: Self.queueKey)
            await LuxAnalyticsQueue.shared.relaunchForTesting(saveDelay: .seconds(1))
        }

        private func stopSDK() async {
            await LuxAnalyticsTestHelper.reset()
            UserDefaults.standard.removeObject(forKey: Self.queueKey)
        }

        @MainActor
        private func waitForActive() async throws {
            var yields = 0
            while !AppActivity.isActive && yields < 1_000 {
                await Task.yield()
                yields += 1
            }
            try #require(AppActivity.isActive, "registration never read the app active")
        }

        /// Events tracked after initialize returns and before the main-actor registration runs
        /// (main thread busy): the flag is still false, so they are on disk at once.
        @MainActor
        @Test func eventTrackedBeforeRegistrationRunsIsWrittenAtOnce() async throws {
            await start()
            let gate = DispatchSemaphore(value: 0)
            let result = Mutex2()
            Task.detached {
                try? await LuxAnalytics.initialize(with: try Self.config())
                let flag = AppActivity.isActive
                await LuxAnalyticsQueue.shared.enqueue(Self.event("in-gap"))
                result.set(flag: flag, saved: Self.savedNames())
                gate.signal()
            }
            // Hold the main thread so the registration stays queued behind it.
            let waited = Self.block(on: gate)
            try #require(waited == .success)
            try await waitForActive()
            let (flag, saved) = result.get()
            await stopSDK()
            #expect(!flag, "flag active before the registration ran")
            #expect(saved.contains("in-gap"), "event tracked before registration not on disk: \(saved)")
        }

        /// While active, a pending save; the app resigns active only (Control Center, a call
        /// banner) and stays inactive: the waiting save is written promptly.
        @MainActor
        @Test func resignOnlyWritesTheWaitingSave() async throws {
            await start()
            try await LuxAnalytics.initialize(with: try Self.config())
            try await waitForActive()
            await LuxAnalyticsQueue.shared.enqueue(Self.event("pending-at-resign"))
            let before = Self.savedNames()
            NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
            try await Task.sleep(for: .milliseconds(200))
            let after = Self.savedNames()
            await LuxAnalyticsQueue.shared.enqueue(Self.event("while-inactive"))
            let inactive = Self.savedNames()
            await stopSDK()
            #expect(!before.contains("pending-at-resign"), "control: save should be batched while active")
            #expect(after.contains("pending-at-resign"), "waiting save not written at resign: \(after)")
            #expect(inactive.contains("while-inactive"), "change while inactive not written at once: \(inactive)")
        }

        /// Resign, then become active again before the resign's saveNow Task runs (a quick
        /// Control Center flick): the waiting save is still written, and batching resumes.
        @MainActor
        @Test func resignThenActiveAgainStillWritesAndBatches() async throws {
            await start()
            try await LuxAnalytics.initialize(with: try Self.config())
            try await waitForActive()
            await LuxAnalyticsQueue.shared.enqueue(Self.event("a"))
            NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            try await Task.sleep(for: .milliseconds(200))
            let afterFlick = Self.savedNames()
            await LuxAnalyticsQueue.shared.enqueue(Self.event("b"))
            let batched = Self.savedNames()
            try await Task.sleep(for: .milliseconds(1_300))
            let later = Self.savedNames()
            await stopSDK()
            #expect(afterFlick.contains("a"), "waiting save lost across a resign/active flick: \(afterFlick)")
            #expect(!batched.contains("b"), "control: batching resumed")
            #expect(later == ["a", "b"], "disk after the delay: \(later)")
        }

        /// A memory warning while active writes the waiting save.
        @MainActor
        @Test func memoryWarningWhileActiveWritesTheWaitingSave() async throws {
            await start()
            try await LuxAnalytics.initialize(with: try Self.config())
            try await waitForActive()
            await LuxAnalyticsQueue.shared.enqueue(Self.event("pending-at-warning"))
            NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
            try await Task.sleep(for: .milliseconds(200))
            let saved = Self.savedNames()
            await stopSDK()
            #expect(saved.contains("pending-at-warning"), "disk: \(saved)")
        }

        /// clear() while active, with a save waiting: the cleared events never reach the disk,
        /// not even from the waiting save, and the blob is gone at once.
        @MainActor
        @Test func clearWhileActiveKeepsClearedEventsOffDisk() async throws {
            await start()
            try await LuxAnalytics.initialize(with: try Self.config())
            try await waitForActive()
            await LuxAnalyticsQueue.shared.enqueue(Self.event("old"))
            try await Task.sleep(for: .milliseconds(1_300))
            let control = Self.savedNames()
            await LuxAnalyticsQueue.shared.enqueue(Self.event("pending"))
            await LuxAnalytics.clearQueue()
            let rightAfterClear = UserDefaults.standard.data(forKey: Self.queueKey)
            try await Task.sleep(for: .milliseconds(1_300))
            let later = Self.savedNames()
            NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            try await Task.sleep(for: .milliseconds(300))
            let background = Self.savedNames()
            await stopSDK()
            #expect(control == ["old"], "control: \(control)")
            #expect(rightAfterClear == nil, "blob survived clear()")
            #expect(later.isEmpty, "cleared events back on disk: \(later)")
            #expect(background.isEmpty, "cleared events back on disk after background: \(background)")
        }

        /// Notifications posted from another thread while the registration's main-actor step
        /// runs: whatever the interleaving, after a final didEnterBackground the flag is false.
        @MainActor
        @Test func backgroundPostedOffMainDuringRegistrationEndsInactive() async throws {
            await start()
            let initialized = Task.detached { try await LuxAnalytics.initialize(with: try Self.config()) }
            Self.blockThread(seconds: 0.2)
            let poster = Task.detached {
                for _ in 0..<200 {
                    NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
                    NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
                }
            }
            try await initialized.value
            await poster.value
            try await Task.sleep(for: .milliseconds(100))
            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            let flag = AppActivity.isActive
            await LuxAnalyticsQueue.shared.enqueue(Self.event("bg"))
            let saved = Self.savedNames()
            await stopSDK()
            #expect(!flag)
            #expect(saved.contains("bg"), "disk: \(saved)")
        }
    }
}

/// A small lock-protected box for handing results from a detached task to a blocked main thread.
private final class Mutex2: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = true
    private var saved: [String] = []

    func set(flag: Bool, saved: [String]) {
        lock.lock()
        self.flag = flag
        self.saved = saved
        lock.unlock()
    }

    func get() -> (Bool, [String]) {
        lock.lock()
        defer { lock.unlock() }
        return (flag, saved)
    }
}
#endif
