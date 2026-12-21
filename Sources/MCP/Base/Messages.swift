import struct Foundation.Data
import class Foundation.JSONDecoder
import class Foundation.JSONEncoder

private let jsonrpc = "2.0"

/// A parameters type whose `params` member may be absent on the wire.
///
/// A message that omits `params` decodes with the value of ``init()``.
public protocol NotRequired {
    /// Creates the default parameters value used when `params` is omitted.
    init()
}

/// Parameters or a result with no members.
///
/// Outside this module, in a file that imports Combine, write `MCP.Empty`:
/// Combine declares an `Empty` publisher too. See <doc:MCP#Name-Collisions>.
public struct Empty: NotRequired, Hashable, Codable, Sendable {
    /// Creates an empty value.
    public init() {}
}

extension Value: NotRequired {
    /// Creates ``Value/null``.
    public init() {
        self = .null
    }
}

// MARK: -

/// A method that can be used to send requests and receive responses.
///
/// `Parameters` must encode as a JSON object. For custom methods (and built-in
/// methods without direct `_meta` merging), when the request carries `_meta`,
/// the parameters are re-encoded through ``Value`` to merge it, so their
/// numbers must fit `Int` or `Double`.
///
/// Outside this module on Apple platforms, in a file that imports Foundation
/// or SwiftUI, write `MCP.Method`: the Objective-C runtime declares a `Method`
/// typealias too. See <doc:MCP#Name-Collisions>.
public protocol Method: Sendable {
    /// The parameters of the method.
    associatedtype Parameters: Codable, Hashable, Sendable = Empty
    /// The result of the method.
    associatedtype Result: Codable, Hashable, Sendable = Empty
    /// The name of the method.
    static var name: String { get }
}

/// Type-erased method for request/response handling
struct AnyMethod: Method, Sendable {
    static var name: String { "" }
    typealias Parameters = Value
    typealias Result = Value
}

extension Method where Parameters: NotRequired {
    /// Creates a request for a method whose parameters are optional or empty.
    ///
    /// - Parameters:
    ///   - id: The JSON-RPC request ID. Defaults to a random ID.
    ///   - meta: Optional request-level metadata, sent as `params._meta`.
    /// - Returns: A request with default parameters.
    public static func request(
        id: ID = .random,
        meta: Metadata? = nil
    ) -> Request<Self> {
        Request(id: id, method: name, params: Parameters(), meta: meta)
    }
}

extension Method where Result == Empty {
    /// Creates an empty success response for a method that returns no result.
    ///
    /// - Parameter id: The ID of the request being answered.
    /// - Returns: A success response with an ``Empty`` result.
    public static func response(id: ID) -> Response<Self> {
        Response(id: id, result: Empty())
    }
}

extension Method {
    /// Creates a request with the given parameters.
    ///
    /// - Parameters:
    ///   - parameters: The request parameters.
    ///   - id: The JSON-RPC request ID. Defaults to a random ID.
    ///   - meta: Optional request-level metadata, sent as `params._meta`.
    /// - Returns: A request carrying `parameters`.
    public static func request(
        _ parameters: Self.Parameters,
        id: ID = .random,
        meta: Metadata? = nil
    ) -> Request<Self> {
        Request(id: id, method: name, params: parameters, meta: meta)
    }

    /// Replaced by ``request(_:id:meta:)``.
    @available(*, unavailable, message: "Use request(_:id:meta:)")
    public static func request(
        id: ID = .random,
        _ parameters: Self.Parameters,
        _meta: Metadata? = nil
    ) -> Request<Self> { fatalError() }

    /// Creates a response with the given result.
    ///
    /// - Parameters:
    ///   - id: The ID of the request being answered.
    ///   - result: The successful result of the method.
    /// - Returns: A success response carrying `result`.
    public static func response(
        id: ID,
        result: Self.Result
    ) -> Response<Self> {
        Response(id: id, result: result)
    }

    /// Creates a response with the given error.
    ///
    /// - Parameters:
    ///   - id: The ID of the request being answered, or `nil` for an unattributed
    ///     JSON-RPC error response.
    ///   - error: The error to report.
    /// - Returns: An error response carrying `error`.
    public static func response(
        id: ID?,
        error: MCPError
    ) -> Response<Self> {
        Response(id: id, error: error)
    }
}

// MARK: -

