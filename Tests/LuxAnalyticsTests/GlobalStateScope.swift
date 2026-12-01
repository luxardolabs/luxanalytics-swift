import Foundation
import Testing

@testable import LuxAnalytics

/// Around every test in a suite that touches process-wide state: reset that state and pin a
/// fixed device context before the test, and reset it again after, each awaited. A reset
/// started in a `defer { Task { … } }` is not awaited and can run during the next test.
struct ResetsGlobalState: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    /// What `AppAnalyticsContext` hands every event in tests. Reading the real device in a
    /// host-less test bundle can block for minutes inside the Simulator.
    static let fixedContext: [String: String] = [
        "device_model": "test",
        "device_type": "iPhone",
        "screen_resolution": "0x0",
        "system_version": "0.0.0",
        "app_version": "test",
        "build_number": "0",
        "locale": "en_US",
        "timezone": "UTC",
        "device_id": "test-device",
        "is_testflight": "false",
        "platform": "ios",
    ]

    func provideScope(
        for test: Test,
        testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        guard testCase != nil else {
            try await function()
            return
        }
        await LuxAnalyticsTestHelper.reset()
        await AppAnalyticsContext.shared.useFixedContext(Self.fixedContext)
        try await function()
        await LuxAnalyticsTestHelper.reset()
    }
}

extension Trait where Self == ResetsGlobalState {
    /// Reset the SDK's process-wide state, awaited, before and after each test.
    static var resetsGlobalState: Self { Self() }
}
