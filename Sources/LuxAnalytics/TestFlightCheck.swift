import Foundation
import StoreKit

/// Whether this build was installed from TestFlight.
///
/// StoreKit answers asynchronously and may need the network, so events wait for it only at the
/// start of a launch, and no longer than `limit`. Until there is an answer, and when StoreKit
/// has none, the build is reported as not TestFlight.
actor TestFlightCheck {
    static let shared = TestFlightCheck(limit: .seconds(1), lookup: askStoreKit)

    private let limit: Duration
    private let lookup: @Sendable () async -> Bool?
    private var answer: Bool?
    private var lookupTask: Task<Void, Never>?
    private var hasWaited = false

    init(limit: Duration, lookup: @escaping @Sendable () async -> Bool?) {
        self.limit = limit
        self.lookup = lookup
    }

    func isTestFlight() async -> Bool {
        if answer == nil, !hasWaited {
            await waitForAnswer()
            hasWaited = true
        }
        return answer ?? false
    }

    /// Return when the lookup ends or `limit` passes, whichever is first. A task group would
    /// wait for the lookup even after the limit, because StoreKit need not honour cancellation.
    private func waitForAnswer() async {
        let task = lookupTask ?? Task { answer = await lookup() }
        lookupTask = task

        let (ended, continuation) = AsyncStream<Void>.makeStream()
        Task {
            await task.value
            continuation.finish()
        }
        let timer = Task { [limit] in
            try? await Task.sleep(for: limit)
            continuation.finish()
        }
        for await _ in ended {}
        timer.cancel()
    }

    /// TestFlight installs run in the App Store's sandbox. So do development, ad hoc and
    /// enterprise builds, but those carry a provisioning profile.
    static func isTestFlight(environment: AppStore.Environment, hasProvisioningProfile: Bool) -> Bool {
        environment == .sandbox && !hasProvisioningProfile
    }

    /// `nil` when StoreKit has no answer: offline before it has cached one, or signed out of the
    /// App Store.
    private static func askStoreKit() async -> Bool? {
        #if targetEnvironment(simulator)
        return false
        #else
        // A build with a profile is never TestFlight, so StoreKit isn't asked.
        let hasProfile = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision") != nil
        guard !hasProfile else { return false }
        // `shared`, never `refresh()`: `refresh()` shows an App Store sign-in prompt.
        guard let transaction = try? await AppTransaction.shared else { return nil }
        // The value is only reported, never used to grant anything, so an unverified
        // transaction's environment will do.
        return isTestFlight(
            environment: transaction.unsafePayloadValue.environment,
            hasProvisioningProfile: hasProfile
        )
        #endif
    }
}