/// A request message.
public struct Request<M: Method>: Hashable, Identifiable, Codable, Sendable {
    /// The request ID.
    public let id: ID
    /// The method name.
    public let method: String
    /// The request parameters.
    public var params: M.Parameters
    /// Request-level metadata, sent as `params._meta`.
    ///
    /// Merged with any `_meta` the parameters encode themselves; on a key
    /// conflict the parameters win. Decoding fills it from `params._meta`,
    /// so a decoded request whose parameters model `_meta` holds the same
    /// keys twice: equality with a request built without `meta` fails, and
    /// a key is removed from the wire only by clearing it in both.
    ///
    /// For custom methods, when `meta` is set, the parameters are re-encoded
    /// through ``Value``, so an integer beyond `Int` or a decimal beyond
    /// `Double` loses precision; most built-in methods merge `_meta` directly.
    public var meta: Metadata?

    init(
        id: ID = .random,
        method: String,
        params: M.Parameters,
        meta: Metadata? = nil
    ) {
        self.id = id
        self.method = method
        self.params = params
        self.meta = meta
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case jsonrpc, id, method, params
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(jsonrpc, forKey: .jsonrpc)
        try container.encode(id, forKey: .id)
        try container.encode(method, forKey: .method)
        if let meta, !meta.fields.isEmpty {
            if let fast = params as? any MetaMergingParameters {
                try container.encode(MetaMergedBox(params: fast, meta: meta), forKey: .params)
            } else {
                try container.encode(try mergingMeta(meta, into: params), forKey: .params)
            }
        } else {
            try container.encode(params, forKey: .params)
        }
    }
}

/// Parameters that can encode themselves with an outer `_meta` envelope merged in
/// without round-tripping through `Value(encoding:)`.
protocol MetaMergingParameters: Encodable {
    func encode(to encoder: any Encoder, mergingMeta meta: Metadata) throws
}

/// Parameters carrying a mutable `meta: Metadata?` property that encodes directly
/// as `_meta`. Adopting this protocol provides `MetaMergingParameters` with own
/// `_meta` keys taking precedence over outer request metadata.
protocol MutableMetaParameters: MetaMergingParameters {
    var meta: Metadata? { get set }
}

extension MutableMetaParameters {
    func encode(to encoder: any Encoder, mergingMeta outerMeta: Metadata) throws {
        var copy = self
        if let own = copy.meta {
            var merged = outerMeta.fields
            merged.merge(own.fields) { _, own in own }
            copy.meta = Metadata(fields: merged)
        } else {
            copy.meta = outerMeta
        }
        try copy.encode(to: encoder)
    }
}

private struct MetaMergedBox: Encodable {
    let params: any MetaMergingParameters
    let meta: Metadata

    func encode(to encoder: any Encoder) throws {
        try params.encode(to: encoder, mergingMeta: meta)
    }
}

extension Empty: MetaMergingParameters {
    func encode(to encoder: any Encoder, mergingMeta meta: Metadata) throws {
        try MetaProbe(meta: meta).encode(to: encoder)
    }
}

private enum AppendedMetaCodingKey: String, CodingKey {
    case meta = "_meta"
}

/// A parameters struct whose `encode(to:)` writes a keyed JSON object and **never**
/// encodes a `_meta` key of its own (types carrying a `meta: Metadata?` property MUST
/// conform to ``MutableMetaParameters`` instead so own fields merge rather than being
/// overwritten). Conforming types inherit direct `_meta` encoding without duplicating
/// their `CodingKeys`.
protocol PlainObjectMetaParameters: MetaMergingParameters {}

extension PlainObjectMetaParameters {
    func encode(to encoder: any Encoder, mergingMeta meta: Metadata) throws {
        try encode(to: encoder)
        var extra = encoder.container(keyedBy: AppendedMetaCodingKey.self)
        try extra.encode(meta, forKey: .meta)
    }
}

/// A method result that can encode itself directly with 2026-07-28 stateless annotations
/// (`resultType`, `_meta.serverInfo`, and cache hints when applicable) without an
/// intermediate `Value` round-trip.
protocol StatelessDirectEncodable: Encodable {
    func encodeWithStatelessAnnotation(
        to encoder: any Encoder,
        serverInfoValue: Value?,
        serverInfoMeta: Metadata?,
        cacheHint: CacheHint?
    ) throws
}

