import CYaml
import Foundation
import Synchronization
import Yams

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// The YAML frontmatter of a `SKILL.md` (SEP-2640), as JSON.
///
/// A skill entry carries its frontmatter as a JSON object that must be
/// identical in content to the file's, and a host compares the two field by
/// field before it loads the skill. Both sides therefore read YAML the way the
/// other SDKs and the conformance harness do: YAML 1.2 with the core schema
/// (`true`, not `yes`; `2024-01-01` is a string). ``Schema/yaml11`` reads it as
/// YAML 1.1 instead, as PyYAML does.
///
/// The input is untrusted: the block is at most ``maximumSize`` bytes,
/// libyaml stops at 1000 levels of nesting, and the converted tree, aliases
/// and `<<` merges expanded, is at most ``maximumNodes`` nodes. A mapping key
/// that is a collection, or an alias of one, is refused before Yams composes
/// the tree: Yams hashes every key to find duplicates, aliases expanded.
/// Yams composes recursively, and 1000 levels overflow the 512 KiB stack of a
/// secondary thread, so ``parse(document:schema:pool:)`` and ``parse(_:schema:pool:)``
/// run on a bounded pool of worker threads with a larger stack and suspend
/// until parsing finishes. ``parseSynchronously(document:schema:)`` parses on the caller's
/// thread with a smaller nesting limit (``maximumSynchronousDepth``) for
/// synchronous server-side setup.
enum SkillFrontmatter {
    /// How plain scalars resolve.
    enum Schema: Sendable {
        /// YAML 1.2, core schema.
        case core
        /// YAML 1.1: `yes`/`no`/`on`/`off` are booleans, `1_000` and `0b1`
        /// are integers, `<<` merges, timestamps stay strings.
        case yaml11
    }

    /// The largest frontmatter block read, in UTF-8 bytes.
    static let maximumSize = 64 * 1024

    /// The most nodes a frontmatter block may expand to, aliases included.
    static let maximumNodes = 10_000

    enum Failure: Error, Equatable, CustomStringConvertible {
        /// The document does not start with a `---` delimited block.
        case missing
        case tooLarge(Int)
        case tooManyNodes
        /// The block is not a YAML mapping.
        case notAMapping
        case syntax(String)
        case unsupportedTag(String)
        /// A value that has no JSON form, such as `.inf`, or a scalar that does
        /// not match its explicit tag.
        case invalidValue(String)
        /// A mapping key that is not a string.
        case invalidKey(String)
        case duplicateKey(String)

        var description: String {
            switch self {
            case .missing: "no YAML frontmatter: the file does not start with a --- delimited block"
            case .tooLarge(let size): "the frontmatter is \(size) bytes; at most \(SkillFrontmatter.maximumSize) are read"
            case .tooManyNodes: "the frontmatter expands to more than \(SkillFrontmatter.maximumNodes) nodes"
            case .notAMapping: "the frontmatter is not a YAML mapping"
            case .syntax(let message): "the frontmatter is not valid YAML: \(message)"
            case .unsupportedTag(let tag): "unsupported YAML tag \(tag)"
            case .invalidValue(let value): "\(value) has no JSON value"
            case .invalidKey(let key): "mapping key \(key) is not a string"
            case .duplicateKey(let key): "duplicate mapping key \(key)"
            }
        }
    }

    // MARK: - Extraction

    /// The YAML between the opening and closing `---` of `document`, or `nil`.
    ///
    /// The same match as `^---\r?\n([\s\S]*?)\r?\n---[ \t]*(?:\r?\n|$)`, after
    /// a leading byte order mark is dropped.
    static func block(in document: String) -> Substring? {
        var text = Substring(document)
        if text.unicodeScalars.first == "\u{FEFF}" { text = text.dropFirst() }
        let bytes = text.utf8
        guard let afterOpening = openingDelimiterEnd(bytes) else { return nil }
        var cursor = afterOpening
        // The lazy group: the first position where a closing delimiter matches.
        while cursor <= bytes.endIndex {
            if let _ = closingDelimiter(at: cursor, in: bytes) {
                return Substring(bytes[afterOpening..<cursor])
            }
            guard cursor < bytes.endIndex else { break }
            cursor = bytes.index(after: cursor)
        }
        return nil
    }

    private static let cr = UInt8(ascii: "\r")
    private static let lf = UInt8(ascii: "\n")
    private static let dash = UInt8(ascii: "-")

    /// The index after `---\r?\n` at the start of `bytes`.
    private static func openingDelimiterEnd(_ bytes: Substring.UTF8View) -> Substring.UTF8View.Index? {
        var index = bytes.startIndex
        for _ in 0..<3 {
            guard index < bytes.endIndex, bytes[index] == dash else { return nil }
            index = bytes.index(after: index)
        }
        if index < bytes.endIndex, bytes[index] == cr { index = bytes.index(after: index) }
        guard index < bytes.endIndex, bytes[index] == lf else { return nil }
        return bytes.index(after: index)
    }

