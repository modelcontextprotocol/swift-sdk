import Foundation

#if canImport(FoundationModels)
    import FoundationModels

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    @available(tvOS, unavailable)
    extension GenerationSchema {
        /// Why a JSON Schema cannot be used as a generation schema, or as the
        /// schema of an MCP tool.
        public struct JSONSchemaError: Error, CustomStringConvertible, LocalizedError, Hashable, Sendable {
            /// The category of a ``JSONSchemaError``.
            ///
            /// Open type: new static members can appear in minor releases.
            public struct Reason: RawRepresentable, Hashable, Sendable, CustomStringConvertible,
                ExpressibleByStringLiteral
            {
                /// The raw string identifier of the reason.
                public let rawValue: String

                /// Creates a reason from its raw string identifier.
                ///
                /// - Parameter rawValue: The raw string identifier.
                public init(rawValue: String) { self.rawValue = rawValue }

                /// Creates a reason from a string literal.
                ///
                /// - Parameter value: The raw string identifier.
                public init(stringLiteral value: String) { self.rawValue = value }

                /// The root schema (or a tool's input/output schema) is not a supported object schema.
                public static let invalidRoot = Reason(rawValue: "invalidRoot")
                /// The schema is malformed or contains an invalid keyword value.
                public static let invalidSchema = Reason(rawValue: "invalidSchema")
                /// The schema uses a JSON Schema construct that cannot be represented as a generation schema.
                public static let unsupportedKeyword = Reason(rawValue: "unsupportedKeyword")
                /// A `$ref` is non-local, unresolved, or forms an unsupported cycle.
                public static let invalidReference = Reason(rawValue: "invalidReference")
                /// Numeric or array bounds are contradictory or exceed conversion limits.
                public static let invalidBounds = Reason(rawValue: "invalidBounds")
                /// The schema exceeds the maximum nesting depth.
                public static let tooDeep = Reason(rawValue: "tooDeep")
                /// The schema exceeds a conversion size budget (converted subschemas,
                /// keyword-list entries, or unique `$ref` resolutions).
                public static let tooLarge = Reason(rawValue: "tooLarge")

                /// The reason's ``rawValue``.
                public var description: String { rawValue }

                /// Matches a ``JSONSchemaError`` whose ``JSONSchemaError/reason`` equals `pattern`.
                public static func ~= (pattern: Reason, error: any Error) -> Bool {
                    (error as? JSONSchemaError)?.reason == pattern
                }
            }

            /// The JSON Pointer (RFC 6901) of the subschema at fault, empty
            /// for the root.
            public let pointer: String
            /// The category of failure.
            public let reason: Reason
            /// A readable explanation of the failure.
            public let message: String

            /// Creates a JSON Schema conversion error.
            ///
            /// - Parameters:
            ///   - pointer: The JSON Pointer (RFC 6901) of the subschema at fault, or `""` for the root.
            ///   - reason: The category of failure.
            ///   - message: A readable explanation of the failure.
            public init(pointer: String, reason: Reason, message: String) {
                self.pointer = pointer
                self.reason = reason
                self.message = message
            }

            /// The message, prefixed with the pointer unless it is the root.
            public var description: String {
                pointer.isEmpty ? message : "\(pointer): \(message)"
            }

            /// The same text as ``description``.
            public var errorDescription: String? { description }
        }

        /// Creates a generation schema from a JSON Schema, such as the input
        /// schema of an MCP tool.
        ///
        /// The root must resolve to an object (`"type": "object"`). The
        /// conversion keeps what a generation schema can express and loosens
        /// constraints it cannot represent rather than narrowing them:
        ///
        /// - Objects keep `properties`, `required` and `description`, in the
        ///   order of `x-order` when it is present. A property that is not
        ///   required, or that may be `null`, is optional; when called through
        ///   ``MCP/Client/LanguageModelTool``, omitted properties that are both
        ///   required and nullable are sent as `null`.
        /// - `string`, `integer`, `number`, `boolean` and `array` keep `enum`
        ///   and `const` of strings, `minimum`, `maximum`, `exclusiveMinimum`,
        ///   `exclusiveMaximum` (within safe generation bounds), `items`,
        ///   `minItems` and `maxItems`. `items: false` caps the array length at
        ///   the count of `prefixItems` (or `0` when absent).
        /// - `anyOf`, `oneOf` and a list of types become choices (merging any
        ///   sibling object `properties`, `required` and `x-order`); `null`
        ///   among them makes the property optional.
        /// - Local JSON Pointer `$ref`s (`#` and `#/...`) and `allOf` with one
        ///   schema are followed.
        /// - A non-root map (an object without `properties`, unless
        ///   `additionalProperties` is `false`), a subschema with no `type`,
        ///   `properties`, `items` or composition keyword, and `true` accept
        ///   any non-null JSON value. An empty root object (including
        ///   `additionalProperties: true`), and an empty or type-less choice of
        ///   a root `anyOf` or `oneOf`, becomes an object with no properties.
        /// - Other keywords, such as `pattern`, `format`, `minLength`, `not`
        ///   or `if`/`then`/`else`, are ignored.
        ///
        /// - Parameters:
        ///   - jsonSchema: The JSON Schema.
        ///   - name: The name of the root schema, such as the tool name.
        /// - Throws: ``JSONSchemaError`` when the root, or a choice of a root
        ///   `anyOf` or `oneOf` (nested choices included), does not resolve to
        ///   an object or is a schema-valued map (or requires
        ///   `minProperties > 0` without `properties`), when the schema exceeds nesting or size
        ///   limits, or when a subschema is `false`, is malformed, has `allOf`
        ///   without exactly one schema, has an unknown `type`, accepts only
        ///   `null`, has contradictory bounds (`minimum > maximum` or
        ///   `minItems > maxItems`) or `minItems > 1000`, has a recursive
        ///   reference cycle that does not cross both a named object or
        ///   multi-branch choice definition and an object property or array
        ///   items boundary, or has a `$ref` outside the document. `SchemaError`
        ///   when the framework refuses the converted schema.
        public init(jsonSchema: Value, name: String) throws {
            var converter = JSONSchemaConverter(document: jsonSchema, rootName: name)
            let root = try converter.convertRoot()
            try self.init(root: root, dependencies: converter.dependencies)
        }
    }

    /// Converts a JSON Schema into `DynamicGenerationSchema`s.
    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    @available(tvOS, unavailable)
    struct JSONSchemaConverter {
        typealias JSONSchemaError = GenerationSchema.JSONSchemaError

        static let maxDepth = 32
        static let maxNodes = 1_024
        static let maxKeywordListEntries = 16_384
        static let maxResolvedPointers = maxNodes * 4
        static let maxIntegerGuideMagnitude: Int64 = (1 << 53) - 1
        static let maxDoubleGuideMagnitude = 9e18
        static let maxMinimumArrayElements = 1_000
        static let maxMaximumArrayElements = 10_000

        /// A converted subschema.
        struct Converted {
            var schema: DynamicGenerationSchema
            /// Whether the subschema also accepts `null`.
            var nullable = false
            /// Number of converted subschema nodes in this subtree.
            var nodeCount = 1
        }

        struct ResolvedReference {
            let pointer: String
            let key: String
            let schema: Value
        }

        private struct ResolvedObjectBranch {
            var keywords: [String: Value]
            /// Target pointer (`initialPointer` when not redirected; `$ref` canonical pointer or `/allOf/0` hop path otherwise).
            var pointer: String
            /// Canonical JSON Pointer of the resolved target in `document`, or `nil` if detached without `$ref`.
            var canonicalPointer: String?
            /// `true` when resolution followed a `$ref` or single-item `allOf`, detaching the
            /// resolved keywords from the caller's JSON Pointer.
            var redirected: Bool
            /// `true` when resolution followed at least one `$ref` to another schema definition.
            var followedRef: Bool
            /// `true` when `current["type"]` was an array already charged and normalized.
            var normalizedTypeArray: Bool
            /// Canonical JSON Pointers traversed while resolving this branch (`$ref` and `allOf/0` hops).
            var visitedPointers: Set<String>
        }

        /// Read-only view over up to three blocked-pointer sets, avoiding `Set.union` copies.
        private struct BlockedPointers {
            let first: Set<String>
            let second: Set<String>
            let third: Set<String>

            init(_ first: Set<String> = [], _ second: Set<String> = [], _ third: Set<String> = []) {
                self.first = first
                self.second = second
                self.third = third
            }

            func contains(_ pointer: String) -> Bool {
                first.contains(pointer) || second.contains(pointer) || third.contains(pointer)
            }
        }

        private enum ResolvedChoiceBranch {
            case matched(ResolvedObjectBranch)
            case notObject(chargedTypePointer: String?)
            case cyclicReference(pointer: String)
        }

        /// Per-pointer reuse and pre-charge hints computed during `rootObjectChoices` so
        /// `convert()` neither reuses mutated/redirected pointers nor double-charges lists.
        /// Reference type so saving/restoring `rootHints` keeps recursive stack frames minimal.
        private final class ChoiceHints {
            var detachedPointers: Set<String> = []
            var rewrittenPointers: Set<String> = []
            var prechargedRequired: Set<String> = []
            var prechargedOrder: Set<String> = []
            /// True canonical document pointers for redirected or detached root choice branches.
            var canonicalPointers: [String: String] = [:]
            /// Per-property canonical owner prefixes for root leaf objects carrying inherited `ObjectBase` properties.
            var propertyCanonicalPrefixes: [String: [String: String?]] = [:]

            init() {}
        }

        private enum NamedReferenceReuse {
            /// Pointer matches `document`; this node and its descendants may reuse `namedReferences`.
            case allowed
            /// This node's keywords were rewritten in place (e.g. merged sibling `ObjectBase` or
            /// root normalization), so this node itself must not reuse `namedReferences`, while
            /// untouched inline descendants (properties, items, and unmutated choice branches)
            /// still match `document`.
            case descendantsOnly
            /// This node's keywords originated from a `$ref` or `allOf` at another location in
            /// `document`; neither this node nor its inline descendants match `pointer`.
            case disallowed

            var forChild: Self {
                switch self {
                case .allowed, .descendantsOnly: .allowed
                case .disallowed: .disallowed
                }
            }
        }

        private struct GuardedBoundaryState {
            let activeReferences: Set<String>
            let namedGuardedReferences: Set<String>
            let guardedActiveReferences: Set<String>
            let inlinedChoicePointers: Set<String>
            let rootHints: ChoiceHints?

            init(
                activeReferences: Set<String>,
                namedGuardedReferences: Set<String>,
                guardedActiveReferences: Set<String>,
                inlinedChoicePointers: Set<String>,
                rootHints: ChoiceHints?
            ) {
                self.activeReferences = activeReferences
                self.namedGuardedReferences = namedGuardedReferences
                self.guardedActiveReferences = guardedActiveReferences
                self.inlinedChoicePointers = inlinedChoicePointers
                self.rootHints = rootHints
            }
        }

        private struct NamedGuardState {
            let activeReferences: Set<String>
            let namedGuardedReferences: Set<String>
            let guardedActiveReferences: Set<String>

            init(
                activeReferences: Set<String>,
                namedGuardedReferences: Set<String>,
                guardedActiveReferences: Set<String>
            ) {
                self.activeReferences = activeReferences
                self.namedGuardedReferences = namedGuardedReferences
                self.guardedActiveReferences = guardedActiveReferences
            }
        }

        private struct InlineNamedEntry {
            let name: String
            let nullable: Bool
            var referenced: Bool

            init(name: String, nullable: Bool, referenced: Bool = false) {
                self.name = name
                self.nullable = nullable
                self.referenced = referenced
            }
        }

        private struct InlineAnchor {
            let pointer: String
            let nullable: Bool

            init(pointer: String, nullable: Bool) {
                self.pointer = pointer
                self.nullable = nullable
            }
        }

        let document: Value
        let rootName: String
        private let effectiveRootName: String
        /// The definitions that are not the root, in the order they are first referenced.
        private(set) var dependencies: [DynamicGenerationSchema] = []

        /// Named target schemas converted (or in progress), keyed by canonical JSON Pointer.
        private var namedReferences: [String: (name: String, nullable: Bool)] = [:]
        /// Canonical JSON Pointers whose `namedReferences` entry is currently provisional (still converting).
        private var inProgressNamedReferences: Set<String> = []
        /// Inline named schemas (`object`, multi-branch `choice`, multi-type) currently being
        /// converted at a canonical pointer, promoted into `dependencies` and `namedReferences`
        /// if re-entered while on the call stack (for example through an unnamed array wrapper).
        private var inProgressInlineNamed: [String: InlineNamedEntry] = [:]
        /// Unnamed target schemas converted once and inlined, keyed by canonical JSON Pointer.
        private var inlined: [String: Converted] = [:]
        /// Unnamed `$ref` target pointers currently executing `convert()` in `reference()`; used
        /// to skip redundant `classifyNamedTarget` scans on guarded recursive re-entry.
        private var inProgressUnnamed: Set<String> = []
        /// Canonical pointers already charged on the active call stack, so guarded recursive
        /// re-entry of an in-progress unnamed wrapper does not double-charge budgets.
        private var activeChargedPointers: Set<String> = []
        /// Unnamed `$ref` pointers currently on the call stack that have not yet crossed both a
        /// named definition (`namedReferences`, or a `$ref`-resolved choice, object, or multi-type
        /// branch anchored by `inProgressInlineNamed`) and an `object()`/`array()` boundary.
        private var activeReferences: Set<String> = []
        /// Subset of `activeReferences` that have crossed an enclosing named definition
        /// (`namedReferences`, or a `$ref`-resolved choice, object, or multi-type branch anchored by
        /// `inProgressInlineNamed`) and await an `object()`/`array()` boundary before release.
        private var namedGuardedReferences: Set<String> = []
        /// Subset of `activeReferences` that have crossed an `object()`/`array()` boundary and await
        /// an enclosing named definition (`namedReferences`, or a `$ref`-resolved choice, object, or
        /// multi-type branch anchored by `inProgressInlineNamed`) before release.
        private var guardedActiveReferences: Set<String> = []
        /// Canonical JSON Pointers of `allOf`/`anyOf`/`oneOf` nodes and the `$ref` targets
        /// followed into them along the current unguarded choice-expansion path; `reference()`
        /// rejects any target in this set. Mutated in place with `defer` removal and reset at
        /// `object()`/`array()` boundaries and leaf choice branches.
        private var inlinedChoicePointers: Set<String> = []
        /// Direct unguarded pointer edges recorded along `allOf`, `anyOf`/`oneOf`, and `$ref`
        /// transitions (never across `object()` property or `array()` items boundaries). Checked
        /// on cached `namedReferences` and `inlined` hits so converting a target first through a
        /// guarded branch cannot hide an unguarded choice cycle on a sibling branch.
        private var unguardedChoiceEdges: [String: Set<String>] = [:]
        /// Cached local JSON Pointer resolutions to avoid repeatedly decoding long pointers across branches.
        private var resolvedPointers: [String: ResolvedReference?] = [:]
        /// Isolated converter-wide memoization and budgets for `choiceBranchesAcceptNull`, kept
        /// separate from conversion counters and `resolvedPointers` so probing neither double-charges
        /// valid schemas nor alters failing-schema error ordering.
        private struct NullabilityProbeState {
            static let maxSteps = JSONSchemaConverter.maxNodes * (JSONSchemaConverter.maxDepth + 1)
            static let maxSinglePointerBytes = 4_096
            static let maxParsedPointerBytes = 524_288
            static let maxMemoPointerBytes = 524_288
            static let maxLiveStackBytes = 524_288

            var resolvedPointers: [String: ResolvedReference?] = [:]
            var parsedPointerBytes = 0
            var memoByPointer: [String: Bool] = [:]
            var memoPointerBytes = 0
            var steps = 0
            var listEntries = 0

            init() {}

            mutating func chargeSteps(_ count: Int = 1) -> Bool {
                guard count >= 0, count <= Self.maxSteps - steps else {
                    steps = Self.maxSteps
                    return false
                }
                steps += count
                return true
            }

            @discardableResult
            mutating func storeMemo(_ value: Bool, for pointer: String) -> Bool {
                let bytes = pointer.utf8.count
                guard bytes <= Self.maxSinglePointerBytes,
                    bytes <= Self.maxMemoPointerBytes - memoPointerBytes
                else {
                    return false
                }
                if memoByPointer[pointer] != nil {
                    return true
                }
                memoPointerBytes += bytes
                memoByPointer[pointer] = value
                return true
            }
        }
        private var nullabilityProbe = NullabilityProbeState()
        /// Active root-choice pre-resolution hints while converting the root `anyOf`/`oneOf` tree;
        /// stored on `self` and cleared across `object()`/`array()`/`reference()` and `!base.isEmpty`
        /// choice boundaries to avoid copying `ChoiceHints` on every recursive stack frame.
        private var rootHints: ChoiceHints?
        private var usedNames: Set<String> = []
        private var totalNodes = 0
        private var totalNullChoices = 0
        private var totalKeywordListEntries = 0
        private(set) var isNamedNullChoices = 0
        private(set) var isNamedKeywordListEntries = 0
        /// The subschema nodes accounted for during root choice pre-resolution. Tests check that
        /// `$ref` DAGs stop at `maxNodes` instead of expanding exponentially.
        private(set) var rootChoiceNodes = 0
        private var rootNullChoices = 0

        init(document: Value, rootName: String) {
            self.document = document
            self.rootName = rootName
            // Reserve "GeneratedContent" so `DynamicGenerationSchema(type: GeneratedContent.self)`
            // never collides with a tool or definition of the same name.
            usedNames.insert("GeneratedContent")
            if rootName == "GeneratedContent" {
                self.effectiveRootName = "GeneratedContent_2"
            } else {
                self.effectiveRootName = rootName
            }
            usedNames.insert(effectiveRootName)
        }

        mutating func convertRoot() throws -> DynamicGenerationSchema {
            let (keywords, rootPointer, initialRootVisited) = try resolveRootKeywords()
            let type = keywords["type"]
            let isObjectType: Bool
            switch type {
            case .string("object")?:
                isObjectType = true
            case .array(let list)? where list == [.string("object")]:
                isObjectType = true
            case nil:
                isObjectType = keywords["items"] == nil && keywords["enum"] == nil && keywords["const"] == nil
            default:
                isObjectType = false
            }
            guard isObjectType else {
                throw JSONSchemaError(
                    pointer: rootPointer, reason: .invalidRoot,
                    message: "The root schema must have type \"object\"")
            }
            let properties = keywords["properties"]?.objectValue ?? [:]
            if properties.isEmpty && keywords["anyOf"] == nil && keywords["oneOf"] == nil {
                try Self.validateObjectWithoutProperties(keywords, at: rootPointer)
            }
            for keyword in ["anyOf", "oneOf"] {
                if let choices = keywords[keyword] {
                    let rootBase = try makeObjectBase(from: keywords, at: rootPointer, canonicalPrefix: rootPointer)
                    let hints = ChoiceHints()
                    var rootVisitedPointers = initialRootVisited
                    let merged = try rootObjectChoices(
                        choices, base: rootBase, keyword: keyword, at: rootPointer,
                        canonicalPointer: rootPointer, visitedPointers: &rootVisitedPointers,
                        hints: hints)
                    rootHints = hints
                    defer { rootHints = nil }
                    return try choice(
                        merged, keyword: keyword, description: keywords["description"]?.stringValue,
                        at: rootPointer, name: effectiveRootName, reserved: true, depth: 0,
                        reuse: .allowed, canonicalPointer: rootPointer
                    ).schema
                }
            }
            return try object(
                keywords, at: rootPointer, name: effectiveRootName, reserved: true, isRoot: true, depth: 0,
                canonicalPointer: rootPointer
            ).schema
        }

        /// Throws when an object of the root (the root itself or one of its choices) has no
        /// `properties` and is a typed map or requires properties. Otherwise it converts to an
        /// object with no properties, since tool arguments are always an object.
        private static func validateObjectWithoutProperties(
            _ keywords: [String: Value], at pointer: String
        ) throws {
            if let minProperties = count(keywords["minProperties"]), minProperties > .int(0) {
                throw JSONSchemaError(
                    pointer: "\(pointer)/minProperties", reason: .invalidRoot,
                    message: "A root schema without properties cannot require minProperties > 0")
            }
            if keywords["patternProperties"] != nil {
                throw JSONSchemaError(
                    pointer: "\(pointer)/patternProperties", reason: .invalidRoot,
                    message: "A root schema that is a typed map is not supported")
            }
            if let additional = keywords["additionalProperties"],
                additional != .bool(false) && additional != .bool(true) && additional != .object([:])
            {
                throw JSONSchemaError(
                    pointer: "\(pointer)/additionalProperties", reason: .invalidRoot,
                    message: "A root schema that is a typed map is not supported")
            }
        }

        /// The choices of a root `anyOf` or `oneOf`, each resolved to an object schema.
        ///
        /// Tool arguments are an object, so every choice must convert to one. A choice that is
        /// not an object, or is a typed map, throws instead of letting the model generate, say,
        /// a string. A `$ref` choice is replaced by its target, so a single choice becomes the
        /// root itself, named after the tool, and `"$ref": "#"` still refers to a defined schema.
        /// A choice with its own `anyOf` or `oneOf` is checked the same way, after the choice's
        /// properties are merged into it. A choice without `properties` is marked
        /// `additionalProperties: false` and `type: "object"`: otherwise conversion, which treats
        /// such a non-root object as any JSON value, would let the model generate a non-object.
        ///
        /// Expansion is bounded by `maxNodes` as well as `maxDepth`, so a `$ref` DAG fails fast
        /// instead of materializing exponentially many merged choices before conversion runs.
        private mutating func rootObjectChoices(
            _ choices: Value, base: ObjectBase, keyword: String, at pointer: String,
            canonicalPointer: String, depth: Int = 0,
            visitedPointers: inout Set<String>, hints: ChoiceHints
        ) throws -> Value {
            guard depth <= Self.maxDepth else {
                throw JSONSchemaError(
                    pointer: canonicalPointer, reason: .tooDeep,
                    message: "The schema is nested deeper than \(Self.maxDepth) levels")
            }
            guard let list = choices.arrayValue, !list.isEmpty else {
                throw JSONSchemaError(
                    pointer: "\(canonicalPointer)/\(keyword)", reason: .invalidSchema,
                    message: "\(keyword) must be a non-empty list")
            }
            var resolved: [Value] = []
            var hasNonNull = false
            for (index, option) in list.enumerated() {
                let branchPointer = "\(pointer)/\(keyword)/\(index)"
                let canonicalBranchPointer = "\(canonicalPointer)/\(keyword)/\(index)"
                if Self.isNull(option) {
                    rootNullChoices += 1
                    if rootNullChoices > Self.maxNodes {
                        throw JSONSchemaError(
                            pointer: canonicalBranchPointer, reason: .tooLarge,
                            message: "The schema exceeds \(Self.maxNodes) converted subschemas")
                    }
                    resolved.append(option)
                    continue
                }
                hasNonNull = true
                if visitedPointers.contains(canonicalBranchPointer) {
                    throw JSONSchemaError(
                        pointer: canonicalBranchPointer, reason: .invalidReference,
                        message: "Cyclic root choice $ref is not supported")
                }
                try addRootChoiceNodes(1, at: canonicalBranchPointer)
                let resolvedBranch = try resolveRootChoiceBranch(
                    option, at: branchPointer, canonicalBranchPointer: canonicalBranchPointer,
                    visitedPointers: visitedPointers, hints: hints)
                var branch = resolvedBranch.keywords
                let branchCanonical = resolvedBranch.canonicalPointer ?? canonicalBranchPointer
                // `convert()` evaluates `allOf` ahead of `anyOf`/`oneOf` and object keywords; leave
                // any un-unwrapped (malformed, multi-schema, or non-object) `allOf` for `convert()`
                // to reject rather than letting sibling keywords mask the `allOf` error.
                if branch["allOf"] != nil {
                    resolved.append(.object(branch))
                    continue
                }
                // Conversion follows the first of `anyOf` and `oneOf`, so check the same one.
                if let nestedKeyword = ["anyOf", "oneOf"].first(where: { branch[$0] != nil }),
                    let nested = branch[nestedKeyword]
                {
                    let nextBase = try mergeObjectBase(
                        base, with: branch, at: branchPointer, canonicalPrefix: branchCanonical)
                    if !base.isEmpty || branch["properties"] != nil || branch["required"] != nil
                        || branch["x-order"] != nil
                    {
                        hints.rewrittenPointers.insert(branchPointer)
                    }
                    // Push sibling object keywords down to leaf branches so intermediate choices
                    // neither retain duplicated dictionaries nor get re-merged in `convert`.
                    branch["properties"] = nil
                    branch["required"] = nil
                    branch["x-order"] = nil
                    var addedVisited: [String] = []
                    for ptr in resolvedBranch.visitedPointers where visitedPointers.insert(ptr).inserted {
                        addedVisited.append(ptr)
                    }
                    if visitedPointers.insert(canonicalBranchPointer).inserted {
                        addedVisited.append(canonicalBranchPointer)
                    }
                    if !branchCanonical.isEmpty, visitedPointers.insert(branchCanonical).inserted {
                        addedVisited.append(branchCanonical)
                    }
                    defer {
                        for ptr in addedVisited { visitedPointers.remove(ptr) }
                    }
                    let mutatedBefore = hints.detachedPointers.count + hints.rewrittenPointers.count
                    branch[nestedKeyword] = try rootObjectChoices(
                        nested, base: nextBase, keyword: nestedKeyword, at: branchPointer,
                        canonicalPointer: branchCanonical, depth: depth + 1,
                        visitedPointers: &visitedPointers,
                        hints: hints)
                    if hints.detachedPointers.count + hints.rewrittenPointers.count > mutatedBefore {
                        hints.rewrittenPointers.insert(branchPointer)
                    }
                } else {
                    try finalizeRootLeafBranch(
                        &branch, resolvedBranch: resolvedBranch, base: base,
                        branchPointer: branchPointer, branchCanonical: branchCanonical, hints: hints)
                }
                resolved.append(.object(branch))
            }
            guard hasNonNull else {
                throw JSONSchemaError(
                    pointer: canonicalPointer, reason: .unsupportedKeyword,
                    message: "A schema that accepts only null is not supported")
            }
            return .array(resolved)
        }

        private mutating func resolveRootChoiceBranch(
            _ option: Value, at branchPointer: String, canonicalBranchPointer: String,
            visitedPointers: Set<String>, hints: ChoiceHints
        ) throws -> ResolvedObjectBranch {
            let resolvedBranch: ResolvedObjectBranch
            switch try resolveObjectChoiceBranch(
                option, at: branchPointer, canonicalPointer: canonicalBranchPointer,
                blockedPointers: BlockedPointers(visitedPointers)
            ) {
            case .matched(let matched):
                resolvedBranch = matched
            case .cyclicReference(let refPointer):
                throw JSONSchemaError(
                    pointer: refPointer, reason: .invalidReference,
                    message: "Cyclic root choice $ref is not supported")
            case .notObject:
                throw JSONSchemaError(
                    pointer: branchPointer, reason: .invalidRoot,
                    message: "Every choice of the root schema must be an object")
            }
            if resolvedBranch.redirected {
                hints.detachedPointers.insert(branchPointer)
                if let canon = resolvedBranch.canonicalPointer {
                    hints.canonicalPointers[branchPointer] = canon
                }
            }
            return resolvedBranch
        }

        private mutating func finalizeRootLeafBranch(
            _ branch: inout [String: Value], resolvedBranch: ResolvedObjectBranch, base: ObjectBase,
            branchPointer: String, branchCanonical: String, hints: ChoiceHints
        ) throws {
            if !base.propertyLayers.isEmpty, branch["properties"] != nil,
                branch["properties"]?.objectValue == nil
            {
                hints.detachedPointers.insert(branchPointer)
                hints.canonicalPointers[branchPointer] = branchCanonical
            }
            let branchHadOrder = branch["x-order"] != nil
            let hadOriginalObjectType =
                !resolvedBranch.normalizedTypeArray && branch["type"] == .string("object")
            let inheritedPrefixes = try applyLeafObjectBase(
                base, to: &branch, at: branchPointer, chargePointer: branchCanonical)
            if !inheritedPrefixes.isEmpty {
                hints.propertyCanonicalPrefixes[branchPointer] = inheritedPrefixes
            }
            if !base.requiredLayers.isEmpty {
                hints.prechargedRequired.insert(branchPointer)
            }
            if !branchHadOrder, !(base.orderRanks?.isEmpty ?? true) {
                hints.prechargedOrder.insert(branchPointer)
            }
            let branchProperties = branch["properties"]?.objectValue ?? [:]
            if branchProperties.isEmpty {
                try Self.validateObjectWithoutProperties(branch, at: branchCanonical)
                branch["additionalProperties"] = .bool(false)
                branch["required"] = nil
            } else {
                try addRootChoiceNodes(branchProperties.count, at: branchCanonical)
            }
            branch["type"] = .string("object")
            if !base.isEmpty || branchProperties.isEmpty || !hadOriginalObjectType {
                hints.rewrittenPointers.insert(branchPointer)
            }
        }

        private mutating func addRootChoiceNodes(_ count: Int, at pointer: String) throws {
            rootChoiceNodes += count
            if rootChoiceNodes > Self.maxNodes {
                throw JSONSchemaError(
                    pointer: pointer, reason: .tooLarge,
                    message: "The schema exceeds \(Self.maxNodes) converted subschemas")
            }
        }

        private mutating func addKeywordListEntries(_ count: Int, at pointer: String) throws {
            guard count > 0 else { return }
            totalKeywordListEntries += count
            if totalKeywordListEntries > Self.maxKeywordListEntries {
                throw JSONSchemaError(
                    pointer: pointer, reason: .tooLarge,
                    message: "The schema exceeds \(Self.maxKeywordListEntries) keyword list entries")
            }
        }

        private mutating func makeObjectBase(
            from keywords: [String: Value], at pointer: String, canonicalPrefix: String?
        ) throws -> ObjectBase {
            let chargePointer = canonicalPrefix ?? pointer
            if let rawReq = keywords["required"]?.arrayValue {
                try addKeywordListEntries(rawReq.count, at: "\(chargePointer)/required")
            }
            if let rawOrder = keywords["x-order"]?.arrayValue {
                try addKeywordListEntries(rawOrder.count, at: "\(chargePointer)/x-order")
            }
            return ObjectBase(keywords, canonicalPrefix: canonicalPrefix)
        }

        private mutating func mergeObjectBase(
            _ base: ObjectBase, with branch: [String: Value], at pointer: String, canonicalPrefix: String?,
            skipKeywordListCharge: Bool = false
        ) throws -> ObjectBase {
            let chargePointer = canonicalPrefix ?? pointer
            if !skipKeywordListCharge {
                if let branchReq = branch["required"]?.arrayValue {
                    try addKeywordListEntries(branchReq.count, at: "\(chargePointer)/required")
                }
                if let branchOrder = branch["x-order"]?.arrayValue {
                    try addKeywordListEntries(branchOrder.count, at: "\(chargePointer)/x-order")
                }
            }
            guard let merged = base.merged(
                with: branch, canonicalPrefix: canonicalPrefix, maxProperties: Self.maxNodes)
            else {
                throw JSONSchemaError(
                    pointer: chargePointer, reason: .tooLarge,
                    message: "The schema exceeds \(Self.maxNodes) converted subschemas")
            }
            return merged
        }

        private mutating func applyLeafObjectBase(
            _ base: ObjectBase, to branch: inout [String: Value], at pointer: String,
            chargePointer: String? = nil
        ) throws -> [String: String?] {
            let errorPointer = chargePointer ?? pointer
            if !base.requiredLayers.isEmpty, let branchReq = branch["required"]?.arrayValue {
                try addKeywordListEntries(branchReq.count, at: "\(errorPointer)/required")
            }
            guard let inheritedPrefixes = Self.applyLeafObjectBase(base, to: &branch, maxProperties: Self.maxNodes)
            else {
                throw JSONSchemaError(
                    pointer: errorPointer, reason: .tooLarge,
                    message: "The schema exceeds \(Self.maxNodes) converted subschemas")
            }
            return inheritedPrefixes
        }

        /// Unwraps top-level `$ref` or single-element `allOf` to reach the root object keywords.
        private mutating func resolveRootKeywords() throws -> ([String: Value], String, Set<String>) {
            var current = document
            var pointer = ""
            var visited: Set<String> = [""]
            var steps = 0
            while true {
                guard steps <= Self.maxDepth else {
                    throw JSONSchemaError(
                        pointer: pointer, reason: .tooDeep,
                        message: "The schema is nested deeper than \(Self.maxDepth) levels")
                }
                guard let keywords = current.objectValue else {
                    let (reason, message): (JSONSchemaError.Reason, String) = switch current {
                    case .bool(true): (.invalidRoot, "The schema must be an object")
                    case .bool(false): (.unsupportedKeyword, "The schema false accepts no value")
                    default: (.invalidSchema, "The schema must be an object")
                    }
                    throw JSONSchemaError(
                        pointer: pointer, reason: reason,
                        message: message)
                }
                if let ref = keywords["$ref"] {
                    guard let refString = ref.stringValue else {
                        throw JSONSchemaError(
                            pointer: "\(pointer)/$ref", reason: .invalidSchema,
                            message: "$ref must be a string")
                    }
                    if refString == "#" {
                        throw JSONSchemaError(
                            pointer: "\(pointer)/$ref", reason: .invalidReference,
                            message: "Root schema cannot reference itself directly")
                    }
                    guard let resolved = try resolveLocalPointerCached(refString, at: "\(pointer)/$ref") else {
                        throw JSONSchemaError(
                            pointer: "\(pointer)/$ref", reason: .invalidReference,
                            message: "Only local JSON Pointer references (#/...) to existing subschemas are supported")
                    }
                    guard visited.insert(resolved.pointer).inserted else {
                        throw JSONSchemaError(
                            pointer: "\(pointer)/$ref", reason: .invalidReference,
                            message: "Cyclic root $ref is not supported")
                    }
                    current = resolved.schema
                    pointer = resolved.pointer
                    steps += 1
                    continue
                }
                if let allOf = keywords["allOf"] {
                    guard let schemas = allOf.arrayValue, !schemas.isEmpty else {
                        throw JSONSchemaError(
                            pointer: "\(pointer)/allOf", reason: .invalidSchema,
                            message: "allOf must be a non-empty list of schemas")
                    }
                    guard schemas.count == 1 else {
                        throw JSONSchemaError(
                            pointer: "\(pointer)/allOf", reason: .unsupportedKeyword,
                            message: "allOf with more than one schema is not supported")
                    }
                    current = schemas[0]
                    pointer = "\(pointer)/allOf/0"
                    guard visited.insert(pointer).inserted else {
                        throw JSONSchemaError(
                            pointer: pointer, reason: .invalidReference,
                            message: "Cyclic root $ref is not supported")
                    }
                    steps += 1
                    continue
                }
                visited.remove("")
                if !pointer.isEmpty {
                    visited.insert(pointer)
                }
                return (keywords, pointer, visited)
            }
        }

        // MARK: - Subschemas

        private mutating func addNodes(_ count: Int = 1, at pointer: String) throws {
            totalNodes += count
            if totalNodes > Self.maxNodes {
                throw JSONSchemaError(
                    pointer: pointer, reason: .tooLarge,
                    message: "The schema exceeds \(Self.maxNodes) converted subschemas")
            }
        }

        private mutating func registerInlineNamed(
            schemaName: String,
            nullable: Bool,
            inlineAnchors: [InlineAnchor],
            effectiveCanonical: String?,
            allowOwnCanonical: Bool
        ) -> [InlineAnchor] {
            var registered: [InlineAnchor] = []
            for anchor in inlineAnchors {
                guard !anchor.pointer.isEmpty, inProgressInlineNamed[anchor.pointer] == nil else { continue }
                let entryNullable = nullable || anchor.nullable
                inProgressInlineNamed[anchor.pointer] = InlineNamedEntry(
                    name: schemaName, nullable: entryNullable)
                registered.append(InlineAnchor(pointer: anchor.pointer, nullable: entryNullable))
            }
            if allowOwnCanonical, let canon = effectiveCanonical, !canon.isEmpty,
                inProgressInlineNamed[canon] == nil
            {
                inProgressInlineNamed[canon] = InlineNamedEntry(name: schemaName, nullable: nullable)
                registered.append(InlineAnchor(pointer: canon, nullable: nullable))
            }
            return registered
        }

        private mutating func unregisterInlineNamed(_ registered: [InlineAnchor]) {
            for anchor in registered {
                inProgressInlineNamed.removeValue(forKey: anchor.pointer)
            }
        }

        private mutating func finalizeInlineNamed(
            _ registered: [InlineAnchor],
            schemaName: String,
            built: DynamicGenerationSchema,
            nullable: Bool
        ) -> Converted? {
            guard !registered.isEmpty,
                registered.contains(where: { inProgressInlineNamed[$0.pointer]?.referenced == true })
            else {
                return nil
            }
            for anchor in registered {
                namedReferences[anchor.pointer] = (schemaName, anchor.nullable || nullable)
            }
            dependencies.append(built)
            return Converted(
                schema: DynamicGenerationSchema(referenceTo: schemaName),
                nullable: nullable,
                nodeCount: 1)
        }

        private mutating func convert(
            _ schema: Value, at pointer: String, name: String, reserved: Bool = false, depth: Int,
            inheritedBase: ObjectBase = ObjectBase(), reuse: NamedReferenceReuse = .allowed,
            canonicalPointer: String? = nil,
            propertyCanonicalPrefixes: [String: String?] = [:],
            hasInlineNamedAnchor: Bool = false,
            inlineAnchors: [InlineAnchor] = [],
            inheritedFollowedRef: Bool = false,
            skipTypeListCharge: Bool = false, skipTypeListChargePointer: String? = nil,
            skipRequiredCharge: Bool = false, skipOrderCharge: Bool = false
        ) throws -> Converted {
            let errorPointer = canonicalPointer ?? pointer
            guard depth <= Self.maxDepth else {
                throw JSONSchemaError(
                    pointer: errorPointer, reason: .tooDeep,
                    message: "The schema is nested deeper than \(Self.maxDepth) levels")
            }
            let effectiveCanonical = canonicalPointer ?? (reuse == .disallowed ? nil : pointer)
            let chargeCanon: String? =
                (reuse == .allowed && inheritedBase.isEmpty && !(effectiveCanonical?.isEmpty ?? true))
                ? effectiveCanonical : nil
            let alreadyCharged = chargeCanon.map { activeChargedPointers.contains($0) } ?? false
            if !reserved, let canon = chargeCanon {
                if let existing = namedReferences[canon] {
                    if reachesBlockedChoicePointer(from: canon) {
                        throw JSONSchemaError(
                            pointer: errorPointer, reason: .invalidReference,
                            message: "Cyclic choice $ref expansion is not supported")
                    }
                    if !alreadyCharged {
                        try addNodes(1, at: errorPointer)
                    }
                    return Converted(
                        schema: DynamicGenerationSchema(referenceTo: existing.name),
                        nullable: existing.nullable,
                        nodeCount: 1)
                }
                if var inProgress = inProgressInlineNamed[canon] {
                    if reachesBlockedChoicePointer(from: canon) {
                        throw JSONSchemaError(
                            pointer: errorPointer, reason: .invalidReference,
                            message: "Cyclic choice $ref expansion is not supported")
                    }
                    inProgress.referenced = true
                    inProgressInlineNamed[canon] = inProgress
                    if !alreadyCharged {
                        try addNodes(1, at: errorPointer)
                    }
                    return Converted(
                        schema: DynamicGenerationSchema(referenceTo: inProgress.name),
                        nullable: inProgress.nullable,
                        nodeCount: 1)
                }
            }
            var insertedChargeCanon: String?
            if !alreadyCharged {
                try addNodes(1, at: errorPointer)
                if let chargeCanon, activeChargedPointers.insert(chargeCanon).inserted {
                    insertedChargeCanon = chargeCanon
                }
            }
            defer {
                if let insertedChargeCanon { activeChargedPointers.remove(insertedChargeCanon) }
            }
            let keywords: [String: Value]
            switch schema {
            case .bool(true):
                return Converted(schema: Self.anyJSON)
            case .bool(false):
                throw JSONSchemaError(
                    pointer: errorPointer, reason: .unsupportedKeyword,
                    message: "The schema false accepts no value")
            case .object(let object):
                keywords = object
            default:
                throw JSONSchemaError(
                    pointer: errorPointer, reason: .invalidSchema,
                    message: "A schema must be an object or a boolean")
            }
            if let ref = keywords["$ref"] {
                guard let ref = ref.stringValue else {
                    throw JSONSchemaError(
                        pointer: "\(errorPointer)/$ref", reason: .invalidSchema,
                        message: "$ref must be a string")
                }
                return try reference(
                    ref, at: pointer, canonicalPointer: effectiveCanonical, name: name, depth: depth,
                    skipTypeListChargePointer: skipTypeListChargePointer)
            }
            if let allOf = keywords["allOf"] {
                return try convertAllOf(
                    allOf, at: pointer, errorPointer: errorPointer, effectiveCanonical: effectiveCanonical,
                    name: name, reserved: reserved, depth: depth, inheritedBase: inheritedBase,
                    reuse: reuse, hasInlineNamedAnchor: hasInlineNamedAnchor,
                    inlineAnchors: inlineAnchors,
                    inheritedFollowedRef: inheritedFollowedRef,
                    skipTypeListChargePointer: skipTypeListChargePointer)
            }
            for keyword in ["anyOf", "oneOf"] {
                if let choices = keywords[keyword] {
                    let base = try mergeObjectBase(
                        inheritedBase, with: keywords, at: pointer, canonicalPrefix: effectiveCanonical,
                        skipKeywordListCharge: alreadyCharged)
                    return try choice(
                        choices, base: base, keyword: keyword,
                        description: keywords["description"]?.stringValue,
                        at: pointer, name: name, reserved: reserved, depth: depth,
                        reuse: reuse,
                        canonicalPointer: effectiveCanonical,
                        hasInheritedBase: !inheritedBase.isEmpty,
                        hasInlineNamedAnchor: hasInlineNamedAnchor,
                        inlineAnchors: inlineAnchors,
                        inheritedFollowedRef: inheritedFollowedRef,
                        skipNullCharge: alreadyCharged)
                }
            }
            if let values = keywords["enum"] {
                return try enumeration(
                    values, keywords, at: pointer, chargePointer: errorPointer,
                    name: name, reserved: reserved, skipListCharge: alreadyCharged)
            }
            if let value = keywords["const"] {
                return try convertConst(value, errorPointer: errorPointer)
            }
            let (types, nullable) = try resolveSchemaTypes(
                keywords, at: pointer, errorPointer: errorPointer,
                skipTypeListCharge: skipTypeListCharge || alreadyCharged,
                skipTypeListChargePointer: skipTypeListChargePointer)
            if types.isEmpty {
                return Converted(schema: Self.anyJSON)
            }
            if types.count > 1 {
                return try convertMultiType(
                    types, keywords, nullable: nullable, at: pointer, errorPointer: errorPointer,
                    effectiveCanonical: effectiveCanonical, name: name, reserved: reserved, depth: depth,
                    reuse: reuse, propertyCanonicalPrefixes: propertyCanonicalPrefixes,
                    hasInlineNamedAnchor: hasInlineNamedAnchor,
                    inlineAnchors: inlineAnchors,
                    inheritedFollowedRef: inheritedFollowedRef,
                    skipNodeCharge: alreadyCharged,
                    skipRequiredCharge: skipRequiredCharge || alreadyCharged,
                    skipOrderCharge: skipOrderCharge || alreadyCharged)
            }
            var converted: Converted
            switch types[0] {
            case "object":
                converted = try object(
                    keywords, at: pointer, name: name, reserved: reserved, isRoot: false, depth: depth,
                    reuse: reuse, canonicalPointer: effectiveCanonical,
                    propertyCanonicalPrefixes: propertyCanonicalPrefixes,
                    nullable: nullable,
                    hasInlineNamedAnchor: hasInlineNamedAnchor,
                    inlineAnchors: inlineAnchors,
                    inheritedFollowedRef: inheritedFollowedRef,
                    skipRequiredCharge: skipRequiredCharge || alreadyCharged,
                    skipOrderCharge: skipOrderCharge || alreadyCharged)
            case "array":
                converted = try array(
                    keywords, at: pointer, name: name, depth: depth,
                    reuse: reuse, canonicalPointer: effectiveCanonical)
            default:
                converted = try typed(
                    types[0], keywords, at: pointer, name: name, reserved: reserved, depth: depth,
                    reuse: reuse, canonicalPointer: effectiveCanonical,
                    propertyCanonicalPrefixes: propertyCanonicalPrefixes,
                    skipRequiredCharge: skipRequiredCharge || alreadyCharged,
                    skipOrderCharge: skipOrderCharge || alreadyCharged)
            }
            converted.nullable = converted.nullable || nullable
            return converted
        }

        private func convertConst(_ value: Value, errorPointer: String) throws -> Converted {
            if let string = value.stringValue {
                return Converted(schema: DynamicGenerationSchema(type: String.self, guides: [.constant(string)]))
            }
            if value == .null {
                throw JSONSchemaError(
                    pointer: "\(errorPointer)/const", reason: .unsupportedKeyword,
                    message: "A schema that accepts only null is not supported")
            }
            return Converted(schema: Self.schema(ofType: Self.type(of: value)))
        }

        private mutating func resolveSchemaTypes(
            _ keywords: [String: Value], at pointer: String, errorPointer: String,
            skipTypeListCharge: Bool, skipTypeListChargePointer: String?
        ) throws -> (types: [String], nullable: Bool) {
            var types: [String]
            switch keywords["type"] {
            case .string(let type)?:
                types = [type]
            case .array(let list)?:
                if !skipTypeListCharge, pointer != skipTypeListChargePointer {
                    try addKeywordListEntries(list.count, at: "\(errorPointer)/type")
                }
                let rawTypes = list.compactMap(\.stringValue)
                guard rawTypes.count == list.count else {
                    throw JSONSchemaError(
                        pointer: "\(errorPointer)/type", reason: .invalidSchema,
                        message: "type must list strings")
                }
                var seenTypes = Set<String>()
                types = rawTypes.filter { seenTypes.insert($0).inserted }
            case nil:
                if keywords["properties"] != nil {
                    types = ["object"]
                } else if keywords["items"] != nil {
                    types = ["array"]
                } else {
                    return ([], false)
                }
            default:
                throw JSONSchemaError(
                    pointer: "\(errorPointer)/type", reason: .invalidSchema,
                    message: "type must be a string or a list of strings")
            }
            let nullable = types.contains("null")
            types.removeAll { $0 == "null" }
            guard !types.isEmpty else {
                throw JSONSchemaError(
                    pointer: errorPointer, reason: .unsupportedKeyword,
                    message: "A schema that accepts only null is not supported")
            }
            return (types, nullable)
        }

        private mutating func convertMultiType(
            _ types: [String], _ keywords: [String: Value], nullable: Bool,
            at pointer: String, errorPointer: String, effectiveCanonical: String?,
            name: String, reserved: Bool, depth: Int, reuse: NamedReferenceReuse,
            propertyCanonicalPrefixes: [String: String?],
            hasInlineNamedAnchor: Bool = false,
            inlineAnchors: [InlineAnchor] = [],
            inheritedFollowedRef: Bool = false,
            skipNodeCharge: Bool = false,
            skipRequiredCharge: Bool, skipOrderCharge: Bool
        ) throws -> Converted {
            let schemaName = reserved ? name : unique(name)
            let registeredInline = !reserved
                ? registerInlineNamed(
                    schemaName: schemaName, nullable: nullable,
                    inlineAnchors: inlineAnchors,
                    effectiveCanonical: effectiveCanonical,
                    allowOwnCanonical: reuse == .allowed)
                : []
            let savedNamedGuard =
                (inheritedFollowedRef && (hasInlineNamedAnchor || !registeredInline.isEmpty))
                ? enterNamedGuard() : nil
            defer {
                if let savedNamedGuard { restoreNamedGuard(savedNamedGuard) }
                unregisterInlineNamed(registeredInline)
            }
            var choices: [DynamicGenerationSchema] = []
            var nodes = 1
            let branchReuse: NamedReferenceReuse = reuse == .disallowed ? .disallowed : .descendantsOnly
            for type in types {
                var single = keywords
                single["type"] = .string(type)
                if !skipNodeCharge {
                    try addNodes(1, at: errorPointer)
                }
                let branch = try typed(
                    type, single, at: pointer, name: "\(schemaName).\(type)", depth: depth + 1,
                    reuse: branchReuse, canonicalPointer: effectiveCanonical,
                    propertyCanonicalPrefixes: propertyCanonicalPrefixes,
                    skipRequiredCharge: skipRequiredCharge,
                    skipOrderCharge: skipOrderCharge)
                choices.append(branch.schema)
                nodes += branch.nodeCount
            }
            let built = DynamicGenerationSchema(
                name: schemaName, description: keywords["description"]?.stringValue, anyOf: choices)
            if let promoted = finalizeInlineNamed(
                registeredInline, schemaName: schemaName, built: built, nullable: nullable)
            {
                return promoted
            }
            return Converted(
                schema: built,
                nullable: nullable,
                nodeCount: nodes)
        }

        private mutating func convertAllOf(
            _ allOf: Value, at pointer: String, errorPointer: String, effectiveCanonical: String?,
            name: String, reserved: Bool, depth: Int, inheritedBase: ObjectBase,
            reuse: NamedReferenceReuse, hasInlineNamedAnchor: Bool = false,
            inlineAnchors: [InlineAnchor] = [],
            inheritedFollowedRef: Bool = false,
            skipTypeListChargePointer: String?
        ) throws -> Converted {
            guard let schemas = allOf.arrayValue, !schemas.isEmpty else {
                throw JSONSchemaError(
                    pointer: "\(errorPointer)/allOf", reason: .invalidSchema,
                    message: "allOf must be a non-empty list of schemas")
            }
            guard schemas.count == 1 else {
                throw JSONSchemaError(
                    pointer: "\(errorPointer)/allOf", reason: .unsupportedKeyword,
                    message: "allOf with more than one schema is not supported")
            }
            var addedCanon: String?
            defer {
                if let addedCanon { inlinedChoicePointers.remove(addedCanon) }
            }
            let nextCanonical: String?
            if let canon = effectiveCanonical {
                if !canon.isEmpty, inlinedChoicePointers.insert(canon).inserted {
                    addedCanon = canon
                }
                let childCanon = "\(canon)/allOf/0"
                if activeReferences.contains(childCanon) || inlinedChoicePointers.contains(childCanon) {
                    throw JSONSchemaError(
                        pointer: childCanon, reason: .invalidReference,
                        message: "Cyclic choice $ref expansion is not supported")
                }
                recordUnguardedEdge(from: canon, to: childCanon)
                nextCanonical = childCanon
            } else {
                nextCanonical = nil
            }
            var nextInlineAnchors = reserved ? [] : inlineAnchors
            if !reserved, reuse == .allowed, inheritedBase.isEmpty,
                let canon = effectiveCanonical, !canon.isEmpty,
                inProgressInlineNamed[canon] == nil
            {
                nextInlineAnchors.append(InlineAnchor(pointer: canon, nullable: false))
            }
            return try convert(
                schemas[0], at: "\(pointer)/allOf/0", name: name, reserved: reserved, depth: depth + 1,
                inheritedBase: inheritedBase, reuse: reuse,
                canonicalPointer: nextCanonical,
                hasInlineNamedAnchor: hasInlineNamedAnchor,
                inlineAnchors: nextInlineAnchors,
                inheritedFollowedRef: inheritedFollowedRef,
                skipTypeListChargePointer: skipTypeListChargePointer)
        }

        private mutating func typed(
            _ type: String, _ keywords: [String: Value], at pointer: String, name: String, reserved: Bool = false,
            depth: Int, reuse: NamedReferenceReuse = .allowed,
            canonicalPointer: String? = nil,
            propertyCanonicalPrefixes: [String: String?] = [:],
            skipRequiredCharge: Bool = false, skipOrderCharge: Bool = false
        ) throws -> Converted {
            let errorPointer = canonicalPointer ?? pointer
            switch type {
            case "object":
                return try object(
                    keywords, at: pointer, name: name, reserved: reserved, isRoot: false, depth: depth,
                    reuse: reuse, canonicalPointer: canonicalPointer,
                    propertyCanonicalPrefixes: propertyCanonicalPrefixes,
                    skipRequiredCharge: skipRequiredCharge,
                    skipOrderCharge: skipOrderCharge)
            case "array":
                return try array(
                    keywords, at: pointer, name: name, depth: depth,
                    reuse: reuse, canonicalPointer: canonicalPointer)
            case "string":
                // `pattern` is omitted: JSON Schema patterns have substring semantics and ECMA-262
                // features (anchors, character classes, lookarounds) that guided generation rejects
                // at run time across the whole session.
                return Converted(schema: DynamicGenerationSchema(type: String.self))
            case "integer":
                return Converted(schema: try integer(keywords, at: errorPointer))
            case "number":
                return Converted(schema: try number(keywords, at: errorPointer))
            case "boolean":
                return Converted(schema: DynamicGenerationSchema(type: Bool.self))
            default:
                throw JSONSchemaError(
                    pointer: "\(errorPointer)/type", reason: .invalidSchema,
                    message: "Unknown type \"\(type)\"")
            }
        }

        private mutating func enterNamedGuard() -> NamedGuardState {
            let saved = NamedGuardState(
                activeReferences: activeReferences,
                namedGuardedReferences: namedGuardedReferences,
                guardedActiveReferences: guardedActiveReferences)
            activeReferences.subtract(guardedActiveReferences)
            guardedActiveReferences = []
            namedGuardedReferences = activeReferences
            return saved
        }

        private mutating func restoreNamedGuard(_ saved: NamedGuardState) {
            activeReferences = saved.activeReferences
            namedGuardedReferences = saved.namedGuardedReferences
            guardedActiveReferences = saved.guardedActiveReferences
        }

        private mutating func enterGuardedBoundary() -> GuardedBoundaryState {
            let saved = GuardedBoundaryState(
                activeReferences: activeReferences,
                namedGuardedReferences: namedGuardedReferences,
                guardedActiveReferences: guardedActiveReferences,
                inlinedChoicePointers: inlinedChoicePointers,
                rootHints: rootHints)
            activeReferences.subtract(namedGuardedReferences)
            namedGuardedReferences = []
            guardedActiveReferences = activeReferences
            inlinedChoicePointers = []
            rootHints = nil
            return saved
        }

        private mutating func restoreGuardedBoundary(_ saved: GuardedBoundaryState) {
            activeReferences = saved.activeReferences
            namedGuardedReferences = saved.namedGuardedReferences
            guardedActiveReferences = saved.guardedActiveReferences
            inlinedChoicePointers = saved.inlinedChoicePointers
            rootHints = saved.rootHints
        }

        private mutating func object(
            _ keywords: [String: Value], at pointer: String, name: String, reserved: Bool, isRoot: Bool, depth: Int,
            reuse: NamedReferenceReuse = .allowed,
            canonicalPointer: String? = nil,
            propertyCanonicalPrefixes: [String: String?] = [:],
            nullable: Bool = false,
            hasInlineNamedAnchor: Bool = false,
            inlineAnchors: [InlineAnchor] = [],
            inheritedFollowedRef: Bool = false,
            skipRequiredCharge: Bool = false, skipOrderCharge: Bool = false
        ) throws -> Converted {
            let description = keywords["description"]?.stringValue
            let properties = keywords["properties"]?.objectValue ?? [:]
            if properties.isEmpty && !isRoot
                && (keywords["additionalProperties"] != .bool(false) || keywords["patternProperties"] != nil)
            {
                // A map, or any object: its keys are not known.
                return Converted(schema: Self.anyJSON)
            }
            let schemaName = reserved ? name : unique(name)
            let (keys, required) = try resolveObjectKeys(
                keywords, properties: properties, chargePointer: canonicalPointer ?? pointer,
                skipRequiredCharge: skipRequiredCharge, skipOrderCharge: skipOrderCharge)

            let childReuse = reuse.forChild
            let effectiveCanonical = canonicalPointer ?? (reuse == .disallowed ? nil : pointer)
            let registeredInline = (!isRoot && !reserved)
                ? registerInlineNamed(
                    schemaName: schemaName, nullable: nullable,
                    inlineAnchors: inlineAnchors,
                    effectiveCanonical: effectiveCanonical,
                    allowOwnCanonical: reuse == .allowed)
                : []
            let savedNamedGuard =
                (inheritedFollowedRef && (hasInlineNamedAnchor || !registeredInline.isEmpty))
                ? enterNamedGuard() : nil
            let savedBoundary = enterGuardedBoundary()
            defer {
                restoreGuardedBoundary(savedBoundary)
                if let savedNamedGuard { restoreNamedGuard(savedNamedGuard) }
                unregisterInlineNamed(registeredInline)
            }
            var converted: [DynamicGenerationSchema.Property] = []
            var nodes = 1
            for key in keys {
                guard let schema = properties[key] else { continue }
                let escapedKey = Self.escaped(key)
                let ownerPrefix: String?
                if let inheritedOrigin = propertyCanonicalPrefixes[key] {
                    ownerPrefix = inheritedOrigin
                } else {
                    ownerPrefix = effectiveCanonical
                }
                let propCanonical = ownerPrefix.map { "\($0)/properties/\(escapedKey)" }
                let property = try convert(
                    schema, at: "\(pointer)/properties/\(escapedKey)", name: "\(schemaName).\(key)",
                    depth: depth + 1, reuse: propCanonical != nil ? .allowed : childReuse,
                    canonicalPointer: propCanonical)
                nodes += property.nodeCount
                converted.append(
                    DynamicGenerationSchema.Property(
                        name: key,
                        description: schema.objectValue?["description"]?.stringValue,
                        schema: property.schema,
                        isOptional: !required.contains(key) || property.nullable))
            }
            let built = DynamicGenerationSchema(name: schemaName, description: description, properties: converted)
            if let promoted = finalizeInlineNamed(
                registeredInline, schemaName: schemaName, built: built, nullable: nullable)
            {
                return promoted
            }
            return Converted(
                schema: built,
                nodeCount: nodes)
        }

        private mutating func resolveObjectKeys(
            _ keywords: [String: Value], properties: [String: Value], chargePointer: String,
            skipRequiredCharge: Bool, skipOrderCharge: Bool
        ) throws -> (keys: [String], required: Set<String>) {
            var required = Set<String>()
            var seenOrder = Set<String>()
            var order: [String] = []
            if !properties.isEmpty {
                if let rawRequired = keywords["required"]?.arrayValue {
                    if !skipRequiredCharge {
                        try addKeywordListEntries(rawRequired.count, at: "\(chargePointer)/required")
                    }
                    for item in rawRequired {
                        if let key = item.stringValue, properties[key] != nil {
                            required.insert(key)
                        }
                    }
                }
                if let rawOrder = keywords["x-order"]?.arrayValue {
                    if !skipOrderCharge {
                        try addKeywordListEntries(rawOrder.count, at: "\(chargePointer)/x-order")
                    }
                    for item in rawOrder {
                        if let key = item.stringValue, properties[key] != nil, seenOrder.insert(key).inserted {
                            order.append(key)
                        }
                    }
                }
            }
            let keys = order + properties.keys.filter { !seenOrder.contains($0) }.sorted()
            return (keys, required)
        }

        private mutating func array(
            _ keywords: [String: Value], at pointer: String, name: String, depth: Int,
            reuse: NamedReferenceReuse = .allowed, canonicalPointer: String? = nil
        ) throws -> Converted {
            var items = Self.anyJSON
            var nodes = 1
            var itemsFalseCap: Int?
            if let schema = keywords["items"] {
                if schema == .bool(false) {
                    itemsFalseCap = keywords["prefixItems"]?.arrayValue?.count ?? 0
                    if itemsFalseCap == 0 {
                        items = DynamicGenerationSchema(type: String.self)
                    }
                } else if schema.objectValue != nil || schema == .bool(true) {
                    let effectiveCanonical = canonicalPointer ?? (reuse == .disallowed ? nil : pointer)
                    let itemsCanonical = effectiveCanonical.map { "\($0)/items" }
                    let savedBoundary = enterGuardedBoundary()
                    defer { restoreGuardedBoundary(savedBoundary) }
                    let element = try convert(
                        schema, at: "\(pointer)/items", name: "\(name).items", depth: depth + 1,
                        reuse: itemsCanonical != nil ? .allowed : reuse.forChild,
                        canonicalPointer: itemsCanonical)
                    items = element.schema
                    nodes += element.nodeCount
                }
            }
            let rawMin = Self.count(keywords["minItems"])
            var rawMax = Self.count(keywords["maxItems"])
            if let cap = itemsFalseCap {
                let capBound = CountBound.int(cap)
                rawMax = min(rawMax ?? capBound, capBound)
            }
            let errorPointer = canonicalPointer ?? pointer
            if let rawMin, let rawMax, rawMin > rawMax {
                throw JSONSchemaError(
                    pointer: errorPointer, reason: .invalidBounds,
                    message: "minItems is greater than maxItems")
            }
            if let rawMin, rawMin > .int(Self.maxMinimumArrayElements) {
                throw JSONSchemaError(
                    pointer: "\(errorPointer)/minItems", reason: .invalidBounds,
                    message: "minItems exceeds \(Self.maxMinimumArrayElements)")
            }
            let minimum = rawMin?.intValue
            let maximum = rawMax?.intValue.flatMap { $0 <= Self.maxMaximumArrayElements ? $0 : nil }
            return Converted(
                schema: DynamicGenerationSchema(
                    arrayOf: items, minimumElements: minimum, maximumElements: maximum),
                nodeCount: nodes)
        }

        private mutating func choice(
            _ choices: Value, base: ObjectBase = ObjectBase(), keyword: String, description: String?,
            at pointer: String, name: String, reserved: Bool, depth: Int,
            reuse: NamedReferenceReuse = .allowed,
            canonicalPointer: String? = nil,
            hasInheritedBase: Bool = false,
            hasInlineNamedAnchor: Bool = false,
            inlineAnchors: [InlineAnchor] = [],
            inheritedFollowedRef: Bool = false,
            skipNullCharge: Bool = false
        ) throws -> Converted {
            let effectiveCanonical = canonicalPointer ?? (reuse == .disallowed ? nil : pointer)
            let (options, nullable) = try scanChoiceOptions(
                choices, keyword: keyword, at: pointer, errorPointer: canonicalPointer ?? pointer,
                effectiveCanonical: effectiveCanonical, skipNullCharge: skipNullCharge)
            var addedChoiceCanon: String?
            if let canon = effectiveCanonical, !canon.isEmpty, inlinedChoicePointers.insert(canon).inserted {
                addedChoiceCanon = canon
            }
            defer {
                if let addedChoiceCanon { inlinedChoicePointers.remove(addedChoiceCanon) }
            }
            if options.count == 1 {
                recordUnguardedEdge(from: effectiveCanonical, to: options[0].canonicalPointer)
                var nextInlineAnchors: [InlineAnchor] = []
                if !reserved {
                    if !inlineAnchors.isEmpty {
                        nextInlineAnchors = inlineAnchors.map {
                            InlineAnchor(pointer: $0.pointer, nullable: $0.nullable || nullable)
                        }
                    }
                    if reuse == .allowed, !hasInheritedBase,
                        let canon = effectiveCanonical, !canon.isEmpty,
                        inProgressInlineNamed[canon] == nil
                    {
                        nextInlineAnchors.append(InlineAnchor(pointer: canon, nullable: nullable))
                    }
                }
                var converted = try convertChoiceBranch(
                    options[0], base: base, name: name, reserved: reserved, depth: depth + 1,
                    reuse: reuse, hasInlineNamedAnchor: hasInlineNamedAnchor,
                    inlineAnchors: nextInlineAnchors,
                    inheritedFollowedRef: inheritedFollowedRef)
                converted.nullable = converted.nullable || nullable
                return converted
            }
            let schemaName = reserved ? name : unique(name)
            let allowOwnCanonical = reuse == .allowed && !hasInheritedBase
            let hasEligibleInlineAnchor =
                !reserved
                && (inlineAnchors.contains { !$0.pointer.isEmpty && inProgressInlineNamed[$0.pointer] == nil }
                    || (allowOwnCanonical
                        && effectiveCanonical.map { !$0.isEmpty && inProgressInlineNamed[$0] == nil } == true))
            let initialChoiceNullable: Bool
            if hasEligibleInlineAnchor && !nullable, let rawChoices = choices.arrayValue {
                initialChoiceNullable = choiceBranchesAcceptNull(
                    rawChoices, at: effectiveCanonical ?? pointer, keyword: keyword, blockedPointers: [])
            } else {
                initialChoiceNullable = nullable
            }
            let registeredInline = !reserved
                ? registerInlineNamed(
                    schemaName: schemaName, nullable: initialChoiceNullable,
                    inlineAnchors: inlineAnchors,
                    effectiveCanonical: effectiveCanonical,
                    allowOwnCanonical: allowOwnCanonical)
                : []
            let choiceHasAnchor = hasInlineNamedAnchor || !registeredInline.isEmpty
            let savedNamedGuard = (inheritedFollowedRef && choiceHasAnchor) ? enterNamedGuard() : nil
            defer {
                if let savedNamedGuard { restoreNamedGuard(savedNamedGuard) }
                unregisterInlineNamed(registeredInline)
            }
            var converted: [DynamicGenerationSchema] = []
            var nodes = 1
            var isNullable = nullable
            for (index, option) in options.enumerated() {
                recordUnguardedEdge(from: effectiveCanonical, to: option.canonicalPointer)
                let branch = try convertChoiceBranch(
                    option, base: base, name: "\(schemaName).\(index)", reserved: false, depth: depth + 1,
                    reuse: reuse, hasInlineNamedAnchor: choiceHasAnchor)
                converted.append(branch.schema)
                nodes += branch.nodeCount
                isNullable = isNullable || branch.nullable
            }
            let built = DynamicGenerationSchema(name: schemaName, description: description, anyOf: converted)
            if let promoted = finalizeInlineNamed(
                registeredInline, schemaName: schemaName, built: built, nullable: isNullable)
            {
                return promoted
            }
            return Converted(
                schema: built,
                nullable: isNullable,
                nodeCount: nodes)
        }

        private mutating func scanChoiceOptions(
            _ choices: Value, keyword: String, at pointer: String, errorPointer: String,
            effectiveCanonical: String?, skipNullCharge: Bool = false
        ) throws -> (options: [(schema: Value, pointer: String, canonicalPointer: String?)], nullable: Bool) {
            guard let choices = choices.arrayValue, !choices.isEmpty else {
                throw JSONSchemaError(
                    pointer: "\(errorPointer)/\(keyword)", reason: .invalidSchema,
                    message: "\(keyword) must be a non-empty list")
            }
            var nullable = false
            var options: [(schema: Value, pointer: String, canonicalPointer: String?)] = []
            for (index, choice) in choices.enumerated() {
                let branchPointer = "\(pointer)/\(keyword)/\(index)"
                let canonicalBranch = effectiveCanonical.map { "\($0)/\(keyword)/\(index)" }
                if Self.isNull(choice) {
                    if !skipNullCharge {
                        totalNullChoices += 1
                        if totalNullChoices > Self.maxNodes {
                            throw JSONSchemaError(
                                pointer: canonicalBranch ?? branchPointer, reason: .tooLarge,
                                message: "The schema exceeds \(Self.maxNodes) converted subschemas")
                        }
                    }
                    nullable = true
                } else {
                    options.append((choice, branchPointer, canonicalBranch))
                    if options.count > Self.maxNodes {
                        break
                    }
                }
            }
            guard !options.isEmpty else {
                throw JSONSchemaError(
                    pointer: errorPointer, reason: .unsupportedKeyword,
                    message: "A schema that accepts only null is not supported")
            }
            return (options, nullable)
        }

        private enum MergedChoiceStep {
            case notObject(chargedTypePointer: String?)
            case allOf(branch: [String: Value], reuse: NamedReferenceReuse, canonicalPointer: String?)
            case nestedChoice(
                branch: [String: Value], nextBase: ObjectBase, reuse: NamedReferenceReuse,
                canonicalPointer: String?, addedChoicePointers: [String], followedRef: Bool)
            case leaf(branch: [String: Value], resolved: ResolvedObjectBranch, reuse: NamedReferenceReuse)
        }

        private mutating func convertChoiceBranch(
            _ option: (schema: Value, pointer: String, canonicalPointer: String?), base: ObjectBase,
            name: String, reserved: Bool, depth: Int, reuse: NamedReferenceReuse,
            hasInlineNamedAnchor: Bool = false,
            inlineAnchors: [InlineAnchor] = [],
            inheritedFollowedRef: Bool = false
        ) throws -> Converted {
            let isDetached = rootHints?.detachedPointers.contains(option.pointer) ?? false
            let effectiveReuse: NamedReferenceReuse =
                (reuse == .disallowed || isDetached)
                ? .disallowed
                : ((rootHints?.rewrittenPointers.contains(option.pointer) ?? false) ? .descendantsOnly : reuse.forChild)
            let branchCanonical =
                rootHints?.canonicalPointers[option.pointer]
                ?? (isDetached ? nil : option.canonicalPointer)
            if let canon = branchCanonical, !canon.isEmpty,
                activeReferences.contains(canon) || inlinedChoicePointers.contains(canon)
            {
                throw JSONSchemaError(
                    pointer: canon, reason: .invalidReference,
                    message: "Cyclic choice $ref expansion is not supported")
            }
            if base.isEmpty {
                return try convert(
                    option.schema, at: option.pointer, name: name, reserved: reserved, depth: depth,
                    reuse: effectiveReuse,
                    canonicalPointer: branchCanonical,
                    propertyCanonicalPrefixes: rootHints?.propertyCanonicalPrefixes[option.pointer] ?? [:],
                    hasInlineNamedAnchor: hasInlineNamedAnchor,
                    inlineAnchors: inlineAnchors,
                    inheritedFollowedRef: inheritedFollowedRef,
                    skipRequiredCharge: rootHints?.prechargedRequired.contains(option.pointer) ?? false,
                    skipOrderCharge: rootHints?.prechargedOrder.contains(option.pointer) ?? false)
            }
            let savedHints = rootHints
            rootHints = nil
            defer { rootHints = savedHints }
            switch try stepMergedChoiceBranch(
                option, branchCanonical: branchCanonical, base: base, effectiveReuse: effectiveReuse
            ) {
            case .notObject(let chargedTypePointer):
                return try convert(
                    option.schema, at: option.pointer, name: name, reserved: reserved, depth: depth,
                    reuse: effectiveReuse,
                    canonicalPointer: branchCanonical,
                    hasInlineNamedAnchor: hasInlineNamedAnchor,
                    inlineAnchors: inlineAnchors,
                    inheritedFollowedRef: inheritedFollowedRef,
                    skipTypeListChargePointer: chargedTypePointer)
            case .allOf(let branch, let branchReuse, let canonicalPointer):
                return try convert(
                    .object(branch), at: option.pointer, name: name, reserved: reserved, depth: depth,
                    reuse: branchReuse, canonicalPointer: canonicalPointer)
            case .nestedChoice(
                let branch, let nextBase, let branchReuse, let canonicalPointer, let addedChoicePointers,
                let followedRef
            ):
                defer {
                    for ptr in addedChoicePointers { inlinedChoicePointers.remove(ptr) }
                }
                return try convert(
                    .object(branch), at: option.pointer, name: name, reserved: reserved, depth: depth,
                    inheritedBase: nextBase, reuse: branchReuse,
                    canonicalPointer: canonicalPointer,
                    hasInlineNamedAnchor: hasInlineNamedAnchor,
                    inlineAnchors: inlineAnchors,
                    inheritedFollowedRef: inheritedFollowedRef || followedRef)
            case .leaf(let branch, let resolved, let branchReuse):
                return try convertLeafChoiceBranch(
                    branch, resolved: resolved, base: base, pointer: option.pointer,
                    name: name, reserved: reserved, depth: depth, branchReuse: branchReuse,
                    hasInlineNamedAnchor: hasInlineNamedAnchor,
                    inlineAnchors: inlineAnchors,
                    inheritedFollowedRef: inheritedFollowedRef)
            }
        }

        private mutating func stepMergedChoiceBranch(
            _ option: (schema: Value, pointer: String, canonicalPointer: String?),
            branchCanonical: String?, base: ObjectBase, effectiveReuse: NamedReferenceReuse
        ) throws -> MergedChoiceStep {
            switch try resolveObjectChoiceBranch(
                option.schema, at: option.pointer, canonicalPointer: branchCanonical,
                blockedPointers: BlockedPointers(activeReferences, inlinedChoicePointers)
            ) {
            case .cyclicReference(let refPointer):
                throw JSONSchemaError(
                    pointer: refPointer, reason: .invalidReference,
                    message: "Cyclic choice $ref expansion is not supported")
            case .notObject(let chargedTypePointer):
                return .notObject(chargedTypePointer: chargedTypePointer)
            case .matched(let resolved):
                var branch = resolved.keywords
                let branchReuse: NamedReferenceReuse =
                    (effectiveReuse == .disallowed || resolved.redirected) ? .disallowed : .descendantsOnly
                if branch["allOf"] != nil {
                    return .allOf(branch: branch, reuse: branchReuse, canonicalPointer: resolved.canonicalPointer)
                }
                if ["anyOf", "oneOf"].contains(where: { branch[$0] != nil }) {
                    recordUnguardedEdge(from: branchCanonical, to: resolved.canonicalPointer)
                    let nextBase = try mergeObjectBase(
                        base, with: branch, at: option.pointer, canonicalPrefix: resolved.canonicalPointer)
                    branch["properties"] = nil
                    branch["required"] = nil
                    branch["x-order"] = nil
                    var addedChoicePointers: [String] = []
                    for ptr in resolved.visitedPointers where inlinedChoicePointers.insert(ptr).inserted {
                        addedChoicePointers.append(ptr)
                    }
                    if let canon = branchCanonical, !canon.isEmpty, inlinedChoicePointers.insert(canon).inserted {
                        addedChoicePointers.append(canon)
                    }
                    if let resolvedCanon = resolved.canonicalPointer, !resolvedCanon.isEmpty,
                        inlinedChoicePointers.insert(resolvedCanon).inserted
                    {
                        addedChoicePointers.append(resolvedCanon)
                    }
                    return .nestedChoice(
                        branch: branch, nextBase: nextBase, reuse: branchReuse,
                        canonicalPointer: resolved.canonicalPointer, addedChoicePointers: addedChoicePointers,
                        followedRef: resolved.followedRef)
                }
                return .leaf(branch: branch, resolved: resolved, reuse: branchReuse)
            }
        }

        private mutating func convertLeafChoiceBranch(
            _ initialBranch: [String: Value], resolved: ResolvedObjectBranch, base: ObjectBase,
            pointer: String, name: String, reserved: Bool, depth: Int, branchReuse: NamedReferenceReuse,
            hasInlineNamedAnchor: Bool = false,
            inlineAnchors: [InlineAnchor] = [],
            inheritedFollowedRef: Bool = false
        ) throws -> Converted {
            var branch = initialBranch
            let leafReuse: NamedReferenceReuse =
                (!base.propertyLayers.isEmpty && branch["properties"] != nil
                    && branch["properties"]?.objectValue == nil)
                ? .disallowed : branchReuse
            let branchHadOrder = branch["x-order"] != nil
            let inheritedPrefixes = try applyLeafObjectBase(
                base, to: &branch, at: pointer,
                chargePointer: resolved.canonicalPointer ?? pointer)
            let savedNamedGuard =
                ((resolved.followedRef || inheritedFollowedRef) && (hasInlineNamedAnchor || !inlineAnchors.isEmpty))
                ? enterNamedGuard() : nil
            let savedInlinedChoicePointers = inlinedChoicePointers
            inlinedChoicePointers = []
            defer {
                if let savedNamedGuard { restoreNamedGuard(savedNamedGuard) }
                inlinedChoicePointers = savedInlinedChoicePointers
            }
            return try convert(
                .object(branch), at: pointer, name: name, reserved: reserved, depth: depth,
                reuse: leafReuse,
                canonicalPointer: resolved.canonicalPointer,
                propertyCanonicalPrefixes: inheritedPrefixes,
                inlineAnchors: inlineAnchors,
                skipTypeListCharge: resolved.normalizedTypeArray,
                skipRequiredCharge: !base.requiredLayers.isEmpty,
                skipOrderCharge: !branchHadOrder && !(base.orderRanks?.isEmpty ?? true))
        }

        private mutating func enumeration(
            _ values: Value, _ keywords: [String: Value], at pointer: String,
            chargePointer: String? = nil, name: String, reserved: Bool, skipListCharge: Bool = false
        ) throws -> Converted {
            let errorPointer = chargePointer ?? pointer
            guard let values = values.arrayValue, !values.isEmpty else {
                throw JSONSchemaError(
                    pointer: "\(errorPointer)/enum", reason: .invalidSchema,
                    message: "enum must be a non-empty list")
            }
            if !skipListCharge {
                try addKeywordListEntries(values.count, at: "\(errorPointer)/enum")
            }
            let nullable = values.contains(.null)
            let others = values.filter { $0 != .null }
            guard !others.isEmpty else {
                throw JSONSchemaError(
                    pointer: errorPointer, reason: .unsupportedKeyword,
                    message: "A schema that accepts only null is not supported")
            }
            let strings = others.compactMap(\.stringValue)
            if strings.count == others.count {
                let schemaName = reserved ? name : unique(name)
                return Converted(
                    schema: DynamicGenerationSchema(
                        name: schemaName, description: keywords["description"]?.stringValue, anyOf: strings),
                    nullable: nullable)
            }
            // Values that are not all strings: generate their type, without the list.
            let types = Set(others.map(Self.type(of:)))
            let schema = types.count == 1 ? Self.schema(ofType: types.first!) : Self.anyJSON
            return Converted(schema: schema, nullable: nullable)
        }

        private mutating func reference(
            _ ref: String, at pointer: String, canonicalPointer: String? = nil, name: String, depth: Int,
            skipTypeListChargePointer: String? = nil
        ) throws -> Converted {
            let refErrorPointer = "\(canonicalPointer ?? pointer)/$ref"
            guard depth <= Self.maxDepth else {
                throw JSONSchemaError(
                    pointer: canonicalPointer ?? pointer, reason: .tooDeep,
                    message: "The schema is nested deeper than \(Self.maxDepth) levels")
            }
            if ref == "#" {
                return Converted(schema: DynamicGenerationSchema(referenceTo: effectiveRootName))
            }
            guard let target = try resolveLocalPointerCached(ref, at: refErrorPointer) else {
                throw JSONSchemaError(
                    pointer: refErrorPointer, reason: .invalidReference,
                    message: "Only local JSON Pointer references (#/...) to existing subschemas are supported")
            }
            guard !inlinedChoicePointers.contains(target.pointer) else {
                throw JSONSchemaError(
                    pointer: refErrorPointer, reason: .invalidReference,
                    message: "Cyclic choice $ref expansion is not supported")
            }
            guard !activeReferences.contains(target.pointer) else {
                throw JSONSchemaError(
                    pointer: refErrorPointer, reason: .invalidReference,
                    message:
                        "A recursive reference cycle must cross a named object or choice schema and an object property or array items boundary"
                )
            }
            recordUnguardedEdge(from: canonicalPointer ?? pointer, to: target.pointer)
            if let existing = namedReferences[target.pointer] {
                if reachesBlockedChoicePointer(from: target.pointer) {
                    throw JSONSchemaError(
                        pointer: refErrorPointer, reason: .invalidReference,
                        message: "Cyclic choice $ref expansion is not supported")
                }
                return Converted(
                    schema: DynamicGenerationSchema(referenceTo: existing.name),
                    nullable: existing.nullable)
            }
            if var inProgress = inProgressInlineNamed[target.pointer] {
                if reachesBlockedChoicePointer(from: target.pointer) {
                    throw JSONSchemaError(
                        pointer: refErrorPointer, reason: .invalidReference,
                        message: "Cyclic choice $ref expansion is not supported")
                }
                inProgress.referenced = true
                inProgressInlineNamed[target.pointer] = inProgress
                return Converted(
                    schema: DynamicGenerationSchema(referenceTo: inProgress.name),
                    nullable: inProgress.nullable)
            }
            if let cached = inlined[target.pointer] {
                if reachesBlockedChoicePointer(from: target.pointer) {
                    throw JSONSchemaError(
                        pointer: refErrorPointer, reason: .invalidReference,
                        message: "Cyclic choice $ref expansion is not supported")
                }
                try addNodes(cached.nodeCount, at: canonicalPointer ?? pointer)
                return cached
            }
            let savedHints = rootHints
            rootHints = nil
            defer { rootHints = savedHints }
            let targetInfo: (isNamed: Bool, nullable: Bool)
            if inProgressUnnamed.contains(target.pointer) {
                targetInfo = (false, false)
            } else {
                targetInfo = try classifyNamedTarget(
                    target.schema, initialPointer: target.pointer,
                    skipTypeListChargePointer: skipTypeListChargePointer)
            }
            if targetInfo.isNamed {
                // Reserve the name and branch-transitive nullability before converting the body
                // so recursive references resolve without unbounded recursion.
                let schemaName = unique(target.key)
                namedReferences[target.pointer] = (schemaName, targetInfo.nullable)
                inProgressNamedReferences.insert(target.pointer)
                let savedNamedGuard = enterNamedGuard()
                defer {
                    inProgressNamedReferences.remove(target.pointer)
                    restoreNamedGuard(savedNamedGuard)
                }
                let converted = try convert(
                    target.schema, at: target.pointer, name: schemaName, reserved: true, depth: depth + 1,
                    skipTypeListChargePointer: skipTypeListChargePointer)
                namedReferences[target.pointer] = (schemaName, converted.nullable)
                dependencies.append(converted.schema)
                return Converted(
                    schema: DynamicGenerationSchema(referenceTo: schemaName),
                    nullable: converted.nullable)
            }
            let insertedInProgress = inProgressUnnamed.insert(target.pointer).inserted
            activeReferences.insert(target.pointer)
            defer {
                activeReferences.remove(target.pointer)
                if insertedInProgress {
                    inProgressUnnamed.remove(target.pointer)
                }
            }
            let converted = try convert(
                target.schema, at: target.pointer, name: name, reserved: false, depth: depth + 1,
                skipTypeListChargePointer: skipTypeListChargePointer)
            inlined[target.pointer] = converted
            return converted
        }

        // MARK: - Numbers

        private func integer(_ keywords: [String: Value], at pointer: String) throws -> DynamicGenerationSchema {
            let minVal = keywords["minimum"]?.numberValue
            let maxVal = keywords["maximum"]?.numberValue
            var lower: Double?
            switch keywords["exclusiveMinimum"] {
            case .bool(true)?:
                lower = minVal.map { $0.rounded(.down) + 1 }
            case let value?:
                lower = minVal.map { $0.rounded(.up) }
                if let bound = value.numberValue {
                    lower = max(lower ?? -.infinity, bound.rounded(.down) + 1)
                }
            case nil:
                lower = minVal.map { $0.rounded(.up) }
            }
            var upper: Double?
            switch keywords["exclusiveMaximum"] {
            case .bool(true)?:
                upper = maxVal.map { $0.rounded(.up) - 1 }
            case let value?:
                upper = maxVal.map { $0.rounded(.down) }
                if let bound = value.numberValue {
                    upper = min(upper ?? .infinity, bound.rounded(.up) - 1)
                }
            case nil:
                upper = maxVal.map { $0.rounded(.down) }
            }
            if let lower, let upper, lower > upper {
                throw JSONSchemaError(
                    pointer: pointer, reason: .invalidBounds,
                    message: "The minimum is greater than the maximum")
            }
            let maxMag = Double(Self.maxIntegerGuideMagnitude)
            let minimum = lower.flatMap { abs($0) <= maxMag ? Int(exactly: $0) : nil }
            let maximum = upper.flatMap { abs($0) <= maxMag ? Int(exactly: $0) : nil }
            switch (minimum, maximum) {
            case let (minimum?, maximum?):
                return DynamicGenerationSchema(type: Int.self, guides: [.range(minimum...maximum)])
            case let (minimum?, nil):
                return DynamicGenerationSchema(type: Int.self, guides: [.minimum(minimum)])
            case let (nil, maximum?):
                return DynamicGenerationSchema(type: Int.self, guides: [.maximum(maximum)])
            case (nil, nil):
                return DynamicGenerationSchema(type: Int.self)
            }
        }

        private func number(_ keywords: [String: Value], at pointer: String) throws -> DynamicGenerationSchema {
            // Exclusive bounds are kept as inclusive: a generation guide has no exclusive form.
            let lowers = [keywords["minimum"], keywords["exclusiveMinimum"]].compactMap { $0?.numberValue }
            let uppers = [keywords["maximum"], keywords["exclusiveMaximum"]].compactMap { $0?.numberValue }
            let rawMin = lowers.max()
            let rawMax = uppers.min()
            if let rawMin, let rawMax, rawMin > rawMax {
                throw JSONSchemaError(
                    pointer: pointer, reason: .invalidBounds,
                    message: "The minimum is greater than the maximum")
            }
            let minimum = rawMin.flatMap { $0.isFinite && abs($0) <= Self.maxDoubleGuideMagnitude ? $0 : nil }
            let maximum = rawMax.flatMap { $0.isFinite && abs($0) <= Self.maxDoubleGuideMagnitude ? $0 : nil }
            switch (minimum, maximum) {
            case let (minimum?, maximum?):
                return DynamicGenerationSchema(type: Double.self, guides: [.range(minimum...maximum)])
            case let (minimum?, nil):
                return DynamicGenerationSchema(type: Double.self, guides: [.minimum(minimum)])
            case let (nil, maximum?):
                return DynamicGenerationSchema(type: Double.self, guides: [.maximum(maximum)])
            case (nil, nil):
                return DynamicGenerationSchema(type: Double.self)
            }
        }

        // MARK: - Helpers

        /// A schema that accepts any non-null JSON value.
        private static var anyJSON: DynamicGenerationSchema {
            DynamicGenerationSchema(type: GeneratedContent.self)
        }

        /// Sibling object keywords (`properties`, `required`, `x-order`) propagated into choices.
        private struct ObjectBase {
            /// Layered `properties` dictionaries with their originating canonical owner pointer
            /// (at most `maxDepth + 1` non-empty layers) so nested merges append in O(1) without
            /// copy-on-write cloning ancestor dictionaries, materializing combined properties and
            /// inherited canonical origins only at leaf branches.
            var propertyLayers: [(properties: [String: Value], canonicalPrefix: String?)]
            /// Layered `required` sets (at most `maxDepth + 1` layers) so nested merges append
            /// without copy-on-write cloning of ancestor sets.
            var requiredLayers: [Set<String>]
            /// Pre-indexed first-seen position of each key in `x-order`, so leaf merging filters
            /// `x-order` in O(P log P) over `combinedProps` instead of copying or scanning the full
            /// ancestor list on every choice branch.
            var orderRanks: [String: Int]?

            var isEmpty: Bool {
                propertyLayers.isEmpty && requiredLayers.isEmpty && (orderRanks?.isEmpty ?? true)
            }

            init(
                propertyLayers: [(properties: [String: Value], canonicalPrefix: String?)] = [],
                requiredLayers: [Set<String>] = [],
                orderRanks: [String: Int]? = nil
            ) {
                self.propertyLayers = propertyLayers
                self.requiredLayers = requiredLayers
                self.orderRanks = orderRanks
            }

            init(_ keywords: [String: Value], canonicalPrefix: String? = nil, includeOrder: Bool = true) {
                if let props = keywords["properties"]?.objectValue, !props.isEmpty {
                    self.propertyLayers = [(props, canonicalPrefix)]
                } else {
                    self.propertyLayers = []
                }
                if let rawReq = keywords["required"]?.arrayValue, !rawReq.isEmpty {
                    let keys = Set(rawReq.compactMap(\.stringValue))
                    self.requiredLayers = keys.isEmpty ? [] : [keys]
                } else {
                    self.requiredLayers = []
                }
                self.orderRanks = includeOrder ? Self.makeOrderRanks(from: keywords["x-order"]) : nil
            }

            private static func makeOrderRanks(from value: Value?) -> [String: Int]? {
                guard let array = value?.arrayValue else { return nil }
                var ranks: [String: Int] = [:]
                for (index, item) in array.enumerated() {
                    if let key = item.stringValue, ranks[key] == nil {
                        ranks[key] = index
                    }
                }
                return ranks
            }

            func isRequired(_ key: String) -> Bool {
                requiredLayers.contains { $0.contains(key) }
            }

            /// Materializes all ancestor `propertyLayers` with `branchProps` (later layers override
            /// earlier ones) alongside each inherited property's originating canonical owner prefix,
            /// returning `nil` if any layer or the combined count exceeds `maxProperties`.
            func mergedProperties(
                with branchProps: [String: Value], maxProperties: Int
            ) -> (properties: [String: Value], inheritedPrefixes: [String: String?])? {
                if branchProps.count > maxProperties { return nil }
                guard let first = propertyLayers.first else { return (branchProps, [:]) }
                if first.properties.count > maxProperties { return nil }
                var inheritedPrefixes: [String: String?] = [:]
                inheritedPrefixes.reserveCapacity(first.properties.count)
                for key in first.properties.keys {
                    inheritedPrefixes[key] = first.canonicalPrefix
                }
                if branchProps.isEmpty, propertyLayers.count == 1 {
                    return (first.properties, inheritedPrefixes)
                }
                var merged = first.properties
                for layer in propertyLayers.dropFirst() {
                    if layer.properties.count > maxProperties { return nil }
                    for (k, v) in layer.properties {
                        merged[k] = v
                        inheritedPrefixes[k] = layer.canonicalPrefix
                        if merged.count > maxProperties { return nil }
                    }
                }
                for (k, v) in branchProps {
                    merged[k] = v
                    inheritedPrefixes.removeValue(forKey: k)
                    if merged.count > maxProperties { return nil }
                }
                return (merged, inheritedPrefixes)
            }

            /// Combines `self` with `branch`'s own object keywords in O(1) for `propertyLayers`,
            /// returning `nil` if any single property layer exceeds `maxProperties`.
            func merged(
                with branch: [String: Value], canonicalPrefix: String? = nil,
                maxProperties: Int, includeOrder: Bool = true
            ) -> ObjectBase? {
                let branchProps = branch["properties"]?.objectValue ?? [:]
                if branchProps.count > maxProperties
                    || propertyLayers.contains(where: { $0.properties.count > maxProperties })
                {
                    return nil
                }
                var combinedPropertyLayers = propertyLayers
                if !branchProps.isEmpty {
                    combinedPropertyLayers.append((branchProps, canonicalPrefix))
                }
                var combinedLayers = requiredLayers
                if let branchReq = branch["required"]?.arrayValue, !branchReq.isEmpty {
                    let keys = Set(branchReq.compactMap(\.stringValue))
                    if !keys.isEmpty {
                        combinedLayers.append(keys)
                    }
                }
                let nextOrderRanks: [String: Int]?
                if !includeOrder {
                    nextOrderRanks = nil
                } else if let branchOrder = branch["x-order"] {
                    nextOrderRanks = Self.makeOrderRanks(from: branchOrder)
                } else {
                    nextOrderRanks = orderRanks
                }
                return ObjectBase(
                    propertyLayers: combinedPropertyLayers,
                    requiredLayers: combinedLayers,
                    orderRanks: nextOrderRanks)
            }
        }

        /// Merges sibling `base` keywords into a leaf object `branch`, filtering `required` and
        /// `x-order` keys to properties present on the merged leaf. Returns per-property canonical
        /// owner prefixes for inherited keys, or `nil` if property count exceeds `maxProperties`.
        private static func applyLeafObjectBase(
            _ base: ObjectBase, to branch: inout [String: Value], maxProperties: Int
        ) -> [String: String?]? {
            guard !base.isEmpty else { return [:] }
            let branchProps = branch["properties"]?.objectValue ?? [:]
            guard let (combinedProps, inheritedPrefixes) = base.mergedProperties(
                with: branchProps, maxProperties: maxProperties)
            else {
                return nil
            }
            if !combinedProps.isEmpty {
                branch["properties"] = .object(combinedProps)
            }
            if !base.requiredLayers.isEmpty {
                if combinedProps.isEmpty {
                    branch["required"] = nil
                } else {
                    var matched = Set<String>()
                    var combinedReq: [Value] = []
                    for key in combinedProps.keys.sorted() where base.isRequired(key) {
                        if matched.insert(key).inserted {
                            combinedReq.append(.string(key))
                        }
                    }
                    for item in branch["required"]?.arrayValue ?? [] {
                        if let key = item.stringValue, combinedProps[key] != nil, matched.insert(key).inserted {
                            combinedReq.append(.string(key))
                        }
                    }
                    branch["required"] = combinedReq.isEmpty ? nil : .array(combinedReq)
                }
            }
            if branch["type"] == nil, !base.propertyLayers.isEmpty || !base.requiredLayers.isEmpty {
                branch["type"] = .string("object")
            }
            if branch["x-order"] == nil, let orderRanks = base.orderRanks, !orderRanks.isEmpty,
                !combinedProps.isEmpty
            {
                let filteredOrder = combinedProps.keys
                    .compactMap { key in orderRanks[key].map { (key, $0) } }
                    .sorted { $0.1 < $1.1 }
                    .map { Value.string($0.0) }
                if !filteredOrder.isEmpty {
                    branch["x-order"] = .array(filteredOrder)
                }
            }
            return inheritedPrefixes
        }

        /// Schema keywords inspected for object choice branches; projecting to this fixed set
        /// avoids copy-on-write cloning of large ignored extension dictionaries on `$ref` targets.
        private static let objectChoiceKeywords = [
            "type", "properties", "required", "x-order", "description",
            "additionalProperties", "patternProperties", "minProperties",
            "anyOf", "oneOf", "allOf",
        ]

        private static func chargeListEntries(
            _ count: Int, at pointer: String, counter: inout Int
        ) throws {
            guard count > 0 else { return }
            counter += count
            if counter > maxKeywordListEntries {
                throw JSONSchemaError(
                    pointer: pointer, reason: .tooLarge,
                    message: "The schema exceeds \(maxKeywordListEntries) keyword list entries")
            }
        }

        private mutating func resolveObjectChoiceBranch(
            _ option: Value, at initialPointer: String, canonicalPointer: String? = nil,
            chargeIsNamed: Bool = false, blockedPointers: BlockedPointers = BlockedPointers()
        ) throws -> ResolvedChoiceBranch {
            let doc = document
            if chargeIsNamed {
                return try Self.resolveObjectChoiceBranch(
                    option, at: initialPointer, canonicalPointer: canonicalPointer,
                    blockedPointers: blockedPointers,
                    resolvePointer: { try Self.resolveLocalPointerCached($0, at: $1, in: doc, cache: &resolvedPointers) },
                    chargeListEntries: { try Self.chargeListEntries($0, at: $1, counter: &isNamedKeywordListEntries) })
            }
            return try Self.resolveObjectChoiceBranch(
                option, at: initialPointer, canonicalPointer: canonicalPointer,
                blockedPointers: blockedPointers,
                resolvePointer: { try Self.resolveLocalPointerCached($0, at: $1, in: doc, cache: &resolvedPointers) },
                chargeListEntries: { try Self.chargeListEntries($0, at: $1, counter: &totalKeywordListEntries) })
        }

        /// Resolves `option` (following local non-root `$ref`s and single-item `allOf`s) when it
        /// represents an object schema into which sibling base properties can be merged.
        private static func resolveObjectChoiceBranch(
            _ option: Value, at initialPointer: String,
            canonicalPointer: String? = nil,
            blockedPointers: BlockedPointers = BlockedPointers(),
            resolvePointer: (String, String) throws -> ResolvedReference?,
            chargeListEntries: (Int, String) throws -> Void
        ) rethrows -> ResolvedChoiceBranch {
            guard let initial = option.objectValue else { return .notObject(chargedTypePointer: nil) }
            let overrideDescription = initial["description"]
            var current = initial
            var currentPointer = initialPointer
            var canonicalCurrent = canonicalPointer
            var lastRefPointer: String?
            var visited = Set<String>()
            var steps = 0
            while true {
                guard steps <= maxDepth else { return .notObject(chargedTypePointer: nil) }
                if let refValue = current["$ref"] {
                    let refPointer = "\(canonicalCurrent ?? currentPointer)/$ref"
                    guard let ref = refValue.stringValue, ref != "#",
                        let resolved = try resolvePointer(ref, refPointer)
                    else {
                        return .notObject(chargedTypePointer: nil)
                    }
                    if let canon = canonicalCurrent, !canon.isEmpty {
                        visited.insert(canon)
                    }
                    if blockedPointers.contains(resolved.pointer) || !visited.insert(resolved.pointer).inserted {
                        return .cyclicReference(pointer: refPointer)
                    }
                    guard let target = resolved.schema.objectValue else {
                        return .notObject(chargedTypePointer: nil)
                    }
                    current = target
                    lastRefPointer = refPointer
                    currentPointer = resolved.pointer
                    canonicalCurrent = resolved.pointer
                    steps += 1
                    continue
                }
                if let allOf = current["allOf"]?.arrayValue, allOf.count == 1 {
                    if allOf[0] == .bool(true) {
                        return .notObject(chargedTypePointer: nil)
                    }
                    if let single = allOf[0].objectValue {
                        if let canon = canonicalCurrent {
                            if !canon.isEmpty {
                                visited.insert(canon)
                            }
                            let nextCanon = "\(canon)/allOf/0"
                            if blockedPointers.contains(nextCanon) || !visited.insert(nextCanon).inserted {
                                return .cyclicReference(pointer: lastRefPointer ?? nextCanon)
                            }
                            canonicalCurrent = nextCanon
                        }
                        current = single
                        currentPointer = "\(currentPointer)/allOf/0"
                        steps += 1
                        continue
                    }
                }
                break
            }
            if let canon = canonicalCurrent, !canon.isEmpty {
                visited.insert(canon)
            }
            if let allOf = current["allOf"] {
                return .matched(
                    ResolvedObjectBranch(
                        keywords: ["allOf": allOf],
                        pointer: currentPointer,
                        canonicalPointer: canonicalCurrent,
                        redirected: steps > 0,
                        followedRef: lastRefPointer != nil,
                        normalizedTypeArray: false,
                        visitedPointers: visited))
            }
            if current["enum"] != nil || current["const"] != nil || current["items"] != nil {
                return .notObject(chargedTypePointer: nil)
            }
            let normalizedType: Value?
            var normalizedTypeArray = false
            switch current["type"] {
            case nil:
                normalizedType = nil
            case .string("object")?:
                normalizedType = .string("object")
            case .array(let list)?:
                try chargeListEntries(list.count, "\(canonicalCurrent ?? currentPointer)/type")
                var hasObject = false
                var hasNull = false
                for item in list {
                    if item == .string("object") {
                        hasObject = true
                    } else if item == .string("null") {
                        hasNull = true
                    } else {
                        return .notObject(chargedTypePointer: currentPointer)
                    }
                }
                guard hasObject else { return .notObject(chargedTypePointer: currentPointer) }
                normalizedType = hasNull ? .array([.string("object"), .string("null")]) : .string("object")
                normalizedTypeArray = true
            default:
                return .notObject(chargedTypePointer: nil)
            }
            var projected: [String: Value] = [:]
            projected.reserveCapacity(objectChoiceKeywords.count)
            for key in objectChoiceKeywords {
                if let value = current[key] {
                    projected[key] = value
                }
            }
            if let normalizedType {
                projected["type"] = normalizedType
            }
            if let overrideDescription, projected["description"] == nil {
                projected["description"] = overrideDescription
            }
            return .matched(
                ResolvedObjectBranch(
                    keywords: projected,
                    pointer: currentPointer,
                    canonicalPointer: canonicalCurrent,
                    redirected: steps > 0,
                    followedRef: lastRefPointer != nil,
                    normalizedTypeArray: normalizedTypeArray,
                    visitedPointers: visited))
        }

        private static func resolveLocalPointerCached(
            _ ref: String, at pointer: String, in document: Value,
            cache: inout [String: ResolvedReference?]
        ) throws -> ResolvedReference? {
            if let cached = cache[ref] {
                return cached
            }
            guard cache.count < maxResolvedPointers else {
                throw JSONSchemaError(
                    pointer: pointer, reason: .tooLarge,
                    message: "The schema exceeds \(maxResolvedPointers) unique $ref resolutions")
            }
            let resolved = resolveLocalPointer(ref, in: document)
            cache[ref] = resolved
            return resolved
        }

        private mutating func resolveLocalPointerCached(
            _ ref: String, at pointer: String
        ) throws -> ResolvedReference? {
            try Self.resolveLocalPointerCached(ref, at: pointer, in: document, cache: &resolvedPointers)
        }

        /// Resolves a local JSON Pointer URI fragment (`#/...`, RFC 6901 §6) in `document`.
        static func resolveLocalPointer(_ ref: String, in document: Value) -> ResolvedReference? {
            guard ref.utf8.starts(with: "#/".utf8) else { return nil }
            let rawPointer = ref[ref.utf8.index(after: ref.startIndex)...]
            let decodedPointer: String
            if rawPointer.utf8.contains(UInt8(ascii: "%")) {
                decodedPointer = String(rawPointer).removingPercentEncoding ?? String(rawPointer)
                guard decodedPointer.utf8.first == UInt8(ascii: "/") else { return nil }
            } else {
                decodedPointer = String(rawPointer)
            }
            var current = document
            var segments: [String] = []
            let utf8 = decodedPointer.utf8
            var segmentStart = utf8.index(after: utf8.startIndex)
            while true {
                let slashIndex = utf8[segmentStart...].firstIndex(of: UInt8(ascii: "/"))
                let raw = slashIndex.map { decodedPointer[segmentStart..<$0] } ?? decodedPointer[segmentStart...]
                let segment: String
                if raw.utf8.contains(UInt8(ascii: "~")) {
                    segment = String(raw)
                        .replacingOccurrences(of: "~1", with: "/", options: .literal)
                        .replacingOccurrences(of: "~0", with: "~", options: .literal)
                } else {
                    segment = String(raw)
                }
                segments.append(segment)
                switch current {
                case .object(let dict):
                    guard let next = dict[segment] else { return nil }
                    current = next
                case .array(let array):
                    guard let index = Self.arrayIndex(segment), array.indices.contains(index) else { return nil }
                    current = array[index]
                default:
                    return nil
                }
                guard let slashIndex else { break }
                segmentStart = utf8.index(after: slashIndex)
            }
            let canonicalPointer = "/" + segments.map(escaped).joined(separator: "/")
            return ResolvedReference(
                pointer: canonicalPointer,
                key: segments.last ?? "Schema",
                schema: current)
        }

        /// Parses an RFC 6901 §4 array index (`"0"` or `[1-9][0-9]*`) so each array element has
        /// one canonical JSON Pointer.
        private static func arrayIndex(_ segment: String) -> Int? {
            if segment == "0" { return 0 }
            guard let first = segment.utf8.first, first >= UInt8(ascii: "1"), first <= UInt8(ascii: "9"),
                segment.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") })
            else {
                return nil
            }
            return Int(segment)
        }

        /// A name that no other schema of the document has.
        private mutating func unique(_ base: String) -> String {
            var candidate = base
            var suffix = 2
            while !usedNames.insert(candidate).inserted {
                candidate = "\(base)_\(suffix)"
                suffix += 1
            }
            return candidate
        }

        private mutating func chargeIsNamedListEntries(_ count: Int, at pointer: String) throws {
            guard count > 0 else { return }
            isNamedKeywordListEntries += count
            if isNamedKeywordListEntries > Self.maxKeywordListEntries {
                throw JSONSchemaError(
                    pointer: pointer, reason: .tooLarge,
                    message: "The schema exceeds \(Self.maxKeywordListEntries) keyword list entries")
            }
        }

        private mutating func recordUnguardedEdge(from source: String?, to target: String?) {
            guard let source, !source.isEmpty, let target, !target.isEmpty, source != target else { return }
            unguardedChoiceEdges[source, default: []].insert(target)
        }

        private func reachesBlockedChoicePointer(from start: String) -> Bool {
            guard !start.isEmpty, !inlinedChoicePointers.isEmpty else {
                return false
            }
            var visited: Set<String> = [start]
            var stack: [String] = [start]
            while let node = stack.popLast() {
                if inlinedChoicePointers.contains(node) {
                    return true
                }
                guard let neighbors = unguardedChoiceEdges[node] else { continue }
                for next in neighbors where visited.insert(next).inserted {
                    stack.append(next)
                }
            }
            return false
        }

        /// Whether a subschema converts to a named `DynamicGenerationSchema`, which can be referenced.
        ///
        /// Bounded by `maxDepth` and visited `$ref` pointers (which return `false` on cycles), plus
        /// separate keyword-list and null-choice budgets so oversized or repeated lists fail fast with
        /// `.tooLarge` without double-counting against the conversion pass that immediately follows.
        mutating func isNamed(
            _ schema: Value, initialPointer: String,
            skipTypeListChargePointer: String? = nil
        ) throws -> Bool {
            try classifyNamedTarget(
                schema, initialPointer: initialPointer,
                skipTypeListChargePointer: skipTypeListChargePointer,
                computeNullable: false
            ).isNamed
        }

        /// Classifies whether `schema` converts to a named `DynamicGenerationSchema` and, when
        /// `computeNullable` is `true`, computes its branch-transitive nullability (delegating
        /// multi-branch choices to `choiceBranchesAcceptNull` with isolated memoization and budgets).
        private mutating func classifyNamedTarget(
            _ schema: Value, initialPointer: String,
            skipTypeListChargePointer initialSkipPointer: String? = nil,
            computeNullable: Bool = true
        ) throws -> (isNamed: Bool, nullable: Bool) {
            var current = schema
            var pointer = initialPointer
            var depth = 0
            var inheritedHasProperties = false
            var inheritedHasRequired = false
            var inheritedHasOrder = false
            var inheritedNullable = false
            var skipTypeListCharge = false
            var skipTypeListChargePointer = initialSkipPointer
            var visited: Set<String> = initialPointer.isEmpty ? [] : [initialPointer]
            while true {
                guard depth <= Self.maxDepth, let keywords = current.objectValue else { return (false, false) }
                if !pointer.isEmpty {
                    visited.insert(pointer)
                }
                if keywords["$ref"] != nil { return (false, false) }
                if let allOf = keywords["allOf"] {
                    guard let schemas = allOf.arrayValue, schemas.count == 1 else { return (false, false) }
                    let childPointer = "\(pointer)/allOf/0"
                    guard !visited.contains(childPointer), !activeReferences.contains(childPointer),
                        !inlinedChoicePointers.contains(childPointer)
                    else {
                        return (false, false)
                    }
                    current = schemas[0]
                    pointer = childPointer
                    depth += 1
                    skipTypeListCharge = false
                    continue
                }
                if let keyword = ["anyOf", "oneOf"].first(where: { keywords[$0] != nil }) {
                    guard let choices = keywords[keyword]?.arrayValue else { return (false, false) }
                    var singleOption: (schema: Value, index: Int)?
                    var nonNullCount = 0
                    var sawNull = false
                    for (index, option) in choices.enumerated() {
                        if Self.isNull(option) {
                            isNamedNullChoices += 1
                            if isNamedNullChoices > Self.maxNodes {
                                throw JSONSchemaError(
                                    pointer: "\(pointer)/\(keyword)/\(index)", reason: .tooLarge,
                                    message: "The schema exceeds \(Self.maxNodes) converted subschemas")
                            }
                            sawNull = true
                            continue
                        }
                        nonNullCount += 1
                        if nonNullCount > 1 {
                            guard computeNullable else { return (true, false) }
                            if inheritedNullable || sawNull {
                                return (true, true)
                            }
                            let trailingEnd = min(choices.count, Self.maxNodes)
                            if (index + 1) < trailingEnd,
                                choices[(index + 1)..<trailingEnd].contains(where: Self.isNull)
                            {
                                return (true, true)
                            }
                            return (
                                true,
                                choiceBranchesAcceptNull(
                                    choices, at: pointer, keyword: keyword, blockedPointers: visited)
                            )
                        }
                        singleOption = (option, index)
                    }
                    guard let only = singleOption else { return (false, false) }
                    let onlyPointer = "\(pointer)/\(keyword)/\(only.index)"
                    guard !visited.contains(onlyPointer), !activeReferences.contains(onlyPointer),
                        !inlinedChoicePointers.contains(onlyPointer)
                    else {
                        return (false, false)
                    }
                    let nextHasProps =
                        inheritedHasProperties || !(keywords["properties"]?.objectValue?.isEmpty ?? true)
                    var nextHasReq = inheritedHasRequired
                    if !nextHasReq, let rawReq = keywords["required"]?.arrayValue, !rawReq.isEmpty {
                        try chargeIsNamedListEntries(rawReq.count, at: "\(pointer)/required")
                        nextHasReq = rawReq.contains { $0.stringValue != nil }
                    }
                    let nextHasOrder: Bool
                    if let branchOrder = keywords["x-order"] {
                        if let rawOrder = branchOrder.arrayValue {
                            try chargeIsNamedListEntries(rawOrder.count, at: "\(pointer)/x-order")
                            nextHasOrder = rawOrder.contains { $0.stringValue != nil }
                        } else {
                            nextHasOrder = false
                        }
                    } else {
                        nextHasOrder = inheritedHasOrder
                    }
                    inheritedNullable = inheritedNullable || sawNull
                    var chargedFallbackTypePointer: String?
                    if nextHasProps || nextHasReq || nextHasOrder {
                        switch try resolveObjectChoiceBranch(
                            only.schema, at: onlyPointer, canonicalPointer: onlyPointer, chargeIsNamed: true,
                            blockedPointers: BlockedPointers(activeReferences, inlinedChoicePointers, visited)
                        ) {
                        case .cyclicReference:
                            return (false, false)
                        case .matched(let resolved):
                            visited.formUnion(resolved.visitedPointers)
                            current = .object(resolved.keywords)
                            pointer = resolved.pointer
                            depth += 1
                            inheritedHasProperties = nextHasProps
                            inheritedHasRequired = nextHasReq
                            inheritedHasOrder = nextHasOrder
                            skipTypeListCharge = resolved.normalizedTypeArray
                            skipTypeListChargePointer = nil
                            continue
                        case .notObject(let chargedTypePointer):
                            chargedFallbackTypePointer = chargedTypePointer
                        }
                    }
                    current = only.schema
                    pointer = onlyPointer
                    depth += 1
                    inheritedHasProperties = false
                    inheritedHasRequired = false
                    inheritedHasOrder = false
                    skipTypeListCharge = false
                    skipTypeListChargePointer = chargedFallbackTypePointer ?? skipTypeListChargePointer
                    continue
                }
                if let enumValue = keywords["enum"] {
                    guard let values = enumValue.arrayValue else { return (false, false) }
                    try chargeIsNamedListEntries(values.count, at: "\(pointer)/enum")
                    var hasNonNull = false
                    var hasNull = false
                    for value in values {
                        if value == .null {
                            hasNull = true
                            continue
                        }
                        guard value.stringValue != nil else { return (false, false) }
                        hasNonNull = true
                    }
                    return (hasNonNull, hasNonNull && (inheritedNullable || hasNull))
                }
                if keywords["const"] != nil { return (false, false) }
                let inheritedHasBase = inheritedHasProperties || inheritedHasRequired
                var types: [String]
                switch keywords["type"] {
                case .string(let type)?:
                    types = [type]
                case .array(let list)?:
                    if !skipTypeListCharge, pointer != skipTypeListChargePointer {
                        try chargeIsNamedListEntries(list.count, at: "\(pointer)/type")
                    }
                    let rawTypes = list.compactMap(\.stringValue)
                    guard rawTypes.count == list.count else { return (false, false) }
                    var seen = Set<String>()
                    types = rawTypes.filter { seen.insert($0).inserted }
                case nil:
                    types = (keywords["properties"] != nil || inheritedHasBase) ? ["object"] : []
                default:
                    return (false, false)
                }
                let hadNull = types.contains("null")
                types.removeAll { $0 == "null" }
                if types.count > 1 { return (true, inheritedNullable || hadNull) }
                guard types == ["object"] else { return (false, false) }
                let properties = keywords["properties"]?.objectValue ?? [:]
                let named = !properties.isEmpty || inheritedHasProperties
                    || (keywords["additionalProperties"] == .bool(false) && keywords["patternProperties"] == nil)
                return (named, named && (inheritedNullable || hadNull))
            }
        }

        /// Checks whether any branch of a multi-branch `anyOf`/`oneOf` accepts `null` so
        /// `reference()` reserves matching nullability for self-recursive named choices before
        /// converting their bodies.
        ///
        /// Uses an iterative depth-independent Tarjan SCC pass backed by `nullabilityProbe` so
        /// inline and `$ref` canonical pointers are deduplicated, `$ref` DAGs and cycles stay
        /// linear across calls, and conversion budgets / `resolvedPointers` error ordering remain
        /// untouched.
        private mutating func choiceBranchesAcceptNull(
            _ choices: [Value], at choicePointer: String, keyword: String, blockedPointers: Set<String>
        ) -> Bool {
            enum Pending {
                case single(Value, pointer: String?)
                case choices([Value], nextIndex: Int, basePointer: String?)
                case done
            }
            struct Frame {
                let pointer: String?
                let index: Int
                var lowlink: Int
                var nullable: Bool
                var tainted: Bool
                var pending: Pending
            }
            enum PushOutcome {
                case resolved(nullable: Bool, tainted: Bool)
                case onStack(index: Int)
                case pushed
                case budgetExceeded
            }

            var frames: [Frame] = []
            var sccStack: [String] = []
            var onStackIndex: [String: Int] = [:]
            var localCleanFalse: Set<String> = []
            var localTaintedFalse: Set<String> = []
            var localMemoBytes = 0
            var liveStackBytes = 0
            var nextIndex = 0

            func recordLocalFalse(_ ptr: String, tainted: Bool) {
                let bytes = ptr.utf8.count
                guard bytes <= NullabilityProbeState.maxSinglePointerBytes,
                    bytes <= NullabilityProbeState.maxLiveStackBytes - localMemoBytes
                else {
                    return
                }
                let inserted = tainted ? localTaintedFalse.insert(ptr).inserted : localCleanFalse.insert(ptr).inserted
                if inserted {
                    localMemoBytes += bytes
                }
            }

            func memoizeFalse(_ ptr: String) {
                if !nullabilityProbe.storeMemo(false, for: ptr) {
                    recordLocalFalse(ptr, tainted: false)
                }
            }

            func appendFrame(pointer: String?, tainted: Bool, pending: Pending) -> Bool {
                let idx: Int
                let trackedPointer: String?
                if let ptr = pointer, !ptr.isEmpty, ptr.utf8.count <= NullabilityProbeState.maxSinglePointerBytes {
                    let bytes = ptr.utf8.count
                    guard bytes <= NullabilityProbeState.maxLiveStackBytes - liveStackBytes else {
                        return false
                    }
                    idx = nextIndex
                    nextIndex += 1
                    sccStack.append(ptr)
                    onStackIndex[ptr] = idx
                    liveStackBytes += bytes
                    trackedPointer = ptr
                } else {
                    idx = Int.max
                    trackedPointer = nil
                }
                frames.append(
                    Frame(
                        pointer: trackedPointer, index: idx, lowlink: idx,
                        nullable: false, tainted: tainted, pending: pending))
                return true
            }

            func push(_ initialSchema: Value, pointer initialPointer: String?) -> PushOutcome {
                var current = initialSchema
                var currentPointer = initialPointer
                while true {
                    let pointerSteps = (currentPointer?.utf8.count ?? 0) / 512
                    guard nullabilityProbe.chargeSteps(1 + pointerSteps) else {
                        return .budgetExceeded
                    }
                    if let ptr = currentPointer, !ptr.isEmpty {
                        if let existing = namedReferences[ptr] {
                            let provisionalFalse = !existing.nullable && inProgressNamedReferences.contains(ptr)
                            return .resolved(nullable: existing.nullable, tainted: provisionalFalse)
                        }
                        if let inProgress = inProgressInlineNamed[ptr] {
                            return .resolved(nullable: inProgress.nullable, tainted: !inProgress.nullable)
                        }
                        if let cached = inlined[ptr] {
                            return .resolved(nullable: cached.nullable, tainted: false)
                        }
                        if let memo = nullabilityProbe.memoByPointer[ptr] {
                            return .resolved(nullable: memo, tainted: false)
                        }
                        if localCleanFalse.contains(ptr) {
                            return .resolved(nullable: false, tainted: false)
                        }
                        if localTaintedFalse.contains(ptr) {
                            return .resolved(nullable: false, tainted: true)
                        }
                        if (activeReferences.contains(ptr) && !guardedActiveReferences.contains(ptr))
                            || inlinedChoicePointers.contains(ptr) || blockedPointers.contains(ptr)
                        {
                            return .resolved(nullable: false, tainted: true)
                        }
                        if let stackIdx = onStackIndex[ptr] {
                            return .onStack(index: stackIdx)
                        }
                    }
                    guard let keywords = current.objectValue else {
                        if let ptr = currentPointer, !ptr.isEmpty {
                            memoizeFalse(ptr)
                        }
                        return .resolved(nullable: false, tainted: false)
                    }
                    if let refValue = keywords["$ref"] {
                        guard let ref = refValue.stringValue, ref != "#" else {
                            if let ptr = currentPointer, !ptr.isEmpty {
                                memoizeFalse(ptr)
                            }
                            return .resolved(nullable: false, tainted: false)
                        }
                        let lookup = probeResolveRef(ref)
                        if lookup.budgetExceeded {
                            return .budgetExceeded
                        }
                        guard let target = lookup.target else {
                            if let ptr = currentPointer, !ptr.isEmpty {
                                if lookup.capped {
                                    recordLocalFalse(ptr, tainted: true)
                                } else {
                                    memoizeFalse(ptr)
                                }
                            }
                            return .resolved(nullable: false, tainted: lookup.capped)
                        }
                        if let ptr = currentPointer, !ptr.isEmpty {
                            guard appendFrame(
                                pointer: ptr, tainted: false,
                                pending: .single(target.schema, pointer: target.pointer))
                            else {
                                return .budgetExceeded
                            }
                            return .pushed
                        }
                        current = target.schema
                        currentPointer = target.pointer
                        continue
                    }
                    if let allOfValue = keywords["allOf"] {
                        guard let schemas = allOfValue.arrayValue, schemas.count == 1 else {
                            if let ptr = currentPointer, !ptr.isEmpty {
                                memoizeFalse(ptr)
                            }
                            return .resolved(nullable: false, tainted: false)
                        }
                        let childPointer = Self.boundedChildPointer(currentPointer, suffix: "/allOf/0")
                        if let ptr = currentPointer, !ptr.isEmpty {
                            guard appendFrame(
                                pointer: ptr, tainted: false,
                                pending: .single(schemas[0], pointer: childPointer))
                            else {
                                return .budgetExceeded
                            }
                            return .pushed
                        }
                        current = schemas[0]
                        currentPointer = childPointer
                        continue
                    }
                    if let nestedKeyword = ["anyOf", "oneOf"].first(where: { keywords[$0] != nil }) {
                        guard let nested = keywords[nestedKeyword]?.arrayValue, !nested.isEmpty else {
                            if let ptr = currentPointer, !ptr.isEmpty {
                                memoizeFalse(ptr)
                            }
                            return .resolved(nullable: false, tainted: false)
                        }
                        let nextBase = Self.boundedChildPointer(currentPointer, suffix: "/\(nestedKeyword)")
                        guard appendFrame(
                            pointer: currentPointer, tainted: false,
                            pending: .choices(nested, nextIndex: 0, basePointer: nextBase))
                        else {
                            return .budgetExceeded
                        }
                        return .pushed
                    }
                    let leaf = probeLeafNullable(keywords)
                    if leaf.capped {
                        if let ptr = currentPointer, !ptr.isEmpty {
                            recordLocalFalse(ptr, tainted: true)
                        }
                        return .resolved(nullable: false, tainted: true)
                    }
                    if let ptr = currentPointer, !ptr.isEmpty {
                        if leaf.nullable {
                            nullabilityProbe.storeMemo(true, for: ptr)
                        } else {
                            memoizeFalse(ptr)
                        }
                    }
                    return .resolved(nullable: leaf.nullable, tainted: false)
                }
            }

            let boundedChoicePointer =
                choicePointer.utf8.count <= NullabilityProbeState.maxSinglePointerBytes ? choicePointer : nil
            let rootBase = Self.boundedChildPointer(boundedChoicePointer, suffix: "/\(keyword)")
            _ = appendFrame(pointer: nil, tainted: false, pending: .choices(choices, nextIndex: 0, basePointer: rootBase))

            while !frames.isEmpty {
                let topIdx = frames.count - 1
                var nextChild: (Value, String?)?
                if !frames[topIdx].nullable {
                    switch frames[topIdx].pending {
                    case .done:
                        break
                    case .single(let childSchema, let childPointer):
                        frames[topIdx].pending = .done
                        nextChild = (childSchema, childPointer)
                    case .choices(let list, let nextIdx, let basePointer) where nextIdx < list.count:
                        frames[topIdx].pending = .choices(list, nextIndex: nextIdx + 1, basePointer: basePointer)
                        let childPointer = Self.boundedChildPointer(basePointer, suffix: "/\(nextIdx)")
                        nextChild = (list[nextIdx], childPointer)
                    case .choices:
                        break
                    }
                }
                if let (childSchema, childPointer) = nextChild {
                    switch push(childSchema, pointer: childPointer) {
                    case .resolved(let nullable, let childTainted):
                        if nullable { frames[topIdx].nullable = true }
                        if childTainted { frames[topIdx].tainted = true }
                    case .onStack(let backIdx):
                        frames[topIdx].lowlink = min(frames[topIdx].lowlink, backIdx)
                    case .pushed:
                        break
                    case .budgetExceeded:
                        return false
                    }
                    continue
                }

                let finished = frames.removeLast()
                var returnedLowlink = finished.lowlink
                if let ptr = finished.pointer, !ptr.isEmpty, finished.lowlink == finished.index {
                    let canMemoize = finished.nullable || !finished.tainted
                    while let popped = sccStack.popLast() {
                        onStackIndex.removeValue(forKey: popped)
                        liveStackBytes -= popped.utf8.count
                        if canMemoize {
                            if finished.nullable {
                                nullabilityProbe.storeMemo(true, for: popped)
                            } else {
                                memoizeFalse(popped)
                            }
                        } else if !finished.nullable {
                            recordLocalFalse(popped, tainted: true)
                        }
                        if popped == ptr { break }
                    }
                    returnedLowlink = Int.max
                }
                if frames.isEmpty { return finished.nullable }
                let parentIdx = frames.count - 1
                frames[parentIdx].lowlink = min(frames[parentIdx].lowlink, returnedLowlink)
                if finished.nullable { frames[parentIdx].nullable = true }
                if finished.tainted { frames[parentIdx].tainted = true }
            }
            return false
        }

        private static func boundedChildPointer(_ base: String?, suffix: String) -> String? {
            guard let base, !base.isEmpty else { return nil }
            guard base.utf8.count <= NullabilityProbeState.maxSinglePointerBytes - suffix.utf8.count else {
                return nil
            }
            return base + suffix
        }

        private mutating func probeResolveRef(
            _ ref: String
        ) -> (target: ResolvedReference?, capped: Bool, budgetExceeded: Bool) {
            let byteCount = ref.utf8.count
            guard byteCount <= NullabilityProbeState.maxSinglePointerBytes else {
                return (nil, true, false)
            }
            let pointerSteps = byteCount / 512
            if pointerSteps > 0, !nullabilityProbe.chargeSteps(pointerSteps) {
                return (nil, true, true)
            }
            let resolved: ResolvedReference?
            if let cached = resolvedPointers[ref] {
                resolved = cached
            } else if let cached = nullabilityProbe.resolvedPointers[ref] {
                resolved = cached
            } else {
                guard nullabilityProbe.resolvedPointers.count < Self.maxResolvedPointers,
                    byteCount <= NullabilityProbeState.maxParsedPointerBytes - nullabilityProbe.parsedPointerBytes
                else {
                    return (nil, true, false)
                }
                nullabilityProbe.parsedPointerBytes += byteCount
                resolved = Self.resolveLocalPointer(ref, in: document)
                nullabilityProbe.resolvedPointers[ref] = resolved
            }
            if let target = resolved, target.pointer.utf8.count > NullabilityProbeState.maxSinglePointerBytes {
                return (nil, true, false)
            }
            return (resolved, false, false)
        }

        private mutating func probeLeafNullable(_ keywords: [String: Value]) -> (nullable: Bool, capped: Bool) {
            if let enumValue = keywords["enum"] {
                guard let values = enumValue.arrayValue, !values.isEmpty else { return (false, false) }
                guard values.count <= Self.maxKeywordListEntries - nullabilityProbe.listEntries else {
                    return (false, true)
                }
                nullabilityProbe.listEntries += values.count
                return (values.contains(.null), false)
            }
            if let constValue = keywords["const"] {
                return (constValue == .null, false)
            }
            switch keywords["type"] {
            case .string("null")?:
                return (true, false)
            case .array(let list)?:
                guard list.count <= Self.maxKeywordListEntries - nullabilityProbe.listEntries else {
                    return (false, true)
                }
                nullabilityProbe.listEntries += list.count
                var hasNull = false
                for entry in list {
                    guard let typeName = entry.stringValue else { return (false, false) }
                    if typeName == "null" { hasNull = true }
                }
                return (hasNull, false)
            default:
                return (false, false)
            }
        }

        static func isNull(_ schema: Value) -> Bool {
            guard let keywords = schema.objectValue else { return false }
            if keywords["$ref"] != nil || keywords["allOf"] != nil || keywords["anyOf"] != nil
                || keywords["oneOf"] != nil
            {
                return false
            }
            if let enumValue = keywords["enum"] {
                return enumValue == .array([.null])
            }
            if let constValue = keywords["const"] {
                return constValue == .null
            }
            return keywords["type"] == .string("null")
        }

        static func type(of value: Value) -> String {
            switch value {
            case .bool: return "boolean"
            case .int: return "integer"
            case .double: return "number"
            case .string: return "string"
            case .array: return "array"
            case .object: return "object"
            case .null: return "null"
            }
        }

        private static func schema(ofType type: String) -> DynamicGenerationSchema {
            switch type {
            case "boolean": return DynamicGenerationSchema(type: Bool.self)
            case "integer": return DynamicGenerationSchema(type: Int.self)
            case "number": return DynamicGenerationSchema(type: Double.self)
            case "string": return DynamicGenerationSchema(type: String.self)
            default: return anyJSON
            }
        }

        /// A non-negative JSON Schema count (`minProperties`, `minItems`, or `maxItems`).
        ///
        /// Finite integral `Double` values strictly greater than `Int.max` remain `.overflow(d)` so
        /// `minItems > maxItems` comparisons preserve exact ordering above `Int.max` on both 32-bit
        /// and 64-bit platforms; `.overflow` is always greater than every `.int`.
        private enum CountBound: Comparable {
            case int(Int)
            case overflow(Double)

            var intValue: Int? {
                guard case let .int(value) = self else { return nil }
                return value
            }

            static func < (lhs: CountBound, rhs: CountBound) -> Bool {
                switch (lhs, rhs) {
                case let (.int(a), .int(b)): return a < b
                case (.int, .overflow): return true
                case (.overflow, .int): return false
                case let (.overflow(a), .overflow(b)): return a < b
                }
            }
        }

        /// A `minProperties`, `minItems`, or `maxItems` value as a non-negative `CountBound`,
        /// or `nil` when it is not a finite integral number.
        private static func count(_ value: Value?) -> CountBound? {
            switch value {
            case .int(let n):
                return .int(max(n, 0))
            case .double(let d):
                guard d.isFinite, d.rounded(.towardZero) == d else { return nil }
                if d <= 0 { return .int(0) }
                if let exact = Int(exactly: d) { return .int(exact) }
                return .overflow(d)
            default:
                return nil
            }
        }

        /// `key` escaped for a JSON Pointer (RFC 6901 §3).
        private static func escaped(_ key: String) -> String {
            guard key.utf8.contains(UInt8(ascii: "~")) || key.utf8.contains(UInt8(ascii: "/")) else {
                return key
            }
            return key
                .replacingOccurrences(of: "~", with: "~0", options: .literal)
                .replacingOccurrences(of: "/", with: "~1", options: .literal)
        }
    }
#endif