/// Applies `serverInfoValue` (using pre-built `serverInfoMeta` when `meta == nil` to avoid
/// allocating a new dictionary) without overwriting a handler-supplied `serverInfo`.
func applyStatelessServerInfo(
    value serverInfoValue: Value?,
    cachedMeta serverInfoMeta: Metadata?,
    to meta: inout Metadata?
) {
    guard let serverInfoValue else { return }
    if meta == nil {
        meta = serverInfoMeta ?? Metadata(fields: [MetaKey.serverInfo: serverInfoValue])
    } else if meta?.fields[MetaKey.serverInfo] == nil {
        meta?.fields[MetaKey.serverInfo] = serverInfoValue
    }
}

private enum StatelessResultTypeCodingKey: String, CodingKey {
    case resultType
}

private enum StatelessEmptyResultCodingKeys: String, CodingKey {
    case resultType
    case meta = "_meta"
}

extension Empty: StatelessDirectEncodable {
    func encodeWithStatelessAnnotation(
        to encoder: any Encoder,
        serverInfoValue: Value?,
        serverInfoMeta: Metadata?,
        cacheHint: CacheHint?
    ) throws {
        var container = encoder.container(keyedBy: StatelessEmptyResultCodingKeys.self)
        try container.encode(ResultType.complete, forKey: .resultType)
        if let meta = serverInfoMeta ?? serverInfoValue.map({ Metadata(fields: [MetaKey.serverInfo: $0]) }) {
            try container.encode(meta, forKey: .meta)
        }
    }
}

/// A non-cacheable result whose `resultType` is always `.complete` and whose `_meta` lives in `var meta: Metadata?`.
protocol SimpleStatelessResult: StatelessDirectEncodable {
    var meta: Metadata? { get set }
}

extension SimpleStatelessResult {
    func encodeWithStatelessAnnotation(
        to encoder: any Encoder,
        serverInfoValue: Value?,
        serverInfoMeta: Metadata?,
        cacheHint: CacheHint?
    ) throws {
        var copy = self
        applyStatelessServerInfo(value: serverInfoValue, cachedMeta: serverInfoMeta, to: &copy.meta)
        try copy.encode(to: encoder)
        var extra = encoder.container(keyedBy: StatelessResultTypeCodingKey.self)
        try extra.encode(ResultType.complete, forKey: .resultType)
    }
}

/// A cacheable result whose `resultType` is always `.complete` and whose `_meta` lives in `var meta: Metadata?`.
protocol CacheableStatelessResult: StatelessDirectEncodable, CacheableResult {
    var meta: Metadata? { get set }
}

extension CacheableStatelessResult {
    func encodeWithStatelessAnnotation(
        to encoder: any Encoder,
        serverInfoValue: Value?,
        serverInfoMeta: Metadata?,
        cacheHint: CacheHint?
    ) throws {
        var copy = self
        applyStatelessServerInfo(value: serverInfoValue, cachedMeta: serverInfoMeta, to: &copy.meta)
        if let cacheHint {
            if copy.timeToLive == nil {
                copy.timeToLive = cacheHint.timeToLive
            }
            if copy.cacheScope == nil {
                copy.cacheScope = cacheHint.scope
            }
        }
        try copy.encode(to: encoder)
        var extra = encoder.container(keyedBy: StatelessResultTypeCodingKey.self)
        try extra.encode(ResultType.complete, forKey: .resultType)
    }
}

/// Annotation parameters applied when encoding a 2026-07-28 stateless response directly.
struct StatelessResponseAnnotation: Sendable {
    let serverInfo: Implementation
    let serverInfoValue: Value?
    let serverInfoMeta: Metadata?
    let method: String
    let cacheHint: CacheHint
    let isCacheable: Bool

    init(
        serverInfo: Implementation,
        serverInfoValue: Value?,
        serverInfoMeta: Metadata? = nil,
        method: String,
        cacheHint: CacheHint,
        isCacheable: Bool
    ) {
        self.serverInfo = serverInfo
        self.serverInfoValue = serverInfoValue
        self.serverInfoMeta = serverInfoMeta ?? serverInfoValue.map { Metadata(fields: [MetaKey.serverInfo: $0]) }
        self.method = method
        self.cacheHint = cacheHint
        self.isCacheable = isCacheable
    }
}

