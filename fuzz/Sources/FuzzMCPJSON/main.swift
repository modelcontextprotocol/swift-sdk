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

    // 1. MCPJSON.parseValue vs Foundation JSONDecoder across enclosingDepth 0, 1, and 2.
    for depth in [0, 1, 2] {
        if let fast = MCPJSON.parseValue(slice, enclosingDepth: depth) {
            guard
                let reference = try? Value.withDecodingDepthOffset(depth, operation: {
                    try referenceDecoder.decode(Value.self, from: raw)
                })
            else {
                fatalError("parseValue(enclosingDepth: \(depth)) accepted input that JSONDecoder rejected")
            }
            precondition(fast == reference, "parseValue(enclosingDepth: \(depth)) decoded differently from JSONDecoder")
            if depth == 0 {
                guard let strict = try? strictDecoder.decode(Value.self, from: raw) else {
                    fatalError("strict MCPJSON.makeDecoder rejected input that parseValue accepted")
                }
                precondition(strict == reference, "strict MCPJSON.makeDecoder decoded differently from JSONDecoder")
            }
        }
    }

    // 2. MCPJSON.parseCallToolResult vs Foundation JSONDecoder across enclosingDepth 0 and 1.
    for depth in [0, 1] {
        if let fast = MCPJSON.parseCallToolResult(slice, using: strictDecoder, enclosingDepth: depth) {
            guard
                let reference = try? Value.withDecodingDepthOffset(depth, operation: {
                    try referenceDecoder.decode(CallTool.Result.self, from: raw)
                })
            else {
                fatalError("parseCallToolResult(enclosingDepth: \(depth)) accepted input that JSONDecoder rejected")
            }
            precondition(
                fast == reference,
                "parseCallToolResult(enclosingDepth: \(depth)) decoded differently from JSONDecoder")
        }
    }

    // 3. MCPJSON.parseCallToolRequest vs Foundation JSONDecoder.
    if let fast = MCPJSON.parseCallToolRequest(slice) {
        guard let reference = try? referenceDecoder.decode(Request<CallTool>.self, from: raw) else {
            fatalError("parseCallToolRequest accepted input that JSONDecoder rejected")
        }
        precondition(fast == reference, "parseCallToolRequest decoded differently from JSONDecoder")
    }

    // 4. MCPJSON.extractTaskID vs Foundation JSONDecoder across enclosingDepth 0 and 1 (depth-80 parity).
    for depth in [0, 1] {
        if let fast = MCPJSON.extractTaskID(from: slice, enclosingDepth: depth) {
            guard
                let reference = try? Value.withDecodingDepthOffset(depth, operation: {
                    try referenceDecoder.decode(Value.self, from: raw)
                }),
                case .object(let dict) = reference
            else {
                fatalError("extractTaskID(enclosingDepth: \(depth)) accepted input that JSONDecoder rejected")
            }
            let expected = dict["taskId"]?.stringValue
                ?? dict["task"]?.objectValue?["taskId"]?.stringValue
            precondition(fast == expected, "extractTaskID(enclosingDepth: \(depth)) disagreed with JSONDecoder")
        }
    }

    // 5. TopLevelJSONScanner.scan vs Foundation JSONSerialization (depth-512 parity) and Value
    //    (id, errorCode, and inspectParams fields without NSNumber Bool/Int bridging ambiguity).
    var cachedObj: [String: Any]?
    var decodedRootValue = false
    var cachedRootObj: [String: Value]?
    for inspectParams in [false, true] {
        if let scanned = TopLevelJSONScanner.scan(slice, inspectParams: inspectParams) {
            let obj: [String: Any]
            if let existing = cachedObj {
                obj = existing
            } else {
                guard let parsed = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else {
                    fatalError("TopLevelJSONScanner accepted input that JSONSerialization rejected")
                }
                cachedObj = parsed
                obj = parsed
            }
            precondition(
                scanned.jsonrpcIs2_0 == ((obj["jsonrpc"] as? String) == "2.0"),
                "TopLevelJSONScanner jsonrpc mismatch")
            precondition(scanned.hasID == (obj["id"] != nil), "TopLevelJSONScanner hasID mismatch")
            precondition(scanned.hasMethod == (obj["method"] != nil), "TopLevelJSONScanner hasMethod mismatch")
            precondition(scanned.method == (obj["method"] as? String), "TopLevelJSONScanner method mismatch")
            precondition(scanned.hasResult == (obj["result"] != nil), "TopLevelJSONScanner hasResult mismatch")
            precondition(scanned.hasError == (obj["error"] != nil), "TopLevelJSONScanner hasError mismatch")
            if !decodedRootValue {
                decodedRootValue = true
                cachedRootObj = (try? referenceDecoder.decode(Value.self, from: raw))?.objectValue
            }
            if let rootObj = cachedRootObj {
                switch rootObj["id"] {
                case .string(let s):
                    precondition(scanned.id == .string(s) && !scanned.idIsNull, "TopLevelJSONScanner string id mismatch")
                case .int(let n):
                    precondition(scanned.id == .number(n) && !scanned.idIsNull, "TopLevelJSONScanner int id mismatch")
                case .null:
                    precondition(scanned.idIsNull && scanned.id == nil, "TopLevelJSONScanner null id mismatch")
                case nil:
                    precondition(!scanned.hasID && scanned.id == nil && !scanned.idIsNull, "TopLevelJSONScanner absent id mismatch")
                default:
                    fatalError("TopLevelJSONScanner accepted non-string/int/null id")
                }
                let expectedErrorCode = rootObj["error"]?.objectValue?["code"]?.intValue
                precondition(scanned.errorCode == expectedErrorCode, "TopLevelJSONScanner errorCode mismatch")
                if inspectParams {
                    let paramsObj = rootObj["params"]?.objectValue
                    precondition(scanned.paramsName == paramsObj?["name"]?.stringValue, "TopLevelJSONScanner paramsName mismatch")
                    precondition(scanned.paramsURI == paramsObj?["uri"]?.stringValue, "TopLevelJSONScanner paramsURI mismatch")
                    precondition(scanned.paramsTaskID == paramsObj?["taskId"]?.stringValue, "TopLevelJSONScanner paramsTaskID mismatch")
                    let pv = paramsObj?["_meta"]?.objectValue?[MetaKey.protocolVersion]?.stringValue
                    if pv == "" {
                        precondition(
                            scanned.hasEmptyMetaProtocolVersion && scanned.metaProtocolVersion == nil,
                            "TopLevelJSONScanner empty protocolVersion mismatch")
                    } else {
                        precondition(
                            !scanned.hasEmptyMetaProtocolVersion && scanned.metaProtocolVersion == pv,
                            "TopLevelJSONScanner protocolVersion mismatch")
                    }
                }
            }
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
