import Foundation
import Testing

@testable import MCP

// SKILL.md frontmatter (SEP-2640): extraction, YAML 1.2 core against the
// `yaml` npm package (Generated/FrontmatterCorpus.swift), YAML 1.1, limits
// and comparison.

private func json(_ text: String) throws -> Value {
    try JSONDecoder().decode(Value.self, from: Data(text.utf8))
}

/// Parses on its own executor and reports whether the parse finished, so a
/// test can see whether the actor is free while the parser runs.
private actor Parsing {
    private(set) var started = false
    private(set) var finished = false

    func parse(_ document: String) async throws {
        started = true
        _ = try await SkillFrontmatter.parse(document: document)
        finished = true
    }

    func state() -> (started: Bool, finished: Bool) { (started, finished) }
}

@Suite("Skill frontmatter")
struct SkillFrontmatterTests {
    @Test("The block is the one the harness's pattern extracts", arguments: frontmatterDocuments.indices)
    func extraction(_ index: Int) {
        let (name, document, block) = frontmatterDocuments[index]
        #expect(SkillFrontmatter.block(in: document).map(String.init) == block, "\(name)")
    }

    @Test("YAML 1.2 core: the same JSON as the yaml package, or refused", arguments: frontmatterCorpus.indices)
    func corpus(_ index: Int) async throws {
        let (name, yaml, expected) = frontmatterCorpus[index]
        guard let expected else {
            await #expect(throws: SkillFrontmatter.Failure.self, "\(name)") { try await SkillFrontmatter.parse(yaml) }
            return
        }
        let parsed = try await SkillFrontmatter.parse(yaml)
        let value = try json(expected)
        #expect(SkillFrontmatter.equivalent(.object(parsed), value), "\(name): \(parsed) != \(value)")
    }

    @Test("Strings stay strings, numbers keep their kind")
    func kinds() async throws {
        let parsed = try await SkillFrontmatter.parse(
            "a: 2.1.0\nb: '1'\nc: 1\nd: 1.5\ne: 0x10\nf: data:text/plain;base64,aGk=")
        #expect(parsed["a"] == "2.1.0")
        #expect(parsed["b"] == "1")
        #expect(parsed["c"] == 1)
        #expect(parsed["d"] == 1.5)
        #expect(parsed["e"] == 16)
        #expect(parsed["f"] == .string("data:text/plain;base64,aGk="))
        #expect(try await SkillFrontmatter.parse("n: 1" + String(repeating: "0", count: 30))["n"] == 1e30)
    }