/// Outcome of invoking a `RequestHandlerBox` via its direct-encoding fast path.
enum EncodedHandlerResponse: Sendable {
    /// Complete JSON-RPC 2.0 response bytes ready to send over the transport.
    case encoded(Data)
    /// Fallback `AnyResponse` (errors or results requiring `Value`-level post-processing).
    case any(AnyResponse)
}

private struct StatelessAnnotatedResultBox: Encodable {
    let result: any StatelessDirectEncodable
    let serverInfoValue: Value?
    let serverInfoMeta: Metadata?
    let cacheHint: CacheHint?

    func encode(to encoder: any Encoder) throws {
        try result.encodeWithStatelessAnnotation(
            to: encoder,
            serverInfoValue: serverInfoValue,
            serverInfoMeta: serverInfoMeta,
            cacheHint: cacheHint)
    }
}

private struct DirectAnnotatedResponse: Encodable {
    let jsonrpc = "2.0"
    let id: ID
    let result: any StatelessDirectEncodable
    let serverInfoValue: Value?
    let serverInfoMeta: Metadata?
    let cacheHint: CacheHint?

    private enum CodingKeys: String, CodingKey {
        case jsonrpc, id, result
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(jsonrpc, forKey: .jsonrpc)
        try container.encode(id, forKey: .id)
        try container.encode(
            StatelessAnnotatedResultBox(
                result: result,
                serverInfoValue: serverInfoValue,
                serverInfoMeta: serverInfoMeta,
                cacheHint: cacheHint),
            forKey: .result)
    }
}

/// Encodes or decodes only `_meta` from a parameters object.
struct MetaProbe: Codable {
    let meta: Metadata?

    private enum CodingKeys: String, CodingKey {
        case meta = "_meta"
    }

    /// Decodes `_meta` from `params`, returning `nil` when `params` or `_meta` is
    /// absent or not an object while propagating `DecodingError.dataCorrupted`
    /// (such as a nesting-depth violation inside `_meta`).
    static func decodeIfPresent<Key: CodingKey>(
        from container: KeyedDecodingContainer<Key>, forKey key: Key
    ) throws -> Metadata? {
        do {
            return try container.decodeIfPresent(MetaProbe.self, forKey: key)?.meta
        } catch DecodingError.typeMismatch, DecodingError.valueNotFound {
            return nil
        }
    }
}

/// Encodes `params` as a JSON object with `meta` merged into its `_meta`;
/// keys already present in the encoded `_meta` win.
private func mergingMeta<P: Codable>(_ meta: Metadata, into params: P) throws -> Value {
    var object: [String: Value]
    switch try Value(encoding: params) {
    case .object(let fields): object = fields
    case .null: object = [:]
    default:
        throw EncodingError.invalidValue(
            params,
            EncodingError.Context(
                codingPath: [], debugDescription: "Parameters with _meta must encode as an object"))
    }
    var merged = meta.fields
    if case .object(let own) = object["_meta"] {
        merged.merge(own) { _, own in own }
    }
    object["_meta"] = .object(merged)
    return .object(object)
}

extension Request {
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(String.self, forKey: .jsonrpc)
        guard version == jsonrpc else {
            throw DecodingError.dataCorruptedError(
                forKey: .jsonrpc, in: container, debugDescription: "Invalid JSON-RPC version")
        }
        // A request's id must be a string or number, never null; `""` is a valid string id.
        if try container.decodeNil(forKey: .id) {
            throw DecodingError.dataCorruptedError(
                forKey: .id, in: container, debugDescription: "Request id must not be null")
        }
        id = try container.decode(ID.self, forKey: .id)
        method = try container.decode(String.self, forKey: .method)
        meta = try MetaProbe.decodeIfPresent(from: container, forKey: .params)

        if M.Parameters.self is NotRequired.Type {
            // For NotRequired parameters, use decodeIfPresent or init()
            params =
                (try container.decodeIfPresent(M.Parameters.self, forKey: .params)
                    ?? (M.Parameters.self as! NotRequired.Type).init() as! M.Parameters)
        } else if let value = try? container.decode(M.Parameters.self, forKey: .params) {
            // If params exists and can be decoded, use it
            params = value
        } else if !container.contains(.params)
            || (try? container.decodeNil(forKey: .params)) == true
        {
            // If params is missing or explicitly null, use Empty for Empty parameters
            // or throw for non-Empty parameters
            if M.Parameters.self == Empty.self {
                params = Empty() as! M.Parameters
            } else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(
                        codingPath: container.codingPath,
                        debugDescription: "Missing required params field"))
            }
        } else {
            // Decode again to report where the parameters are wrong.
            _ = try container.decode(M.Parameters.self, forKey: .params)
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: container.codingPath,
                    debugDescription: "Invalid params field"))
        }
    }
}

