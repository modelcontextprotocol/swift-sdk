import class Foundation.JSONDecoder
import class Foundation.JSONEncoder

// Multi round-trip requests (SEP-2322).
//
// At protocol 2026-07-28 a server cannot send requests to the client. When
// `tools/call`, `prompts/get` or `resources/read` needs input, the server
// returns an input-required result that carries `inputRequests`; the client
// fulfills them and sends the request again with `inputResponses` and the
// echoed `requestState`.

/// A request that a server embeds in an input-required result.
///
/// The client fulfills it as it would fulfill the same request sent by the
/// server, and returns the outcome as an ``InputResponse`` under the same key.
///
/// No other case is added in 1.x: a kind from a later revision is ``unknown(method:params:)``.
public enum InputRequest: Hashable, Sendable {
    /// `elicitation/create`: ask the user for input.
    case elicitation(CreateElicitation.Parameters)
    /// `sampling/createMessage`: ask the client's model for a completion.
    ///
    /// > Important: Sampling is deprecated by the specification (SEP-2577) and can be removed in
    ///   the first revision released on or after 2027-07-28. It works on every revision that has it.
    ///   To migrate, call the API of an LLM provider from the server.
    case sampling(CreateSamplingMessage.Parameters)
    /// `roots/list`: ask for the client's roots.
    ///
    /// - Parameter meta: Optional request metadata, encoded as `params._meta`.
    ///
    /// > Important: Roots is deprecated by the specification (SEP-2577) and can be removed in the
    ///   first revision released on or after 2027-07-28. It works on every revision that has it. To
    ///   migrate, pass directories or files in tool arguments, resource URIs or server configuration.
    case listRoots(meta: Metadata? = nil)
    /// A request the SDK does not know, from a later revision: its method and
    /// `params`. The client fulfills it with the handler registered for the
    /// method, if any.
    case unknown(method: String, params: Value)

    /// The method of the request.
    public var method: String {
        switch self {
        case .elicitation: return CreateElicitation.name
        case .sampling: return CreateSamplingMessage.name
        case .listRoots: return ListRoots.name
        case .unknown(let method, _): return method
        }
    }

    /// Creates a form elicitation input request.
    ///
    /// - Parameters:
    ///   - message: The prompt shown to the user.
    ///   - requestedSchema: The schema describing the requested form fields.
    ///   - meta: Optional request metadata.
    /// - Returns: An ``elicitation(_:)`` input request configured for form mode.
    public static func elicitation(
        message: String,
        requestedSchema: Elicitation.RequestedSchema = .init(),
        meta: Metadata? = nil
    ) -> InputRequest {
        .elicitation(.form(.init(message: message, requestedSchema: requestedSchema, meta: meta)))
    }

    /// Creates a URL-mode elicitation input request.
    ///
    /// - Parameters:
    ///   - message: The prompt explaining why the user should visit `url`.
    ///   - url: The external URL for the user to visit.
    ///   - elicitationID: The unique identifier for this elicitation (2025-11-25). It is left
    ///     out at 2026-07-28, which removed it; at 2025-11-25 an empty ID is replaced with a
    ///     generated one.
    ///   - meta: Optional request metadata.
    /// - Returns: An ``elicitation(_:)`` input request configured for URL mode.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/client/elicitation
    public static func elicitation(
        message: String,
        url: String,
        elicitationID: String,
        meta: Metadata? = nil
    ) -> InputRequest {
        .elicitation(.url(.init(message: message, url: url, elicitationID: elicitationID, meta: meta)))
    }

    /// The capability the client must declare to receive this request.
    func isSupported(by capabilities: Client.Capabilities) -> Bool {
        switch self {
        case .elicitation(let params):
            guard let elicitation = capabilities.elicitation else { return false }
            switch params {
            case .url: return elicitation.url != nil
            // An empty declaration means form, as the wire decoder reads it.
            case .form: return elicitation.form != nil || elicitation.url == nil
            // The SDK does not know which sub-capability the mode needs.
            case .unknown: return true
            }
        case .sampling(let params):
            guard let sampling = capabilities.sampling else { return false }
            if params.usesTools, sampling.tools == nil { return false }
            if params.usesContext, sampling.context == nil { return false }
            return true
        case .listRoots: return capabilities.roots != nil
        // The SDK does not know which capability it needs.
        case .unknown: return true
        }
    }

