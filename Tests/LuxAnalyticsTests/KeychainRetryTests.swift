import Foundation
import Security
import Testing

@testable import LuxAnalytics

#if canImport(UIKit)
import UIKit
#endif

extension GlobalStateTests {
    /// getOrCreateKey runs on every enqueue. While the Keychain can't give the key because the
    /// device is locked, or ever (no entitlement, as in this test bundle), each call used to make
    /// two Keychain calls; those failures now wait retryInterval. Any other failure is asked
    /// again on the next call, and unlocking the device ends the wait at once, so a save made
    /// right after unlock reaches the disk.
    @Suite(.serialized)
    struct KeychainRetryTests {
        @Test func onlyALockedOrUnentitledKeychainWaits() {
            #expect(QueueEncryption.waitsBeforeRetry(errSecInteractionNotAllowed))
            #expect(QueueEncryption.waitsBeforeRetry(errSecMissingEntitlement))
            #expect(!QueueEncryption.waitsBeforeRetry(errSecNotAvailable))
            #expect(!QueueEncryption.waitsBeforeRetry(errSecItemNotFound))
            #expect(!QueueEncryption.waitsBeforeRetry(errSecDuplicateItem))
            #expect(!QueueEncryption.waitsBeforeRetry(errSecSuccess))
        }

        @Test func anUnreadableKeychainIsAskedAtMostOnceASecond() {
            // Own the window: start with none open, then let one failing call open it.
            QueueEncryption.deleteKey()
            let keyAvailable = QueueEncryption.getOrCreateKey() != nil
            let before = QueueEncryption.keychainAttempts
            for _ in 0..<100 {
                _ = QueueEncryption.getOrCreateKey()
            }
            #expect(QueueEncryption.keychainAttempts - before == 0, "key available: \(keyAvailable)")
        }

        @Test func anUnreadableKeychainIsAskedAgainAfterTheInterval() async throws {
            QueueEncryption.deleteKey()
            guard QueueEncryption.getOrCreateKey() == nil else {
                // The Keychain answered here, so the key is cached and no retry is due.
                let before = QueueEncryption.keychainAttempts
                _ = QueueEncryption.getOrCreateKey()
                #expect(QueueEncryption.keychainAttempts == before)
                return
            }
            let before = QueueEncryption.keychainAttempts
            try await Task.sleep(for: QueueEncryption.retryInterval + .milliseconds(100))
            _ = QueueEncryption.getOrCreateKey()
            #expect(QueueEncryption.keychainAttempts == before + 1)
        }

        #if canImport(UIKit)
        /// Events tracked while the device was locked are saved on the first enqueue after
        /// unlock, not up to retryInterval later.
        @Test func unlockingTheDeviceEndsTheWait() async {
            QueueEncryption.deleteKey()
            guard QueueEncryption.getOrCreateKey() == nil else {
                let before = QueueEncryption.keychainAttempts
                _ = QueueEncryption.getOrCreateKey()
                #expect(QueueEncryption.keychainAttempts == before)
                return
            }
            await MainActor.run {
                NotificationCenter.default.post(
                    name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
            }
            let before = QueueEncryption.keychainAttempts
            _ = QueueEncryption.getOrCreateKey()
            #expect(QueueEncryption.keychainAttempts == before + 1)
        }
        #endif
    }
}