/// A type-erased request for request/response handling
typealias AnyRequest = Request<AnyMethod>

/// A method whose JSON-RPC request can be decoded directly from raw UTF-8 JSON bytes
/// without `JSONDecoder` overhead, returning `nil` to fall back to `JSONDecoder` for
/// unusual fields or error diagnostics.
protocol RawJSONRequestDecodable: Method {
    static func decodeRequestFromRawJSON(_ data: Data) -> Request<Self>?
}

private func decodeRawJSONRequest<T: RawJSONRequestDecodable, M: Method>(
    _ type: T.Type, from data: Data, as _: Request<M>.Type
) -> Request<M>? {
    type.decodeRequestFromRawJSON(data) as? Request<M>
}

extension AnyRequest {
    init<T: Method>(_ request: Request<T>) throws {
        let encoder = MCPJSON.makeEncoder()
        let decoder = MCPJSON.makeDecoder()

        let data = try encoder.encode(request)
        self = try decoder.decode(AnyRequest.self, from: data)
    }
}

/// A type-erased request handler that decodes a concrete method request, invokes the handler
/// with its context, and encodes the response back to ``AnyResponse``.
struct RequestHandlerBox<Context: Sendable>: Sendable {
    private let _call: @Sendable (AnyRequest, Context) async throws -> AnyResponse
    private let _callEncoded:
        @Sendable (Data?, AnyRequest?, Context, StatelessResponseAnnotation?) async throws -> EncodedHandlerResponse

    /// Where decoding failed, without Swift type names or debug text: the
    /// peer sees the path of the member and the kind of problem only.
    static func problem(in error: any Error) -> String {
        guard let error = error as? DecodingError else { return "" }
        func path(_ codingPath: [any CodingKey], _ last: (any CodingKey)? = nil) -> String {
            let keys = (codingPath + (last.map { [$0] } ?? []))
                .map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }
            return keys.isEmpty ? "params" : keys.joined(separator: ".")
        }
        switch error {
        case .keyNotFound(let key, let context):
            return ": missing \(path(context.codingPath, key))"
        case .valueNotFound(_, let context):
            return ": missing value at \(path(context.codingPath))"
        case .typeMismatch(_, let context):
            return ": wrong type at \(path(context.codingPath))"
        case .dataCorrupted(let context):
            return ": invalid value at \(path(context.codingPath))"
        @unknown default:
            return ""
        }
    }

    init<M: Method>(
        _ handler: @escaping @Sendable (Request<M>, Context) async throws -> Response<M>
    ) {
        self._call = { request, context in
            let encoder = MCPJSON.makeEncoder()

            // Create a concrete request from the type-erased one.
            let data = try encoder.encode(request)
            let typedRequest: Request<M>
            do {
                if let fastMethod = M.self as? any RawJSONRequestDecodable.Type,
                    let fastDecoded = decodeRawJSONRequest(fastMethod, from: data, as: Request<M>.self)
                {
                    typedRequest = fastDecoded
                } else {
                    let decoder = MCPJSON.makeDecoder()
                    typedRequest = try decoder.decode(Request<M>.self, from: data)
                }
            } catch {
                throw MCPError.invalidParams("Invalid params for \(M.name)\(Self.problem(in: error))")
            }

            // Handle with concrete type
            let response = try await handler(typedRequest, context)

            // Convert result to AnyMethod response
            switch response.result {
            case .success(let result):
                return Response(id: response.id, result: Swift.Result.success(try Value(encoding: result)))
            case .failure(let error):
                return Response(id: response.id, error: error)
            }
        }

        self._callEncoded = { rawData, request, context, annotation in
            let requestData: Data
            if let rawData {
                requestData = rawData
            } else if let request {
                requestData = try MCPJSON.makeEncoder().encode(request)
            } else {
                throw MCPError.internalError("Missing request data")
            }

            let typedRequest: Request<M>
            if let fastMethod = M.self as? any RawJSONRequestDecodable.Type,
                let fastDecoded = decodeRawJSONRequest(fastMethod, from: requestData, as: Request<M>.self)
            {
                typedRequest = fastDecoded
            } else {
                let decoder = MCPJSON.makeDecoder()
                do {
                    typedRequest = try decoder.decode(Request<M>.self, from: requestData)
                } catch {
                    throw MCPError.invalidParams("Invalid params for \(M.name)\(Self.problem(in: error))")
                }
            }

            let response = try await handler(typedRequest, context)

            switch response.result {
            case .failure(let error):
                return .any(Response(id: response.id, error: error))
            case .success(let result):
                let sortedEncoder = MCPJSON.makeSortedEncoder()
                guard let annotation else {
                    return .encoded(try sortedEncoder.encode(response))
                }
                if let id = response.id, let direct = result as? any StatelessDirectEncodable {
                    let envelope = DirectAnnotatedResponse(
                        id: id,
                        result: direct,
                        serverInfoValue: annotation.serverInfoValue,
                        serverInfoMeta: annotation.serverInfoMeta,
                        cacheHint: annotation.isCacheable ? annotation.cacheHint : nil)
                    return .encoded(try sortedEncoder.encode(envelope))
                }
                let annotated = StatelessRequests.annotate(
                    try Value(encoding: result),
                    method: annotation.method,
                    serverInfo: annotation.serverInfo,
                    serverInfoValue: annotation.serverInfoValue,
                    cacheHint: annotation.cacheHint)
                return .any(Response(id: response.id, result: .success(annotated)))
            }
        }
    }

    func callAsFunction(_ request: AnyRequest, context: Context) async throws -> AnyResponse {
        try await _call(request, context)
    }

    func callEncoding(
        rawData: Data?,
        request: AnyRequest?,
        context: Context,
        annotation: StatelessResponseAnnotation?
    ) async throws -> EncodedHandlerResponse {
        try await _callEncoded(rawData, request, context, annotation)
    }
}

