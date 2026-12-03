import CryptoKit
import Foundation
import Synchronization

/// Handles encryption and decryption of the event queue
enum QueueEncryption {

    /// The cached key, so the Keychain is hit at most once per process lifetime once it
    /// answers, not on every queue save/load (getOrCreateKey runs on every enqueue/flush).
    private struct KeyState {
        var key: SymmetricKey?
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
        /// Delete the stored key.
        var deleteKey: @Sendable () -> Void

        static let system = live()

        /// The Keychain calls made with these Security functions, the real ones by default.
        /// Tests pass recording ones, to hold the exact query each call sends: no test bundle
        /// can reach the real Keychain.
        static func live(
            copyMatching: @escaping @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus =
                SecItemCopyMatching,
            add: @escaping @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemAdd,
            delete: @escaping @Sendable (CFDictionary) -> OSStatus = SecItemDelete
        ) -> KeychainCalls {
            KeychainCalls(
                copyKey: {
                    var result: CFTypeRef?
                    let status = copyMatching(readQuery() as CFDictionary, &result)
                    return (status, result as? Data)
                },
                addKey: { keyData in
                    add(addQuery(keyData) as CFDictionary, nil)
                },
                deleteKey: {
                    _ = delete(itemQuery() as CFDictionary)
                }
            )
        }

        /// The one Keychain item that holds the key.
        static func itemQuery() -> [String: Any] {
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "com.luxardolabs.LuxAnalytics",
                kSecAttrAccount as String: "EncryptionKey",
            ]
        }

        /// Read the item's data.
        static func readQuery() -> [String: Any] {
            itemQuery().merging([kSecReturnData as String: true]) { $1 }
        }

        /// Store `keyData` as the item, readable after first unlock and never leaving the device.
        static func addQuery(_ keyData: Data) -> [String: Any] {
            itemQuery().merging([
                kSecValueData as String: keyData,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]) { $1 }
        }
    }

    /// Use `calls` for the Keychain, with no key cached. For tests.
    static func useKeychain(_ calls: KeychainCalls) {
        state.withLock {
            $0.keychain = calls
            $0.key = nil
        }
    }

    /// How many times the Keychain has been asked for the key in this process.
    static var keychainAttempts: Int {
        state.withLock { $0.attempts }
    }

    /// Generate a key for queue encryption (stored in Keychain)
    static func generateKey() -> SymmetricKey {
        return SymmetricKey(size: .bits256)
    }

    /// What looking up the key found.
    enum KeyLookup {
        case key(SymmetricKey)
        /// The Keychain refused because the device hasn't been unlocked since it started
        /// (`errSecInteractionNotAllowed`): a later lookup can succeed.
        case locked
        /// The Keychain failed for another reason (a missing entitlement, a broken access
        /// group): encryption isn't available in this process.
        case unavailable
    }

    /// Get or create the encryption key
    static func getOrCreateKey() -> SymmetricKey? {
        if case .key(let key) = lookUpKey() { return key }
        return nil
    }

    /// Get or create the encryption key, saying why there is none.
    static func lookUpKey() -> KeyLookup {
        state.withLock { state -> KeyLookup in
            if let existing = state.key {
                return .key(existing)
            }
            state.attempts += 1

            // Try to retrieve existing key from Keychain
            let (status, storedKey) = state.keychain.copyKey()

            if status == errSecSuccess, let keyData = storedKey {
                let key = SymmetricKey(data: keyData)
                state.key = key
                return .key(key)
            }

            // Generate a new key and store it. SecItemAdd never replaces an existing item.
            let newKey = generateKey()
            let addStatus = state.keychain.addKey(newKey.withUnsafeBytes { Data($0) })
            if addStatus == errSecSuccess {
                state.key = newKey
                return .key(newKey)
            }

            // If we can't store the key, encryption is not available: for now, if either call was
            // refused because the device hasn't been unlocked since it started; otherwise for good.
            let locked = status == errSecInteractionNotAllowed || addStatus == errSecInteractionNotAllowed
            return locked ? .locked : .unavailable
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
        // Delete and clear the cache under one lock, so a concurrent getOrCreateKey() can't
        // cache the key being deleted; the next call then makes a new one.
        state.withLock {
            $0.keychain.deleteKey()
            $0.key = nil
        }
    }
}
