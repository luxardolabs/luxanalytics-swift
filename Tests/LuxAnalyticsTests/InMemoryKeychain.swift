import Foundation
import Security
import Synchronization

@testable import LuxAnalytics

extension QueueEncryption.KeychainCalls {
    /// A Keychain that lives in memory, answering as the real one does for one item: a read
    /// finds the stored key or errSecItemNotFound, a write stores it or errSecDuplicateItem.
    /// This package's test bundle has no Keychain entitlement, so the real one refuses every
    /// call; with this, the queue really encrypts and saves in tests.
    static func inMemory() -> Self {
        let stored = InMemoryItem()
        return Self(
            copyKey: {
                guard let data = stored.data else { return (errSecItemNotFound, nil) }
                return (errSecSuccess, data)
            },
            addKey: { data in
                stored.storeIfEmpty(data) ? errSecSuccess : errSecDuplicateItem
            },
            deleteKey: { stored.clear() }
        )
    }
}

private final class InMemoryItem: Sendable {
    private let value = Mutex<Data?>(nil)

    var data: Data? { value.withLock { $0 } }

    func storeIfEmpty(_ data: Data) -> Bool {
        value.withLock { current in
            guard current == nil else { return false }
            current = data
            return true
        }
    }

    func clear() { value.withLock { $0 = nil } }
}
