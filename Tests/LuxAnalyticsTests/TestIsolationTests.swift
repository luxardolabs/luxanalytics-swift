import Foundation
import Testing

@testable import LuxAnalytics

extension GlobalStateTests {
    /// What one test leaves behind must not reach the next.
    @Suite(.serialized)
    struct TestIsolationTests {
        /// reset() drops the instance; its autoflush task and lifecycle observers must go
        /// with it, or every later test runs beside a stale timer and stale observers.
        @Test func resetStopsTheOldInstance() async throws {
            await LuxAnalyticsTestHelper.reset()
            let config = try LuxAnalyticsConfiguration(
                dsn: "https://iso-test@127.0.0.1:9/api/v1/events/iso", autoFlushInterval: 3_600)
            try await LuxAnalytics.initialize(with: config)
            let instance = try #require(await LuxAnalyticsStorage.shared.getInstance())
            // Let the @MainActor observer registration run.
            try await Task.sleep(for: .milliseconds(300))
            #expect(await instance.hasLiveResources)

            await LuxAnalyticsTestHelper.reset()
            #expect(await !instance.hasLiveResources)
        }

        /// Events tracked in these suites carry the fixed test context, so no test reads the
        /// real device (which can block inside the Simulator).
        @Test func trackedEventsCarryTheFixedContext() async throws {
            let config = try LuxAnalyticsConfiguration(
                dsn: "https://iso-test@127.0.0.1:9/api/v1/events/iso", autoFlushInterval: 3_600)
            try await LuxAnalytics.initialize(with: config)
            let instance = try #require(await LuxAnalyticsStorage.shared.getInstance())
            try await instance.track("context_check")
            let event = try #require(await LuxAnalyticsQueue.shared.dequeue(limit: 1).first?.event)
            #expect(event.metadata["device_model"] == ResetsGlobalState.fixedContext["device_model"])
            #expect(event.metadata["device_id"] == ResetsGlobalState.fixedContext["device_id"])
        }

        /// A reset straight after initialize, before the observers are registered, must not
        /// leave them registered once registration does run.
        @Test func resetBeforeObserversRegisterLeavesNone() async throws {
            await LuxAnalyticsTestHelper.reset()
            let config = try LuxAnalyticsConfiguration(
                dsn: "https://iso-test@127.0.0.1:9/api/v1/events/iso", autoFlushInterval: 3_600)
            try await LuxAnalytics.initialize(with: config)
            let instance = try #require(await LuxAnalyticsStorage.shared.getInstance())

            await LuxAnalyticsTestHelper.reset()
            try await Task.sleep(for: .milliseconds(300))
            #expect(await !instance.hasLiveResources)
        }
    }
}