    /// Adds the capability this request needs to `capabilities`.
    func require(in capabilities: inout Client.Capabilities) {
        switch self {
        case .elicitation(let params):
            var elicitation = capabilities.elicitation ?? .init(form: nil)
            switch params {
            case .url: elicitation.url = .init()
            case .form: elicitation.form = .init()
            case .unknown: break
            }
            capabilities.elicitation = elicitation
        case .sampling(let params):
            var sampling = capabilities.sampling ?? .init()
            if params.usesTools { sampling.tools = .init() }
            if params.usesContext { sampling.context = .init() }
            capabilities.sampling = sampling
        case .listRoots: capabilities.roots = capabilities.roots ?? .init()
        case .unknown: break
        }
    }

    /// The `params` of the request.
    func params() throws -> Value {
        switch self {
        case .elicitation(let params): return try Value(encoding: params)
        case .sampling(let params): return try Value(encoding: params)
        case .listRoots(let meta):
            if let meta {
                return ["_meta": .object(meta.fields)]
            }
            return [:]
        case .unknown(_, let params): return params
        }
    }
}

extension InputRequest: Codable {
    private enum CodingKeys: String, CodingKey {
        case method, params
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let method = try container.decode(String.self, forKey: .method)
        switch method {
        case CreateElicitation.name:
            self = .elicitation(try container.decode(CreateElicitation.Parameters.self, forKey: .params))
        case CreateSamplingMessage.name:
            self = .sampling(try container.decode(CreateSamplingMessage.Parameters.self, forKey: .params))
        case ListRoots.name:
            let meta = try container.decodeIfPresent(MetaProbe.self, forKey: .params)?.meta
            self = .listRoots(meta: meta)
        default:
            let params = try container.decodeIfPresent(Value.self, forKey: .params)
            self = .unknown(method: method, params: params ?? [:])
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(method, forKey: .method)
        switch self {
        case .elicitation(let params): try container.encode(params, forKey: .params)
        case .sampling(let params): try container.encode(params, forKey: .params)
        case .listRoots(let meta):
            if let meta {
                try container.encode(MetaProbe(meta: meta), forKey: .params)
            } else {
                try container.encode(Empty(), forKey: .params)
            }
        case .unknown(_, let params): try container.encode(params, forKey: .params)
        }
    }
}

/// The client's outcome for one ``InputRequest``.
///
/// On the wire it is the plain result of the request. Decoding tells the
/// kinds apart by shape: `roots` for roots, `action` for elicitation,
/// `content` or `model` for sampling, otherwise ``unknown(_:)``. A result
/// with one of these keys that does not decode as that kind is also
/// ``unknown(_:)``, so a handler that reads ``elicitation``, ``sampling`` or
/// ``roots`` gets `nil` for a malformed result.
///
/// No other case is added in 1.x: a kind from a later revision is ``unknown(_:)``.
public enum InputResponse: Hashable, Sendable {
    /// The result of `elicitation/create`.
    case elicitation(CreateElicitation.Result)
    /// The result of `sampling/createMessage`.
    ///
    /// > Important: Sampling is deprecated by the specification (SEP-2577) and can be removed in
    ///   the first revision released on or after 2027-07-28. It works on every revision that has it.
    ///   To migrate, call the API of an LLM provider from the server.
    case sampling(CreateSamplingMessage.Result)
    /// The result of `roots/list`.
    ///
    /// > Important: Roots is deprecated by the specification (SEP-2577) and can be removed in the
    ///   first revision released on or after 2027-07-28. It works on every revision that has it. To
    ///   migrate, pass directories or files in tool arguments, resource URIs or server configuration.
    case roots(ListRoots.Result)
    /// The result of a request the SDK does not know, as received.
    case unknown(Value)

