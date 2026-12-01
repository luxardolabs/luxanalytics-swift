import CryptoKit
import Foundation
import Synchronization

#if canImport(UIKit)
import UIKit
#endif

/// Handles encryption and decryption of the event queue
enum QueueEncryption {

    /// The cached key, so the Keychain is hit at most once per process lifetime once it
    /// answers, not on every queue save/load (getOrCreateKey runs on every enqueue/flush).
    private struct KeyState {
        var key: SymmetricKey?
        /// When the Keychain last failed in a way that waits (waitsBeforeRetry); nil otherwise.
        var failedAt: ContinuousClock.Instant?
        /// Whether the unlock observer is registered.
        var watchingUnlock = false
        /// How many times the Keychain has been asked for the key. Read by tests.
        var attempts = 0
    }

    private static let state = Mutex(KeyState())

    /// After the Keychain fails to give the key, how long until it is asked again.
    static let retryInterval: Duration = .seconds(1)

    /// Whether a failure with this status waits retryInterval before the Keychain is asked again:
    /// a locked device (which unlocking ends at once, see watchForUnlock) or a missing
    /// entitlement (which never ends). Any other failure is asked again on the next call, so a
    /// save is never skipped that the Keychain could have answered.
    static func waitsBeforeRetry(_ status: OSStatus) -> Bool {
        status == errSecInteractionNotAllowed || status == errSecMissingEntitlement
    }

    /// End a wait as soon as the device unlocks, so the first save after unlock reaches the
    /// disk. Registered once, the first time a failure waits; it lives as long as the process.
    private static func watchForUnlock(_ state: inout KeyState) {
        #if canImport(UIKit)
        guard !state.watchingUnlock else { return }
        state.watchingUnlock = true
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil,
            queue: nil
        ) { _ in
            Self.state.withLock { $0.failedAt = nil }
        }
        #endif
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
            // While the device is locked or the entitlement is missing, every enqueue would ask
            // the Keychain twice. Ask at most once per retryInterval; the queue stays in memory.
            if let failedAt = state.failedAt, ContinuousClock.now - failedAt < retryInterval {
                return nil
            }
            state.attempts += 1

            // Try to retrieve existing key from Keychain
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "com.luxardolabs.LuxAnalytics",
                kSecAttrAccount as String: "EncryptionKey",
                kSecReturnData as String: true,
            ]

            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)

            if status == errSecSuccess, let keyData = result as? Data {
                let key = SymmetricKey(data: keyData)
                state.key = key
                state.failedAt = nil
                return key
            }

            // Generate new key
            let newKey = generateKey()
            let keyData = newKey.withUnsafeBytes { Data($0) }

            // Store in Keychain
            let addQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "com.luxardolabs.LuxAnalytics",
                kSecAttrAccount as String: "EncryptionKey",
                kSecValueData as String: keyData,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]

            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus == errSecSuccess {
                state.key = newKey
                state.failedAt = nil
                return newKey
            }

            // If we can't store the key, encryption is not available
            if waitsBeforeRetry(status) || waitsBeforeRetry(addStatus) {
                state.failedAt = .now
                watchForUnlock(&state)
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