    /// Whether `\r?\n---[ \t]*(?:\r?\n|$)` matches at `start`.
    private static func closingDelimiter(at start: Substring.UTF8View.Index, in bytes: Substring.UTF8View) -> Bool? {
        var index = start
        if index < bytes.endIndex, bytes[index] == cr { index = bytes.index(after: index) }
        guard index < bytes.endIndex, bytes[index] == lf else { return nil }
        index = bytes.index(after: index)
        for _ in 0..<3 {
            guard index < bytes.endIndex, bytes[index] == dash else { return nil }
            index = bytes.index(after: index)
        }
        while index < bytes.endIndex, bytes[index] == UInt8(ascii: " ") || bytes[index] == UInt8(ascii: "\t") {
            index = bytes.index(after: index)
        }
        if index == bytes.endIndex { return true }
        if bytes[index] == cr { index = bytes.index(after: index) }
        return index < bytes.endIndex && bytes[index] == lf ? true : nil
    }

    // MARK: - Parsing

    /// The frontmatter of `document` as a JSON object, parsed on a worker thread
    /// with a ``parsingStackSize`` stack without blocking the caller's thread.
    static func parse(
        document: String,
        schema: Schema = .core,
        pool: ParsingWorkerPool = parsingPool
    ) async throws -> [String: Value] {
        try Task.checkCancellation()
        guard let block = block(in: document) else { throw Failure.missing }
        return try await parse(String(block), schema: schema, pool: pool)
    }

    /// The deepest expanded nesting accepted by ``parse(_:schema:pool:)`` and
    /// ``parse(document:schema:pool:)``, matching libyaml's syntactic nesting cap
    /// even when YAML aliases chain collections.
    static let maximumDepth = 1000

    /// `yaml`, a frontmatter block, as a JSON object, parsed on a worker thread
    /// with a ``parsingStackSize`` stack without blocking the caller's thread.
    static func parse(
        _ yaml: String,
        schema: Schema = .core,
        pool: ParsingWorkerPool = parsingPool
    ) async throws -> [String: Value] {
        try Task.checkCancellation()
        guard yaml.utf8.count <= maximumSize else { throw Failure.tooLarge(yaml.utf8.count) }
        return try await pool.run {
            try compose(yaml, schema: schema, maximumDepth: maximumDepth)
        }
    }

    /// The deepest nesting accepted by ``parseSynchronously(document:schema:)``,
    /// chosen to stay well within a 512 KiB secondary-thread stack.
    static let maximumSynchronousDepth = 128

    /// The frontmatter of `document` as a JSON object, parsed synchronously on
    /// the caller's thread.
    ///
    /// Used by ``SkillPackage``'s synchronous initializers. Refuses nesting
    /// deeper than ``maximumSynchronousDepth`` before Yams recurses so a
    /// secondary thread's stack cannot overflow.
    static func parseSynchronously(document: String, schema: Schema = .core) throws -> [String: Value] {
        guard let block = block(in: document) else { throw Failure.missing }
        let yaml = String(block)
        guard yaml.utf8.count <= maximumSize else { throw Failure.tooLarge(yaml.utf8.count) }
        return try compose(yaml, schema: schema, maximumDepth: maximumSynchronousDepth)
    }

    /// The stack of each parsing worker thread: 1000 levels of Yams and of the
    /// converter, with room to spare.
    static let parsingStackSize = 16 << 20

    /// Shared bounded pool of ``parsingStackSize``-stack worker threads.
    static let parsingPool = ParsingWorkerPool()

    /// A bounded pool of dedicated OS threads with ``parsingStackSize`` stacks
    /// for running recursive YAML parsing off Swift's cooperative thread pool.
    ///
    /// Workers are spawned lazily on demand up to `maxWorkers` so processes
    /// that never parse skills spawn zero threads. Dedicated worker threads
    /// sleep on `NSCondition` while idle; async callers only acquire the lock
    /// briefly for O(1) enqueue and cancellation operations.
    ///
    /// Worker threads retain the inner `Core` rather than the outer handle, so
    /// dropping a `ParsingWorkerPool` without calling `shutdown()` triggers
    /// `deinit` and tears down all workers cleanly.
    final class ParsingWorkerPool: Sendable {
        static let defaultMaxWorkers = min(4, max(2, ProcessInfo.processInfo.activeProcessorCount))

        private enum JobState {
            case created
            case queued
            case running
            case failed
            case cancelled
        }

        /// `@unchecked Sendable`: every mutable field on `Job` is accessed
        /// exclusively while holding the owning `Core`'s `condition` lock.
        private final class Job: @unchecked Sendable {
            var state: JobState = .created
            weak var prev: Job?
            var next: Job?
            var execute: (@Sendable () -> Void)?
            var fail: (@Sendable (any Error) -> Void)?

            func takeExecution() -> (execute: @Sendable () -> Void, droppedFail: (@Sendable (any Error) -> Void)?) {
                state = .running
                let execute = self.execute
                let fail = self.fail
                self.execute = nil
                self.fail = nil
                return (execute ?? {}, fail)
            }

            func takeFailure() -> (fail: (@Sendable (any Error) -> Void)?, droppedExecute: (@Sendable () -> Void)?) {
                let fail = self.fail
                let execute = self.execute
                self.fail = nil
                self.execute = nil
                return (fail, execute)
            }
        }

