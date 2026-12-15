import Foundation

#if canImport(FoundationModels)
    import FoundationModels

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    @available(tvOS, unavailable)
    extension JSONSchemaConverter {
        // MARK: - Required-nullable backfill

        /// Fills `null` (best effort, within fixed traversal budgets) for any property omitted from
        /// `arguments` that `schema` marks as both `required` and nullable, recursively across nested
        /// objects and arrays. When a budget runs out, the keys filled so far are returned.
        static func backfillRequiredNulls(in arguments: [String: Value], schema: Value) -> [String: Value] {
            if let keywords = schema.objectValue,
                keywords["$ref"] == nil, keywords["allOf"] == nil,
                keywords["anyOf"] == nil, keywords["oneOf"] == nil
            {
                guard let props = keywords["properties"]?.objectValue, !props.isEmpty,
                    props.count <= JSONSchemaConverter.maxNodes
                else {
                    return arguments
                }
                if keywords["required"] == nil {
                    let hasNested: Bool
                    if arguments.count <= props.count {
                        hasNested = arguments.contains { key, value in
                            props[key] != nil && (value.objectValue != nil || value.arrayValue != nil)
                        }
                    } else {
                        hasNested = props.keys.contains { key in
                            guard let value = arguments[key] else { return false }
                            return value.objectValue != nil || value.arrayValue != nil
                        }
                    }
                    if !hasNested { return arguments }
                }
            }
            var pass = BackfillPass(document: schema)
            return pass.run(arguments)
        }

        /// Bounded pass for `backfillRequiredNulls` with depth-independent nullability and plan unwrapping.
        ///
        /// Uses iterative Tarjan SCC over canonical `$ref` pointers for cycle-safe `[String: Bool]`
        /// nullability, value-type arena-indexed plans (`[ValuePlan]` and `[ObjectPlan]`) for
        /// per-pointer and inline array/object memoization, and pass-level step, keyword-list,
        /// pointer-parse, and output budgets. Value traversal and choice-branch resolution remain
        /// bounded by `JSONSchemaConverter.maxDepth`.
        private struct BackfillPass {
            static let maxSteps = 16_384
            static let maxKeywordListEntries = 16_384
            static let maxPlanKeywordListEntries = 49_152
            static let maxPointerCacheEntries = 4_096
            static let maxSinglePointerBytes = 4_096
            static let maxParsedPointerBytes = 524_288
            static let maxVisitedArgumentNodes = 65_536
            static let maxSynthesizedNulls = 65_536
            static let maxValueKeyChecks = 262_144

            private enum BudgetKind {
                case plan
                case nullability
                case compaction
            }

            private enum CachedPlan {
                case noOp
                case plan(Int)

                var planIndex: Int? {
                    switch self {
                    case .noOp: nil
                    case .plan(let index): index
                    }
                }
            }

            private struct Budget {
                var steps = 0
                var listEntries = 0
                let listLimit: Int
                var exhausted = false

                mutating func chargeStep(_ count: Int = 1) -> Bool {
                    guard count >= 0, !exhausted else { return false }
                    if count == 0 { return true }
                    steps += count
                    if steps > BackfillPass.maxSteps {
                        exhausted = true
                        return false
                    }
                    return true
                }

                mutating func chargeList(_ count: Int) -> Bool {
                    guard count >= 0, !exhausted else { return false }
                    if count == 0 { return true }
                    listEntries += count
                    if listEntries > listLimit {
                        exhausted = true
                        return false
                    }
                    return true
                }
            }

            private struct PointerCache {
                var resolved: [String: ResolvedReference] = [:]
                var missing: Set<String> = []
                var parsedBytes = 0

                enum ResolveResult {
                    case found(ResolvedReference)
                    case missing
                    case budgetExceeded
                }

                mutating func resolveAndInsert(_ ref: String, in document: Value) -> ResolveResult {
                    parsedBytes += ref.utf8.count
                    if parsedBytes > BackfillPass.maxParsedPointerBytes {
                        return .budgetExceeded
                    }
                    if let target = JSONSchemaConverter.resolveLocalPointer(ref, in: document) {
                        if resolved.count < BackfillPass.maxPointerCacheEntries {
                            resolved[ref] = target
                        }
                        return .found(target)
                    }
                    if missing.count < BackfillPass.maxPointerCacheEntries {
                        missing.insert(ref)
                    }
                    return .missing
                }
            }

            private struct ObjectPlan {
                let properties: [String: Value]
                /// Required keys whose nullability has not yet been resolved (dropped once proven non-nullable).
                var unprobedRequired: [String]
                /// Required keys confirmed to accept `null` (reused directly on subsequent objects).
                var confirmedNullableRequired: [String] = []
                /// Tracks whether this plan has been applied at least once so reused plans compact
                /// present non-nullable required keys out of `unprobedRequired`.
                var hasBeenVisited = false
                var propertyPlans: [String: CachedPlan] = [:]
            }

            private struct ValuePlan {
                let objectPlanIndex: Int?
                let itemsSchema: Value?
                var itemsPlan: CachedPlan?
            }

            private struct ResolvedBranch {
                let keywords: [String: Value]
                let pointer: String?
                let visitedPointers: Set<String>
            }

            private struct ProbeFrame {
                let choices: [Value]
                var nextIndex = 0
                let pointer: String?
                let index: Int
                var lowlink: Int
                /// Sibling `properties` declared on this nested choice wrapper (O(1) CoW reference).
                /// Stripped from `surviving` only if this subtree's SCC reaches an object leaf.
                let branchProps: [String: Value]?
                var hasObjectLeaf = false
            }

            private enum PendingChildren {
                case done
                case single(Value, pointer: String?)
                case choices([Value], Int)
            }

            private struct NullabilityFrame {
                let pointer: String?
                let index: Int
                var lowlink: Int
                var nullable: Bool
                var pending: PendingChildren
            }

            private enum PushOutcome {
                case resolved(Bool)
                case onStack(index: Int)
                case pushed
                case budgetExceeded
            }

            let document: Value
            private var primaryPointers = PointerCache()
            private var compactionPointers = PointerCache()
            private var plans: [ValuePlan] = []
            private var objectPlans: [ObjectPlan] = []
            private var planByPointer: [String: CachedPlan] = [:]
            private var nullableByPointer: [String: Bool] = [:]
            private var planBudget = Budget(listLimit: maxPlanKeywordListEntries)
            private var nullabilityBudget = Budget(listLimit: maxKeywordListEntries)
            private var compactionBudget = Budget(listLimit: maxKeywordListEntries)
            private var visitedArgumentNodes = 0
            private var synthesizedNulls = 0
            private var valueKeyChecks = 0

            init(document: Value) {
                self.document = document
            }

            private var valueBudgetExhausted: Bool {
                visitedArgumentNodes >= Self.maxVisitedArgumentNodes
                    || synthesizedNulls >= Self.maxSynthesizedNulls
                    || valueKeyChecks >= Self.maxValueKeyChecks
            }

            mutating func run(_ arguments: [String: Value]) -> [String: Value] {
                guard let rootIndex = resolvePlan(for: document, initialPointer: ""),
                    let rootObjectIndex = plans[rootIndex].objectPlanIndex
                else {
                    return arguments
                }
                return backfillObject(arguments, objectPlanIndex: rootObjectIndex, depth: 0) ?? arguments
            }

            private mutating func backfillObject(
                _ arguments: [String: Value], objectPlanIndex: Int, depth: Int
            ) -> [String: Value]? {
                guard depth <= JSONSchemaConverter.maxDepth, !valueBudgetExhausted else {
                    return nil
                }
                visitedArgumentNodes += 1
                var result: [String: Value]? = nil
                do {
                    for key in objectPlans[objectPlanIndex].confirmedNullableRequired {
                        guard !valueBudgetExhausted else { break }
                        valueKeyChecks += 1
                        if arguments[key] == nil {
                            synthesizedNulls += 1
                            if result == nil { result = arguments }
                            result?[key] = .null
                        }
                    }
                }
                let isReused = objectPlans[objectPlanIndex].hasBeenVisited
                objectPlans[objectPlanIndex].hasBeenVisited = true
                if !nullabilityBudget.exhausted && !valueBudgetExhausted
                    && !objectPlans[objectPlanIndex].unprobedRequired.isEmpty
                {
                    let unprobed = objectPlans[objectPlanIndex].unprobedRequired
                    var stillUnprobed: [String] = []
                    var presentKeys: [String] = []
                    var newlyConfirmed: [String] = []
                    var changed = false
                    // First probe genuinely omitted keys using pass-wide `nullabilityBudget` so
                    // expensive present keys can never starve an omitted required-nullable key.
                    for (index, key) in unprobed.enumerated() {
                        guard !valueBudgetExhausted, !nullabilityBudget.exhausted else {
                            stillUnprobed.append(contentsOf: unprobed[index...])
                            break
                        }
                        valueKeyChecks += 1
                        if arguments[key] != nil {
                            presentKeys.append(key)
                            continue
                        }
                        guard let propSchema = objectPlans[objectPlanIndex].properties[key] else {
                            changed = true
                            continue
                        }
                        let isNullable = acceptsNull(propSchema, budget: .nullability)
                        if nullabilityBudget.exhausted {
                            stillUnprobed.append(contentsOf: unprobed[index...])
                            break
                        }
                        changed = true
                        if isNullable {
                            newlyConfirmed.append(key)
                            synthesizedNulls += 1
                            if result == nil { result = arguments }
                            result?[key] = .null
                        }
                    }
                    // On plan reuse, speculatively compact remaining present keys under an isolated
                    // compaction budget so non-nullable keys are dropped permanently without
                    // touching pass-wide `nullabilityBudget` or `primaryPointers`.
                    if isReused && !presentKeys.isEmpty && !nullabilityBudget.exhausted
                        && !compactionBudget.exhausted && !valueBudgetExhausted
                    {
                        for (index, key) in presentKeys.enumerated() {
                            guard !valueBudgetExhausted, !compactionBudget.exhausted else {
                                stillUnprobed.append(contentsOf: presentKeys[index...])
                                break
                            }
                            guard let propSchema = objectPlans[objectPlanIndex].properties[key] else {
                                changed = true
                                continue
                            }
                            let isNullable = acceptsNull(propSchema, budget: .compaction)
                            if compactionBudget.exhausted {
                                stillUnprobed.append(contentsOf: presentKeys[index...])
                                break
                            }
                            changed = true
                            if isNullable {
                                newlyConfirmed.append(key)
                            }
                        }
                    } else if changed && !presentKeys.isEmpty {
                        stillUnprobed.append(contentsOf: presentKeys)
                    }
                    if changed {
                        objectPlans[objectPlanIndex].unprobedRequired = stillUnprobed
                        if !newlyConfirmed.isEmpty {
                            objectPlans[objectPlanIndex].confirmedNullableRequired.append(contentsOf: newlyConfirmed)
                        }
                    }
                }
                guard depth < JSONSchemaConverter.maxDepth, !valueBudgetExhausted else { return result }
                let properties = objectPlans[objectPlanIndex].properties
                var nestedKeys: [String] = []
                if arguments.count <= properties.count {
                    for (key, value) in arguments {
                        guard valueKeyChecks < Self.maxValueKeyChecks else { break }
                        valueKeyChecks += 1
                        switch value {
                        case .object, .array:
                            if properties[key] != nil { nestedKeys.append(key) }
                        default:
                            break
                        }
                    }
                } else {
                    for key in properties.keys {
                        guard valueKeyChecks < Self.maxValueKeyChecks else { break }
                        valueKeyChecks += 1
                        if let value = arguments[key] {
                            switch value {
                            case .object, .array:
                                nestedKeys.append(key)
                            default:
                                break
                            }
                        }
                    }
                }
                if nestedKeys.count > 1 { nestedKeys.sort() }
                for key in nestedKeys {
                    if valueBudgetExhausted { break }
                    guard let value = arguments[key],
                        let childPlanIndex = resolvePropertyPlan(for: key, in: objectPlanIndex)
                    else { continue }
                    if let updatedChild = backfillValue(value, planIndex: childPlanIndex, depth: depth + 1) {
                        if result == nil { result = arguments }
                        result?[key] = updatedChild
                    }
                }
                return result
            }

            private mutating func backfillValue(_ value: Value, planIndex: Int, depth: Int) -> Value? {
                guard depth <= JSONSchemaConverter.maxDepth, !valueBudgetExhausted else { return nil }
                switch value {
                case .object(let child):
                    guard let objectPlanIndex = plans[planIndex].objectPlanIndex else {
                        visitedArgumentNodes += 1
                        return nil
                    }
                    // Same depth: conversion spends one unit per object level, already spent by the caller.
                    return backfillObject(child, objectPlanIndex: objectPlanIndex, depth: depth).map(Value.object)
                case .array(let elements):
                    guard !elements.isEmpty, depth < JSONSchemaConverter.maxDepth,
                        let itemsPlanIndex = resolveItemsPlan(in: planIndex)
                    else {
                        visitedArgumentNodes += 1
                        return nil
                    }
                    visitedArgumentNodes += 1
                    var updated: [Value]? = nil
                    for (index, element) in elements.enumerated() {
                        if valueBudgetExhausted { break }
                        if let updatedElement = backfillValue(element, planIndex: itemsPlanIndex, depth: depth + 1) {
                            if updated == nil { updated = elements }
                            updated?[index] = updatedElement
                        }
                    }
                    return updated.map(Value.array)
                default:
                    visitedArgumentNodes += 1
                    return nil
                }
            }

            private mutating func resolvePropertyPlan(for key: String, in objectPlanIndex: Int) -> Int? {
                if let cached = objectPlans[objectPlanIndex].propertyPlans[key] {
                    return cached.planIndex
                }
                guard let propSchema = objectPlans[objectPlanIndex].properties[key] else { return nil }
                let resolved = resolvePlan(for: propSchema)
                if !planBudget.exhausted {
                    objectPlans[objectPlanIndex].propertyPlans[key] = resolved.map(CachedPlan.plan) ?? .noOp
                }
                return resolved
            }

            private mutating func resolveItemsPlan(in planIndex: Int) -> Int? {
                if let cached = plans[planIndex].itemsPlan {
                    return cached.planIndex
                }
                guard let itemsSchema = plans[planIndex].itemsSchema else { return nil }
                let resolved = resolvePlan(for: itemsSchema)
                if !planBudget.exhausted {
                    plans[planIndex].itemsPlan = resolved.map(CachedPlan.plan) ?? .noOp
                }
                return resolved
            }

            // MARK: Plan resolution

            private mutating func resolvePlan(for schema: Value, initialPointer: String? = nil) -> Int? {
                guard !planBudget.exhausted else { return nil }
                var current = schema
                var currentPointer = initialPointer
                var isRootLeaf = initialPointer == ""
                var visitedRefs: Set<String> = []
                var pointersToCache: [String] = []
                if let initialPointer {
                    if let cached = planByPointer[initialPointer] {
                        return cached.planIndex
                    }
                    visitedRefs.insert(initialPointer)
                    pointersToCache.append(initialPointer)
                }
                var inheritedProps: [String: Value] = [:]
                var inheritedRequired: Set<String> = []
                var hasInheritedBase: Bool { !inheritedProps.isEmpty || !inheritedRequired.isEmpty }
                var resolvedKeywords: [String: Value]?
                var resolvedIsMultiChoice = false
                var prevalidatedObjectType = false

                while true {
                    guard planBudget.chargeStep() else { return nil }
                    guard let keywords = current.objectValue else { return cachePlan(nil, for: pointersToCache) }
                    if let refValue = keywords["$ref"] {
                        guard let ref = refValue.stringValue, let target = resolveRef(ref, budget: .plan) else {
                            return cachePlan(nil, for: pointersToCache)
                        }
                        if !hasInheritedBase, !isRootLeaf, let cached = planByPointer[target.pointer] {
                            return cachePlan(cached.planIndex, for: pointersToCache)
                        }
                        guard visitedRefs.insert(target.pointer).inserted else {
                            return cachePlan(nil, for: pointersToCache)
                        }
                        if !hasInheritedBase { pointersToCache.append(target.pointer) }
                        current = target.schema
                        currentPointer = hasInheritedBase ? nil : target.pointer
                        continue
                    }
                    if let allOf = keywords["allOf"] {
                        guard let schemas = allOf.arrayValue, schemas.count == 1 else {
                            return cachePlan(nil, for: pointersToCache)
                        }
                        current = schemas[0]
                        currentPointer?.append("/allOf/0")
                        continue
                    }
                    if let choiceKey = ["anyOf", "oneOf"].first(where: { keywords[$0] != nil }) {
                        isRootLeaf = false
                        guard let choices = keywords[choiceKey]?.arrayValue, !choices.isEmpty else {
                            return cachePlan(nil, for: pointersToCache)
                        }
                        var singleOption: Value?
                        var nonNullCount = 0
                        for option in choices {
                            guard planBudget.chargeStep() else { return nil }
                            if JSONSchemaConverter.isNull(option) { continue }
                            nonNullCount += 1
                            if nonNullCount == 1 { singleOption = option } else { break }
                        }
                        if nonNullCount == 0 { return cachePlan(nil, for: pointersToCache) }
                        if nonNullCount == 1, let onlyOption = singleOption {
                            guard mergeSiblingBase(
                                from: keywords, into: &inheritedProps, required: &inheritedRequired)
                            else { return cachePlan(nil, for: pointersToCache) }
                            if !hasInheritedBase {
                                current = onlyOption
                                currentPointer = nil
                                continue
                            }
                            if let branch = resolveObjectBranch(onlyOption) {
                                guard visitedRefs.isDisjoint(with: branch.visitedPointers) else {
                                    return cachePlan(nil, for: pointersToCache)
                                }
                                visitedRefs.formUnion(branch.visitedPointers)
                                if branch.keywords["anyOf"] == nil && branch.keywords["oneOf"] == nil {
                                    resolvedKeywords = branch.keywords
                                    prevalidatedObjectType = true
                                    break
                                }
                                current = .object(branch.keywords)
                                currentPointer = branch.pointer
                                continue
                            }
                            if planBudget.exhausted { return nil }
                            inheritedProps.removeAll(keepingCapacity: false)
                            inheritedRequired.removeAll(keepingCapacity: false)
                            current = onlyOption
                            currentPointer = nil
                            continue
                        }
                        resolvedKeywords = keywords
                        resolvedIsMultiChoice = true
                        break
                    }
                    resolvedKeywords = keywords
                    break
                }

                guard let keywords = resolvedKeywords else { return cachePlan(nil, for: pointersToCache) }
                if resolvedIsMultiChoice {
                    guard mergeSiblingBase(from: keywords, into: &inheritedProps, required: &inheritedRequired),
                        !inheritedProps.isEmpty,
                        let retainedProps = probeRetainedChoiceProperties(
                            keywords, properties: inheritedProps, initialPointer: currentPointer),
                        let reqKeys = sortedRequiredKeys(in: retainedProps, from: inheritedRequired),
                        planBudget.chargeList(retainedProps.count)
                    else { return cachePlan(nil, for: pointersToCache) }
                    let objectIndex = appendObjectPlan(properties: retainedProps, unprobedRequired: reqKeys)
                    plans.append(ValuePlan(objectPlanIndex: objectIndex, itemsSchema: nil))
                    return cachePlan(plans.count - 1, for: pointersToCache)
                }

                // Leaf schema: match `convertRoot()` for explicit root objects with `enum`/`const`,
                // and `convert()` keyword precedence (`enum` -> `const` -> `type`) everywhere else.
                var acceptsObject = false
                var acceptsArray = false
                if prevalidatedObjectType {
                    acceptsObject = true
                } else {
                    if keywords["enum"] != nil || keywords["const"] != nil {
                        let rootObjectWithEnumOrConst =
                            isRootLeaf
                            && (keywords["type"] == .string("object")
                                || keywords["type"] == .array([.string("object")]))
                        guard rootObjectWithEnumOrConst else {
                            return cachePlan(nil, for: pointersToCache)
                        }
                        // Root-only override: cache strictly under `""` so non-root `$ref`s to the
                        // same target still obey subschema `enum`/`const` precedence.
                        pointersToCache = [""]
                    }
                    switch keywords["type"] {
                    case .string("object")?:
                        acceptsObject = true
                    case .string("array")?:
                        acceptsArray = true
                    case .array(let list)?:
                        guard planBudget.chargeList(list.count) else { return nil }
                        for item in list {
                            guard let typeName = item.stringValue else { return cachePlan(nil, for: pointersToCache) }
                            if typeName == "object" {
                                acceptsObject = true
                            } else if typeName == "array" {
                                acceptsArray = true
                            }
                        }
                    case nil:
                        if keywords["properties"] != nil || hasInheritedBase {
                            acceptsObject = true
                        } else if keywords["items"] != nil {
                            acceptsArray = true
                        }
                    default:
                        return cachePlan(nil, for: pointersToCache)
                    }
                }

                var objectPlanIndex: Int?
                if acceptsObject {
                    guard mergeSiblingBase(from: keywords, into: &inheritedProps, required: &inheritedRequired)
                    else { return cachePlan(nil, for: pointersToCache) }
                    if !inheritedProps.isEmpty {
                        guard let reqKeys = sortedRequiredKeys(in: inheritedProps, from: inheritedRequired),
                            planBudget.chargeList(inheritedProps.count)
                        else { return cachePlan(nil, for: pointersToCache) }
                        objectPlanIndex = appendObjectPlan(properties: inheritedProps, unprobedRequired: reqKeys)
                    }
                }
                let itemsSchema: Value? =
                    acceptsArray && keywords["items"]?.objectValue != nil ? keywords["items"] : nil
                guard objectPlanIndex != nil || itemsSchema != nil else {
                    return cachePlan(nil, for: pointersToCache)
                }
                plans.append(ValuePlan(objectPlanIndex: objectPlanIndex, itemsSchema: itemsSchema))
                return cachePlan(plans.count - 1, for: pointersToCache)
            }

            private mutating func appendObjectPlan(
                properties: [String: Value], unprobedRequired: [String]
            ) -> Int {
                objectPlans.append(ObjectPlan(properties: properties, unprobedRequired: unprobedRequired))
                return objectPlans.count - 1
            }

            private mutating func sortedRequiredKeys(
                in properties: [String: Value], from required: Set<String>
            ) -> [String]? {
                guard !required.isEmpty, !properties.isEmpty else { return [] }
                guard planBudget.chargeList(min(required.count, properties.count)) else { return nil }
                var keys: [String] = []
                if required.count <= properties.count {
                    for key in required where properties[key] != nil { keys.append(key) }
                } else {
                    for key in properties.keys where required.contains(key) { keys.append(key) }
                }
                keys.sort()
                return keys
            }

            private mutating func mergeSiblingBase(
                from keywords: [String: Value],
                into properties: inout [String: Value],
                required: inout Set<String>
            ) -> Bool {
                if let rawReq = keywords["required"]?.arrayValue, !rawReq.isEmpty {
                    guard planBudget.chargeList(rawReq.count) else { return false }
                    for item in rawReq {
                        if let key = item.stringValue { required.insert(key) }
                    }
                }
                if let branchProps = keywords["properties"]?.objectValue, !branchProps.isEmpty {
                    guard properties.count <= JSONSchemaConverter.maxNodes,
                        branchProps.count <= JSONSchemaConverter.maxNodes,
                        planBudget.chargeList(branchProps.count)
                    else { return false }
                    if properties.isEmpty {
                        properties = branchProps
                    } else {
                        for (key, value) in branchProps {
                            properties[key] = value
                            if properties.count > JSONSchemaConverter.maxNodes { return false }
                        }
                    }
                }
                return true
            }

            private mutating func resolveObjectBranch(_ option: Value) -> ResolvedBranch? {
                guard let initial = option.objectValue else { return nil }
                var current = initial
                var currentPointer: String?
                var visited = Set<String>()
                var steps = 0
                while true {
                    guard steps <= JSONSchemaConverter.maxDepth, planBudget.chargeStep() else { return nil }
                    if let refValue = current["$ref"] {
                        guard let ref = refValue.stringValue, ref != "#",
                            let resolved = resolveRef(ref, budget: .plan),
                            visited.insert(resolved.pointer).inserted,
                            let target = resolved.schema.objectValue
                        else { return nil }
                        current = target
                        currentPointer = resolved.pointer
                        steps += 1
                        continue
                    }
                    if let allOf = current["allOf"]?.arrayValue, allOf.count == 1 {
                        if allOf[0] == .bool(true) { return nil }
                        if let single = allOf[0].objectValue {
                            current = single
                            currentPointer?.append("/allOf/0")
                            steps += 1
                            continue
                        }
                    }
                    break
                }
                if current["allOf"] != nil || current["enum"] != nil || current["const"] != nil
                    || current["items"] != nil
                { return nil }
                switch current["type"] {
                case nil, .string("object")?:
                    break
                case .array(let list)?:
                    guard planBudget.chargeList(list.count) else { return nil }
                    var hasObject = false
                    for item in list {
                        if item == .string("object") {
                            hasObject = true
                        } else if item != .string("null") {
                            return nil
                        }
                    }
                    guard hasObject else { return nil }
                default:
                    return nil
                }
                return ResolvedBranch(keywords: current, pointer: currentPointer, visitedPointers: visited)
            }

            /// Whether a choice branch that did not receive merged sibling object keywords can still
            /// accept a JSON object at runtime (fail-closed `true` on cycle, multi-element `allOf`,
            /// or budget exhaustion).
            private mutating func canAcceptObject(_ option: Value) -> Bool {
                var current = option
                var visited = Set<String>()
                var steps = 0
                while true {
                    guard steps <= JSONSchemaConverter.maxDepth, planBudget.chargeStep() else { return true }
                    if current == .bool(true) { return true }
                    guard let keywords = current.objectValue else { return false }
                    if let refValue = keywords["$ref"] {
                        guard let ref = refValue.stringValue else { return false }
                        if ref == "#" { return true }
                        guard let target = resolveRef(ref, budget: .plan) else { return planBudget.exhausted }
                        guard visited.insert(target.pointer).inserted else { return true }
                        current = target.schema
                        steps += 1
                        continue
                    }
                    if let allOf = keywords["allOf"] {
                        guard let schemas = allOf.arrayValue, !schemas.isEmpty else { return false }
                        guard schemas.count == 1 else { return true }
                        current = schemas[0]
                        steps += 1
                        continue
                    }
                    if keywords["anyOf"] != nil || keywords["oneOf"] != nil { return true }
                    if let enumValue = keywords["enum"] {
                        guard let values = enumValue.arrayValue, !values.isEmpty else { return false }
                        guard planBudget.chargeList(values.count) else { return true }
                        var nonNullType: String?
                        for value in values where value != .null {
                            let t = JSONSchemaConverter.type(of: value)
                            if t == "object" || t == "array" { return true }
                            if let existing = nonNullType, existing != t { return true }
                            nonNullType = t
                        }
                        return false
                    }
                    if let constValue = keywords["const"] {
                        return constValue.objectValue != nil || constValue.arrayValue != nil
                    }
                    switch keywords["type"] {
                    case .string("object")?:
                        return true
                    case .string(_)?:
                        return false
                    case .array(let list)?:
                        guard planBudget.chargeList(list.count) else { return true }
                        return list.contains(.string("object"))
                    case nil:
                        return keywords["properties"] != nil || keywords["items"] == nil
                    default:
                        return false
                    }
                }
            }

            /// Returns the subset of sibling `properties` on a multi-branch `anyOf`/`oneOf` that
            /// survive un-overridden across every reachable object-accepting branch, returning `nil`
            /// if any un-merged branch can accept a JSON object at runtime, if no object leaf is
            /// reachable, or if the plan budget is exhausted.
            ///
            /// Uses iterative Tarjan SCC post-order DFS so a nested choice wrapper's own sibling
            /// `properties` are stripped from `surviving` if and only if its SCC reaches an object
            /// leaf, memoizing `hasObjectLeafByPointer` in O(V + E) without tainting ancestors above
            /// closed cycles or copying `Set<String>` per branch.
            private mutating func probeRetainedChoiceProperties(
                _ keywords: [String: Value], properties: [String: Value], initialPointer: String?
            ) -> [String: Value]? {
                guard properties.count <= JSONSchemaConverter.maxNodes,
                    let rootKey = ["anyOf", "oneOf"].first(where: { keywords[$0] != nil }),
                    let rootChoices = keywords[rootKey]?.arrayValue, !rootChoices.isEmpty
                else { return nil }
                var surviving = Set(properties.keys)
                var hasObjectLeafByPointer: [String: Bool] = [:]
                var sccStack: [(pointer: String?, branchProps: [String: Value]?)] = []
                var onStackIndex: [String: Int] = [:]
                var nextIndex = 0
                var frames: [ProbeFrame] = []

                func pushFrame(choices: [Value], pointer: String?, branchProps: [String: Value]?) {
                    let idx: Int
                    if let ptr = pointer {
                        idx = nextIndex
                        nextIndex += 1
                        sccStack.append((pointer: ptr, branchProps: branchProps))
                        onStackIndex[ptr] = idx
                    } else {
                        idx = Int.max
                    }
                    frames.append(
                        ProbeFrame(
                            choices: choices, pointer: pointer, index: idx, lowlink: idx,
                            branchProps: branchProps))
                }

                pushFrame(choices: rootChoices, pointer: initialPointer, branchProps: nil)

                while !frames.isEmpty {
                    let topIdx = frames.count - 1
                    if frames[topIdx].nextIndex < frames[topIdx].choices.count {
                        let option = frames[topIdx].choices[frames[topIdx].nextIndex]
                        frames[topIdx].nextIndex += 1
                        guard planBudget.chargeStep() else { return nil }
                        if JSONSchemaConverter.isNull(option) { continue }
                        guard let resolved = resolveObjectBranch(option) else {
                            if planBudget.exhausted || canAcceptObject(option) { return nil }
                            continue
                        }
                        let branchProps = resolved.keywords["properties"]?.objectValue
                        let nonEmptyProps = (branchProps?.isEmpty == false) ? branchProps : nil
                        let nestedKey = ["anyOf", "oneOf"].first(where: { resolved.keywords[$0] != nil })
                        guard let nestedKey else {
                            if let props = nonEmptyProps {
                                guard planBudget.chargeList(props.count) else { return nil }
                                for key in props.keys { surviving.remove(key) }
                                if surviving.isEmpty { return nil }
                            }
                            frames[topIdx].hasObjectLeaf = true
                            continue
                        }
                        guard let nestedChoices = resolved.keywords[nestedKey]?.arrayValue,
                            !nestedChoices.isEmpty
                        else { return nil }
                        if let ptr = resolved.pointer {
                            if let cachedHasLeaf = hasObjectLeafByPointer[ptr] {
                                if cachedHasLeaf { frames[topIdx].hasObjectLeaf = true }
                                continue
                            }
                            if let backIndex = onStackIndex[ptr] {
                                frames[topIdx].lowlink = min(frames[topIdx].lowlink, backIndex)
                                continue
                            }
                        }
                        pushFrame(choices: nestedChoices, pointer: resolved.pointer, branchProps: nonEmptyProps)
                        continue
                    }

                    let finished = frames.removeLast()
                    var returnedLowlink = finished.lowlink
                    if let ptr = finished.pointer {
                        if finished.lowlink == finished.index {
                            while let popped = sccStack.popLast() {
                                if let poppedPtr = popped.pointer {
                                    onStackIndex.removeValue(forKey: poppedPtr)
                                    hasObjectLeafByPointer[poppedPtr] = finished.hasObjectLeaf
                                }
                                if finished.hasObjectLeaf, let props = popped.branchProps {
                                    guard planBudget.chargeList(props.count) else { return nil }
                                    for key in props.keys { surviving.remove(key) }
                                    if surviving.isEmpty { return nil }
                                }
                                if popped.pointer == ptr { break }
                            }
                            returnedLowlink = Int.max
                        }
                    } else if let props = finished.branchProps {
                        if finished.hasObjectLeaf {
                            guard planBudget.chargeList(props.count) else { return nil }
                            for key in props.keys { surviving.remove(key) }
                            if surviving.isEmpty { return nil }
                        } else if finished.lowlink < Int.max {
                            sccStack.append((pointer: nil, branchProps: props))
                        }
                    }

                    if frames.isEmpty {
                        guard finished.hasObjectLeaf, !surviving.isEmpty else { return nil }
                        return surviving.count == properties.count
                            ? properties
                            : properties.filter { surviving.contains($0.key) }
                    }
                    let parentIdx = frames.count - 1
                    frames[parentIdx].lowlink = min(frames[parentIdx].lowlink, returnedLowlink)
                    if finished.hasObjectLeaf { frames[parentIdx].hasObjectLeaf = true }
                }
                return nil
            }

            private mutating func cachePlan(_ index: Int?, for pointers: [String]) -> Int? {
                guard !planBudget.exhausted else { return nil }
                let stored: CachedPlan = index.map(CachedPlan.plan) ?? .noOp
                for ptr in pointers { planByPointer[ptr] = stored }
                return index
            }

            // MARK: Cycle-safe depth-independent nullability (iterative Tarjan SCC)

            private func isBudgetExhausted(_ kind: BudgetKind) -> Bool {
                switch kind {
                case .plan: planBudget.exhausted
                case .nullability: nullabilityBudget.exhausted
                case .compaction: compactionBudget.exhausted
                }
            }

            private mutating func exhaustBudget(_ kind: BudgetKind) {
                switch kind {
                case .plan: planBudget.exhausted = true
                case .nullability: nullabilityBudget.exhausted = true
                case .compaction: compactionBudget.exhausted = true
                }
            }

            private mutating func chargeStep(_ count: Int = 1, for kind: BudgetKind) -> Bool {
                switch kind {
                case .plan: planBudget.chargeStep(count)
                case .nullability: nullabilityBudget.chargeStep(count)
                case .compaction: compactionBudget.chargeStep(count)
                }
            }

            private mutating func chargeList(_ count: Int, for kind: BudgetKind) -> Bool {
                switch kind {
                case .plan: planBudget.chargeList(count)
                case .nullability: nullabilityBudget.chargeList(count)
                case .compaction: compactionBudget.chargeList(count)
                }
            }

            private mutating func acceptsNull(_ schema: Value, budget: BudgetKind = .nullability) -> Bool {
                guard !isBudgetExhausted(budget) else { return false }
                var frames: [NullabilityFrame] = []
                var sccStack: [String] = []
                var onStackIndex: [String: Int] = [:]
                var nextIndex = 0

                func appendFrame(pointer: String?, pending: PendingChildren) {
                    let idx: Int
                    if let ptr = pointer {
                        idx = nextIndex
                        nextIndex += 1
                        sccStack.append(ptr)
                        onStackIndex[ptr] = idx
                    } else {
                        idx = Int.max
                    }
                    frames.append(
                        NullabilityFrame(
                            pointer: pointer, index: idx, lowlink: idx, nullable: false, pending: pending))
                }

                func push(_ initialSchema: Value, pointer initialPointer: String?) -> PushOutcome {
                    var current = initialSchema
                    var currentPointer = initialPointer
                    while true {
                        if let ptr = currentPointer {
                            if let cached = nullableByPointer[ptr] { return .resolved(cached) }
                            if let stackIdx = onStackIndex[ptr] { return .onStack(index: stackIdx) }
                        }
                        guard chargeStep(for: budget) else { return .budgetExceeded }
                        // JSON Schema `true` accepts `null`; matches pre-existing backfill behavior.
                        if current == .bool(true) {
                            if let ptr = currentPointer { nullableByPointer[ptr] = true }
                            return .resolved(true)
                        }
                        guard let keywords = current.objectValue else {
                            if let ptr = currentPointer { nullableByPointer[ptr] = false }
                            return .resolved(false)
                        }
                        if let refValue = keywords["$ref"] {
                            guard let ref = refValue.stringValue,
                                let target = resolveRef(ref, budget: budget)
                            else {
                                if isBudgetExhausted(budget) { return .budgetExceeded }
                                if let ptr = currentPointer { nullableByPointer[ptr] = false }
                                return .resolved(false)
                            }
                            if let ptr = currentPointer {
                                appendFrame(pointer: ptr, pending: .single(target.schema, pointer: target.pointer))
                                return .pushed
                            }
                            current = target.schema
                            currentPointer = target.pointer
                            continue
                        }
                        if let allOfValue = keywords["allOf"] {
                            guard let schemas = allOfValue.arrayValue, schemas.count == 1 else {
                                if let ptr = currentPointer { nullableByPointer[ptr] = false }
                                return .resolved(false)
                            }
                            if let ptr = currentPointer {
                                appendFrame(pointer: ptr, pending: .single(schemas[0], pointer: nil))
                                return .pushed
                            }
                            current = schemas[0]
                            continue
                        }
                        if let choiceKey = ["anyOf", "oneOf"].first(where: { keywords[$0] != nil }) {
                            guard let choices = keywords[choiceKey]?.arrayValue, !choices.isEmpty else {
                                if let ptr = currentPointer { nullableByPointer[ptr] = false }
                                return .resolved(false)
                            }
                            appendFrame(pointer: currentPointer, pending: .choices(choices, 0))
                            return .pushed
                        }
                        let leafNullable = checkLeafNullable(keywords, budget: budget)
                        if isBudgetExhausted(budget) { return .budgetExceeded }
                        if let ptr = currentPointer { nullableByPointer[ptr] = leafNullable }
                        return .resolved(leafNullable)
                    }
                }

                switch push(schema, pointer: nil) {
                case .resolved(let val): return val
                case .onStack, .budgetExceeded: return false
                case .pushed: break
                }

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
                        case .choices(let choices, let nextIdx) where nextIdx < choices.count:
                            frames[topIdx].pending = .choices(choices, nextIdx + 1)
                            nextChild = (choices[nextIdx], nil)
                        case .choices:
                            break
                        }
                    }
                    if let (childSchema, childPointer) = nextChild {
                        switch push(childSchema, pointer: childPointer) {
                        case .resolved(let val):
                            if val { frames[topIdx].nullable = true }
                        case .onStack(let backIndex):
                            frames[topIdx].lowlink = min(frames[topIdx].lowlink, backIndex)
                        case .pushed:
                            break
                        case .budgetExceeded:
                            return false
                        }
                        continue
                    }

                    let finished = frames.removeLast()
                    var returnedLowlink = finished.lowlink
                    if let ptr = finished.pointer, finished.lowlink == finished.index {
                        while let popped = sccStack.popLast() {
                            onStackIndex.removeValue(forKey: popped)
                            nullableByPointer[popped] = finished.nullable
                            if popped == ptr { break }
                        }
                        returnedLowlink = Int.max
                    }
                    if frames.isEmpty { return finished.nullable }
                    let parentIdx = frames.count - 1
                    frames[parentIdx].lowlink = min(frames[parentIdx].lowlink, returnedLowlink)
                    if finished.nullable { frames[parentIdx].nullable = true }
                }
                return false
            }

            private mutating func checkLeafNullable(_ keywords: [String: Value], budget: BudgetKind) -> Bool {
                if let enumValue = keywords["enum"] {
                    guard let values = enumValue.arrayValue, !values.isEmpty,
                        chargeList(values.count, for: budget)
                    else { return false }
                    return values.contains(.null)
                }
                if let constValue = keywords["const"] { return constValue == .null }
                switch keywords["type"] {
                case .string("null")?:
                    return true
                case .array(let list)?:
                    guard chargeList(list.count, for: budget) else { return false }
                    var hasNull = false
                    for item in list {
                        guard let typeName = item.stringValue else { return false }
                        if typeName == "null" { hasNull = true }
                    }
                    return hasNull
                default:
                    return false
                }
            }

            private mutating func resolveRef(_ ref: String, budget: BudgetKind) -> ResolvedReference? {
                if ref == "#" { return ResolvedReference(pointer: "", key: "Schema", schema: document) }
                let byteCount = ref.utf8.count
                guard byteCount <= Self.maxSinglePointerBytes else {
                    exhaustBudget(budget)
                    return nil
                }
                let hitSteps = byteCount / 512
                if let cached = primaryPointers.resolved[ref] {
                    return chargeStep(hitSteps, for: budget) ? cached : nil
                }
                if primaryPointers.missing.contains(ref) {
                    _ = chargeStep(hitSteps, for: budget)
                    return nil
                }
                if budget == .compaction {
                    if let cached = compactionPointers.resolved[ref] {
                        return chargeStep(hitSteps, for: budget) ? cached : nil
                    }
                    if compactionPointers.missing.contains(ref) {
                        _ = chargeStep(hitSteps, for: budget)
                        return nil
                    }
                    switch compactionPointers.resolveAndInsert(ref, in: document) {
                    case .found(let target): return target
                    case .missing: return nil
                    case .budgetExceeded:
                        exhaustBudget(budget)
                        return nil
                    }
                }
                switch primaryPointers.resolveAndInsert(ref, in: document) {
                case .found(let target): return target
                case .missing: return nil
                case .budgetExceeded:
                    exhaustBudget(budget)
                    return nil
                }
            }
        }
    }
#endif
