import Foundation

/// A local wait before dispatching a model request. Transport failures after
/// dispatch never become this error, even if the provider reports zero usage.
public struct ChatGPTRecoveryPending: Error, LocalizedError, @unchecked Sendable {
    public let underlying: any Error
    public let retryAt: Date

    public init(underlying: any Error, retryAt: Date) {
        self.underlying = underlying
        self.retryAt = retryAt
    }

    public var errorDescription: String? { underlying.localizedDescription }

    public static func delay(attempt: Int) -> TimeInterval {
        let delays: [TimeInterval] = [2, 5, 10, 30, 60]
        return delays[min(max(0, attempt - 1), delays.count - 1)]
    }
}

/// Diagnostic metadata only. Never persist a response body, request payload,
/// authorization header or provider-supplied human-readable message.
struct ChatGPTFailureDiagnostic: Codable {
    let at: Date
    let statusCode: Int
    let code: String?
    let requestID: String?
    let retryAfter: Date?
    let kind: String

    init(at: Date, failure: ChatGPTProviderFailure) {
        self.at = at
        statusCode = failure.statusCode
        code = failure.code
        requestID = failure.requestID
        retryAfter = failure.retryAfter
        kind = failure.kind.rawValue
    }
}
