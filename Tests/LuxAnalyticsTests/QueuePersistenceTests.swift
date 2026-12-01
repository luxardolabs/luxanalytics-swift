import Foundation
import Security
import Testing

@testable import LuxAnalytics

extension GlobalStateTests {
    /// How the queue reaches the disk and comes back: always encrypted, never in plaintext, and
    /// a saved queue this launch can't read is left where it is. The first two tests came from
    /// the adversarial pass on LUXANALYTI-183.
    @Suite(.serialized)
    struct QueuePersistenceTests {
        static let queueKey = "com.luxardolabs.LuxAnalytics.eventQueue.v2"

        private func event(_ name: String) -> AnalyticsEvent {
            AnalyticsEvent(name: name, timestamp: "2026-01-01T00:00:00Z", userId: nil, sessionId: nil, metadata: [:])
        }

        /// A Keychain that refuses every call, as one does before first unlock.
        private static let locked = QueueEncryption.KeychainCalls(
            copyKey: { (errSecInteractionNotAllowed, nil) },
            addKey: { _ in errSecInteractionNotAllowed },
            deleteKey: {}
        )

        /// One UserDefaults domain for these tests, emptied before and after each, as a launch
        /// finds it. A name per test would leave an empty plist on the Simulator every run.
        /// Each use opens a new instance: one handed to a queue (an actor) can't be used here too.
        private func freshSuite() throws -> String {
            let suite = "LuxAnalyticsTests.queuePersistence"
            try defaults(suite).removePersistentDomain(forName: suite)
            return suite
        }

        private func defaults(_ suite: String) throws -> UserDefaults {
            try #require(UserDefaults(suiteName: suite))
        }

        /// With no key, an enqueue writes nothing to disk in plaintext.
        @Test func noKeyMeansNothingWrittenInPlaintext() async throws {
            UserDefaults.standard.removeObject(forKey: Self.queueKey)
            QueueEncryption.useKeychain(Self.locked)
            await LuxAnalyticsQueue.shared.enqueue(event("secret-event-name"))
            let blob = UserDefaults.standard.data(forKey: Self.queueKey) ?? Data()
            #expect(!blob.contains(Data("secret-event-name".utf8)), "queue saved in plaintext: \(blob.count) bytes")
        }

        /// With a key, the saved queue exists and is sealed.
        @Test func withAKeyTheQueueIsSavedSealed() async throws {
            UserDefaults.standard.removeObject(forKey: Self.queueKey)
            await LuxAnalyticsQueue.shared.enqueue(event("secret-event-name"))
            let blob = try #require(UserDefaults.standard.data(forKey: Self.queueKey))
            #expect(!blob.contains(Data("secret-event-name".utf8)))
            #expect(QueueEncryption.decrypt(blob) != nil)
        }

        /// A queue saved by an earlier launch loads with that launch's key.
        @Test func aSavedQueueLoadsWithItsKey() async throws {
            let suite = try freshSuite()
            defer { try? defaults(suite).removePersistentDomain(forName: suite) }
            let keychain = QueueEncryption.KeychainCalls.inMemory()
            QueueEncryption.useKeychain(keychain)
            let earlier = LuxAnalyticsQueue(userDefaults: try defaults(suite))
            await earlier.enqueue(event("saved-1"))
            await earlier.enqueue(event("saved-2"))

            QueueEncryption.useKeychain(keychain)  // the next launch: same Keychain, nothing cached
            let next = LuxAnalyticsQueue(userDefaults: try defaults(suite))
            #expect(await next.queueSize == 2)
        }

        /// A saved queue this launch can't decrypt (the Keychain is locked, or the key is gone)
        /// is not deleted at load: loading leaves the saved bytes exactly as they were.
        @Test(arguments: ["locked", "other key"])
        func anUnreadableSavedQueueIsLeftOnDiskAtLoad(_ why: String) async throws {
            let suite = try freshSuite()
            defer { try? defaults(suite).removePersistentDomain(forName: suite) }
            QueueEncryption.useKeychain(.inMemory())
            let earlier = LuxAnalyticsQueue(userDefaults: try defaults(suite))
            await earlier.enqueue(event("saved"))
            let saved = try #require(try defaults(suite).data(forKey: Self.queueKey))

            QueueEncryption.useKeychain(why == "locked" ? Self.locked : .inMemory())
            let next = LuxAnalyticsQueue(userDefaults: try defaults(suite))
            #expect(await next.queueSize == 0)
            #expect(try defaults(suite).data(forKey: Self.queueKey) == saved)
        }
    }
}