    @Test("Integers beyond a double are refused, not infinite")
    func hugeIntegers() async {
        for literal in [
            "1" + String(repeating: "0", count: 400), "-" + String(repeating: "9", count: 400),
            "0x" + String(repeating: "f", count: 300), "0o" + String(repeating: "7", count: 400),
        ] {
            await #expect(throws: SkillFrontmatter.Failure.invalidValue(literal)) {
                try await SkillFrontmatter.parse("n: \(literal)")
            }
            await #expect(throws: SkillFrontmatter.Failure.self) {
                try await SkillFrontmatter.parse("n: !!int \(literal)")
            }
        }
    }

    @Test("Parsing in the background leaves the caller's actor free")
    func background() async throws {
        // A large block: many nodes, well under the limits.
        let fields = (0..<1500).map { "k\($0): [a, b, c]" }.joined(separator: "\n")
        let document = "---\n" + fields + "\n---\n"
        #expect(try await SkillFrontmatter.parse(document: document).count == 1500)
        // A parse that held the actor would finish before any read of its
        // state; one that frees it is seen unfinished. On a loaded runner a
        // parse can finish before the next hop, so several are tried.
        var seenUnfinished = false
        for _ in 0..<20 where !seenUnfinished {
            let parsing = Parsing()
            let task = Task { try await parsing.parse(document) }
            while true {
                let state = await parsing.state()
                guard state.started else {
                    await Task.yield()
                    continue
                }
                seenUnfinished = !state.finished
                break
            }
            try await task.value
            #expect(await parsing.state().finished)
        }
        #expect(seenUnfinished)
    }

    @Test("A document: missing frontmatter, a non-mapping, the body ignored")
    func documents() async throws {
        await #expect(throws: SkillFrontmatter.Failure.missing) {
            try await SkillFrontmatter.parse(document: "# Title\n")
        }
        await #expect(throws: SkillFrontmatter.Failure.notAMapping) {
            try await SkillFrontmatter.parse(document: "---\n\n---\n")
        }
        let parsed = try await SkillFrontmatter.parse(
            document: "\u{FEFF}---\r\nname: a\r\ndescription: b\r\n---\r\n: not yaml [")
        #expect(parsed == ["name": "a", "description": "b"])
    }

    @Test("Duplicate keys are refused, quoted or not")
    func duplicates() async {
        await #expect(throws: SkillFrontmatter.Failure.self) { try await SkillFrontmatter.parse("a: 1\na: 2") }
        await #expect(throws: SkillFrontmatter.Failure.duplicateKey("a")) {
            try await SkillFrontmatter.parse("a: 1\n'a': 2")
        }
        await #expect(throws: SkillFrontmatter.Failure.duplicateKey("1")) {
            try await SkillFrontmatter.parse("1: a\n'1': b")
        }
    }

    @Test("Limits: block size, expanded nodes, nesting", .timeLimit(.minutes(2)))
    func limits() async throws {
        let large = "a: \"" + String(repeating: "x", count: SkillFrontmatter.maximumSize) + "\""
        await #expect(throws: SkillFrontmatter.Failure.tooLarge(large.utf8.count)) {
            try await SkillFrontmatter.parse(large)
        }

        // Nine levels of ten aliases: a billion nodes from a few hundred bytes.
        var laughs = "a: &a [lol, lol, lol, lol, lol, lol, lol, lol, lol, lol]\n"
        let names = Array("bcdefghij")
        for (index, name) in names.enumerated() {
            let previous = index == 0 ? "a" : String(names[index - 1])
            let refs = Array(repeating: "*\(previous)", count: 10).joined(separator: ", ")
            laughs += "\(name): &\(name) [\(refs)]\n"
        }
        await #expect(throws: SkillFrontmatter.Failure.tooManyNodes) { try await SkillFrontmatter.parse(laughs) }

        // The same tree as a key: composing would hash it expanded, so a key
        // that is a collection, or an alias of one, is refused before.
        for key in ["*j : x", "? *j\n: x", "[*j]: x", "{k: *j}: x"] {
            await #expect(throws: SkillFrontmatter.Failure.invalidKey("that is a collection"), "\(key)") {
                try await SkillFrontmatter.parse(laughs + key)
            }
            await #expect(throws: SkillFrontmatter.Failure.invalidKey("that is a collection"), "\(key)") {
                try await SkillFrontmatter.parse(laughs + key, schema: .yaml11)
            }
        }
        #expect(try await SkillFrontmatter.parse("k: &k name\n*k : v") == ["k": "name", "name": "v"])

        // YAML 1.1 merges count too: twenty levels of two merges each.
        var merges = "l0: &l0 {}\n"
        for level in 1...20 { merges += "l\(level): &l\(level) {<<: [*l\(level - 1), *l\(level - 1)]}\n" }
        await #expect(throws: SkillFrontmatter.Failure.tooManyNodes) {
            try await SkillFrontmatter.parse(merges, schema: .yaml11)
        }

        // libyaml stops at 1000 levels. Just below, Yams and the converter
        // recurse deeper than a task's stack allows: parsing has its own.
        let deep = "a: " + String(repeating: "[", count: 5000) + String(repeating: "]", count: 5000)
        await #expect(throws: SkillFrontmatter.Failure.self) { try await SkillFrontmatter.parse(deep) }
        for (depth, style) in [(990, "flow"), (300, "block")] {
            let nested =
                style == "flow"
                ? "a: " + String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
                : (0..<depth).map { String(repeating: " ", count: $0) + "k:" }.joined(separator: "\n") + " 1"
            await #expect(throws: Never.self, "\(style)") { try await SkillFrontmatter.parse(nested) }
        }

        // Synchronous parsing refuses deep nesting before Yams recurses so a
        // cooperative thread's stack cannot overflow.
        let tooDeepForSync =
            "---\na: " + String(repeating: "[", count: SkillFrontmatter.maximumSynchronousDepth)
            + String(repeating: "]", count: SkillFrontmatter.maximumSynchronousDepth) + "\n---\n"
        #expect(throws: SkillFrontmatter.Failure.self) {
            try SkillFrontmatter.parseSynchronously(document: tooDeepForSync)
        }

        // YAML alias chains whose expanded depth exceeds the limit are also refused
        // even when each block stays below the syntactic nesting cap.
        let blockDepth = 64
        let openBrackets = String(repeating: "[", count: blockDepth)
        let closeBrackets = String(repeating: "]", count: blockDepth)
        let syncAliasChain = """
            ---
            a0: &a0 \(openBrackets)1\(closeBrackets)
            a1: &a1 \(openBrackets)*a0\(closeBrackets)
            a2: &a2 \(openBrackets)*a1\(closeBrackets)
            ---
            """
        #expect(throws: SkillFrontmatter.Failure.self) {
            try SkillFrontmatter.parseSynchronously(document: syncAliasChain)
        }

        // Shallow alias chains within the limit still parse synchronously.
        let shallowAliasChain = """
            ---
            name: demo
            description: Demo skill
            a0: &a0 [[1]]
            a1: [*a0]
            ---
            """
        let shallowParsed = try SkillFrontmatter.parseSynchronously(document: shallowAliasChain)
        #expect(shallowParsed["a1"] == .array([.array([.array([.int(1)])])]))

        // Async parsing also rejects alias chains whose expanded depth exceeds maximumDepth.
        var asyncAliasLines = ["a0: &a0 " + String(repeating: "[", count: 200) + "1" + String(repeating: "]", count: 200)]
        for index in 1...5 {
            let prefix = String(repeating: "[", count: 200)
            let suffix = String(repeating: "]", count: 200)
            asyncAliasLines.append("a\(index): &a\(index) \(prefix)*a\(index - 1)\(suffix)")
        }
        await #expect(throws: SkillFrontmatter.Failure.self) {
            try await SkillFrontmatter.parse(asyncAliasLines.joined(separator: "\n"))
        }

        // Re-binding the same anchor name across sibling collections must not reset
        // tracked subtree height or bypass the depth cap in sync or async parsing.
        let shadowedSync =
            "---\na: [&x [1], "
            + Array(repeating: "&x [*x]", count: 200).joined(separator: ", ")
            + "]\n---\n"
        #expect(throws: SkillFrontmatter.Failure.self) {
            try SkillFrontmatter.parseSynchronously(document: shadowedSync)
        }
        let shadowedAsync =
            "a: [&x [1], "
            + Array(repeating: "&x [*x]", count: 1100).joined(separator: ", ")
            + "]"
        await #expect(throws: SkillFrontmatter.Failure.self) {
            try await SkillFrontmatter.parse(shadowedAsync)
        }

        // Shadowing a prior scalar anchor with a collection still resolves `*a`
        // inside the collection's own keys to the earlier scalar (post-order binding).
        let scalarShadow = """
            ---
            s: &a "name"
            m: &a
              *a: 1
            ---
            """
        let scalarShadowParsed = try SkillFrontmatter.parseSynchronously(document: scalarShadow)
        #expect(scalarShadowParsed["s"] == "name")
        #expect(scalarShadowParsed["m"] == ["name": 1])

        // YAML 1.1 `<<` merge chains (both direct and sequence merges) are also
        // bounded by maximumDepth.
        let shadowedMergeSync =
            "---\na: [&x {k: 1}, "
            + Array(repeating: "&x {<<: *x}", count: 200).joined(separator: ", ")
            + "]\n---\n"
        #expect(throws: SkillFrontmatter.Failure.self) {
            try SkillFrontmatter.parseSynchronously(document: shadowedMergeSync, schema: .yaml11)
        }
        let sequenceMergeSync =
            "---\na: [&x {k: 1}, "
            + Array(repeating: "&x {<<: [*x]}", count: 100).joined(separator: ", ")
            + "]\n---\n"
        #expect(throws: SkillFrontmatter.Failure.self) {
            try SkillFrontmatter.parseSynchronously(document: sequenceMergeSync, schema: .yaml11)
        }
    }

    @Test("YAML 1.1: booleans, numbers, merge keys, timestamps as written")
    func yaml11() async throws {
        let yaml = """
            a: yes
            b: Off
            c: 1_000
            d: 0b101
            e: 2024-01-01
            f: y
            base: &base {x: 1, y: 2}
            merged:
              <<: *base
              y: 3
            list:
              <<: [{p: 1}, {p: 2, q: 2}]
            """
        let parsed = try await SkillFrontmatter.parse(yaml, schema: .yaml11)
        #expect(parsed["a"] == true)
        #expect(parsed["b"] == false)
        #expect(parsed["c"] == 1000)
        #expect(parsed["d"] == 5)
        #expect(parsed["e"] == "2024-01-01")
        #expect(parsed["f"] == "y")
        #expect(parsed["merged"] == ["x": 1, "y": 3])
        #expect(parsed["list"] == ["p": 1, "q": 2])

        let core = try await SkillFrontmatter.parse(yaml)
        #expect(core["a"] == "yes")
        #expect(core["merged"] == ["<<": ["x": 1, "y": 2], "y": 3])
        await #expect(throws: SkillFrontmatter.Failure.self) {
            try await SkillFrontmatter.parse("a: .inf", schema: .yaml11)
        }
    }

    @Test("Comparison: numbers by value, key order ignored, data: URLs are strings")
    func comparison() async throws {
        let file = try await SkillFrontmatter.parse("n: 1.0\nm: {b: 2, a: 1}\nl: [1, 2]\nd: data:text/plain;base64,aGk=")
        let entry = try json(#"{"m":{"a":1,"b":2},"l":[1,2],"n":1,"d":"data:text/plain;base64,aGk="}"#)
        guard case .object(let object) = entry else { Issue.record("not an object"); return }
        #expect(object["d"] == .string("data:text/plain;base64,aGk="))
        #expect(SkillFrontmatter.matches(file, object))

        #expect(!SkillFrontmatter.equivalent([1, 2], [2, 1]))
        #expect(!SkillFrontmatter.equivalent(true, 1))
        #expect(!SkillFrontmatter.equivalent("1", 1))
        #expect(!SkillFrontmatter.equivalent(.null, ""))
        #expect(!SkillFrontmatter.matches(["a": 1], ["a": 1, "b": .null]))
        #expect(!SkillFrontmatter.equivalent("data:text/plain;base64,aGk=", "data:,hi"))

        // Deep YAML-parsed Value trees compare iteratively on cooperative threads without overflowing.
        let deepYAML = "a: " + String(repeating: "[", count: 500) + "1" + String(repeating: "]", count: 500)
        let deepYAMLFloat = "a: " + String(repeating: "[", count: 500) + "1.0" + String(repeating: "]", count: 500)
        let deepYAMLDiff = "a: " + String(repeating: "[", count: 500) + "2" + String(repeating: "]", count: 500)
        let parsedInt = try await SkillFrontmatter.parse(deepYAML)
        let parsedFloat = try await SkillFrontmatter.parse(deepYAMLFloat)
        let parsedDiff = try await SkillFrontmatter.parse(deepYAMLDiff)
        #expect(SkillFrontmatter.matches(parsedInt, parsedFloat))
        #expect(!SkillFrontmatter.matches(parsedInt, parsedDiff))

        // Multi-branch trees exercise stack push/pop with trailing siblings and numeric coercion.
        let multiLHS: Value = .array([
            .object([
                "first": .array([.object(["k": .int(1)]), .double(2.0)]),
                "second": .array([.int(3), .object(["nested": .double(4.0)])]),
            ]),
            .array([.int(5), .int(6)]),
            .double(7.0),
        ])
        let multiRHS: Value = .array([
            .object([
                "second": .array([.double(3.0), .object(["nested": .int(4)])]),
                "first": .array([.object(["k": .double(1.0)]), .int(2)]),
            ]),
            .array([.double(5.0), .double(6.0)]),
            .int(7),
        ])
        let multiDiffTail: Value = .array([
            .object([
                "first": .array([.object(["k": .double(1.0)]), .int(2)]),
                "second": .array([.double(3.0), .object(["nested": .int(4)])]),
            ]),
            .array([.double(5.0), .double(6.0)]),
            .int(8),
        ])
        let multiDiffSiblingKey: Value = .array([
            .object([
                "first": .array([.object(["k": .double(1.0)]), .int(2)]),
                "second": .array([.double(3.0), .object(["nested": .int(9)])]),
            ]),
            .array([.double(5.0), .double(6.0)]),
            .int(7),
        ])
        #expect(SkillFrontmatter.equivalent(multiLHS, multiRHS))
        #expect(!SkillFrontmatter.equivalent(multiLHS, multiDiffTail))
        #expect(!SkillFrontmatter.equivalent(multiLHS, multiDiffSiblingKey))
    }
}

