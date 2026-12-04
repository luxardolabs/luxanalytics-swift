import Foundation
import Testing

@testable import LuxAnalytics

#if canImport(UIKit)
import UIKit
#endif

#if canImport(UIKit)
extension GlobalStateTests {
    /// The activity flag follows the app even when the app's state changes while the SDK is
    /// registering its observers.
    @Suite(.serialized)
    struct ObserverRegistrationTests {
        private static let queueKey = "com.luxardolabs.LuxAnalytics.eventQueue.v2"

        private func event(_ name: String) -> AnalyticsEvent {
            AnalyticsEvent(name: name, timestamp: "2026-01-01T00:00:00Z", userId: nil, sessionId: nil, metadata: [:])
        }

        private static func savedNames() -> [String]? {
            guard let blob = UserDefaults.standard.data(forKey: queueKey) else { return nil }
            guard let plain = QueueEncryption.decrypt(blob),
                let events = JSONCoders.decode([QueuedEvent].self, from: plain)
            else { return ["<unreadable>"] }
            return events.map(\.event.name)
        }

        /// Block the calling thread (the main thread, in the tests that use it).
        private static func blockThread(seconds: TimeInterval) {
            Thread.sleep(forTimeInterval: seconds)
        }

        private func config() throws -> LuxAnalyticsConfiguration {
            try LuxAnalyticsConfiguration(
                dsn: "https://registration-test@127.0.0.1:9/api/v1/events/registration", autoFlushInterval: 3_600, maxRetryAttempts: 3)
        }

        private func stopSDK() async {
            await LuxAnalyticsTestHelper.reset()
            UserDefaults.standard.removeObject(forKey: Self.queueKey)
        }

        /// The SDK is initialized while the app is active (lazily, on first use, or after a
        /// consent screen), and the app resigns active and enters the background the moment the
        /// registration has read its state: the flag follows it to inactive, and an event
        /// tracked in the background is written at once.
        @MainActor
        @Test func resignAndBackgroundRightAfterRegistrationLeaveTheFlagInactive() async throws {
            await LuxAnalyticsTestHelper.reset()
            UserDefaults.standard.removeObject(forKey: Self.queueKey)
            await LuxAnalyticsQueue.shared.relaunchForTesting(saveDelay: .seconds(1))
            // Initialize from off the main actor while the main thread is busy (a frame being
            // laid out): the registration Task is queued on the main actor behind it.
            let initialized = Task.detached { try await LuxAnalytics.initialize(with: try self.config()) }
            // initialize needs nothing from the main actor: it completes while the main thread
            // is blocked, and queues the registration behind it.
            Self.blockThread(seconds: 0.3)
            // The main thread frees up: the registration reads applicationState (the test
            // process reports active).
            var yields = 0
            while !AppActivity.isActive && yields < 1_000 {
                await Task.yield()
                yields += 1
            }
            try #require(AppActivity.isActive, "registration never read the app active")
            // The app resigns active and enters the background now.
            NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            // Registration completes; the app stays in the background.
            try await initialized.value
            try await Task.sleep(for: .milliseconds(300))
            let flagInBackground = AppActivity.isActive
            await LuxAnalyticsQueue.shared.enqueue(event("tracked-in-background"))
            // Suspended well inside the 1 s delay.
            try await Task.sleep(for: .milliseconds(200))
            let saved = Self.savedNames() ?? []
            await stopSDK()
            #expect(!flagInBackground, "flag says active while the app is in the background")
            #expect(
                saved.contains("tracked-in-background"),
                "event tracked in the background not written before suspension; disk: \(saved)")
        }

        /// The same notifications well after registration.
        @MainActor
        @Test func resignAndBackgroundAfterRegistrationLeaveTheFlagInactive() async throws {
            await LuxAnalyticsTestHelper.reset()
            UserDefaults.standard.removeObject(forKey: Self.queueKey)
            await LuxAnalyticsQueue.shared.relaunchForTesting(saveDelay: .seconds(1))
            try await LuxAnalytics.initialize(with: try config())
            try await Task.sleep(for: .milliseconds(300))
            NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            try await Task.sleep(for: .milliseconds(300))
            let flagInBackground = AppActivity.isActive
            await LuxAnalyticsQueue.shared.enqueue(event("tracked-in-background"))
            try await Task.sleep(for: .milliseconds(200))
            let saved = Self.savedNames() ?? []
            await stopSDK()
            #expect(!flagInBackground)
            #expect(saved.contains("tracked-in-background"), "disk: \(saved)")
        }
    }
}
#endif
