import Foundation

// Resources that the server answers itself, before the application's
// `resources/read` and `resources/list` handlers: the views of
// `serveAppResources(_:listsInResources:)` and the skill files of
// `serveSkills(from:listsInResources:)`.

/// A source of resources that the server answers before the application's
/// handlers.
struct BuiltInResourceSource: Sendable {
    /// The key of the source's position in a listing cursor. It also orders
    /// the sources.
    let key: Key
    /// Whether `resources/list` includes the source's resources.
    let lists: Bool
    /// The contents of the resource at a URI; `nil` when the source does not
    /// have it.
    let read: @Sendable (String, Server.HandlerContext) async throws -> ReadResource.Result?
    /// A page of the source's resources, by its own cursor.
    let list: @Sendable (String?, Server.HandlerContext) async throws -> ListResources.Result

    /// The sources, in the order that `resources/read` consults them and
    /// `resources/list` lists them.
    enum Key: String, CaseIterable, Comparable, Sendable {
        case apps = "u"
        case skills = "s"

        static func < (lhs: Self, rhs: Self) -> Bool {
            allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
        }
    }
}

extension Array where Element == BuiltInResourceSource {
    /// The sources with `source` added, or in place of the source with its
    /// key, in order.
    func installing(_ source: BuiltInResourceSource) -> Self {
        (filter { $0.key != source.key } + [source]).sorted { $0.key < $1.key }
    }
}

extension Server {
    /// The response to a `resources/read` of a built-in resource, or to a
    /// `resources/list` that includes built-in resources; `nil` for the
    /// application's handler.
    ///
    /// A `resources/read` consults the sources in order. The first
    /// `resources/list` page is the application's first page and the first
    /// page of each listed source, so a client that reads one page sees all
    /// of them. Later pages continue the application's listing, then each
    /// source's, in order. The cursor carries every position. A merged page
    /// has the shortest `ttlMs` of its pages, and is `private` when any of
    /// them is; a page without a hint, such as the views', counts with
    /// `cacheHint`, the hint that the server adds to a result without one.
    static func builtInResources(
        _ request: Request<AnyMethod>,
        context: HandlerContext,
        sources: [BuiltInResourceSource],
        applicationList: RequestHandlerBox<HandlerContext>?,
        cacheHint: CacheHint
    ) async throws -> Response<AnyMethod>? {
        let params = request.params.objectValue ?? [:]
        if request.method == ReadResource.name {
            guard let uri = params["uri"]?.stringValue else { return nil }
            for source in sources {
                if let result = try await source.read(uri, context) {
                    return Response(id: request.id, result: try Value(encoding: result))
                }
            }
            return nil
        }
        let listed = sources.filter(\.lists)
        guard request.method == ListResources.name, !listed.isEmpty else { return nil }

        var position = ResourceListingCursor.start(
            listsApplication: applicationList != nil, sources: listed.map(\.key))
        if let value = params["cursor"], value != .null {
            guard let cursor = value.stringValue, var decoded = ResourceListingCursor(cursor) else {
                throw MCPError.invalidParams("Invalid cursor")
            }
            // A position that this server cannot advance would give a next
            // cursor on every page.
            if applicationList == nil { decoded.application = .done }
            decoded.sources = decoded.sources.filter { key, _ in listed.contains { $0.key == key } }
            position = decoded
        }
        var resources: [Value] = []
        var meta: Value?
        var pages: [[String: Value]] = []
        var next = position
        if let application = applicationList, case .page(let cursor) = position.application {
            var forwarded = params
            forwarded["cursor"] = cursor.map(Value.string)
            let response = try await application(
                Request<AnyMethod>(
                    id: request.id, method: request.method, params: .object(forwarded), meta: request.meta),
                context: context)
            guard case .success(let value) = response.result, let object = value.objectValue else { return response }
            resources += object["resources"]?.arrayValue ?? []
            meta = object["_meta"]
            pages.append(object)
            next.application = object["nextCursor"]?.stringValue.map { .page($0) } ?? .done
        }
        // Each source joins the first page, and follows the application's
        // last page and the earlier sources' last pages.
        var earlierDone = position.application == .done
        for source in listed {
            let current = position.sources[source.key] ?? .done
            defer { earlierDone = earlierDone && current == .done }
            guard case .page(let cursor) = current, cursor == nil || earlierDone else { continue }
            let page = try await source.list(cursor, context)
            let encoded = try Value(encoding: page)
            resources += encoded.objectValue?["resources"]?.arrayValue ?? []
            if meta == nil { meta = encoded.objectValue?["_meta"] }
            pages.append(encoded.objectValue ?? [:])
            next.sources[source.key] = page.nextCursor.map { .page($0) } ?? .done
        }
        var result: [String: Value] = ["resources": .array(resources)]
        if let cursor = next.encoded { result["nextCursor"] = .string(cursor) }
        if let meta { result["_meta"] = meta }
        result.merge(mergedCacheHints(pages, default: cacheHint)) { current, _ in current }
        return Response(id: request.id, result: .object(result))
    }

