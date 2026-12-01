import Foundation
import Security
import Synchronization
import Testing

@testable import LuxAnalytics

/// The calls a scripted Keychain received, in order.
private final class CallLog: Sendable {
    private let log = Mutex<[String]>([])
    func add(_ call: String) { log.withLock { $0.append(call) } }
    var value: [String] { log.withLock { $0 } }
}

extension GlobalStateTests {
    /// How QueueEncryption uses the Keychain, and the exact item it reads and writes. The first
    /// three tests came from the adversarial pass on LUXANALYTI-183.
    @Suite(.serialized)
    struct KeychainBehaviourTests {
        /// Any failed read, not only errSecItemNotFound, goes on to make and store a new key,
        /// and the stored key is then cached.
        @Test(arguments: [errSecInteractionNotAllowed, errSecNotAvailable, errSecMissingEntitlement, errSecDecode])
        func anyFailedReadGoesOnToStoreANewKey(copy: OSStatus) {
            let calls = CallLog()
            QueueEncryption.useKeychain(
                QueueEncryption.KeychainCalls(
                    copyKey: {
                        calls.add("copy")
                        return (copy, nil)
                    },
                    addKey: { _ in
                        calls.add("add")
                        return errSecSuccess
                    },
                    deleteKey: { calls.add("delete") }
                ))
            #expect(QueueEncryption.getOrCreateKey() != nil)
            #expect(QueueEncryption.getOrCreateKey() != nil)
            #expect(calls.value == ["copy", "add"])
        }

        /// deleteKey deletes through the Keychain exactly once, and the next call reads again.
        @Test func deleteKeyDeletesOnceThenReadsAgain() {
            let calls = CallLog()
            let stored = Data(repeating: 9, count: 32)
            QueueEncryption.useKeychain(
                QueueEncryption.KeychainCalls(
                    copyKey: {
                        calls.add("copy")
                        return (errSecSuccess, stored)
                    },
                    addKey: { _ in
                        calls.add("add")
                        return errSecSuccess
                    },
                    deleteKey: { calls.add("delete") }
                ))
            _ = QueueEncryption.getOrCreateKey()
            QueueEncryption.deleteKey()
            _ = QueueEncryption.getOrCreateKey()
            #expect(calls.value == ["copy", "delete", "copy"])
        }

        /// An enqueue really writes the queue encrypted with this test's key, and a different
        /// key can't read it.
        @Test func aSavedQueueIsUnreadableUnderAnotherKey() async throws {
            await LuxAnalyticsQueue.shared.enqueue(
                AnalyticsEvent(name: "saved", timestamp: "2026-01-01T00:00:00Z", userId: nil, sessionId: nil, metadata: [:]))
            let blob = try #require(UserDefaults.standard.data(forKey: "com.luxardolabs.LuxAnalytics.eventQueue.v2"))
            #expect(QueueEncryption.decrypt(blob) != nil)
            QueueEncryption.useKeychain(.inMemory())
            #expect(QueueEncryption.decrypt(blob) == nil)
        }

        /// The production calls read and write one item: this service and account, readable
        /// after first unlock and never leaving the device. No test bundle can reach the real
        /// Keychain, so the queries themselves are what is held.
        @Test func theProductionQueriesNameOneDeviceOnlyItem() throws {
            let item = QueueEncryption.KeychainCalls.itemQuery()
            #expect(item[kSecClass as String] as? String == kSecClassGenericPassword as String)
            #expect(item[kSecAttrService as String] as? String == "com.luxardolabs.LuxAnalytics")
            #expect(item[kSecAttrAccount as String] as? String == "EncryptionKey")
            #expect(item.count == 3)

            let read = QueueEncryption.KeychainCalls.readQuery()
            #expect(read[kSecReturnData as String] as? Bool == true)
            #expect(read.count == 4)

            let keyData = Data(repeating: 1, count: 32)
            let add = QueueEncryption.KeychainCalls.addQuery(keyData)
            #expect(add[kSecValueData as String] as? Data == keyData)
            #expect(
                add[kSecAttrAccessible as String] as? String
                    == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
            #expect(add.count == 5)
            for key in [kSecClass, kSecAttrService, kSecAttrAccount] {
                let name = key as String
                #expect(add[name] as? String == item[name] as? String)
                #expect(read[name] as? String == item[name] as? String)
            }
        }
    }
}