// MARK: -

/// A response message.
public struct Response<M: Method>: Hashable, Identifiable, Codable, Sendable {
    /// The response ID, or `nil` for a JSON-RPC `null` ID on an unattributed error response
    /// (JSON-RPC 2.0 §5).
    public let id: ID?
    /// The response result.
    public var result: Swift.Result<M.Result, MCPError>

    /// Creates a response with a result or an error.
    ///
    /// - Parameters:
    ///   - id: See ``id``.
    ///   - result: See ``result``.
    public init(
        id: ID?,
        result: Swift.Result<M.Result, MCPError>
    ) {
        self.id = id
        self.result = result
    }

    /// Creates a success response.
    ///
    /// - Parameters:
    ///   - id: The JSON-RPC request identifier this response answers.
    ///   - result: The successful result of the method.
    public init(
        id: ID,
        result: M.Result
    ) {
        self.init(id: id, result: .success(result))
    }

    /// Creates an error response.
    ///
    /// - Parameters:
    ///   - id: See ``id``.
    ///   - error: The error to report.
    public init(
        id: ID?,
        error: MCPError
    ) {
        self.init(id: id, result: .failure(error))
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case jsonrpc, id, result, error
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(jsonrpc, forKey: .jsonrpc)
        if let id {
            try container.encode(id, forKey: .id)
        } else {
            if case .success = result {
                throw EncodingError.invalidValue(
                    self,
                    EncodingError.Context(
                        codingPath: container.codingPath + [CodingKeys.id],
                        debugDescription: "A success response cannot have a null ID"))
            }
            try container.encodeNil(forKey: .id)
        }

        switch result {
        case .success(let result):
            try container.encode(result, forKey: .result)
        case .failure(let error):
            try container.encode(error, forKey: .error)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(String.self, forKey: .jsonrpc)
        guard version == jsonrpc else {
            throw DecodingError.dataCorruptedError(
                forKey: .jsonrpc, in: container, debugDescription: "Invalid JSON-RPC version")
        }
        guard container.contains(.id) else {
            throw DecodingError.keyNotFound(
                CodingKeys.id,
                DecodingError.Context(
                    codingPath: container.codingPath,
                    debugDescription: "Missing required 'id' field"))
        }
        if try container.decodeNil(forKey: .id) {
            id = nil
        } else {
            id = try container.decode(ID.self, forKey: .id)
        }
        if id == nil, container.contains(.result) {
            throw DecodingError.dataCorruptedError(
                forKey: .id, in: container,
                debugDescription: "A success response cannot have a null ID")
        }
        if let result = try? container.decode(M.Result.self, forKey: .result) {
            self.result = .success(result)
        } else if let error = try? container.decode(MCPError.self, forKey: .error) {
            self.result = .failure(error)
        } else {
            // Decode again to report where the result or the error is wrong.
            if container.contains(.result) {
                _ = try container.decode(M.Result.self, forKey: .result)
            } else if container.contains(.error) {
                _ = try container.decode(MCPError.self, forKey: .error)
            }
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: container.codingPath,
                    debugDescription: "Invalid response"))
        }
    }
}