    /// The elicitation result, if this is one.
    public var elicitation: CreateElicitation.Result? {
        if case .elicitation(let result) = self { return result }
        return nil
    }

    /// The sampling result, if this is one.
    public var sampling: CreateSamplingMessage.Result? {
        if case .sampling(let result) = self { return result }
        return nil
    }

    /// The roots, if this is a roots result.
    public var roots: [Root]? {
        if case .roots(let result) = self { return result.roots }
        return nil
    }

    /// Decodes the result of a request of `method`: the response is sent on
    /// as the handler returned it.
    init(method: String, result: Value) throws {
        switch method {
        case CreateElicitation.name: self = .elicitation(try CreateElicitation.Result(decoding: result))
        case CreateSamplingMessage.name: self = .sampling(try CreateSamplingMessage.Result(decoding: result))
        case ListRoots.name: self = .roots(try ListRoots.Result(decoding: result))
        default: self = .unknown(result)
        }
    }
}

extension InputResponse: Codable {
    private enum ShapeKeys: String, CodingKey {
        case roots, action, content, model
    }

    private struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    private static let elicitationResultKeys: Set<String> = ["action", "content", "_meta"]
    private static let knownElicitationActions: Set<CreateElicitation.Result.Action> = [.accept, .decline, .cancel]

    public init(from decoder: Decoder) throws {
        let shape = try decoder.container(keyedBy: ShapeKeys.self)
        // A result of a later kind may share a key with a known one: it is
        // unknown when it does not decode as the kind its shape suggests.
        if shape.contains(.roots), let result = try? ListRoots.Result(from: decoder) {
            self = .roots(result)
        } else if shape.contains(.action), !shape.contains(.model),
            let result = try? CreateElicitation.Result(from: decoder),
            try Self.knownElicitationActions.contains(result.action)
                || Set(decoder.container(keyedBy: AnyKey.self).allKeys.map(\.stringValue))
                    .isSubset(of: Self.elicitationResultKeys)
        {
            self = .elicitation(result)
        } else if shape.contains(.content) || shape.contains(.model),
            let result = try? CreateSamplingMessage.Result(from: decoder)
        {
            self = .sampling(result)
        } else {
            self = .unknown(try Value(from: decoder))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .elicitation(let result): try result.encode(to: encoder)
        case .sampling(let result): try result.encode(to: encoder)
        case .roots(let result): try result.encode(to: encoder)
        case .unknown(let value): try value.encode(to: encoder)
        }
    }
}

// MARK: - Carriers

/// What an input-required result asks the client for (SEP-2322).
///
/// Frozen: no case is added in 1.x (a result carries input requests, state, or both).
public enum InputRequirement: Hashable, Sendable {
    /// Requests the client fulfills before it retries, and state it echoes.
    case requests([String: InputRequest], requestState: String? = nil)
    /// Only state: the server isn't done; the client retries with it.
    case requestState(String)

    /// The input requests, if any.
    var inputRequests: [String: InputRequest]? {
        if case .requests(let requests, _) = self { return requests }
        return nil
    }

    /// The request state to echo, if any.
    var requestState: String? {
        switch self {
        case .requests(_, let state): return state
        case .requestState(let state): return state
        }
    }

    /// Returns a copy carrying `state`.
    func withRequestState(_ state: String) -> InputRequirement {
        switch self {
        case .requests(let requests, _): return .requests(requests, requestState: state)
        case .requestState: return .requestState(state)
        }
    }