        private final class ThreadBodyBox: Sendable {
            let body: @Sendable () -> Void

            init(_ body: @escaping @Sendable () -> Void) {
                self.body = body
            }
        }

        /// One-shot ownership box transferring `work` into `Job.execute` so
        /// suspended `run` / `withTaskCancellationHandler` frames do not retain
        /// caller captures after enqueueing.
        private final class WorkBox<T: Sendable>: Sendable {
            private let storage: Mutex<(@Sendable () throws -> T)?>

            init(_ work: consuming @escaping @Sendable () throws -> T) {
                self.storage = Mutex(consume work)
            }

            func take() -> (@Sendable () throws -> T)? {
                storage.withLock { work in
                    let taken = work
                    work = nil
                    return taken
                }
            }
        }

        /// Shared mutable state owned by the handle and live worker threads.
        ///
        /// `@unchecked Sendable`: `NSCondition` is an `NSObject` (not `Sendable`
        /// on Linux); every mutable field is read and written exclusively while
        /// holding `condition`'s lock, and immutable fields are `Sendable`.
        private final class Core: @unchecked Sendable {
            let maxWorkers: Int
            private let stackSize: Int
            private let spawnThread: @Sendable (Int, @escaping @Sendable () -> Void) -> Int32

            private let condition = NSCondition()
            private var head: Job?
            private var tail: Job?
            private var queuedJobCount = 0
            private var spawnedWorkers = 0
            private var idleWorkers = 0
            private var isShutDown = false

            init(
                maxWorkers: Int,
                stackSize: Int,
                spawnThread: @escaping @Sendable (Int, @escaping @Sendable () -> Void) -> Int32
            ) {
                self.maxWorkers = max(1, maxWorkers)
                self.stackSize = stackSize
                self.spawnThread = spawnThread
            }

            var workerCount: Int {
                condition.lock()
                defer { condition.unlock() }
                return spawnedWorkers
            }

            var queuedCount: Int {
                condition.lock()
                defer { condition.unlock() }
                return queuedJobCount
            }

            func run<T: Sendable>(_ work: consuming @escaping @Sendable () throws -> T) async throws -> T {
                try Task.checkCancellation()
                let job = Job()
                let workBox = WorkBox(consume work)
                return try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        enqueue(job, workBox: workBox, continuation: continuation)
                    }
                } onCancel: {
                    cancel(job)
                }
            }

            func shutdown() {
                condition.lock()
                guard !isShutDown else {
                    condition.unlock()
                    return
                }
                isShutDown = true
                var drained = drainQueueLocked(newState: .cancelled)
                condition.broadcast()
                condition.unlock()

                let failures = drained.map(\.fail)
                withExtendedLifetime(drained) {}
                drained.removeAll()
                for fail in failures {
                    fail?(CancellationError())
                }
            }

            private func enqueue<T: Sendable>(
                _ job: Job,
                workBox: WorkBox<T>,
                continuation: CheckedContinuation<T, any Error>
            ) {
                let shouldSpawn = enqueueJob(job, workBox: workBox, continuation: continuation)
                if shouldSpawn {
                    condition.lock()
                    if isShutDown || queuedJobCount == 0 {
                        spawnedWorkers -= 1
                        condition.unlock()
                        return
                    }
                    condition.unlock()

                    let core = self
                    let status = spawnThread(stackSize) { [core] in
                        core.workerLoop()
                    }
                    if status != 0 {
                        handleWorkerSpawnFailure(status: status)
                    }
                }
            }

            /// Moves `work` into `job.execute` and clears `work` before returning so
            /// `enqueueJob` holds no reference to the closure when it unlocks `condition`.
            private static func installExecute<T: Sendable>(
                from work: inout (@Sendable () throws -> T)?,
                into job: Job,
                continuation: CheckedContinuation<T, any Error>
            ) -> Bool {
                guard let ownedWork = work else { return false }
                work = nil
                job.execute = {
                    continuation.resume(with: Result { try ownedWork() })
                }
                return true
            }

            /// Moves `work` out of `workBox` into `job.execute` and unlocks before
            /// returning so no local reference to `work` survives on the stack while
            /// `spawnThread` / `handleWorkerSpawnFailure` runs or after unlocking.
            private func enqueueJob<T: Sendable>(
                _ job: Job,
                workBox: WorkBox<T>,
                continuation: CheckedContinuation<T, any Error>
            ) -> Bool {
                var work = workBox.take()
                condition.lock()
                if job.state == .cancelled || isShutDown {
                    job.state = .cancelled
                    condition.unlock()
                    withExtendedLifetime(work) {}
                    work = nil
                    continuation.resume(throwing: CancellationError())
                    return false
                }

                guard Self.installExecute(from: &work, into: job, continuation: continuation) else {
                    condition.unlock()
                    continuation.resume(throwing: CancellationError())
                    return false
                }
                job.fail = { error in
                    continuation.resume(throwing: error)
                }
                job.state = .queued
                enqueueLocked(job)

                let shouldSpawn = idleWorkers < queuedJobCount && spawnedWorkers < maxWorkers
                if shouldSpawn {
                    spawnedWorkers += 1
                }
                condition.signal()
                condition.unlock()
                return shouldSpawn
            }

