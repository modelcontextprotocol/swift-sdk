// Differential fuzzer for MCPJSON's zero-throw UTF-8 JSON parsers and scanner.
// Enforces CLAUDE.md's invariant: the fast parsers and scanner must never crash
// and must never accept input that Foundation rejects or decodes differently.

import Foundation
@testable import MCP

private let referenceDecoder = JSONDecoder()
private let strictDecoder = MCPJSON.makeDecoder()

@_cdecl("LLVMFuzzerTestOneInput")
public func fuzz(_ start: UnsafeRawPointer, _ count: Int) -> CInt {
    let raw = Data(bytes: start, count: count)
    // Exercise non-zero `Data.startIndex` slicing on every input.
    var padded = Data(capacity: count + 2)
    padded.append(0xFF)
    padded.append(raw)
    padded.append(0xFE)
    let slice = padded[1..<(1 + count)]

    // 1. MCPJSON.parseValue vs Foundation JSONDecoder (and strict MCPJSON.makeDecoder).
    if let fast = MCPJSON.parseValue(slice) {
        guard let reference = try? referenceDecoder.decode(Value.self, from: raw) else {
            fatalError("parseValue accepted input that JSONDecoder rejected")
        }
        precondition(fast == reference, "parseValue decoded differently from JSONDecoder")
        guard let strict = try? strictDecoder.decode(Value.self, from: raw) else {
            fatalError("strict MCPJSON.makeDecoder rejected input that parseValue accepted")
        }
        precondition(strict == reference, "strict MCPJSON.makeDecoder decoded differently from JSONDecoder")
    }

    // 2. MCPJSON.parseCallToolResult vs Foundation JSONDecoder (covers content-block fast path).
    if let fast = MCPJSON.parseCallToolResult(slice, using: strictDecoder) {
        guard let reference = try? referenceDecoder.decode(CallTool.Result.self, from: raw) else {
            fatalError("parseCallToolResult accepted input that JSONDecoder rejected")
        }
        precondition(fast == reference, "parseCallToolResult decoded differently from JSONDecoder")
    }

    // 3. MCPJSON.parseCallToolRequest vs Foundation JSONDecoder.
    if let fast = MCPJSON.parseCallToolRequest(slice) {
        guard let reference = try? referenceDecoder.decode(Request<CallTool>.self, from: raw) else {
            fatalError("parseCallToolRequest accepted input that JSONDecoder rejected")
        }
        precondition(fast == reference, "parseCallToolRequest decoded differently from JSONDecoder")
    }

    // 4. MCPJSON.extractTaskID vs Foundation JSONDecoder (depth-80 parity).
    if let fast = MCPJSON.extractTaskID(from: slice) {
        guard let reference = try? referenceDecoder.decode(Value.self, from: raw),
            case .object(let dict) = reference
        else {
            fatalError("extractTaskID accepted input that JSONDecoder rejected as a Value object")
        }
        let expected = dict["taskId"]?.stringValue
            ?? dict["task"]?.objectValue?["taskId"]?.stringValue
        precondition(fast == expected, "extractTaskID disagreed with JSONDecoder")
    }

    // 5. TopLevelJSONScanner.scan vs Foundation JSONSerialization (depth-512 parity).
    for inspectParams in [false, true] {
        if let scanned = TopLevelJSONScanner.scan(slice, inspectParams: inspectParams) {
            guard let obj = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else {
                fatalError("TopLevelJSONScanner accepted input that JSONSerialization rejected")
            }
            precondition(
                scanned.jsonrpcIs2_0 == ((obj["jsonrpc"] as? String) == "2.0"),
                "TopLevelJSONScanner jsonrpc mismatch")
            precondition(scanned.hasID == (obj["id"] != nil), "TopLevelJSONScanner hasID mismatch")
            precondition(scanned.hasMethod == (obj["method"] != nil), "TopLevelJSONScanner hasMethod mismatch")
            precondition(scanned.method == (obj["method"] as? String), "TopLevelJSONScanner method mismatch")
            precondition(scanned.hasResult == (obj["result"] != nil), "TopLevelJSONScanner hasResult mismatch")
            precondition(scanned.hasError == (obj["error"] != nil), "TopLevelJSONScanner hasError mismatch")
            if let idRange = scanned.idValueRange {
                let spliced = TopLevelJSONScanner.splice(
                    slice, range: idRange, with: MCPJSON.encodeID(.string("fuzz-id")))
                guard let splicedObj = (try? JSONSerialization.jsonObject(with: spliced)) as? [String: Any] else {
                    fatalError("TopLevelJSONScanner.splice produced invalid JSON")
                }
                precondition((splicedObj["id"] as? String) == "fuzz-id", "TopLevelJSONScanner.splice id mismatch")
            }
        }
    }

    return 0
}
