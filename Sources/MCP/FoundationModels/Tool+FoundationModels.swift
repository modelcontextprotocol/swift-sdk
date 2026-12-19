import Foundation

#if canImport(FoundationModels)
    import FoundationModels

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    @available(tvOS, unavailable)
    extension MCP.Tool {
        /// Creates a tool whose input schema is the generation schema of a
        /// `Generable` type.
        ///
        /// ```swift
        /// @Generable
        /// struct WeatherQuery {
        ///     @Guide(description: "City name")
        ///     var city: String
        /// }
        ///
        /// let tool = try MCP.Tool(
        ///     name: "get_weather",
        ///     description: "Forecast for a city",
        ///     arguments: WeatherQuery.self)
        /// ```
        ///
        /// Decode the arguments of a call with
        /// ``CallTool/Parameters/arguments(as:)``.
        ///
        /// - Parameters:
        ///   - name: See ``name``.
        ///   - description: See ``description``.
        ///   - arguments: The `Generable` type whose generation schema defines ``inputSchema``.
        ///   - title: See ``title``.
        ///   - annotations: See ``annotations``.
        ///   - icons: See ``icons``.
        ///   - execution: See ``execution``.
        ///   - meta: See ``meta``.
        /// - Throws: ``FoundationModels/GenerationSchema/JSONSchemaError``
        ///   when the schema of `arguments` is not an object, as MCP requires
        ///   (a `@Generable` enum or a `String` cannot be the arguments), or
        ///   `EncodingError` when the schema contains a non-finite bound.
        public init<Arguments: Generable>(
            name: String,
            description: String?,
            arguments: Arguments.Type,
            title: String? = nil,
            annotations: Annotations = [],
            icons: [Icon]? = nil,
            execution: Execution? = nil,
            meta: Metadata? = nil
        ) throws {
            self.init(
                name: name,
                description: description,
                inputSchema: try Self.objectSchema(Arguments.generationSchema, of: "arguments"),
                title: title,
                annotations: annotations,
                icons: icons,
                execution: execution,
                meta: meta)
        }

        /// Creates a tool whose input and output schemas are the generation
        /// schemas of `Generable` types.
        ///
        /// Return the output of a call with
        /// ``CallTool/Result/init(_:isError:meta:)``, which fills
        /// `structuredContent`.
        ///
        /// - Parameters:
        ///   - name: See ``name``.
        ///   - description: See ``description``.
        ///   - arguments: The `Generable` type whose generation schema defines ``inputSchema``.
        ///   - output: The `Generable` type whose generation schema defines ``outputSchema``.
        ///   - title: See ``title``.
        ///   - annotations: See ``annotations``.
        ///   - icons: See ``icons``.
        ///   - execution: See ``execution``.
        ///   - meta: See ``meta``.
        /// - Throws: ``FoundationModels/GenerationSchema/JSONSchemaError``
        ///   when the schema of `arguments` or `output` is not an object, as
        ///   MCP requires, or `EncodingError` when a schema contains a
        ///   non-finite bound.
        public init<Arguments: Generable, Output: Generable>(
            name: String,
            description: String?,
            arguments: Arguments.Type,
            output: Output.Type,
            title: String? = nil,
            annotations: Annotations = [],
            icons: [Icon]? = nil,
            execution: Execution? = nil,
            meta: Metadata? = nil
        ) throws {
            self.init(
                name: name,
                description: description,
                inputSchema: try Self.objectSchema(Arguments.generationSchema, of: "arguments"),
                title: title,
                annotations: annotations,
                outputSchema: try Self.objectSchema(Output.generationSchema, of: "output"),
                icons: icons,
                execution: execution,
                meta: meta)
        }

        /// Creates the MCP definition of a FoundationModels tool.
        ///
        /// The name, description and input schema are the tool's. When the
        /// tool's `Output` is a `Generable` type whose schema is an object,
        /// that schema is the output schema. Serve calls with
        /// `call(_:)` on the tool.
        ///
        /// - Parameters:
        ///   - tool: The FoundationModels tool to expose over MCP.
        ///   - title: See ``title``.
        ///   - annotations: See ``annotations``.
        ///   - icons: See ``icons``.
        ///   - execution: See ``execution``.
        ///   - meta: See ``meta``.
        /// - Throws: ``FoundationModels/GenerationSchema/JSONSchemaError``
        ///   when the tool's parameters are not an object, as MCP requires, or
        ///   `EncodingError` when a schema contains a non-finite bound.
        public init<T: FoundationModels.Tool>(
            _ tool: T,
            title: String? = nil,
            annotations: Annotations = [],
            icons: [Icon]? = nil,
            execution: Execution? = nil,
            meta: Metadata? = nil
        ) throws {
            var outputSchema: Value?
            if let output = T.Output.self as? any Generable.Type {
                let encoded = try Value(encoding: output.generationSchema)
                if encoded.objectValue?["type"]?.stringValue == "object" {
                    outputSchema = encoded
                }
            }
            self.init(
                name: tool.name,
                description: tool.description,
                inputSchema: try Self.objectSchema(tool.parameters, of: "arguments"),
                title: title,
                annotations: annotations,
                outputSchema: outputSchema,
                icons: icons,
                execution: execution,
                meta: meta)
        }

        /// `schema` as JSON Schema, which must be an object.
        static func objectSchema(_ schema: GenerationSchema, of role: String) throws -> Value {
            let value = try Value(encoding: schema)
            guard value.objectValue?["type"]?.stringValue == "object" else {
                throw GenerationSchema.JSONSchemaError(
                    pointer: "", reason: .invalidRoot,
                    message: "The schema of the tool's \(role) must be an object")
            }
            return value
        }
    }

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    @available(tvOS, unavailable)
    extension CallTool.Parameters {
        /// Decodes the call's arguments into a FoundationModels type, such as a
        /// `@Generable` struct.
        ///
        /// Missing arguments are decoded as an empty object. Decoding checks
        /// the structure and property types of `T`; `@Guide` constraints
        /// (such as ranges, counts or patterns) are not enforced on remote
        /// arguments and must be checked by the tool. Integers decoded as
        /// ``Value/int(_:)`` outside IEEE-754 exact `Double` precision (`±2^53`)
        /// and non-finite numbers are rejected rather than rounded. An integer
        /// literal that does not fit in `Int` (above `2^31` on 32-bit watchOS)
        /// is decoded by ``Value`` as a `Double` before this check, so it is
        /// already rounded.
        ///
        /// - Parameter type: The target type to decode from the call arguments.
        /// - Returns: The decoded arguments value of type `T`.
        /// - Throws: ``MCPError/invalidParams(_:)`` with a sanitized message
        ///   (matching ``MCP/Server/addTool(_:title:annotations:icons:execution:meta:)``
        ///   and `FoundationModels.Tool.call(_:)`) when the arguments do not
        ///   match `type`, contain a ``Value/int(_:)`` outside exact `Double`
        ///   precision, or contain a non-finite number, so that the call is
        ///   answered with -32602 without echoing raw numeric literals or
        ///   underlying error details. Any ``MCPError`` or `CancellationError`
        ///   thrown by `T.init(_:)` is rethrown unchanged.
        public func arguments<T: ConvertibleFromGeneratedContent>(as type: T.Type = T.self) throws -> T {
            switch try decodeFoundationModelsArguments(as: type, toolName: name) {
            case .success(let decoded):
                return decoded
            case .invalid(let message):
                throw MCPError.invalidParams(message)
            }
        }

        /// Outcome of decoding FoundationModels tool arguments.
        enum DecodedFoundationModelsArguments<Arguments> {
            case success(Arguments)
            case invalid(String)
        }

        /// Decodes the call's arguments into `type`, returning either the
        /// decoded value or a sanitized invalid-arguments message suitable for
        /// untrusted peers.
        ///
        /// `MCPRequestHeaders.sanitized(toolName)` runs only on failure paths
        /// so valid calls incur no sanitization overhead. Any ``MCPError`` or
        /// `CancellationError` thrown by `type.init(_:)` is rethrown unchanged.
        func decodeFoundationModelsArguments<T: ConvertibleFromGeneratedContent>(
            as type: T.Type,
            toolName: String
        ) throws -> DecodedFoundationModelsArguments<T> {
            let root = Value.object(arguments ?? [:])
            if let failure = Self.firstUnrepresentableNumber(in: root) {
                let safeName = MCPRequestHeaders.sanitized(toolName)
                switch failure {
                case .integerExceedsDoublePrecision:
                    return .invalid(
                        "Invalid arguments for tool '\(safeName)': integer exceeds exact Double precision.")
                case .nonFiniteNumber:
                    return .invalid(
                        "Invalid arguments for tool '\(safeName)': non-finite number is not valid JSON.")
                }
            }
            do {
                return .success(try type.init(GeneratedContent(root)))
            } catch let error as MCPError {
                throw error
            } catch let error as CancellationError {
                throw error
            } catch {
                let safeName = MCPRequestHeaders.sanitized(toolName)
                return .invalid("Invalid arguments for tool '\(safeName)'.")
            }
        }

        /// Reason a numeric value cannot be represented losslessly in `GeneratedContent`.
        enum RepresentableNumberFailure {
            case integerExceedsDoublePrecision
            case nonFiniteNumber
        }

        /// Whether `integer` converts losslessly to an IEEE-754 `Double`.
        static func isExactInDouble(_ integer: Int64) -> Bool {
            let maxExact: Int64 = 1 << 53
            return (-maxExact...maxExact).contains(integer)
        }

        /// Returns the first number in `value` that cannot convert losslessly
        /// to a finite `Double` in `GeneratedContent`, or `nil` if all numbers
        /// are representable.
        static func firstUnrepresentableNumber(in value: Value) -> RepresentableNumberFailure? {
            switch value {
            case .int(let integer):
                guard Self.isExactInDouble(Int64(integer)) else {
                    return .integerExceedsDoublePrecision
                }
                return nil
            case .double(let number):
                return number.isFinite ? nil : .nonFiniteNumber
            case .array(let elements):
                for element in elements {
                    if let failure = firstUnrepresentableNumber(in: element) {
                        return failure
                    }
                }
                return nil
            case .object(let properties):
                for element in properties.values {
                    if let failure = firstUnrepresentableNumber(in: element) {
                        return failure
                    }
                }
                return nil
            case .null, .bool, .string:
                return nil
            }
        }
    }

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    @available(tvOS, unavailable)
    extension CallTool.Result {
        /// Creates the result of a call from a FoundationModels value, such as
        /// a `@Generable` struct or a `String`.
        ///
        /// A structure becomes `structuredContent`, and its JSON one text block
        /// for clients that do not read structured content. Null-valued object
        /// properties (such as `nil` optionals built with
        /// `GeneratedContent(properties:)`) are omitted so the result conforms
        /// to the non-nullable properties of a `GenerationSchema`. A string
        /// becomes one text block. Any other value becomes one text block with
        /// its JSON.
        ///
        /// - Parameters:
        ///   - output: The FoundationModels output value to encode into the tool result.
        ///   - isError: See ``isError``.
        ///   - meta: See ``meta``.
        /// - Throws: `EncodingError` when `output` contains a non-finite
        ///   floating-point value (`NaN` or `Infinity`) that cannot be encoded
        ///   as JSON.
        public init(
            _ output: some ConvertibleToGeneratedContent,
            isError: Bool = false,
            meta: Metadata? = nil
        ) throws {
            let content = output.generatedContent
            switch content.kind {
            case .structure:
                let structured = Self.droppingNullProperties(Value(content))
                let text = try Self.encodeJSONText(structured)
                self.init(
                    content: [.text(text)],
                    structuredContent: Optional.some(structured),
                    isError: isError,
                    meta: meta)
            case .string(let text):
                self.init(content: [.text(text)], isError: isError, meta: meta)
            default:
                let encoded = try Self.encodeJSONText(Self.droppingNullProperties(Value(content)))
                self.init(content: [.text(encoded)], isError: isError, meta: meta)
            }
        }

        private static func droppingNullProperties(_ value: Value) -> Value {
            switch value {
            case .object(let properties):
                var cleaned: [String: Value] = [:]
                cleaned.reserveCapacity(properties.count)
                for (key, property) in properties where property != .null {
                    cleaned[key] = droppingNullProperties(property)
                }
                return .object(cleaned)
            case .array(let elements):
                return .array(elements.map(droppingNullProperties))
            default:
                return value
            }
        }

        private static func encodeJSONText(_ value: Value) throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(value)
            return String(decoding: data, as: UTF8.self)
        }
    }

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, watchOS 27.0, *)
    @available(tvOS, unavailable)
    extension FoundationModels.Tool where Output: ConvertibleToGeneratedContent {
        /// Serves a `tools/call` request with this tool.
        ///
        /// Decodes the arguments, calls `call(arguments:)` and returns its
        /// output with `CallTool.Result(_:isError:meta:)`.
        ///
        /// Invalid arguments return a sanitized tool error result (`isError: true`)
        /// per SEP-1303, matching ``MCP/Server/addTool(_:title:annotations:icons:execution:meta:)``
        /// so that the model can read the error and correct the call.
        ///
        /// An error the tool throws becomes a result with `isError` set as well.
        /// The text is the error's `errorDescription` when it conforms to
        /// `LocalizedError`, and `"The tool failed."` otherwise: the bridged
        /// `localizedDescription` of other errors names the module, type and
        /// case, which must not reach an untrusted client. Conform the error to
        /// `LocalizedError` (or catch errors in the tool) to send a specific
        /// message. `MCPError` and `CancellationError` are thrown unchanged.
        ///
        /// - Parameter parameters: The incoming `tools/call` parameters.
        /// - Returns: The encoded tool call result, or an error result with `isError` set when arguments are invalid or the tool throws a non-MCP error.
        /// - Throws: Any ``MCPError`` or `CancellationError` thrown while decoding `Arguments` or executing the tool.
        public func call(_ parameters: CallTool.Parameters) async throws -> CallTool.Result {
            switch try Server.decodeFoundationModelsArguments(parameters, as: Arguments.self, toolName: name) {
            case .success(let arguments):
                return try await call(decodedArguments: arguments)
            case .failure(let errorResult):
                return errorResult
            }
        }

        func call(decodedArguments arguments: Arguments) async throws -> CallTool.Result {
            try await Server.executeToolHandler {
                try CallTool.Result(try await call(arguments: arguments))
            }
        }
    }
#endif
