import Foundation
import Testing

@testable import LuxAnalytics

/// The bytes the SDK really sends, through `encodePayload`, hold exactly the keys its wire
/// models declare. ContractTests holds those keys to scripts/contract_facts.py; this holds the
/// call site to them, so a field the call site fills but a model test leaves nil still shows.
@Suite
struct WireBodyTests {
    private func keys(of data: Data) throws -> Set<String> {
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return Set(object.keys)
    }

    @Test func singleEventBodyHasEveryEventKey() throws {
        let event = QueuedEvent(
            event: AnalyticsEvent(
                name: "a", timestamp: "2026-11-30T12:00:00Z", userId: "u", sessionId: "s", metadata: ["k": "v"]))
        let data = try LuxAnalytics.encodePayload([event])
        #expect(try keys(of: data) == Set(AnalyticsEvent.CodingKeys.allCases.map(\.stringValue)))
    }

    @Test func batchBodyHasEveryBatchKey() throws {
        let events = ["a", "b"].map {
            QueuedEvent(
                event: AnalyticsEvent(
                    name: $0, timestamp: "2026-11-30T12:00:00Z", userId: nil, sessionId: "s", metadata: [:]))
        }
        let data = try LuxAnalytics.encodePayload(events)
        #expect(try keys(of: data) == Set(BatchPayload.CodingKeys.allCases.map(\.stringValue)))
    }
}
