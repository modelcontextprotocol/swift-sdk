@testable import MCP

/// Holds the validators that wait on it until a test lets them through.
///
/// Each wait counts an arrival, so a test can wait until a request is
/// suspended in its validators before it changes the transport's state.
actor ValidationGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// How many times a validator has waited on the gate.
    private(set) var arrivals = 0

    /// Waits until the gate opens, or until ``releaseOne()`` lets this
    /// waiter through. Returns at once while the gate is open.
    func wait() async {
        arrivals += 1
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// Lets the oldest waiter through; the gate stays closed.
    func releaseOne() {
        guard !waiters.isEmpty else { return }
        waiters.removeFirst().resume()
    }

    /// Lets every waiter through, and every later one.
    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

/// A validator that waits on a ``ValidationGate`` for the requests it
/// applies to, then lets them through.
struct GateValidator: HTTPRequestValidator {
    let gate: ValidationGate
    let applies: @Sendable (HTTPRequest, HTTPValidationContext) -> Bool

    /// A validator that holds the requests with HTTP method `method`.
    init(_ gate: ValidationGate, method: String) {
        self.gate = gate
        self.applies = { _, context in context.httpMethod == method }
    }

    init(_ gate: ValidationGate, applies: @escaping @Sendable (HTTPRequest, HTTPValidationContext) -> Bool) {
        self.gate = gate
        self.applies = applies
    }

    func validate(_ request: HTTPRequest, context: HTTPValidationContext) async -> HTTPResponse? {
        if applies(request, context) { await gate.wait() }
        return nil
    }
}
