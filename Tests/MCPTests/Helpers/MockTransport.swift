import Logging

import struct Foundation.Data
import class Foundation.JSONDecoder
import class Foundation.JSONEncoder
import struct Foundation.POSIXError

@testable import MCP

#if canImport(System)
    import System
#else
    @preconcurrency import SystemPackage
#endif

/// Mock transport for testing
actor MockTransport: Transport {
    nonisolated let logger: Logger

    let encoder = JSONEncoder()
    let decoder = JSONDecoder()

    var isConnected = false

    private(set) var sentData: [Data] = []
    var sentMessages: [String] {
        return sentData.compactMap { data in
            guard let string = String(data: data, encoding: .utf8) else {
                logger.error("Failed to decode sent data as UTF-8")
                return nil
            }
            return string
        }
    }

    /// The stream `receive()` returns on every call. It buffers what
    /// `queue(data:)` delivers before anyone reads it.
    private let dataStream: AsyncThrowingStream<Data, Swift.Error>
    private let dataStreamContinuation: AsyncThrowingStream<Data, Swift.Error>.Continuation

    var shouldFailConnect = false
    var shouldFailSend = false
    private(set) var disconnectCount = 0
    private var shouldPauseSend = false
    private var keepSendPausedOnDisconnect = false
    private var sendGate: CheckedContinuation<Void, any Swift.Error>?
    var isSendPaused: Bool { sendGate != nil }

    init(logger: Logger = Logger(label: "mcp.test.transport")) {
        self.logger = logger
        (dataStream, dataStreamContinuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
    }

    public func connect() async throws {
        if shouldFailConnect {
            // Errno, as Windows' POSIXErrorCode has no socket errors.
            throw MCPError.transportError(Errno.connectionRefused)
        }
        isConnected = true
    }

    public func disconnect() async {
        disconnectCount += 1
        isConnected = false
        if !keepSendPausedOnDisconnect, let gate = sendGate {
            sendGate = nil
            gate.resume(throwing: MCPError.connectionClosed)
        }
        dataStreamContinuation.finish()
    }

    /// The `options.relatedRequestID` of each send, in call order.
    private(set) var relatedRequestIDs: [ID?] = []

    public func send(_ message: Data, options: TransportSendOptions) async throws {
        if shouldPauseSend {
            shouldPauseSend = false
            try await withCheckedThrowingContinuation { sendGate = $0 }
        }
        if shouldFailSend {
            throw MCPError.transportError(POSIXError(.EIO))
        }
        sentData.append(message)
        relatedRequestIDs.append(options.relatedRequestID)
    }

    public func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        dataStream
    }

    func setFailConnect(_ shouldFail: Bool) {
        shouldFailConnect = shouldFail
    }

    func setFailSend(_ shouldFail: Bool) {
        shouldFailSend = shouldFail
    }

    func setPauseSend(_ shouldPause: Bool) {
        shouldPauseSend = shouldPause
    }

    func setKeepSendPausedOnDisconnect(_ keep: Bool) {
        keepSendPausedOnDisconnect = keep
    }

    func resumeSend(throwing error: (any Swift.Error)? = nil) {
        shouldPauseSend = false
        if let gate = sendGate {
            sendGate = nil
            if let error {
                gate.resume(throwing: error)
            } else {
                gate.resume()
            }
        }
    }

    func queue(data: Data) {
        dataStreamContinuation.yield(data)
    }

    func queue<M: Method>(request: Request<M>) throws {
        queue(data: try encoder.encode(request))
    }

    func queue<M: Method>(response: Response<M>) throws {
        queue(data: try encoder.encode(response))
    }

    func queue<N: Notification>(notification: Message<N>) throws {
        queue(data: try encoder.encode(notification))
    }

    func queue(batch requests: [AnyRequest]) throws {
        queue(data: try encoder.encode(requests))
    }

    func queue(batch responses: [AnyResponse]) throws {
        queue(data: try encoder.encode(responses))
    }

    func decodeLastSentMessage<T: Decodable>() -> T? {
        guard let lastMessage = sentData.last else { return nil }
        do {
            return try decoder.decode(T.self, from: lastMessage)
        } catch {
            return nil
        }
    }

    struct WaitTimedOut: Swift.Error {}

    /// Waits until at least `count` messages were sent. Tests use it instead
    /// of a fixed sleep, which is too short on a slow machine.
    func waitForSentMessages(count: Int = 1, timeout: Duration = .seconds(30)) async throws {
        let deadline = ContinuousClock.now + timeout
        while sentData.count < count {
            guard ContinuousClock.now < deadline else { throw WaitTimedOut() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func clearMessages() {
        sentData.removeAll()
    }
}

/// Connects `client` over `transport` and answers its `initialize` request
/// at the newest handshake revision, declaring `capabilities` for the server.
func connectAnsweringInitialize(
    _ client: Client, over transport: MockTransport, serverCapabilities capabilities: Server.Capabilities = .init()
) async throws {
    let answer = Task {
        do {
            try await transport.waitForSentMessages()
            guard let data = await transport.sentData.first else {
                throw MCPError.internalError("The client sent no initialize request")
            }
            let request = try JSONDecoder().decode(Request<Initialize>.self, from: data)
            try await transport.queue(
                response: Initialize.response(
                    id: request.id,
                    result: .init(
                        protocolVersion: Version.latestHandshake, capabilities: capabilities,
                        serverInfo: .init(name: "s", version: "1"), instructions: nil)))
        } catch {
            if !(error is CancellationError) { await transport.disconnect() }
            throw error
        }
    }
    do {
        try await client.connect(transport: transport)
    } catch {
        answer.cancel()
        if case .failure(let answerError) = await answer.result, !(answerError is CancellationError) {
            throw answerError
        }
        throw error
    }
    try await answer.value
}
