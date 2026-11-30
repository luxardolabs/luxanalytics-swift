import Foundation
import Testing

@testable import Contracts

// The SDK sends EventCreate (one event) and BatchEventRequest (two or more) and reads nothing
// back but the status, so its wire models are checked both ways: what it encodes has exactly
// the server's keys, and a server-shaped body decodes (the persisted queue decodes events too).
// The encoder is configured as JSONCoders.wireEncoder is (sorted keys, default strategies).

private func wireEncoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return encoder
}

private func object(_ data: Data) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

/// The wire keys of each component, read from scripts/contract_facts.py: the one home of the
/// wire shape, which the gate's contract stage holds to the server's spec. A hand-written copy
/// here could be edited in step with the Swift, or left behind when the facts change.
private let factKeys: [String: Set<String>] = {
    let facts = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("scripts/contract_facts.py")
    let dump =
        "import json, runpy, sys\n"
        + "facts = runpy.run_path(sys.argv[1])\n"
        + "print(json.dumps({name: sorted(fields) for name, fields in facts['EXPECTED'].items()}))"
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["python3", "-I", "-c", dump, facts.path]
    let out = Pipe()
    process.standardOutput = out
    do {
        try process.run()
    } catch {
        return [:]
    }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0,
        let parsed = try? JSONDecoder().decode([String: [String]].self, from: data)
    else { return [:] }
    return parsed.mapValues(Set.init)
}()

private var eventCreateKeys: Set<String> { factKeys["EventCreate"] ?? [] }
private var batchKeys: Set<String> { factKeys["BatchEventRequest"] ?? [] }

@Suite("Wire models: EventCreate and BatchEventRequest")
struct WireTests {
    @Test("The contract facts can be read")
    func factsAreRead() {
        #expect(!eventCreateKeys.isEmpty, "scripts/contract_facts.py gave no EventCreate keys")
        #expect(!batchKeys.isEmpty, "scripts/contract_facts.py gave no BatchEventRequest keys")
    }

    @Test("BatchPayload can encode exactly the BatchEventRequest keys")
    func batchCodingKeysAreBatchEventRequest() {
        #expect(Set(BatchPayload.CodingKeys.allCases.map(\.stringValue)) == batchKeys)
    }

    @Test("AnalyticsEvent can encode exactly the EventCreate keys, whatever its values")
    func codingKeysAreEventCreate() {
        // An encoded event shows only the keys its values carry: a new optional field left
        // nil in these tests would never appear. The key set itself catches it.
        let keys = Set(AnalyticsEvent.CodingKeys.allCases.map(\.stringValue))
        #expect(keys == eventCreateKeys)
    }

    @Test("An event with both ids encodes exactly the EventCreate keys")
    func eventEncodesEveryKey() throws {
        let event = AnalyticsEvent(
            name: "screen_view",
            timestamp: "2026-11-30T12:00:00Z",
            userId: "u-1",
            sessionId: "s-1",
            metadata: ["screen": "home"]
        )
        let json = try object(try wireEncoder().encode(event))
        #expect(Set(json.keys) == eventCreateKeys)
        #expect(json["id"] as? String == event.id)
        #expect(json["user_id"] as? String == "u-1")
        #expect(json["session_id"] as? String == "s-1")
        #expect(json["metadata"] as? [String: String] == ["screen": "home"])
    }

    @Test("Nil ids are left out, which the server reads as null")
    func nilIdsAreOmitted() throws {
        let event = AnalyticsEvent(
            name: "launch",
            timestamp: "2026-11-30T12:00:00Z",
            userId: nil,
            sessionId: nil,
            metadata: [:]
        )
        let json = try object(try wireEncoder().encode(event))
        #expect(Set(json.keys) == eventCreateKeys.subtracting(["user_id", "session_id"]))
        #expect(UUID(uuidString: try #require(json["id"] as? String)) != nil)
    }

    @Test("A server-shaped EventCreate body, explicit nulls included, decodes")
    func eventCreateDecodes() throws {
        let body = Data(
            """
            {"id":"9F1C2D3E-0000-4000-8000-000000000001","name":"purchase",
             "timestamp":"2026-11-30T12:00:00Z","user_id":null,"session_id":"s-9",
             "metadata":{"sku":"A1"}}
            """.utf8
        )
        let event = try JSONDecoder().decode(AnalyticsEvent.self, from: body)
        #expect(event.id == "9F1C2D3E-0000-4000-8000-000000000001")
        #expect(event.name == "purchase")
        #expect(event.userId == nil)
        #expect(event.sessionId == "s-9")
        #expect(event.metadata == ["sku": "A1"])
    }

    @Test("An event survives an encode-decode round trip unchanged")
    func eventRoundTrips() throws {
        let event = AnalyticsEvent(
            name: "tap",
            timestamp: "2026-11-30T12:00:00Z",
            userId: "u-2",
            sessionId: nil,
            metadata: ["k": "v"]
        )
        let back = try JSONDecoder().decode(AnalyticsEvent.self, from: try wireEncoder().encode(event))
        #expect(back.id == event.id)
        #expect(back.name == event.name)
        #expect(back.timestamp == event.timestamp)
        #expect(back.userId == event.userId)
        #expect(back.sessionId == event.sessionId)
        #expect(back.metadata == event.metadata)
    }

    @Test("BatchPayload encodes as BatchEventRequest: one `events` key of EventCreate objects")
    func batchEncodes() throws {
        let events = ["a", "b"].map {
            AnalyticsEvent(name: $0, timestamp: "2026-11-30T12:00:00Z", userId: nil, sessionId: "s", metadata: [:])
        }
        let json = try object(try wireEncoder().encode(BatchPayload(events: events)))
        #expect(Set(json.keys) == batchKeys)
        let items = try #require(json["events"] as? [[String: Any]])
        #expect(items.count == 2)
        #expect(items.map { $0["name"] as? String } == ["a", "b"])
        for item in items {
            #expect(Set(item.keys).isSubset(of: eventCreateKeys))
        }
    }
}