@Suite("SkillFrontmatter Worker Pool", .serialized, .timeLimit(.minutes(2)))
struct SkillFrontmatterWorkerPoolTests {
    @Test("Lazy zero-thread start and bounded worker cap under concurrent burst")
    func testConcurrentBurstCapsWorkerThreads() async throws {
        let testPool = SkillFrontmatter.ParsingWorkerPool(maxWorkers: 4)
        defer { testPool.shutdown() }

        #expect(testPool.workerCount == 0)

        let totalJobs = 64
        let maxObservedWorkers = Locked(0)

        let poolResults = try await withThrowingTaskGroup(of: Int.self) { group in
            for index in 0..<totalJobs {
                group.addTask {
                    try await testPool.run {
                        let current = testPool.workerCount
                        maxObservedWorkers.withLock { $0 = max($0, current) }
                        return index * 2
                    }
                }
            }
            var values: [Int] = []
            for try await value in group {
                values.append(value)
            }
            return values
        }

        #expect(poolResults.count == totalJobs)
        #expect(Set(poolResults) == Set((0..<totalJobs).map { $0 * 2 }))
        #expect(testPool.workerCount >= 1)
        #expect(testPool.workerCount <= testPool.maxWorkers)
        #expect(maxObservedWorkers.withLock { $0 } <= testPool.maxWorkers)

        // Also exercise the shared SkillFrontmatter.parse burst end-to-end.
        let parsed = try await withThrowingTaskGroup(of: Int.self) { group in
            for index in 0..<totalJobs {
                group.addTask {
                    let result = try await SkillFrontmatter.parse("name: skill-\(index)\nindex: \(index)")
                    return result["index"]?.intValue ?? -1
                }
            }
            var indices: [Int] = []
            for try await idx in group {
                indices.append(idx)
            }
            return indices
        }

        #expect(parsed.count == totalJobs)
        #expect(Set(parsed) == Set(0..<totalJobs))
        #expect(SkillFrontmatter.parsingPool.workerCount >= 1)
        #expect(SkillFrontmatter.parsingPool.workerCount <= SkillFrontmatter.parsingPool.maxWorkers)
    }

