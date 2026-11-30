import Foundation
import Testing

@testable import Contracts

// The SDK sends EventCreate (one event) or BatchEventRequest (two or more) and reads nothing
// back but the status. Every body here is built by the SDK's own `Wire.body(for:)`, compiled
// from the symlinked Wire.swift and AnalyticsEvent.swift, and held to scripts/contract_facts.py:
// the one home of the wire shape, which the gate's contract stage holds to the server's spec.
// Nothing here is a hand copy of a key, a type or an optional flag.

/// One field of a component: its Swift type as the facts spell it, and whether the wire
/// lets it be null or left out.
private struct Field: Decodable {
    let type: String
    let optional: Bool
}

private struct Facts: Decodable {
    /// component -> field -> type and optional flag
    let expected: [String: [String: Field]]
    /// wire component -> Swift model name
    let alias: [String: String]
}

private let facts: Facts? = {
    let file = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("scripts/contract_facts.py")
    let dump =
        "import json, runpy, sys\n"
        + "f = runpy.run_path(sys.argv[1])\n"
        + "print(json.dumps({'expected': {c: {k: {'type': t, 'optional': o} for k, (t, o) in fs.items()}"
        + " for c, fs in f['EXPECTED'].items()}, 'alias': f.get('ALIAS', {})}))"
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["python3", "-I", "-c", dump, file.path]
    let out = Pipe()
    process.standardOutput = out
    do {
        try process.run()
    } catch {
        return nil
    }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { return nil }
    return try? JSONDecoder().decode(Facts.self, from: data)
}()

private func fields(_ component: String) -> [String: Field] {
    facts?.expected[component] ?? [:]
}

/// Every way `value` breaks what the facts say a `type` is. A type this checker does not know
/// is a problem, never a pass, so a new wire type cannot slip through unchecked.
private func problems(_ value: Any, as type: String, at path: String) -> [String] {
    if let component = facts?.expected.keys.first(where: { $0 == type || facts?.alias[$0] == type }) {
        guard let object = value as? [String: Any] else { return ["\(path): not an object (\(type))"] }
        return problems(object, as: component, at: path)
    }
    if type.hasPrefix("[String: "), type.hasSuffix("]") {
        let inner = String(type.dropFirst("[String: ".count).dropLast())
        guard let object = value as? [String: Any] else { return ["\(path): not a map (\(type))"] }
        return object.flatMap { problems($0.value, as: inner, at: "\(path).\($0.key)") }
    }
    if type.hasPrefix("["), type.hasSuffix("]") {
        let inner = String(type.dropFirst().dropLast())
        guard let array = value as? [Any] else { return ["\(path): not an array (\(type))"] }
        return array.enumerated().flatMap { problems($0.element, as: inner, at: "\(path)[\($0.offset)]") }
    }
    let isBool = (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
    switch type {
    case "String":
        return value is String ? [] : ["\(path): not a String"]
    case "Bool":
        return isBool ? [] : ["\(path): not a Bool"]
    case "Int":
        guard let number = value as? NSNumber, !isBool, number.doubleValue == number.doubleValue.rounded() else {
            return ["\(path): not an Int"]
        }
        return []
    case "Double":
        return (value is NSNumber && !isBool) ? [] : ["\(path): not a Double"]
    default:
        return ["\(path): type \(type) is not one WireTests can check"]
    }
}

/// Every way an object breaks a component: a key the facts don't have, a required key
/// missing or null, or a value of the wrong type.
private func problems(_ object: [String: Any], as component: String, at path: String) -> [String] {
    let expected = fields(component)
    guard !expected.isEmpty else { return ["\(path): no facts for \(component)"] }
    var found = object.keys.filter { expected[$0] == nil }.map { "\(path).\($0): not in \(component)" }
    for (key, field) in expected {
        guard let value = object[key], !(value is NSNull) else {
            if !field.optional { found.append("\(path).\(key): required by \(component), missing") }
            continue
        }
        found += problems(value, as: field.type, at: "\(path).\(key)")
    }
    return found
}

private func json(_ data: Data) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

/// Events covering every optional field set and unset, and values the encoder must not mangle.
private let samples: [AnalyticsEvent] = [
    AnalyticsEvent(
        name: "screen_view", timestamp: "2026-11-30T12:00:00Z", userId: "u-1", sessionId: "s-1",
        metadata: ["screen": "home"]),
    AnalyticsEvent(name: "launch", timestamp: "2026-11-30T12:00:00Z", userId: nil, sessionId: nil, metadata: [:]),
    AnalyticsEvent(
        name: "tap ✓ \u{2028}\"\\", timestamp: "2026-11-30T12:00:00.123Z", userId: "", sessionId: nil,
        metadata: ["emoji": "🎉", "": "empty key"]),
]

@Suite("Wire bodies vs scripts/contract_facts.py")
struct WireTests {
    @Test("The contract facts are read, with both components the SDK sends")
    func factsAreRead() {
        #expect(facts != nil, "scripts/contract_facts.py could not be read")
        #expect(!fields("EventCreate").isEmpty)
        #expect(!fields("BatchEventRequest").isEmpty)
    }

    @Test("The models' coding keys are exactly the facts' keys")
    func codingKeysAreTheFacts() {
        #expect(Set(AnalyticsEvent.CodingKeys.allCases.map(\.stringValue)) == Set(fields("EventCreate").keys))
        #expect(Set(BatchPayload.CodingKeys.allCases.map(\.stringValue)) == Set(fields("BatchEventRequest").keys))
    }

    @Test("A single event is sent bare, as an EventCreate the facts accept", arguments: samples.indices)
    func singleBodyIsEventCreate(_ index: Int) throws {
        let body = try json(try Wire.body(for: [samples[index]]))
        #expect(problems(body, as: "EventCreate", at: "body").isEmpty, "\(problems(body, as: "EventCreate", at: "body"))")
    }

    @Test("Several events are sent as a BatchEventRequest the facts accept")
    func batchBodyIsBatchEventRequest() throws {
        let body = try json(try Wire.body(for: samples))
        #expect(problems(body, as: "BatchEventRequest", at: "body").isEmpty, "\(problems(body, as: "BatchEventRequest", at: "body"))")
        #expect((body["events"] as? [Any])?.count == samples.count)
    }

    @Test("The checker itself rejects a body that breaks the facts")
    func checkerRejects() throws {
        let good = try json(try Wire.body(for: [samples[0]]))
        var extra = good
        extra["device_id"] = "d"
        var missing = good
        missing["name"] = nil
        var wrongType = good
        wrongType["timestamp"] = 1_764_504_000
        #expect(problems(good, as: "EventCreate", at: "body").isEmpty, "\(problems(good, as: "EventCreate", at: "body"))")
        #expect(!problems(extra, as: "EventCreate", at: "body").isEmpty)
        #expect(!problems(missing, as: "EventCreate", at: "body").isEmpty)
        #expect(!problems(wrongType, as: "EventCreate", at: "body").isEmpty)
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

    @Test("Every sample survives an encode-decode round trip unchanged", arguments: samples.indices)
    func eventRoundTrips(_ index: Int) throws {
        let event = samples[index]
        let back = try JSONDecoder().decode(AnalyticsEvent.self, from: try Wire.body(for: [event]))
        #expect(back.id == event.id)
        #expect(back.name == event.name)
        #expect(back.timestamp == event.timestamp)
        #expect(back.userId == event.userId)
        #expect(back.sessionId == event.sessionId)
        #expect(back.metadata == event.metadata)
    }
}
