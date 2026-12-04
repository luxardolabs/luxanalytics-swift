import Foundation

@testable import LuxAnalytics

/// Test helper to reset LuxAnalytics state between tests
enum LuxAnalyticsTestHelper {
    static func reset() async {
        // Stop the old instance first: dropping it alone leaves its autoflush task and
        // lifecycle observers registered beside every later test.
        await LuxAnalyticsStorage.shared.getInstance()?.stop()

        // Clear the storage through the actor
        await LuxAnalyticsStorage.shared.setInstance(nil)
        await LuxAnalyticsStorage.shared.setConfiguration(nil)

        // A fresh in-memory Keychain: the test bundle's real one refuses every call (no
        // entitlement), and a test's scripted Keychain must not reach the next test. Set first:
        // clearing opens the queue, and a queue that opens without a key saves nothing.
        QueueEncryption.useKeychain(.inMemory())

        // The app starts inactive, as a launch does until the SDK sees it active
        AppActivity.set(false)

        // Delete the saved queue, then start the queue as a new launch would
        await LuxAnalyticsQueue.shared.clear()
        await LuxAnalyticsQueue.shared.relaunchForTesting()

        // Reset circuit breakers
        await GlobalCircuitBreaker.shared.clear()

        // Reset diagnostics
        await LuxAnalyticsDiagnostics.shared.reset()
    }

    static func initializeForTesting() async throws {
        await reset()
        let config = try LuxAnalyticsConfiguration(
            dsn: "https://test-public-id@test.com/api/v1/events/test-project-id",
            debugLogging: true
        )
        try await LuxAnalytics.initialize(with: config)
    }
}
