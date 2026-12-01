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
        },
        deleteKey: {}
    )
}

extension GlobalStateTests {
    /// getOrCreateKey asks the Keychain on every call until it has the key, whatever the
    /// failure, and once it has the key it never asks again or replaces it.
    @Suite(.serialized)
    struct KeychainSeamTests {
        @Test(
            "Every failure is asked again on the next call",
            arguments: [
                (errSecMissingEntitlement, errSecMissingEntitlement),
                (errSecInteractionNotAllowed, errSecInteractionNotAllowed),
                (errSecItemNotFound, errSecInteractionNotAllowed),
                (errSecNotAvailable, errSecNotAvailable),
                (errSecMissingEntitlement, errSecDuplicateItem),
            ])
        func everyFailureIsAskedAgain(copy: OSStatus, add: OSStatus) {
            QueueEncryption.useKeychain(scripted(copy: copy, add: add))
            let before = QueueEncryption.keychainAttempts
            for _ in 0..<3 {
                #expect(QueueEncryption.getOrCreateKey() == nil)
            }
            #expect(QueueEncryption.keychainAttempts - before == 3)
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
                    },
                    deleteKey: {}
                ))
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
            #expect(QueueEncryption.getOrCreateKey() != nil)
            _ = QueueEncryption.getOrCreateKey()
            #expect(adds.value == 1)
        }

        @Test func deleteKeyGoesThroughTheKeychainAndTheNextCallMakesANewKey() throws {
            let first = try #require(QueueEncryption.getOrCreateKey())
            QueueEncryption.deleteKey()
            let second = try #require(QueueEncryption.getOrCreateKey())
            #expect(first.withUnsafeBytes { Data($0) } != second.withUnsafeBytes { Data($0) })
        }

    }
}