            private func cancel(_ job: Job) {
                condition.lock()
                var drained: (fail: (@Sendable (any Error) -> Void)?, droppedExecute: (@Sendable () -> Void)?)
                switch job.state {
                case .created:
                    job.state = .cancelled
                    drained = (nil, nil)
                case .queued:
                    removeLocked(job)
                    job.state = .cancelled
                    drained = job.takeFailure()
                case .running, .failed, .cancelled:
                    drained = (nil, nil)
                }
                condition.unlock()
                withExtendedLifetime(drained.droppedExecute) {}
                drained.droppedExecute = nil
                drained.fail?(CancellationError())
            }

            private func handleWorkerSpawnFailure(status: Int32) {
                condition.lock()
                spawnedWorkers -= 1
                guard spawnedWorkers == 0 else {
                    condition.signal()
                    condition.unlock()
                    return
                }
                var drained = drainQueueLocked(newState: .failed)
                condition.unlock()

                let failures = drained.map(\.fail)
                withExtendedLifetime(drained) {}
                drained.removeAll()
                let error = MCPError.internalError(
                    "Unable to start frontmatter parsing thread (errno: \(status))"
                )
                for fail in failures {
                    fail?(error)
                }
            }

            private func nextExecution() -> (execute: @Sendable () -> Void, droppedFail: (@Sendable (any Error) -> Void)?)? {
                condition.lock()
                defer { condition.unlock() }
                while head == nil && !isShutDown {
                    idleWorkers += 1
                    condition.wait()
                    idleWorkers -= 1
                }
                if isShutDown {
                    spawnedWorkers -= 1
                    return nil
                }
                guard let job = dequeueLocked() else {
                    return nil
                }
                return job.takeExecution()
            }

            private func workerLoop() {
                while true {
                    guard let next = nextExecution() else {
                        return
                    }
                    #if canImport(ObjectiveC)
                        autoreleasepool {
                            next.execute()
                        }
                    #else
                        next.execute()
                    #endif
                    withExtendedLifetime(next.droppedFail) {}
                }
            }

            private func enqueueLocked(_ job: Job) {
                job.prev = tail
                job.next = nil
                if let tail {
                    tail.next = job
                } else {
                    head = job
                }
                tail = job
                queuedJobCount += 1
            }

            private func dequeueLocked() -> Job? {
                guard let job = head else { return nil }
                head = job.next
                if let head {
                    head.prev = nil
                } else {
                    tail = nil
                }
                job.prev = nil
                job.next = nil
                queuedJobCount -= 1
                return job
            }

            private func removeLocked(_ job: Job) {
                let prev = job.prev
                let next = job.next
                if let prev {
                    prev.next = next
                } else {
                    head = next
                }
                if let next {
                    next.prev = prev
                } else {
                    tail = prev
                }
                job.prev = nil
                job.next = nil
                queuedJobCount -= 1
            }