/// A type-erased response for request/response handling
typealias AnyResponse = Response<AnyMethod>

extension AnyResponse {
    init<T: Method>(_ response: Response<T>) throws {
        switch response.result {
        case .success(let result):
            self = Response<AnyMethod>(
                id: response.id,
                result: .success(try Value(encoding: result))
            )
        case .failure(let error):
            self = Response<AnyMethod>(
                id: response.id,
                result: .failure(error)
            )
        }
    }
}

// MARK: -

/// A notification method: its name and the type of its parameters.
///
/// Conform a caseless `enum` to define a notification; ``Message`` carries
/// an instance on the wire. Outside this module, in a file that imports
/// Foundation, write `MCP.Notification`: Foundation declares a
/// `Notification` type too. See <doc:MCP#Name-Collisions>.
public protocol Notification: Sendable {
    /// The parameters of the notification.
    associatedtype Parameters: Hashable, Codable, Sendable = Empty
    /// The name of the notification, for example `notifications/tools/list_changed`.
    static var name: String { get }
}

/// A type-erased notification for message handling
enum AnyNotification: Notification, Sendable {
    static var name: String { "" }
    typealias Parameters = Value
}

/// A message that can be used to send notifications.
public struct Message<N: Notification>: Hashable, Codable, Sendable {
    /// The method name.
    public let method: String
    /// The notification parameters.
    public var params: N.Parameters
    /// Notification-level metadata, sent as `params._meta`.
    ///
    /// Merged with any `_meta` the parameters encode themselves; on a key
    /// conflict the parameters win. Decoding fills it from `params._meta`,
    /// so a decoded notification whose parameters model `_meta` holds the
    /// same keys twice: equality with a message built without `meta` fails,
    /// and a key is removed from the wire only by clearing it in both.
    ///
    /// When it is set, the parameters are re-encoded through ``Value``, so
    /// an integer beyond `Int` or a decimal beyond `Double` loses precision.
    public var meta: Metadata?

    /// Creates a notification message.
    ///
    /// On 2026-07-28 `subscriptions/listen` streams, subscription notifications
    /// forward custom `meta` to every matching subscriber (stripping client-request
    /// envelope keys and overwriting `io.modelcontextprotocol/subscriptionId` per
    /// stream). Avoid attaching caller-private metadata to broadcast notifications,
    /// or use ``Server/notify(_:where:)`` for scoped delivery.
    ///
    /// - Parameters:
    ///   - params: See ``params``.
    ///   - meta: See ``meta``.
    public init(_ params: N.Parameters, meta: Metadata? = nil) {
        self.method = N.name
        self.params = params
        self.meta = meta
    }

    /// Creates a type-erased notification message with an explicit method name.
    internal init(method: String, params: N.Parameters, meta: Metadata? = nil) {
        self.method = method
        self.params = params
        self.meta = meta
    }

    /// Replaced by ``init(_:meta:)``.
    @available(*, unavailable, message: "Use Message(_:meta:) or N.message(_:); the method name comes from N.name")
    public init(method: String, params: N.Parameters, _meta: Metadata? = nil) { fatalError() }

    private enum CodingKeys: String, CodingKey {
        case jsonrpc, method, params
    }