    /// The caching hints of a page merged from `pages`: the shortest
    /// `ttlMs`, and `private` when any page is private, so that no entry is
    /// cached longer or more widely than its own page allows. A page without
    /// a hint counts with `defaultHint`, which the server would add to it
    /// alone. When no page has a hint, the merged page has none either, and
    /// the server adds `defaultHint`.
    private static func mergedCacheHints(_ pages: [[String: Value]], default defaultHint: CacheHint) -> [String: Value]
    {
        var hints: [String: Value] = [:]
        if let first = pages.lazy.compactMap({ $0[ResultKeys.ttlMs] }).first {
            let ttls = pages.compactMap { page -> Int? in
                guard let ttl = page[ResultKeys.ttlMs] else { return defaultHint.timeToLive.wholeMilliseconds }
                return ttl.intValue
            }
            hints[ResultKeys.ttlMs] = ttls.min().map(Value.int) ?? first
        }
        if let first = pages.lazy.compactMap({ $0[ResultKeys.cacheScope] }).first {
            let isPrivate = pages.contains {
                ($0[ResultKeys.cacheScope]?.stringValue ?? defaultHint.scope.rawValue) == CacheScope.private.rawValue
            }
            hints[ResultKeys.cacheScope] = isPrivate ? .string(CacheScope.private.rawValue) : first
        }
        return hints
    }
}

// MARK: - Merged resources/list

/// Where a `resources/list` that includes built-in resources stands in the
/// application's listing and in each source's: a page still to read, by its
/// cursor (`nil` for the first), or done.
struct ResourceListingCursor: Equatable {
    enum Position: Equatable {
        case page(String?)
        case done
    }

    var application: Position
    var sources: [BuiltInResourceSource.Key: Position]

    static func start(listsApplication: Bool, sources: [BuiltInResourceSource.Key]) -> Self {
        .init(
            application: listsApplication ? .page(nil) : .done,
            sources: Dictionary(uniqueKeysWithValues: sources.map { ($0, .page(nil)) }))
    }

    private static let prefix = "mcp-resources:"
    private static let applicationKey = "a"

    private var isDone: Bool {
        application == .done && sources.values.allSatisfy { $0 == .done }
    }

    /// The cursor of this position, or `nil` when every listing is done.
    var encoded: String? {
        guard !isDone else { return nil }
        var object: [String: Value] = [:]
        if case .page(let cursor) = application { object[Self.applicationKey] = cursor.map(Value.string) ?? .null }
        for (key, position) in sources {
            if case .page(let cursor) = position { object[key.rawValue] = cursor.map(Value.string) ?? .null }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(Value.object(object)) else { return nil }
        return Self.prefix + data.base64EncodedString()
    }

    /// The position a cursor of ``encoded`` names; `nil` for any other string.
    init?(_ cursor: String) {
        guard cursor.hasPrefix(Self.prefix), let data = Data(base64Encoded: String(cursor.dropFirst(Self.prefix.count))),
            let value = MCPJSON.parseValue(data)?.objectValue
                ?? (try? MCPJSON.makeDecoder().decode([String: Value].self, from: data))
        else { return nil }
        let known = Set([Self.applicationKey] + BuiltInResourceSource.Key.allCases.map(\.rawValue))
        guard value.keys.allSatisfy(known.contains) else { return nil }
        func position(_ key: String) -> Position? {
            switch value[key] {
            case nil: return .done
            case .null?: return .page(nil)
            case .string(let cursor)?: return .page(cursor)
            default: return nil
            }
        }
        guard let application = position(Self.applicationKey) else { return nil }
        var sources: [BuiltInResourceSource.Key: Position] = [:]
        for key in BuiltInResourceSource.Key.allCases {
            guard let position = position(key.rawValue) else { return nil }
            if position != .done { sources[key] = position }
        }
        self.init(application: application, sources: sources)
        guard !isDone else { return nil }
    }

    init(application: Position, sources: [BuiltInResourceSource.Key: Position]) {
        self.application = application
        self.sources = sources
    }
}
