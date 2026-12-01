import CryptoKit
import Foundation
import Synchronization

/// Handles encryption and decryption of the event queue
enum QueueEncryption {

    /// The cached key, so the Keychain is hit at most once per process lifetime once it
    /// answers, not on every queue save/load (getOrCreateKey runs on every enqueue/flush).
    private struct KeyState {
        var key: SymmetricKey?
        /// When the Keychain last failed in a way that waits (waitsBeforeRetry); nil otherwise.
        var failedAt: ContinuousClock.Instant?
        /// How many times the Keychain has been asked for the key. Read by tests.
        var attempts = 0
        /// The Keychain calls in use: the system's, or a test's scripted answers.
        var keychain = KeychainCalls.system
    }

    private static let state = Mutex(KeyState())

    /// The two Keychain calls getOrCreateKey makes. Tests replace them to script the Keychain's
    /// answers: the Simulator can't be locked, and this package's test bundle has no entitlement.
    struct KeychainCalls: Sendable {
        /// Read the stored key: the status, and the key's bytes on success.
        var copyKey: @Sendable () -> (OSStatus, Data?)
        /// Store a new key's bytes: the status.
        var addKey: @Sendable (Data) -> OSStatus

        static let system = KeychainCalls(
            copyKey: {
                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: "com.luxardolabs.LuxAnalytics",
                    kSecAttrAccount as String: "EncryptionKey",
                    kSecReturnData as String: true,
                ]
                var result: AnyObject?
                let status = SecItemCopyMatching(query as CFDictionary, &result)
                return (status, result as? Data)
            },
            addKey: { keyData in
                let addQuery: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: "com.luxardolabs.LuxAnalytics",
                    kSecAttrAccount as String: "EncryptionKey",
                    kSecValueData as String: keyData,
                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                ]
                return SecItemAdd(addQuery as CFDictionary, nil)
            }
        )
    }

    /// Use `calls` for the Keychain, with no key cached and no wait running. For tests.
    static func useKeychain(_ calls: KeychainCalls) {
        state.withLock {
            $0.keychain = calls
            $0.key = nil
            $0.failedAt = nil
        }
    }

    /// After the Keychain fails to give the key, how long until it is asked again.
    static let retryInterval: Duration = .seconds(1)

    /// Whether a failure with this status waits retryInterval before the Keychain is asked
    /// again: only a missing entitlement, which never clears, and every save fails either way. A
    /// locked device and every other failure are asked again on the next call, so no save is
    /// skipped that the Keychain could have answered.
    static func waitsBeforeRetry(_ status: OSStatus) -> Bool {
        status == errSecMissingEntitlement
    }

    /// How many times the Keychain has been asked for the key in this process.
    static var keychainAttempts: Int {
        state.withLock { $0.attempts }
    }

    /// Generate a key for queue encryption (stored in Keychain)
    static func generateKey() -> SymmetricKey {
        return SymmetricKey(size: .bits256)
    }

    /// Get or create the encryption key
    static func getOrCreateKey() -> SymmetricKey? {
        state.withLock { state -> SymmetricKey? in
            if let existing = state.key {
                return existing
            }
            // Without the entitlement, every enqueue would ask the Keychain twice and fail. Ask at
            // most once per retryInterval; the queue stays in memory, as it would anyway.
            if let failedAt = state.failedAt, ContinuousClock.now - failedAt < retryInterval {
                return nil
            }
            state.attempts += 1

            // Try to retrieve existing key from Keychain
            let (status, storedKey) = state.keychain.copyKey()

            if status == errSecSuccess, let keyData = storedKey {
                let key = SymmetricKey(data: keyData)
                state.key = key
                state.failedAt = nil
                return key
            }

            // Generate a new key and store it. SecItemAdd never replaces an existing item.
            let newKey = generateKey()
            let addStatus = state.keychain.addKey(newKey.withUnsafeBytes { Data($0) })
            if addStatus == errSecSuccess {
                state.key = newKey
                state.failedAt = nil
                return newKey
            }

            // If we can't store the key, encryption is not available
            if waitsBeforeRetry(status) || waitsBeforeRetry(addStatus) {
                state.failedAt = .now
            } else {
                state.failedAt = nil
            }
            return nil
        }
    }

    /// Encrypt data
    static func encrypt(_ data: Data) -> Data? {
        guard let key = getOrCreateKey() else { return nil }

        do {
            let sealedBox = try AES.GCM.seal(data, using: key)
            return sealedBox.combined
        } catch {
            SecureLogger.log("Encryption failed: \(error)", category: .error, level: .error)
            return nil
        }
    }

    /// Decrypt data
    static func decrypt(_ data: Data) -> Data? {
        guard let key = getOrCreateKey() else { return nil }

        do {
            let sealedBox = try AES.GCM.SealedBox(combined: data)
            return try AES.GCM.open(sealedBox, using: key)
        } catch {
            SecureLogger.log("Decryption failed: \(error)", category: .error, level: .error)
            return nil
        }
    }

    /// Delete the encryption key (for testing or reset)
    static func deleteKey() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.luxardolabs.LuxAnalytics",
            kSecAttrAccount as String: "EncryptionKey",
        ]

        SecItemDelete(query as CFDictionary)
        // Clear the in-memory cache so a subsequent getOrCreateKey() regenerates
        // rather than returning the just-deleted key.
        state.withLock {
            $0.key = nil
            $0.failedAt = nil
        }
    }
}