            private func drainQueueLocked(
                newState: JobState
            ) -> [(fail: (@Sendable (any Error) -> Void)?, droppedExecute: (@Sendable () -> Void)?)] {
                var drained: [(fail: (@Sendable (any Error) -> Void)?, droppedExecute: (@Sendable () -> Void)?)] = []
                while let job = dequeueLocked() {
                    job.state = newState
                    drained.append(job.takeFailure())
                }
                return drained
            }
        }

        private let core: Core

        var maxWorkers: Int { core.maxWorkers }

        /// The number of live worker threads currently owned by this pool.
        var workerCount: Int { core.workerCount }

        /// The number of queued jobs waiting for a worker thread.
        var queuedCount: Int { core.queuedCount }

        init(
            maxWorkers: Int = defaultMaxWorkers,
            stackSize: Int = SkillFrontmatter.parsingStackSize,
            spawnThread: @escaping @Sendable (Int, @escaping @Sendable () -> Void) -> Int32 = ParsingWorkerPool.defaultSpawnThread
        ) {
            self.core = Core(maxWorkers: maxWorkers, stackSize: stackSize, spawnThread: spawnThread)
        }

        deinit {
            core.shutdown()
        }

        /// Executes `work` on a worker thread with `stackSize` stack space.
        ///
        /// If the calling task is already cancelled or is cancelled before a
        /// worker dequeues the job, `work` is never executed and
        /// `CancellationError` is thrown.
        func run<T: Sendable>(_ work: consuming @escaping @Sendable () throws -> T) async throws -> T {
            defer { withExtendedLifetime(self) {} }
            return try await core.run(consume work)
        }

        /// Stops idle workers and fails any queued jobs with `CancellationError`.
        func shutdown() {
            core.shutdown()
        }

        /// Starts a detached worker thread with `stackSize` bytes of stack,
        /// returning `0` on success or the failing POSIX status code.
        static func defaultSpawnThread(
            stackSize: Int,
            _ body: @escaping @Sendable () -> Void
        ) -> Int32 {
            #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
                var attr = pthread_attr_t()
                let initStatus = pthread_attr_init(&attr)
                guard initStatus == 0 else { return initStatus }
                defer { _ = pthread_attr_destroy(&attr) }

                let detachStatus = pthread_attr_setdetachstate(&attr, Int32(PTHREAD_CREATE_DETACHED))
                guard detachStatus == 0 else { return detachStatus }

                let stackStatus = pthread_attr_setstacksize(&attr, stackSize)
                guard stackStatus == 0 else { return stackStatus }

                let box = Unmanaged.passRetained(ThreadBodyBox(body))
                let opaque = box.toOpaque()
                let status: Int32
                #if canImport(Darwin)
                    var thread: pthread_t?
                    status = pthread_create(
                        &thread,
                        &attr,
                        { raw in
                            pthread_setname_np("mcp.frontmatter")
                            let box = Unmanaged<ThreadBodyBox>.fromOpaque(raw).takeRetainedValue()
                            box.body()
                            return nil
                        },
                        opaque
                    )
                #else
                    #if canImport(Musl)
                        var thread: OpaquePointer? = nil
                    #else
                        var thread = pthread_t()
                    #endif
                    status = pthread_create(
                        &thread,
                        &attr,
                        { raw in
                            // `Glibc` / `Musl` Swift overlays do not import `pthread_setname_np`
                            // (`_GNU_SOURCE`); `Thread.current.name` delegates to it once per worker.
                            Thread.current.name = "mcp.frontmatter"
                            guard let raw else { return nil }
                            let box = Unmanaged<ThreadBodyBox>.fromOpaque(raw).takeRetainedValue()
                            box.body()
                            return nil
                        },
                        opaque
                    )
                #endif

                if status != 0 {
                    box.release()
                    return status
                }
                return 0
            #else
                let thread = Thread(block: body)
                thread.name = "mcp.frontmatter"
                thread.stackSize = stackSize
                thread.start()
                return 0
            #endif
        }
    }

    private static func compose(_ yaml: String, schema: Schema, maximumDepth: Int? = nil) throws -> [String: Value] {
        try checkKeys(yaml, maximumDepth: maximumDepth)
        let root: Node?
        do {
            root = try Yams.compose(yaml: yaml, schema == .core ? coreResolver : .default)
        } catch let error as YamlError {
            if case .duplicatedKeysInMapping(let duplicates, _) = error {
                throw Failure.duplicateKey(duplicates.joined(separator: ", "))
            }
            throw Failure.syntax("\(error)")
        } catch {
            throw Failure.syntax("\(error)")
        }
        guard let root, case .mapping = root else { throw Failure.notAMapping }
        var converter = Converter(schema: schema, maximumDepth: maximumDepth)
        guard case .object(let object) = try converter.value(of: root) else { throw Failure.notAMapping }
        return object
    }

    /// Refuses a mapping key that is a collection or an alias of one, and
    /// refuses collection nesting deeper than `maximumDepth` (including depth
    /// added by YAML alias chains), from libyaml's events before Yams composes:
    /// composing hashes each key to find duplicates, and an alias-shared key
    /// hashes its expanded tree, of any size. The converter enforces the same
    /// limits on the composed tree. A syntax error is left to the composer to
    /// report.
    private static func checkKeys(_ yaml: String, maximumDepth: Int? = nil) throws {
        struct OpenCollection {
            /// `nil` for a sequence; for a mapping, whether its next node is a key.
            var isMappingKey: Bool?
            /// Anchor name on this collection, if any.
            let anchor: String?
            /// Tallest collection subtree height among completed children.
            var childHeight: Int = 0
        }

        var parser = yaml_parser_t()
        guard yaml_parser_initialize(&parser) == 1 else { throw Failure.syntax("libyaml did not start") }
        defer { yaml_parser_delete(&parser) }
        yaml_parser_set_encoding(&parser, YAML_UTF8_ENCODING)
        let bytes = Array(yaml.utf8)
        var open: [OpenCollection] = []
        // The anchors whose latest definition is a collection.
        var collections = Set<String>()
        // Expanded collection height of each anchor (0 for scalars, >= 1 for collections).
        var anchorHeights: [String: Int] = [:]
        func anchorName(_ name: UnsafeMutablePointer<yaml_char_t>?) -> String? {
            name.map { String(cString: $0) }
        }
        func setAnchor(_ name: String?, collection: Bool, height: Int) {
            guard let name else { return }
            anchorHeights[name] = height
            if collection {
                collections.insert(name)
            } else {
                collections.remove(name)
            }
        }
        func completed(height: Int) {
            guard !open.isEmpty else { return }
            let lastIndex = open.count - 1
            if height > open[lastIndex].childHeight {
                open[lastIndex].childHeight = height
            }
            if let isKey = open[lastIndex].isMappingKey {
                open[lastIndex].isMappingKey = !isKey
            }
        }
        try bytes.withUnsafeBufferPointer { buffer in
            yaml_parser_set_input_string(&parser, buffer.baseAddress, buffer.count)
            while true {
                var event = yaml_event_t()
                guard yaml_parser_parse(&parser, &event) == 1 else { return }
                defer { yaml_event_delete(&event) }
                let isKey = open.last?.isMappingKey == true
                switch event.type {
                case YAML_STREAM_END_EVENT:
                    return
                case YAML_SCALAR_EVENT:
                    setAnchor(anchorName(event.data.scalar.anchor), collection: false, height: 0)
                    completed(height: 0)
                case YAML_ALIAS_EVENT:
                    let name = anchorName(event.data.alias.anchor)
                    if isKey, let name, collections.contains(name) {
                        throw Failure.invalidKey("that is a collection")
                    }
                    let aliasHeight = name.flatMap { anchorHeights[$0] } ?? 0
                    if let maximumDepth, open.count + aliasHeight > maximumDepth {
                        throw Failure.syntax("exceeds maximum nesting depth of \(maximumDepth)")
                    }
                    completed(height: aliasHeight)
                case YAML_SEQUENCE_START_EVENT, YAML_MAPPING_START_EVENT:
                    if isKey { throw Failure.invalidKey("that is a collection") }
                    if let maximumDepth, open.count >= maximumDepth {
                        throw Failure.syntax("exceeds maximum nesting depth of \(maximumDepth)")
                    }
                    let isMapping = event.type == YAML_MAPPING_START_EVENT
                    let name = anchorName(
                        isMapping ? event.data.mapping_start.anchor : event.data.sequence_start.anchor)
                    open.append(OpenCollection(isMappingKey: isMapping ? true : nil, anchor: name))
                case YAML_SEQUENCE_END_EVENT, YAML_MAPPING_END_EVENT:
                    let frame = open.removeLast()
                    let height = min(frame.childHeight + 1, Int.max - 1)
                    // Record the closing collection's anchor in post-order to match Yams's binding.
                    setAnchor(frame.anchor, collection: true, height: height)
                    completed(height: height)
                default:
                    continue
                }
            }
        }
    }

    /// Plain scalars without a tag resolve to `implicitTag`, so that the
    /// converter applies the core schema to them and only to them.
    private static let implicitTag = Tag.Name(rawValue: "tag:modelcontextprotocol.io,2026:implicit")
    private static let coreResolver: Resolver = {
        guard let resolver = try? Resolver.basic.appending(implicitTag, "^") else {
            preconditionFailure("the pattern ^ is valid")
        }
        return resolver
    }()

    private struct Converter {
        let schema: Schema
        let maximumDepth: Int?
        var nodes = 0
        var depth = 0

        /// Counts one more node of the expanded tree.
        private mutating func count() throws {
            nodes += 1
            guard nodes <= SkillFrontmatter.maximumNodes else { throw Failure.tooManyNodes }
        }

        mutating func value(of node: Node) throws -> Value {
            try count()
            let tag = node.tag.rawValue
            switch node {
            case .scalar(let scalar):
                return try value(of: scalar, tag: tag)
            case .sequence(let sequence):
                guard tag == Tag.Name.seq.rawValue else { throw Failure.unsupportedTag(tag) }
                if let maximumDepth, depth >= maximumDepth {
                    throw Failure.syntax("exceeds maximum nesting depth of \(maximumDepth)")
                }
                depth += 1
                defer { depth -= 1 }
                return .array(try sequence.map { try value(of: $0) })
            case .mapping(let mapping):
                guard tag == Tag.Name.map.rawValue else { throw Failure.unsupportedTag(tag) }
                if let maximumDepth, depth >= maximumDepth {
                    throw Failure.syntax("exceeds maximum nesting depth of \(maximumDepth)")
                }
                depth += 1
                defer { depth -= 1 }
                return .object(try object(of: mapping))
            case .alias:
                throw Failure.syntax("unresolved alias")
            }
        }

        private mutating func object(of mapping: Node.Mapping) throws -> [String: Value] {
            var object: [String: Value] = [:]
            var merged: [String: Value] = [:]
            for (keyNode, valueNode) in mapping {
                if schema == .yaml11, keyNode.tag.rawValue == Tag.Name.merge.rawValue {
                    for (key, value) in try mergedEntries(of: valueNode) where merged[key] == nil {
                        merged[key] = value
                    }
                    continue
                }
                let key = try self.key(keyNode)
                guard object[key] == nil else { throw Failure.duplicateKey(key) }
                object[key] = try value(of: valueNode)
            }
            // Explicit keys win over merged ones (YAML 1.1 merge).
            return object.merging(merged) { explicit, _ in explicit }
        }

        /// The entries a `<<` value merges: a mapping, or a sequence of them
        /// (the first wins). Each merged mapping counts as a node, as many
        /// times as it is merged.
        private mutating func mergedEntries(of node: Node) throws -> [(String, Value)] {
            try count()
            switch node {
            case .mapping(let mapping):
                if let maximumDepth, depth >= maximumDepth {
                    throw Failure.syntax("exceeds maximum nesting depth of \(maximumDepth)")
                }
                depth += 1
                defer { depth -= 1 }
                return try object(of: mapping).map { ($0.key, $0.value) }
            case .sequence(let sequence):
                if let maximumDepth, depth >= maximumDepth {
                    throw Failure.syntax("exceeds maximum nesting depth of \(maximumDepth)")
                }
                depth += 1
                defer { depth -= 1 }
                var entries: [(String, Value)] = []
                var seen = Set<String>()
                for element in sequence {
                    guard case .mapping(let mapping) = element else {
                        throw Failure.invalidValue("a << value that is not a mapping")
                    }
                    try count()
                    if let maximumDepth, depth >= maximumDepth {
                        throw Failure.syntax("exceeds maximum nesting depth of \(maximumDepth)")
                    }
                    depth += 1
                    defer { depth -= 1 }
                    for (key, value) in try object(of: mapping) where seen.insert(key).inserted {
                        entries.append((key, value))
                    }
                }
                return entries
            default:
                throw Failure.invalidValue("a << value that is not a mapping")
            }
        }

        /// A scalar key as a string; integers, booleans and null are written
        /// out as JavaScript does (`007` is `"7"`, `null` is `""`).
        private mutating func key(_ node: Node) throws -> String {
            guard let scalar = node.scalar else { throw Failure.invalidKey("that is a collection") }
            switch try value(of: node) {
            case .string(let key): return key
            case .int(let key): return String(key)
            case .bool(let key): return key ? "true" : "false"
            case .null: return ""
            default: throw Failure.invalidKey(scalar.string)
            }
        }

        private func value(of scalar: Node.Scalar, tag: String) throws -> Value {
            let text = scalar.string
            switch schema {
            case .core:
                if tag == SkillFrontmatter.implicitTag.rawValue { return try Core.resolve(text) }
                return try Core.value(text, tag: tag)
            case .yaml11:
                return try YAML11.value(scalar, tag: tag)
            }
        }
    }

    // MARK: - YAML 1.2 core schema

    /// The YAML 1.2 core schema, with the patterns of the `yaml` npm package.
    private enum Core {
        static func resolve(_ text: String) throws -> Value {
            if isNull(text) { return .null }
            if let bool = bool(text) { return .bool(bool) }
            if let number = try number(text) { return number }
            return .string(text)
        }

        static func value(_ text: String, tag: String) throws -> Value {
            switch tag {
            case Tag.Name.str.rawValue:
                return .string(text)
            case Tag.Name.null.rawValue:
                guard isNull(text) else { throw Failure.invalidValue("!!null \(text)") }
                return .null
            case Tag.Name.bool.rawValue:
                guard let bool = bool(text) else { throw Failure.invalidValue("!!bool \(text)") }
                return .bool(bool)
            case Tag.Name.int.rawValue:
                guard let integer = try integer(text) else { throw Failure.invalidValue("!!int \(text)") }
                return integer
            case Tag.Name.float.rawValue:
                // A float written as one: `!!float 1` is refused, as by `yaml`.
                if isNonFinite(text) { throw Failure.invalidValue(text) }
                guard isFloat(text, fractionOrExponent: true), let double = Double(text), double.isFinite else {
                    throw Failure.invalidValue("!!float \(text)")
                }
                return .double(double)
            default:
                throw Failure.unsupportedTag(tag)
            }
        }

        static func isNull(_ text: String) -> Bool {
            ["", "~", "null", "Null", "NULL"].contains(text)
        }

        static func bool(_ text: String) -> Bool? {
            switch text {
            case "true", "True", "TRUE": true
            case "false", "False", "FALSE": false
            default: nil
            }
        }

        /// An integer or a float; `nil` when `text` is neither. Infinity and
        /// NaN have no JSON value.
        static func number(_ text: String) throws -> Value? {
            if let integer = try integer(text) { return integer }
            if isNonFinite(text) { throw Failure.invalidValue(text) }
            guard isFloat(text), let double = Double(text), double.isFinite else { return nil }
            return .double(double)
        }

        /// `[-+]?[0-9]+`, `0o[0-7]+` or `0x[0-9a-fA-F]+`. Beyond `Int`, a
        /// double, as JSON numbers are; beyond a double, refused: infinity has
        /// no JSON value.
        static func integer(_ text: String) throws -> Value? {
            let utf8 = Array(text.utf8)
            func all(_ bytes: ArraySlice<UInt8>, _ allowed: (UInt8) -> Bool) -> Bool {
                !bytes.isEmpty && bytes.allSatisfy(allowed)
            }
            let isDigit = { (byte: UInt8) in byte >= 0x30 && byte <= 0x39 }
            if utf8.count > 2, utf8[0] == UInt8(ascii: "0") {
                let digits = utf8[2...]
                if utf8[1] == UInt8(ascii: "o"), all(digits, { $0 >= 0x30 && $0 <= 0x37 }) {
                    return try radix(String(decoding: digits, as: UTF8.self), 8, text: text)
                }
                if utf8[1] == UInt8(ascii: "x"), all(digits, { Character(Unicode.Scalar($0)).isHexDigit }) {
                    return try radix(String(decoding: digits, as: UTF8.self), 16, text: text)
                }
            }
            let signed = utf8.first == UInt8(ascii: "-") || utf8.first == UInt8(ascii: "+")
            guard all(utf8[(signed ? 1 : 0)...], isDigit) else { return nil }
            if let integer = Int(text) { return .int(integer) }
            guard let double = Double(text) else { return nil }
            guard double.isFinite else { throw Failure.invalidValue(text) }
            return .double(double)
        }

        static func radix(_ digits: String, _ radix: Int, text: String) throws -> Value? {
            if let integer = Int(digits, radix: radix) { return .int(integer) }
            // Beyond Int: the nearest double, as a JavaScript number.
            var double = 0.0
            for character in digits {
                guard let digit = character.hexDigitValue else { return nil }
                double = double * Double(radix) + Double(digit)
            }
            guard double.isFinite else { throw Failure.invalidValue(text) }
            return .double(double)
        }

        /// `[-+]?(\.[0-9]+|[0-9]+(\.[0-9]*)?)([eE][-+]?[0-9]+)?`; with
        /// `fractionOrExponent`, not an integer.
        static func isFloat(_ text: String, fractionOrExponent: Bool = false) -> Bool {
            var bytes = Substring(text).utf8[...]
            if let first = bytes.first, first == UInt8(ascii: "-") || first == UInt8(ascii: "+") {
                bytes = bytes.dropFirst()
            }
            let isDigit = { (byte: UInt8) in byte >= 0x30 && byte <= 0x39 }
            let integerDigits = bytes.prefix(while: isDigit).count
            bytes = bytes.dropFirst(integerDigits)
            var fractionDigits = 0
            var decorated = false
            if bytes.first == UInt8(ascii: ".") {
                decorated = true
                bytes = bytes.dropFirst()
                fractionDigits = bytes.prefix(while: isDigit).count
                bytes = bytes.dropFirst(fractionDigits)
            } else if integerDigits == 0 {
                return false
            }
            guard integerDigits > 0 || fractionDigits > 0 else { return false }
            if let e = bytes.first, e == UInt8(ascii: "e") || e == UInt8(ascii: "E") {
                decorated = true
                bytes = bytes.dropFirst()
                if let sign = bytes.first, sign == UInt8(ascii: "-") || sign == UInt8(ascii: "+") {
                    bytes = bytes.dropFirst()
                }
                let exponentDigits = bytes.prefix(while: isDigit).count
                guard exponentDigits > 0 else { return false }
                bytes = bytes.dropFirst(exponentDigits)
            }
            return bytes.isEmpty && (decorated || !fractionOrExponent)
        }

        static func isNonFinite(_ text: String) -> Bool {
            var body = Substring(text)
            if body.first == "-" || body.first == "+" { body = body.dropFirst() }
            return [".inf", ".Inf", ".INF"].contains(body) || [".nan", ".NaN", ".NAN"].contains(text)
        }
    }

    // MARK: - YAML 1.1

    /// YAML 1.1 through Yams' default resolver and constructors.
    private enum YAML11 {
        static func value(_ scalar: Node.Scalar, tag: String) throws -> Value {
            let node = Node.scalar(scalar)
            switch tag {
            case Tag.Name.str.rawValue, Tag.Name.timestamp.rawValue, Tag.Name.value.rawValue,
                Tag.Name.merge.rawValue:
                return .string(scalar.string)
            case Tag.Name.null.rawValue:
                guard node.null != nil else { throw Failure.invalidValue("!!null \(scalar.string)") }
                return .null
            case Tag.Name.bool.rawValue:
                guard let bool = node.bool else { throw Failure.invalidValue("!!bool \(scalar.string)") }
                return .bool(bool)
            case Tag.Name.int.rawValue:
                if let integer = node.int { return .int(integer) }
                guard let double = node.float, double.isFinite else {
                    throw Failure.invalidValue("!!int \(scalar.string)")
                }
                return .double(double)
            case Tag.Name.float.rawValue:
                guard let double = node.float else { throw Failure.invalidValue("!!float \(scalar.string)") }
                guard double.isFinite else { throw Failure.invalidValue(scalar.string) }
                return .double(double)
            default:
                throw Failure.unsupportedTag(tag)
            }
        }
    }

    // MARK: - Comparison

    /// Whether two frontmatter objects have the same JSON content: numbers
    /// compare by value (`1` and `1.0` are equal), key order does not matter,
    /// and strings compare as strings.
    static func matches(_ lhs: [String: Value], _ rhs: [String: Value]) -> Bool {
        equivalent(.object(lhs), .object(rhs))
    }

    static func equivalent(_ lhs: Value, _ rhs: Value) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null): return true
        case (.bool(let a), .bool(let b)): return a == b
        case (.int(let a), .int(let b)): return a == b
        case (.double(let a), .double(let b)): return a == b
        case (.int(let a), .double(let b)), (.double(let b), .int(let a)): return Double(a) == b
        case (.string(let a), .string(let b)): return a == b
        case (.array(let a), .array(let b)):
            return a.count == b.count && zip(a, b).allSatisfy { equivalent($0, $1) }
        case (.object(let a), .object(let b)):
            return a.count == b.count
                && a.allSatisfy { key, value in b[key].map { equivalent(value, $0) } ?? false }
        default: return false
        }
    }
}