    @Test("Pre-cancelled tasks throw CancellationError without spawning workers or executing work")
    func testPreCancelledTaskThrowsImmediately() async {
        let pool = SkillFrontmatter.ParsingWorkerPool(maxWorkers: 2)
        defer { pool.shutdown() }

        let executed = Locked(false)
        let preCancelledTask = Task<Void, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            await #expect(throws: CancellationError.self) {
                _ = try await pool.run {
                    executed.withLock { $0 = true }
                    return 42
                }
            }
            await #expect(throws: CancellationError.self) {
                _ = try await SkillFrontmatter.parse("name: cancelled")
            }
            await #expect(throws: CancellationError.self) {
                _ = try await SkillFrontmatter.parse(document: "---\nname: cancelled\n---\n")
            }
        }
        await preCancelledTask.value

        #expect(!executed.withLock { $0 })
        #expect(pool.workerCount == 0)
    }

    @Test("Queued task cancelled before worker dequeue throws CancellationError without running work")
    func testQueuedTaskCancellationSkipsExecution() async throws {
        let pool = SkillFrontmatter.ParsingWorkerPool(maxWorkers: 1)
        defer { pool.shutdown() }

        let gate = WorkerGate()
        defer { gate.release() }

        let blockerTask = Task {
            try await pool.run {
                gate.markStartedAndWait()
                return "blocker-done"
            }
        }

        // Wait until the single worker is actively blocked inside blockerTask.
        #expect(await eventually { gate.didStart })

        let cancelledJobRan = Locked(false)
        let queuedTask = Task {
            try await pool.run {
                cancelledJobRan.withLock { $0 = true }
                return "should-never-run"
            }
        }

        // Wait until queuedTask is sitting in the FIFO queue behind blockerTask.
        #expect(await eventually { pool.queuedCount == 1 })

        queuedTask.cancel()

        // queuedTask must resume immediately with CancellationError while blockerTask is still blocked.
        await #expect(throws: CancellationError.self) {
            _ = try await queuedTask.value
        }
        #expect(pool.queuedCount == 0)
        #expect(!cancelledJobRan.withLock { $0 })

        // Enqueue a follow-up job, release blockerTask, and verify normal progress resumes.
        let followUpTask = Task {
            try await pool.run { "follow-up-done" }
        }
        gate.release()

        #expect(try await blockerTask.value == "blocker-done")
        #expect(try await followUpTask.value == "follow-up-done")
        #expect(!cancelledJobRan.withLock { $0 })
        #expect(pool.workerCount == 1)
    }

    @Test("Cancelling head, middle, and tail queued jobs preserves strict FIFO order")
    func testCancellingHeadMiddleTailPreservesFIFOOrder() async throws {
        let pool = SkillFrontmatter.ParsingWorkerPool(maxWorkers: 1)
        defer { pool.shutdown() }

        let gate = WorkerGate()
        defer { gate.release() }

        let blockerTask = Task {
            try await pool.run {
                gate.markStartedAndWait()
                return -1
            }
        }
        #expect(await eventually { gate.didStart })

        let executedOrder = Locked<[Int]>([])
        var queuedTasks: [Task<Int, any Error>] = []
        for index in 0..<5 {
            let task = Task {
                try await pool.run {
                    executedOrder.withLock { $0.append(index) }
                    return index
                }
            }
            queuedTasks.append(task)
            // Wait after each enqueue so queue insertion order is deterministically [0, 1, 2, 3, 4].
            #expect(await eventually { pool.queuedCount == index + 1 })
        }

        // Cancel head (0), middle (2), and tail (4).
        for cancelledIndex in [0, 2, 4] {
            queuedTasks[cancelledIndex].cancel()
        }
        for cancelledIndex in [0, 2, 4] {
            await #expect(throws: CancellationError.self) {
                _ = try await queuedTasks[cancelledIndex].value
            }
        }
        #expect(pool.queuedCount == 2)

        gate.release()
        #expect(try await blockerTask.value == -1)
        #expect(try await queuedTasks[1].value == 1)
        #expect(try await queuedTasks[3].value == 3)
        #expect(executedOrder.withLock { $0 } == [1, 3])
        #expect(pool.queuedCount == 0)
    }

    @Test("shutdown() cancels queued jobs, rejects post-shutdown runs, and stops all workers")
    func testShutdownCancelsQueuedJobsAndStopsWorkers() async throws {
        let pool = SkillFrontmatter.ParsingWorkerPool(maxWorkers: 1)

        let gate = WorkerGate()
        defer { gate.release() }

        let blockerTask = Task {
            try await pool.run {
                gate.markStartedAndWait()
                return "blocker-done"
            }
        }
        #expect(await eventually { gate.didStart })

        let queuedWorkRan = Locked(0)
        var queuedTasks: [Task<Int, any Error>] = []
        for index in 0..<3 {
            let task = Task {
                try await pool.run {
                    queuedWorkRan.withLock { $0 += 1 }
                    return index
                }
            }
            queuedTasks.append(task)
            #expect(await eventually { pool.queuedCount == index + 1 })
        }

        pool.shutdown()

        for task in queuedTasks {
            await #expect(throws: CancellationError.self) {
                _ = try await task.value
            }
        }
        #expect(pool.queuedCount == 0)

        let postShutdownRan = Locked(false)
        await #expect(throws: CancellationError.self) {
            _ = try await pool.run {
                postShutdownRan.withLock { $0 = true }
                return 99
            }
        }
        #expect(!postShutdownRan.withLock { $0 })

        gate.release()
        #expect(try await blockerTask.value == "blocker-done")
        #expect(await eventually { pool.workerCount == 0 })
        #expect(queuedWorkRan.withLock { $0 } == 0)

        // Repeated shutdown() is a safe no-op.
        pool.shutdown()
        #expect(pool.workerCount == 0)
    }

    @Test("Dropping a ParsingWorkerPool without calling shutdown() tears down its workers via deinit")
    func testDroppingPoolTearsDownWorkersViaDeinit() async throws {
        let activeThreads = Locked(0)
        do {
            let pool = SkillFrontmatter.ParsingWorkerPool(
                maxWorkers: 2,
                spawnThread: { stackSize, body in
                    activeThreads.withLock { $0 += 1 }
                    let status = SkillFrontmatter.ParsingWorkerPool.defaultSpawnThread(stackSize: stackSize) {
                        defer { activeThreads.withLock { $0 -= 1 } }
                        body()
                    }
                    if status != 0 {
                        activeThreads.withLock { $0 -= 1 }
                    }
                    return status
                }
            )

            let gate = WorkerGate()
            defer { gate.release() }

            let task1 = Task {
                try await pool.run {
                    gate.markStartedAndWait()
                    return 1
                }
            }
            let task2 = Task {
                try await pool.run {
                    gate.markStartedAndWait()
                    return 2
                }
            }

            #expect(await eventually { gate.startedWorkerCount == 2 })
            #expect(activeThreads.withLock { $0 } == 2)
            gate.release()
            #expect(try await task1.value == 1)
            #expect(try await task2.value == 2)
        }

        // Exiting the scope drops the handle without calling shutdown(); deinit must stop both worker threads.
        #expect(await eventually { activeThreads.withLock { $0 } == 0 })
    }

    @Test("Saturating maxWorkers achieves full parallelism while strictly capping worker threads")
    func testSaturatingMaxWorkersProvesParallelismAndCap() async throws {
        let maxWorkers = 3
        let pool = SkillFrontmatter.ParsingWorkerPool(maxWorkers: maxWorkers)
        defer { pool.shutdown() }

        let gate = WorkerGate()
        defer { gate.release() }

        let activeWorkers = Locked(0)
        let peakWorkers = Locked(0)

        var saturatingTasks: [Task<Int, any Error>] = []
        for index in 0..<maxWorkers {
            saturatingTasks.append(
                Task {
                    try await pool.run {
                        let current = activeWorkers.withLock { count -> Int in
                            count += 1
                            return count
                        }
                        peakWorkers.withLock { $0 = max($0, current) }
                        defer { activeWorkers.withLock { $0 -= 1 } }
                        gate.markStartedAndWait()
                        return index
                    }
                }
            )
        }

        // All maxWorkers threads must be simultaneously active on the gate.
        #expect(await eventually { gate.startedWorkerCount == maxWorkers })
        #expect(pool.workerCount == maxWorkers)
        #expect(peakWorkers.withLock { $0 } == maxWorkers)

        // Enqueue extra jobs while all workers are saturated; worker count must stay capped.
        let extraCount = 5
        var extraTasks: [Task<Int, any Error>] = []
        for index in 0..<extraCount {
            extraTasks.append(
                Task {
                    try await pool.run {
                        let current = activeWorkers.withLock { count -> Int in
                            count += 1
                            return count
                        }
                        peakWorkers.withLock { $0 = max($0, current) }
                        defer { activeWorkers.withLock { $0 -= 1 } }
                        return maxWorkers + index
                    }
                }
            )
        }

        #expect(await eventually { pool.queuedCount == extraCount })
        #expect(pool.workerCount == maxWorkers)

        gate.release()

        var results: [Int] = []
        for task in saturatingTasks + extraTasks {
            results.append(try await task.value)
        }
        #expect(Set(results) == Set(0..<(maxWorkers + extraCount)))
        #expect(peakWorkers.withLock { $0 } == maxWorkers)
        #expect(pool.workerCount == maxWorkers)
        #expect(pool.queuedCount == 0)
    }

    @Test("Worker thread spawn failure fails queued jobs with MCPError.internalError carrying errno")
    func testSpawnFailureFailsQueuedJobs() async {
        let fakeErrno: Int32 = 11
        let pool = SkillFrontmatter.ParsingWorkerPool(
            maxWorkers: 2,
            spawnThread: { _, _ in fakeErrno }
        )
        defer { pool.shutdown() }

        do {
            _ = try await pool.run { "never" }
            Issue.record("Expected MCPError.internalError on spawn failure")
        } catch let error as MCPError {
            if case .internalError(let message) = error {
                #expect(message?.contains("errno: \(fakeErrno)") == true)
            } else {
                Issue.record("Expected MCPError.internalError, got \(error)")
            }
        } catch {
            Issue.record("Expected MCPError.internalError, got \(error)")
        }
        #expect(pool.workerCount == 0)
        #expect(pool.queuedCount == 0)

        #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
            // Verify real pthread_attr_setstacksize/pthread_create failure reporting
            // rejects an impossibly small stack cleanly without starting a thread.
            let invalidStackPool = SkillFrontmatter.ParsingWorkerPool(
                maxWorkers: 1,
                stackSize: 1
            )
            defer { invalidStackPool.shutdown() }

            do {
                _ = try await invalidStackPool.run { "never" }
                Issue.record("Expected MCPError.internalError for invalid stack size")
            } catch let error as MCPError {
                if case .internalError(let message) = error {
                    #expect(message?.contains("errno:") == true)
                } else {
                    Issue.record("Expected MCPError.internalError, got \(error)")
                }
            } catch {
                Issue.record("Expected MCPError.internalError, got \(error)")
            }
            #expect(invalidStackPool.workerCount == 0)
            #expect(invalidStackPool.queuedCount == 0)
        #endif
    }

    @Test("Work closures capturing pool or deinit probes that re-enter pool never deadlock")
    func testWorkClosureDeinitTouchingPoolDoesNotDeadlock() async throws {
        final class DeinitProbe: Sendable {
            let pool: SkillFrontmatter.ParsingWorkerPool
            let callShutdown: Bool
            let observedDeinit: Locked<Bool>

            init(
                pool: SkillFrontmatter.ParsingWorkerPool,
                callShutdown: Bool,
                observedDeinit: Locked<Bool>
            ) {
                self.pool = pool
                self.callShutdown = callShutdown
                self.observedDeinit = observedDeinit
            }

            deinit {
                _ = pool.workerCount
                _ = pool.queuedCount
                if callShutdown {
                    pool.shutdown()
                }
                observedDeinit.withLock { $0 = true }
            }
        }

        // Constructs the work closure so DeinitProbe is owned exclusively by the
        // closure itself — never retained in the caller or enclosing Task scope.
        // Records a weak liveness check so tests can verify the exact point at
        // which the pool drops the closure.
        func makeProbeWork<T: Sendable>(
            pool: SkillFrontmatter.ParsingWorkerPool,
            callShutdown: Bool,
            observedDeinit: Locked<Bool>,
            isProbeAlive: Locked<(@Sendable () -> Bool)?>? = nil,
            result: T
        ) -> @Sendable () -> T {
            let probe = DeinitProbe(
                pool: pool,
                callShutdown: callShutdown,
                observedDeinit: observedDeinit
            )
            isProbeAlive?.withLock { $0 = { [weak probe] in probe != nil } }
            return {
                _ = probe
                return result
            }
        }

        func startProbeTask(
            on pool: SkillFrontmatter.ParsingWorkerPool,
            callShutdown: Bool,
            observedDeinit: Locked<Bool>,
            isProbeAlive: Locked<(@Sendable () -> Bool)?>? = nil,
            result: Int
        ) -> Task<Int, any Error> {
            Task {
                try await pool.run(
                    makeProbeWork(
                        pool: pool,
                        callShutdown: callShutdown,
                        observedDeinit: observedDeinit,
                        isProbeAlive: isProbeAlive,
                        result: result
                    )
                )
            }
        }

        // 1. Completion path: work closure is the sole owner of DeinitProbe, which
        // touches pool state and calls shutdown() when released after execution.
        let completionDeinit = Locked(false)
        let completionPool = SkillFrontmatter.ParsingWorkerPool(maxWorkers: 1)
        let result = try await completionPool.run(
            makeProbeWork(
                pool: completionPool,
                callShutdown: true,
                observedDeinit: completionDeinit,
                result: "ok"
            )
        )
        #expect(result == "ok")
        #expect(await eventually { completionDeinit.withLock { $0 } })
        #expect(await eventually { completionPool.workerCount == 0 })

        // 2. Queued cancellation path: cancelling a queued job releases work
        // synchronously inside Core.cancel(_:) strictly after unlocking NSCondition.
        let cancelDeinit = Locked(false)
        let cancelProbeAlive = Locked<(@Sendable () -> Bool)?>(nil)
        do {
            let pool = SkillFrontmatter.ParsingWorkerPool(maxWorkers: 1)
            defer { pool.shutdown() }
            let gate = WorkerGate()
            defer { gate.release() }

            let blocker = Task {
                try await pool.run {
                    gate.markStartedAndWait()
                    return 0
                }
            }
            #expect(await eventually { gate.didStart })

            let cancelledTask = startProbeTask(
                on: pool,
                callShutdown: false,
                observedDeinit: cancelDeinit,
                isProbeAlive: cancelProbeAlive,
                result: 1
            )
            #expect(await eventually { pool.queuedCount == 1 })
            #expect(cancelProbeAlive.withLock { $0?() } == true)
            #expect(!cancelDeinit.withLock { $0 })

            cancelledTask.cancel()
            // Ownership was transferred to Job.execute before suspension, so
            // Core.cancel(_:) deallocates DeinitProbe synchronously before
            // cancelledTask.value is awaited.
            #expect(cancelDeinit.withLock { $0 })
            #expect(cancelProbeAlive.withLock { $0?() } == false)

            await #expect(throws: CancellationError.self) {
                _ = try await cancelledTask.value
            }
            gate.release()
            #expect(try await blocker.value == 0)
        }

        // 3. Shutdown path: draining queued jobs releases work synchronously
        // inside Core.shutdown() strictly after unlocking NSCondition.
        let shutdownDeinit = Locked(false)
        let shutdownProbeAlive = Locked<(@Sendable () -> Bool)?>(nil)
        do {
            let pool = SkillFrontmatter.ParsingWorkerPool(maxWorkers: 1)
            let gate = WorkerGate()
            defer { gate.release() }

            let blocker = Task {
                try await pool.run {
                    gate.markStartedAndWait()
                    return 0
                }
            }
            #expect(await eventually { gate.didStart })

            let queuedTask = startProbeTask(
                on: pool,
                callShutdown: true,
                observedDeinit: shutdownDeinit,
                isProbeAlive: shutdownProbeAlive,
                result: 2
            )
            #expect(await eventually { pool.queuedCount == 1 })
            #expect(shutdownProbeAlive.withLock { $0?() } == true)
            #expect(!shutdownDeinit.withLock { $0 })

            pool.shutdown()
            // DeinitProbe must deallocate synchronously during pool.shutdown(),
            // before awaiting queuedTask.value.
            #expect(shutdownDeinit.withLock { $0 })
            #expect(shutdownProbeAlive.withLock { $0?() } == false)

            await #expect(throws: CancellationError.self) {
                _ = try await queuedTask.value
            }
            gate.release()
            #expect(try await blocker.value == 0)
            #expect(await eventually { pool.workerCount == 0 })
        }

        // 4. Spawn failure path: enqueue releases its local reference to work
        // before calling spawnThread, so handleWorkerSpawnFailure(status:) is
        // the sole owner and deallocates DeinitProbe strictly after unlocking.
        let spawnFailureDeinit = Locked(false)
        let spawnProbeAlive = Locked<(@Sendable () -> Bool)?>(nil)
        let aliveDuringSpawn = Locked(false)
        let deinitDuringSpawn = Locked(false)
        do {
            let pool = SkillFrontmatter.ParsingWorkerPool(
                maxWorkers: 1,
                spawnThread: { _, _ in
                    aliveDuringSpawn.withLock { $0 = spawnProbeAlive.withLock { $0?() } ?? false }
                    deinitDuringSpawn.withLock { $0 = spawnFailureDeinit.withLock { $0 } }
                    return 11
                }
            )
            defer { pool.shutdown() }

            await #expect(throws: MCPError.self) {
                _ = try await pool.run(
                    makeProbeWork(
                        pool: pool,
                        callShutdown: true,
                        observedDeinit: spawnFailureDeinit,
                        isProbeAlive: spawnProbeAlive,
                        result: "never"
                    )
                )
            }
            #expect(aliveDuringSpawn.withLock { $0 })
            #expect(!deinitDuringSpawn.withLock { $0 })
            #expect(spawnFailureDeinit.withLock { $0 })
            #expect(spawnProbeAlive.withLock { $0?() } == false)
        }
    }

    @Test("verifyFrontmatter propagates worker spawn failure directly without YAML 1.1 fallback")
    func testVerifyFrontmatterPropagatesSpawnFailureWithoutYAML11Fallback() async {
        let spawnAttempts = Locked(0)
        let failingPool = SkillFrontmatter.ParsingWorkerPool(
            maxWorkers: 1,
            spawnThread: { _, _ in
                spawnAttempts.withLock { $0 += 1 }
                return 11
            }
        )
        defer { failingPool.shutdown() }

        let skill = Skill(
            uri: "skill://broken/SKILL.md",
            frontmatter: ["name": "broken"],
            resources: .dynamic
        )
        let document = "---\nname: broken\n---\n"

        do {
            try await Client.verifyFrontmatter(
                of: document,
                against: skill,
                options: .init(acceptsYAML11Frontmatter: true),
                pool: failingPool
            )
            Issue.record("Expected MCPError.internalError from verifyFrontmatter")
        } catch let error as MCPError {
            if case .internalError(let message) = error {
                #expect(message?.contains("errno: 11") == true)
            } else {
                Issue.record("Expected MCPError.internalError, got \(error)")
            }
        } catch {
            Issue.record("Expected non-SkillVerificationError internal error, got \(error)")
        }

        // Must NOT retry via YAML 1.1 fallback after a local worker spawn failure.
        #expect(spawnAttempts.withLock { $0 } == 1)
    }

    @Test("verifyFrontmatter propagates non-Failure worker spawn error from YAML 1.1 fallback")
    func testVerifyFrontmatterYAML11FallbackPropagatesNonFailureError() async {
        let corePool = SkillFrontmatter.ParsingWorkerPool(maxWorkers: 1)
        defer { corePool.shutdown() }

        // 1. Primary .core parse fails with SkillFrontmatter.Failure (`!!float 1` is
        // rejected in YAML 1.2 core), entering matchesYAML11(); .yaml11 hits a worker
        // spawn failure which must propagate directly instead of wrapping into
        // SkillVerificationError(.frontmatterMismatch, ...).
        let failureSpawnAttempts = Locked(0)
        let failureYAML11Pool = SkillFrontmatter.ParsingWorkerPool(
            maxWorkers: 1,
            spawnThread: { _, _ in
                failureSpawnAttempts.withLock { $0 += 1 }
                return 11
            }
        )
        defer { failureYAML11Pool.shutdown() }

        let coreFailureDoc = "---\nname: legacy\ncount: !!float 1\n---\n"
        let coreFailureSkill = Skill(
            uri: "skill://legacy/SKILL.md",
            frontmatter: ["name": "legacy", "count": 1.0],
            resources: .dynamic
        )
        let failureSchemas = Locked<[SkillFrontmatter.Schema]>([])
        do {
            try await Client.verifyFrontmatter(
                of: coreFailureDoc,
                against: coreFailureSkill,
                options: .init(acceptsYAML11Frontmatter: true)
            ) { doc, schema in
                failureSchemas.withLock { $0.append(schema) }
                let targetPool = schema == .core ? corePool : failureYAML11Pool
                return try await SkillFrontmatter.parse(document: doc, schema: schema, pool: targetPool)
            }
            Issue.record("Expected MCPError.internalError from YAML 1.1 fallback after .core Failure")
        } catch let error as MCPError {
            if case .internalError(let message) = error {
                #expect(message?.contains("errno: 11") == true)
            } else {
                Issue.record("Expected MCPError.internalError, got \(error)")
            }
        } catch {
            Issue.record("Expected non-SkillVerificationError internal error, got \(error)")
        }
        #expect(failureSchemas.withLock { $0 } == [.core, .yaml11])
        #expect(failureSpawnAttempts.withLock { $0 } == 1)

        // 2. Primary .core succeeds with a frontmatter mismatch, entering
        // matchesYAML11(); .yaml11 spawn failure must also propagate directly.
        let mismatchSpawnAttempts = Locked(0)
        let mismatchYAML11Pool = SkillFrontmatter.ParsingWorkerPool(
            maxWorkers: 1,
            spawnThread: { _, _ in
                mismatchSpawnAttempts.withLock { $0 += 1 }
                return 11
            }
        )
        defer { mismatchYAML11Pool.shutdown() }

        let mismatchDoc = "---\nname: legacy\nflag: yes\n---\n"
        let mismatchSkill = Skill(
            uri: "skill://legacy/SKILL.md",
            frontmatter: ["name": "legacy", "flag": true],
            resources: .dynamic
        )
        let mismatchSchemas = Locked<[SkillFrontmatter.Schema]>([])
        do {
            try await Client.verifyFrontmatter(
                of: mismatchDoc,
                against: mismatchSkill,
                options: .init(acceptsYAML11Frontmatter: true)
            ) { doc, schema in
                mismatchSchemas.withLock { $0.append(schema) }
                let targetPool = schema == .core ? corePool : mismatchYAML11Pool
                return try await SkillFrontmatter.parse(document: doc, schema: schema, pool: targetPool)
            }
            Issue.record("Expected MCPError.internalError from YAML 1.1 fallback after .core mismatch")
        } catch let error as MCPError {
            if case .internalError(let message) = error {
                #expect(message?.contains("errno: 11") == true)
            } else {
                Issue.record("Expected MCPError.internalError, got \(error)")
            }
        } catch {
            Issue.record("Expected non-SkillVerificationError internal error, got \(error)")
        }
        #expect(mismatchSchemas.withLock { $0 } == [.core, .yaml11])
        #expect(mismatchSpawnAttempts.withLock { $0 } == 1)
    }

    @Test("Partial spawn failure with one live worker still completes queued work")
    func testPartialSpawnFailureCompletesQueuedWorkOnLiveWorker() async throws {
        let spawnAttempts = Locked(0)
        let pool = SkillFrontmatter.ParsingWorkerPool(
            maxWorkers: 2,
            spawnThread: { stackSize, body in
                let attempt = spawnAttempts.withLock { count -> Int in
                    count += 1
                    return count
                }
                if attempt == 1 {
                    return SkillFrontmatter.ParsingWorkerPool.defaultSpawnThread(stackSize: stackSize, body)
                }
                return 11
            }
        )
        defer { pool.shutdown() }

        let gate = WorkerGate()
        defer { gate.release() }

        let task1 = Task {
            try await pool.run {
                gate.markStartedAndWait()
                return "worker-1"
            }
        }
        #expect(await eventually { gate.didStart })
        #expect(pool.workerCount == 1)

        // While worker 1 is busy, enqueueing task 2 attempts to spawn worker 2
        // which fails; wait until handleWorkerSpawnFailure has decremented
        // spawnedWorkers back to 1 before asserting and releasing worker 1.
        let task2 = Task {
            try await pool.run { "completed-on-worker-1" }
        }
        #expect(
            await eventually {
                spawnAttempts.withLock { $0 } == 2 && pool.workerCount == 1 && pool.queuedCount == 1
            }
        )
        #expect(pool.workerCount == 1)
        #expect(pool.queuedCount == 1)

        gate.release()
        #expect(try await task1.value == "worker-1")
        #expect(try await task2.value == "completed-on-worker-1")
        #expect(pool.workerCount == 1)
        #expect(pool.queuedCount == 0)
    }

    @Test("Concurrent callers whose worker spawns all fail each receive MCPError.internalError cleanly")
    func testConcurrentSpawnFailuresBothFailCleanly() async {
        let pool = SkillFrontmatter.ParsingWorkerPool(
            maxWorkers: 2,
            spawnThread: { _, _ in 11 }
        )
        defer { pool.shutdown() }

        let errorCount = await withTaskGroup(of: Bool.self) { group in
            for index in 0..<2 {
                group.addTask {
                    do {
                        _ = try await pool.run { index }
                        return false
                    } catch let error as MCPError {
                        if case .internalError(let message) = error {
                            return message?.contains("errno: 11") == true
                        }
                        return false
                    } catch {
                        return false
                    }
                }
            }
            var matched = 0
            for await ok in group {
                if ok { matched += 1 }
            }
            return matched
        }

        #expect(errorCount == 2)
        #expect(pool.workerCount == 0)
        #expect(pool.queuedCount == 0)
    }

    @Test("Cancelling a task while its job is running on a worker settles cleanly without double-resume")
    func testCancellingRunningJobSettlesCleanly() async throws {
        let pool = SkillFrontmatter.ParsingWorkerPool(maxWorkers: 1)
        defer { pool.shutdown() }

        let gate = WorkerGate()
        defer { gate.release() }

        let runningTask = Task {
            try await pool.run {
                gate.markStartedAndWait()
                return "running-done"
            }
        }
        #expect(await eventually { gate.didStart })

        // Cancel while the job is actively in `.running` state on the worker thread.
        runningTask.cancel()

        // Enqueue a follow-up job to confirm the worker remains healthy afterwards.
        let followUpTask = Task {
            try await pool.run { "follow-up" }
        }
        #expect(await eventually { pool.queuedCount == 1 })

        gate.release()
        #expect(try await runningTask.value == "running-done")
        #expect(try await followUpTask.value == "follow-up")
        #expect(pool.workerCount == 1)
        #expect(pool.queuedCount == 0)
    }

    @Test("Deeply nested YAML still succeeds on the 16 MiB worker pool stack")
    func testDeeplyNestedYAMLSucceedsOnWorkerPool() async throws {
        let deepFlow = "a: " + String(repeating: "[", count: 900) + "1" + String(repeating: "]", count: 900)
        let deepBlock = (0..<300).map { String(repeating: " ", count: $0) + "k:" }.joined(separator: "\n") + " 1"

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    let parsedFlow = try await SkillFrontmatter.parse(deepFlow)
                    #expect(parsedFlow["a"] != nil)
                }
                group.addTask {
                    let parsedBlock = try await SkillFrontmatter.parse(deepBlock)
                    #expect(parsedBlock["k"] != nil)
                }
            }
            try await group.waitForAll()
        }
    }
}
