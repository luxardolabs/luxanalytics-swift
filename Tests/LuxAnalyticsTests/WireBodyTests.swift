import Foundation
import Testing

@testable import LuxAnalytics

/// The request body for queued events, as the send path builds it.
func wireBody(_ events: [QueuedEvent]) throws -> Data {
    try Wire.body(for: events.map(\.event))
}

/// The body built inside the SDK module holds exactly the keys its wire models declare.
/// ContractTests holds those keys, and the bytes, to scripts/contract_facts.py on the host.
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
        let data = try wireBody([event])
        #expect(try keys(of: data) == Set(AnalyticsEvent.CodingKeys.allCases.map(\.stringValue)))
    }

    @Test func batchBodyHasEveryBatchKey() throws {
        let events = ["a", "b"].map {
            QueuedEvent(
                event: AnalyticsEvent(
                    name: $0, timestamp: "2026-11-30T12:00:00Z", userId: nil, sessionId: "s", metadata: [:]))
        }
        let data = try wireBody(events)
        #expect(try keys(of: data) == Set(BatchPayload.CodingKeys.allCases.map(\.stringValue)))
    }
}
