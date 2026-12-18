import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Only bounded, structured provider diagnostics leave the HTTP response parser.
/// Response messages, request content and arbitrary headers are never retained.
public struct ChatGPTProviderFailure: Error, LocalizedError, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Kind: String, Sendable, Equatable {
        case rateLimited, usageLimit, signInRequired, accessDenied, requestRejected, serviceUnavailable
    }

    public let statusCode: Int
    public let code: String?
    public let requestID: String?
    public let retryAfter: Date?
    public let kind: Kind
    /// Set only at the Responses transport boundary. Never infer this from
    /// a persisted diagnostic, a generic access error, or a stream event.
    public internal(set) var deniedBeforeInference = false
    /// Transport evidence for this attempt only. Never store generated text.
    public internal(set) var receivedOutput = false

    static let maximumBodyBytes = 16 * 1024
    static let maximumIdentifierBytes = 128

    public init(statusCode: Int, code: String? = nil, requestID: String? = nil, retryAfter: Date? = nil) {
        self.statusCode = statusCode
        self.code = Self.safeIdentifier(code)
        self.requestID = Self.safeIdentifier(requestID)
        self.retryAfter = retryAfter.flatMap { $0.timeIntervalSinceReferenceDate.isFinite ? $0 : nil }
        switch self.code {
        case "subscription_sharing_usage_limit_exceeded", "subscription_sharing_usage_unavailable", "insufficient_quota":
            kind = .usageLimit
        case "rate_limit_exceeded", "rate_limit_error":
            kind = .rateLimited
        case "invalid_grant", "invalid_token", "invalid_client":
            kind = .signInRequired
        default:
            switch statusCode {
            case 401: kind = .signInRequired
            case 402, 403: kind = .accessDenied
            case 429: kind = .rateLimited
            case 408, 500...599: kind = .serviceUnavailable
            default: kind = .requestRejected
            }
        }
    }

    public var errorDescription: String? {
        let message: String
        switch kind {
        case .rateLimited: message = "ChatGPT is temporarily rate limited."
        case .usageLimit: message = "ChatGPT plan usage is unavailable or has reached its limit."
        case .signInRequired: message = "Sign in to ChatGPT again."
        case .accessDenied: message = "ChatGPT denied account access for this request."
        case .requestRejected: message = "ChatGPT rejected this request."
        case .serviceUnavailable: message = "ChatGPT is temporarily unavailable."
        }
        var details = ["HTTP \(statusCode)"]
        if let code { details.append("code: \(code)") }
        if let requestID { details.append("request: \(requestID)") }
        return message + " (" + details.joined(separator: "; ") + ")"
    }

    public var description: String { errorDescription ?? "ChatGPT provider failure" }
    public var debugDescription: String { description }

    static func parse(response: HTTPURLResponse, body: Data, now: Date = Date()) -> Self {
        Self(statusCode: response.statusCode, code: parseCode(body),
             requestID: response.value(forHTTPHeaderField: "x-request-id"),
             retryAfter: parseRetryAfter(response.value(forHTTPHeaderField: "Retry-After"), now: now))
    }

    static func parseCode(_ body: Data) -> String? {
        // Never decode beyond the capture limit, even when used outside the sink.
        // A truncated/malformed object supplies no code; headers remain usable.
        guard let object = try? JSONSerialization.jsonObject(with: Data(body.prefix(maximumBodyBytes))) as? [String: Any] else { return nil }
        if let error = object["error"] as? [String: Any] {
            return safeIdentifier(error["code"] as? String)
        }
        // OAuth errors use a top-level string; other provider errors can put the
        // code at the top level. Neither form admits the human-readable message.
        return safeIdentifier(object["code"] as? String) ?? safeIdentifier(object["error"] as? String)
    }

    private static func safeIdentifier(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= maximumIdentifierBytes,
              value.utf8.allSatisfy({ byte in
                  (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
                      || byte == 45 || byte == 46 || byte == 95
              }) else { return nil }
        return value
    }

    private static func parseRetryAfter(_ header: String?, now: Date) -> Date? {
        guard let header, header.utf8.count <= maximumIdentifierBytes else { return nil }
        let value = header.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return nil }
        if value.utf8.allSatisfy({ (48...57).contains($0) }) {
            guard let seconds = TimeInterval(value), seconds.isFinite,
                  now.timeIntervalSinceReferenceDate.isFinite,
                  seconds <= Date.distantFuture.timeIntervalSince(now) else { return nil }
            return now.addingTimeInterval(seconds)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.isLenient = false
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        guard let date = formatter.date(from: value), formatter.string(from: date) == value else { return nil }
        return date
    }
}

/// Keeps at most 16 KiB while a rejected response arrives. Reaching the bound
/// ends the request; a subsequent transport failure cannot erase HTTP details.
struct ChatGPTProviderFailureCapture {
    private let headers: ChatGPTProviderFailure
    private var body = Data()

    init(response: HTTPURLResponse, now: Date = Date()) {
        headers = ChatGPTProviderFailure.parse(response: response, body: Data(), now: now)
    }

    var bufferedByteCount: Int { body.count }

    @discardableResult mutating func append(_ bytes: Data) -> Bool {
        body.append(contentsOf: bytes.prefix(ChatGPTProviderFailure.maximumBodyBytes - body.count))
        return body.count == ChatGPTProviderFailure.maximumBodyBytes
    }

    var failure: ChatGPTProviderFailure {
        ChatGPTProviderFailure(statusCode: headers.statusCode, code: ChatGPTProviderFailure.parseCode(body),
                               requestID: headers.requestID, retryAfter: headers.retryAfter)
    }
}
