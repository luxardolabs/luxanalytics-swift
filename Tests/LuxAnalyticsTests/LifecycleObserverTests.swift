#if canImport(UIKit)
import Foundation
import Testing
import UIKit

@testable import LuxAnalytics

extension GlobalStateTests {
    /// The lifecycle observers are registered with `queue: nil`, so each block runs on the
    /// posting thread. Posting the three notifications from a background thread, then from
    /// main, with the SDK initialised must not trap.
    @Suite(.serialized)
    struct LifecycleObserverTests {
        @Test func lifecycleNotificationsPostedOffMainDoNotTrap() async throws {
            await LuxAnalyticsTestHelper.reset()
            let config = try LuxAnalyticsConfiguration(
                dsn: "https://obs-test@127.0.0.1:9/api/v1/events/obs", autoFlushInterval: 3_600, maxRetryAttempts: 0)
            try await LuxAnalytics.initialize(with: config)
            // Let the @MainActor registration Task run.
            try await Task.sleep(for: .milliseconds(300))
            let names: [Notification.Name] = [
                UIApplication.didReceiveMemoryWarningNotification,
                UIApplication.didEnterBackgroundNotification,
                UIApplication.willTerminateNotification,
            ]
            let postedOffMain = await withCheckedContinuation { (continuation: CheckedContinuation<Int, Never>) in
                Thread.detachNewThread {
                    for name in names { NotificationCenter.default.post(name: name, object: nil) }
                    continuation.resume(returning: names.count)
                }
            }
            await MainActor.run {
                for name in names { NotificationCenter.default.post(name: name, object: nil) }
            }
            try await Task.sleep(for: .milliseconds(500))
            #expect(postedOffMain == names.count)
            await LuxAnalyticsTestHelper.reset()
        }
    }
}
#endif
