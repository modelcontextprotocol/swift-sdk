import Foundation

/// The Model Context Protocol supports cancellation of requests through
/// notification messages.
///
/// In the handshake revisions either side sends it to cancel a request it
/// sent. At 2026-07-28 a client sends it on every transport except Streamable
/// HTTP, where closing the request's response stream cancels the request, and
/// a server sends it only to tear down a `subscriptions/listen` stream the
/// client opened.
///
/// Cancellation is advisory: the receiver should make a best-effort attempt
/// to cancel the operation, but may not always be able to do so.
///
/// - SeeAlso: https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/cancellation
/// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/cancellation
public struct CancelledNotification: Notification {
    public static let name: String = "notifications/cancelled"

    /// The parameters of `notifications/cancelled`.
    public struct Parameters: Hashable, Codable, Sendable {
        /// The ID of the request to cancel.
        ///
        /// This MUST correspond to the ID of a request previously issued
        /// in the same direction. Optional per the spec (`requestId?`).
        public let requestId: ID?

        /// An optional human-readable reason for the cancellation.
        public let reason: String?

        /// Creates cancellation parameters.
        public init(requestId: ID? = nil, reason: String? = nil) {
            self.requestId = requestId
            self.reason = reason
        }
    }
}
