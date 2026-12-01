import Foundation
import Security
import Synchronization
import Testing

@testable import LuxAnalytics

/// Counts calls from inside a scripted Keychain.
private final class CallCount: Sendable {
    private let count = Mutex(0)
    func bump() { count.withLock { $0 += 1 } }
    var value: Int { count.withLock { $0 } }
}

/// A Keychain that answers every read with `copy` and every write with `add`.
private func scripted(copy: OSStatus, add: OSStatus, adds: CallCount = CallCount()) -> QueueEncryption.KeychainCalls {
    QueueEncryption.KeychainCalls(
        copyKey: { (copy, nil) },
        addKey: { _ in
            adds.bump()
            return add
        }
    )
}

extension GlobalStateTests {
    /// getOrCreateKey runs on every enqueue. Only a Keychain that will never answer (no
    /// entitlement, as in this test bundle) waits retryInterval between asks. A locked device or
    /// any other failure is asked on every call, as before, so no save is skipped that the
    /// Keychain could have answered.
    @Suite(.serialized)
    struct KeychainRetryTests {
        @Test func onlyAMissingEntitlementWaits() {
            #expect(QueueEncryption.waitsBeforeRetry(errSecMissingEntitlement))
            #expect(!QueueEncryption.waitsBeforeRetry(errSecInteractionNotAllowed))
            #expect(!QueueEncryption.waitsBeforeRetry(errSecNotAvailable))
            #expect(!QueueEncryption.waitsBeforeRetry(errSecItemNotFound))
            #expect(!QueueEncryption.waitsBeforeRetry(errSecDuplicateItem))
            #expect(!QueueEncryption.waitsBeforeRetry(errSecSuccess))
        }

        @Test(
            "A locked or briefly failing Keychain is asked on every call",
            arguments: [
                (errSecInteractionNotAllowed, errSecInteractionNotAllowed),
                (errSecItemNotFound, errSecInteractionNotAllowed),
                (errSecNotAvailable, errSecNotAvailable),
            ])
        func aFailureThatCanClearIsAskedOnEveryCall(copy: OSStatus, add: OSStatus) {
            QueueEncryption.useKeychain(scripted(copy: copy, add: add))
            defer { QueueEncryption.useKeychain(.system) }
            let before = QueueEncryption.keychainAttempts
            for _ in 0..<3 {
                #expect(QueueEncryption.getOrCreateKey() == nil)
            }
            #expect(QueueEncryption.keychainAttempts - before == 3)
        }

        @Test func anUnentitledKeychainIsAskedAtMostOnceASecond() {
            QueueEncryption.useKeychain(scripted(copy: errSecMissingEntitlement, add: errSecMissingEntitlement))
            defer { QueueEncryption.useKeychain(.system) }
            #expect(QueueEncryption.getOrCreateKey() == nil)
            let before = QueueEncryption.keychainAttempts
            for _ in 0..<100 {
                #expect(QueueEncryption.getOrCreateKey() == nil)
            }
            #expect(QueueEncryption.keychainAttempts - before == 0)
        }

        @Test func anUnentitledKeychainIsAskedAgainAfterTheInterval() async throws {
            QueueEncryption.useKeychain(scripted(copy: errSecMissingEntitlement, add: errSecMissingEntitlement))
            defer { QueueEncryption.useKeychain(.system) }
            #expect(QueueEncryption.getOrCreateKey() == nil)
            let before = QueueEncryption.keychainAttempts
            try await Task.sleep(for: QueueEncryption.retryInterval + .milliseconds(100))
            #expect(QueueEncryption.getOrCreateKey() == nil)
            #expect(QueueEncryption.keychainAttempts == before + 1)
        }

        @Test func aStoredKeyIsReadCachedAndNeverReplaced() {
            let stored = Data(repeating: 7, count: 32)
            let adds = CallCount()
            QueueEncryption.useKeychain(
                QueueEncryption.KeychainCalls(
                    copyKey: { (errSecSuccess, stored) },
                    addKey: { _ in
                        adds.bump()
                        return errSecSuccess
                    }
                ))
            defer { QueueEncryption.useKeychain(.system) }
            let before = QueueEncryption.keychainAttempts
            let key = QueueEncryption.getOrCreateKey()
            #expect(key?.withUnsafeBytes { Data($0) } == stored)
            for _ in 0..<10 {
                _ = QueueEncryption.getOrCreateKey()
            }
            #expect(QueueEncryption.keychainAttempts - before == 1)
            #expect(adds.value == 0)
        }

        @Test func aNewKeyIsStoredOnlyWhenNoneIsFound() {
            let adds = CallCount()
            QueueEncryption.useKeychain(scripted(copy: errSecItemNotFound, add: errSecSuccess, adds: adds))
            defer { QueueEncryption.useKeychain(.system) }
            #expect(QueueEncryption.getOrCreateKey() != nil)
            _ = QueueEncryption.getOrCreateKey()
            #expect(adds.value == 1)
        }
    }
}
