import Foundation

/// The request body the SDK sends, built in one place. This file and AnalyticsEvent.swift are
/// Foundation-only and self-contained: ContractTests compiles them on the macOS host and holds
/// the bytes `body(for:)` returns to everything scripts/contract_facts.py says about the wire.
/// The send path calls `body(for:)` and nothing else builds a body.
enum Wire {
    /// Sorted keys keep the bytes stable for the same events.
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }()

    /// One event is sent bare, as the server's EventCreate. Several are wrapped as
    /// `{"events": [...]}`, its BatchEventRequest.
    static func body(for events: [AnalyticsEvent]) throws -> Data {
        if events.count == 1 {
            return try encoder.encode(events[0])
        }
        return try encoder.encode(BatchPayload(events: events))
    }
}

/// The batch wire shape, the server's BatchEventRequest. Its keys and `encode(to:)` are written
/// out, as AnalyticsEvent's are, so a second witness in another file fails to compile.
struct BatchPayload: Encodable {
    let events: [AnalyticsEvent]

    enum CodingKeys: String, CodingKey, CaseIterable {
        case events
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(events, forKey: .events)
    }
}