    /// The requirement as 2026-07-28 sends it: see ``InputRequest/shapedForStateless``.
    var shapedForStateless: InputRequirement {
        guard case .requests(let requests, let state) = self else { return self }
        return .requests(requests.mapValues(\.shapedForStateless), requestState: state)
    }
}

extension InputRequest {
    /// The request as 2026-07-28 sends it. That revision removed `elicitationId`
    /// from URL-mode elicitations, so an ID is cleared and left out.
    var shapedForStateless: InputRequest {
        guard case .elicitation(.url(var url)) = self, !url.elicitationID.isEmpty else { return self }
        url.elicitationID = ""
        return .elicitation(.url(url))
    }
}

/// The result of a request that may ask for input: `tools/call`,
/// `prompts/get` or `resources/read`.
protocol InputRequiringResult: Codable, Sendable {
    var inputRequirement: InputRequirement? { get set }
    var resultType: ResultType { get }
    /// Whether the result also carries its normal content.
    var hasContent: Bool { get }
}

extension InputRequiringResult {
    var isInputRequired: Bool { resultType == .inputRequired }
    var inputRequests: [String: InputRequest]? { inputRequirement?.inputRequests }
    var requestState: String? {
        get { inputRequirement?.requestState }
        set {
            if let newValue, let current = inputRequirement {
                inputRequirement = current.withRequestState(newValue)
            }
        }
    }
}

/// The parameters of a request that may be retried with input responses.
protocol InputRespondingParameters: Codable, Sendable {
    var inputResponses: [String: InputResponse]? { get }
    var requestState: String? { get }
    /// A copy that carries the responses and state for the next round.
    func retrying(inputResponses: [String: InputResponse]?, requestState: String?) -> Self
    /// What a sealed `requestState` is bound to: the tool or prompt name or
    /// resource URI, and the arguments.
    var stateBinding: (target: String, arguments: Value) { get }
}

enum MRTR {
    /// The methods whose results may ask for input.
    static let carriers: Set<String> = [CallTool.name, GetPrompt.name, ReadResource.name]

    /// The most handler calls the server bridge makes for one request. The
    /// client uses `Client.Configuration.multiRoundTrip.maximumRounds`.
    static let maxRounds = 10

    /// The client's first wait before retrying a result without input requests.
    static let stateOnlyInitialDelay: Duration = .milliseconds(50)
    static let stateOnlyMaximumDelay: Duration = .milliseconds(250)

    /// Decodes `inputResponses`, rejecting an explicit `null`.
    static func decodeInputResponses<Key: CodingKey>(
        _ container: KeyedDecodingContainer<Key>, forKey key: Key
    ) throws -> [String: InputResponse]? {
        guard container.contains(key) else { return nil }
        if try container.decodeNil(forKey: key) {
            throw DecodingError.dataCorruptedError(
                forKey: key, in: container, debugDescription: "inputResponses must be an object")
        }
        return try container.decode([String: InputResponse].self, forKey: key)
    }

    /// Decodes an ``InputRequirement`` from an `input_required` result container.
    static func decodeInputRequirement<Key: CodingKey>(
        from container: KeyedDecodingContainer<Key>,
        requestsKey: Key,
        stateKey: Key,
        resultTypeKey: Key
    ) throws -> InputRequirement {
        let requests = try container.decodeIfPresent([String: InputRequest].self, forKey: requestsKey)
        let state = try container.decodeIfPresent(String.self, forKey: stateKey)
        if let requests {
            return .requests(requests, requestState: state)
        }
        if let state {
            return .requestState(state)
        }
        throw DecodingError.dataCorruptedError(
            forKey: resultTypeKey, in: container,
            debugDescription: "input_required result must include inputRequests or requestState")
    }

    /// The resultType a result carries: `inputRequired` whenever
    /// `inputRequirement` is set, otherwise any unknown declared type or `complete`.
    static func resultType(declared: ResultType?, inputRequirement: InputRequirement?) -> ResultType {
        if inputRequirement != nil { return .inputRequired }
        return declared ?? .complete
    }

    /// The unknown resultType to preserve for a decoded result: `nil` for
    /// `complete` and `input_required` (whose state lives in `inputRequirement`),
    /// so decoded, factory-built, and mutated results compare equal.
    static func declared(_ decoded: ResultType?) -> ResultType? {
        switch decoded {
        case nil, .complete, .inputRequired: return nil
        default: return decoded
        }
    }
}

extension Decodable {
    /// Decodes a value from its JSON `Value`.
    init(decoding value: Value) throws {
        self = try MCPJSON.makeDecoder().decode(Self.self, from: MCPJSON.makeEncoder().encode(value))
    }
}
