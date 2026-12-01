import Foundation
import Testing

@testable import LuxAnalytics

extension GlobalStateTests {
    /// getOrCreateKey runs on every enqueue. While the Keychain can't give the key (before
    /// first unlock, or this unentitled test bundle), each call used to make two Keychain
    /// calls; it now asks at most once a second.
    @Suite(.serialized)
    struct KeychainRetryTests {
        @Test func anUnreadableKeychainIsAskedAtMostOnceASecond() {
            let keyAvailable = QueueEncryption.getOrCreateKey() != nil
            let before = QueueEncryption.keychainAttempts
            for _ in 0..<100 {
                _ = QueueEncryption.getOrCreateKey()
            }
            // A cached key never asks again; a failure asks again only after the interval.
            #expect(QueueEncryption.keychainAttempts - before == 0, "key available: \(keyAvailable)")
        }

        @Test func anUnreadableKeychainIsAskedAgainAfterTheInterval() async throws {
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
    }
}