    /// A member a notification must not have.
    private enum RequestKeys: String, CodingKey {
        case id
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(jsonrpc, forKey: .jsonrpc)
        try container.encode(method, forKey: .method)
        if let meta, !meta.fields.isEmpty {
            try container.encode(try mergingMeta(meta, into: params), forKey: .params)
        } else if N.Parameters.self != Empty.self {
            try container.encode(params, forKey: .params)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(String.self, forKey: .jsonrpc)
        guard version == jsonrpc else {
            throw DecodingError.dataCorruptedError(
                forKey: .jsonrpc, in: container, debugDescription: "Invalid JSON-RPC version")
        }
        // A message with an `id` is a request, even when the id is not one
        // a request may have; it is never a notification.
        let requestKeys = try decoder.container(keyedBy: RequestKeys.self)
        guard !requestKeys.contains(.id) else {
            throw DecodingError.dataCorruptedError(
                forKey: .id, in: requestKeys, debugDescription: "A notification must not have an id")
        }
        method = try container.decode(String.self, forKey: .method)
        meta = try MetaProbe.decodeIfPresent(from: container, forKey: .params)

        if N.Parameters.self is NotRequired.Type {
            // For NotRequired parameters, use decodeIfPresent or init()
            params =
                (try container.decodeIfPresent(N.Parameters.self, forKey: .params)
                    ?? (N.Parameters.self as! NotRequired.Type).init() as! N.Parameters)
        } else if let value = try? container.decode(N.Parameters.self, forKey: .params) {
            // If params exists and can be decoded, use it
            params = value
        } else if !container.contains(.params)
            || (try? container.decodeNil(forKey: .params)) == true
        {
            // If params is missing or explicitly null, use Empty for Empty parameters
            // or throw for non-Empty parameters
            if N.Parameters.self == Empty.self {
                params = Empty() as! N.Parameters
            } else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(
                        codingPath: container.codingPath,
                        debugDescription: "Missing required params field"))
            }
        } else {
            // Decode again to report where the parameters are wrong.
            _ = try container.decode(N.Parameters.self, forKey: .params)
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: container.codingPath,
                    debugDescription: "Invalid params field"))
        }
    }
}

/// A type-erased message for message handling
typealias AnyMessage = Message<AnyNotification>

extension Notification where Parameters == Empty {
    /// Creates a message with empty parameters.
    ///
    /// On 2026-07-28 `subscriptions/listen` streams, subscription notifications
    /// forward `meta` to every matching subscriber (with
    /// `io.modelcontextprotocol/subscriptionId` overwritten per stream). Avoid
    /// attaching caller-private or request-scoped metadata to broadcast
    /// notifications.
    ///
    /// - Parameter meta: Optional notification-level metadata, sent as `params._meta`.
    /// - Returns: A notification message with ``Empty`` parameters.
    public static func message(meta: Metadata? = nil) -> Message<Self> {
        Message(Empty(), meta: meta)
    }
}

extension Notification {
    /// Creates a message with the given parameters.
    ///
    /// On 2026-07-28 `subscriptions/listen` streams, subscription notifications
    /// forward `meta` to every matching subscriber (with
    /// `io.modelcontextprotocol/subscriptionId` overwritten per stream). Avoid
    /// attaching caller-private or request-scoped metadata to broadcast
    /// notifications.
    ///
    /// - Parameters:
    ///   - parameters: The notification parameters.
    ///   - meta: Optional notification-level metadata, sent as `params._meta`.
    /// - Returns: A notification message carrying `parameters`.
    public static func message(
        _ parameters: Parameters,
        meta: Metadata? = nil
    ) -> Message<Self> {
        Message(parameters, meta: meta)
    }
}

/// A notification handler added with ``Server/addNotificationHandler(for:_:)``.
public struct NotificationHandlerRegistration: Sendable {
    private let _remove: @Sendable () async -> Void

    init(remove: @escaping @Sendable () async -> Void) {
        self._remove = remove
    }

    /// Removes the handler; later notifications no longer reach it. Removing twice does nothing.
    public func remove() async {
        await _remove()
    }
}

/// A type-erased notification handler.
struct NotificationHandlerBox: Sendable {
    private let _call: @Sendable (Message<AnyNotification>) async throws -> Void

    init<N: Notification>(
        _ handler: @escaping @Sendable (Message<N>) async throws -> Void
    ) {
        self._call = { notification in
            // Create a concrete notification from the type-erased one
            let data = try MCPJSON.makeEncoder().encode(notification)
            let typedNotification = try MCPJSON.makeDecoder().decode(Message<N>.self, from: data)

            try await handler(typedNotification)
        }
    }

    func callAsFunction(_ notification: Message<AnyNotification>) async throws {
        try await _call(notification)
    }
}
