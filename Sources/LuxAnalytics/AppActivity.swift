import Synchronization

/// Whether the app is active in the foreground, as its lifecycle notifications last said.
///
/// The SDK's observers set it on the posting thread as each notification arrives, so it follows
/// the notifications' order. The queue reads it on every change: it batches its saves only while
/// the app is active, because a suspended app can be ended without notice. Until the SDK has read
/// the app's state, it says inactive, and every change is written at once.
enum AppActivity {
    private static let active = Mutex(false)

    static var isActive: Bool {
        active.withLock { $0 }
    }

    static func set(_ isActive: Bool) {
        active.withLock { $0 = isActive }
    }
}
