import Foundation
import Dispatch
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import VaultClassifierCore

public struct ChatGPTHTTPClient: Sendable {
    public typealias Sender = @Sendable (URLRequest, @escaping @Sendable (Data) throws -> Void) async throws -> Void
    private let sender: Sender
    public init(sender: @escaping Sender = { request, consume in try await ChatGPTHTTP.send(request, consume: consume) }) { self.sender = sender }

    func data(_ plan: ChatGPTPlanProtocol.Request, token: String? = nil, limit: Int = 262144) async throws -> Data {
        let buffer = LockedData(limit: limit)
        try await sender(try request(plan, token: token)) { try buffer.append($0) }
        return buffer.value
    }

    struct RevokedBeforeSend: Error {}

    func inference(_ plan: ChatGPTPlanProtocol.Request, token: String, maximumTextBytes: Int = 262144, withoutDeadline: Bool = false) async throws -> (String, Int?, [RuleAICitation]) {
        let stream = LockedStream(maximumTextBytes: maximumTextBytes)
        var prepared = try request(plan, token: token)
        if withoutDeadline { prepared.timeoutInterval = .infinity }
        do { try ClassificationDispatchGuard.checkCancellation() }
        catch { throw RevokedBeforeSend() }
        do {
            try await sender(prepared) { try stream.append($0) }
        } catch var failure as ChatGPTProviderFailure {
            // A direct 403 before SSE rejects admission. A partial stream,
            // a 402, and a lost response carry no such proof.
            failure.receivedOutput = stream.hasOutput
            failure.deniedBeforeInference = failure.statusCode == 403 && failure.kind == .accessDenied
                && plan.method == "POST" && plan.url.absoluteString == ChatGPTPlanProtocol.resource + "/responses"
                && !stream.receivedBytes
            throw failure
        } catch where TaggingRetry.isTransient(error) && stream.hasOutput {
            // A socket error after a complete answer must not discard it.
            // Partial output also proves the provider already generated tokens.
            return try stream.finish()
        }
        return try stream.finish()
    }

    private func request(_ plan: ChatGPTPlanProtocol.Request, token: String?) throws -> URLRequest {
        var request = URLRequest(url: plan.url)
        request.httpMethod = plan.method; request.httpBody = plan.body
        request.timeoutInterval = 60
        if let contentType = plan.contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        request.setValue(plan.url.path.hasSuffix("/responses") ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
        if let token {
            guard plan.url.scheme == "https", plan.url.host == "api.openai.com", !token.isEmpty,
                  !token.contains("\r"), !token.contains("\n") else { throw ChatGPTPlanError.invalidAuthorization }
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        return request
    }
}

private final class LockedData: @unchecked Sendable {
    let limit: Int; private let lock = NSLock(); private var data = Data()
    init(limit: Int) { self.limit = limit }
    func append(_ bytes: Data) throws {
        try lock.withLock {
            guard bytes.count <= limit - data.count else { throw ChatGPTPlanError.responseTooLarge }
            data.append(bytes)
        }
    }
    var value: Data { lock.withLock { data } }
}

private final class LockedStream: @unchecked Sendable {
    private let lock = NSLock(); private var parser = ChatGPTPlanStream()
    private let maximumTextBytes: Int
    private var started = false
    var hasOutput: Bool { lock.withLock { parser.completed || !parser.text.isEmpty } }
    var receivedBytes: Bool { lock.withLock { started } }
    init(maximumTextBytes: Int) { self.maximumTextBytes = maximumTextBytes }
    func append(_ bytes: Data) throws {
        try lock.withLock {
            if !bytes.isEmpty { started = true }
            try parser.append(bytes)
            if parser.text.utf8.count > maximumTextBytes { throw ChatGPTPlanError.responseTooLarge }
        }
    }
    func finish() throws -> (String, Int?, [RuleAICitation]) { try lock.withLock { (try parser.finish(), parser.totalTokens, parser.citations) } }
}

/// A fresh ephemeral session for one bounded request. It streams actual network
/// chunks and rejects redirects instead of forwarding credentials to a new URL.
public enum ChatGPTHTTP {
    static func validateResponse(_ response: URLResponse, streaming: Bool) throws {
        guard let response = response as? HTTPURLResponse else { throw ChatGPTPlanError.failedResponse }
        guard response.statusCode == 200 else {
            throw ChatGPTProviderFailure.parse(response: response, body: Data())
        }
        guard streaming else { return }
        // The live plan route can omit Content-Type while sending valid SSE.
        // An explicit conflicting type is rejected; an absent type still must
        // pass bounded SSE framing and response.completed validation downstream.
        let contentType = response.value(forHTTPHeaderField: "Content-Type")?
            .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard contentType.isEmpty || contentType == "text/event-stream" else { throw ChatGPTPlanError.invalidResponse }
    }

    public static func send(_ request: URLRequest, consume: @escaping @Sendable (Data) throws -> Void) async throws {
        try await send(request, configuration: .ephemeral, consume: consume)
    }

    // The same sink can be exercised with an isolated URLProtocol fixture.
    static func send(_ request: URLRequest, configuration: URLSessionConfiguration, errorBodyCaptureTimeout: TimeInterval = 5,
                     consume: @escaping @Sendable (Data) throws -> Void) async throws {
        // Tests may shorten this internal bound; callers cannot extend or
        // disable the production error-body deadline through this seam.
        let timeout = errorBodyCaptureTimeout.isFinite && errorBodyCaptureTimeout > 0 ? min(errorBodyCaptureTimeout, 5) : 5
        let sink = ResponseSink(configuration: configuration, errorBodyCaptureTimeout: timeout, consume: consume)
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in sink.start(request, continuation: continuation) }
        }, onCancel: { sink.cancel() })
    }
}

private final class ResponseSink: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let configuration: URLSessionConfiguration
    private let errorBodyCaptureTimeout: TimeInterval
    private let consume: @Sendable (Data) throws -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var cancelled = false
    private var ended = false
    private var rejectedResponse: ChatGPTProviderFailureCapture?
    private var rejectedResponseDeadline: DispatchSourceTimer?
    init(configuration: URLSessionConfiguration, errorBodyCaptureTimeout: TimeInterval, consume: @escaping @Sendable (Data) throws -> Void) {
        self.configuration = configuration; self.errorBodyCaptureTimeout = errorBodyCaptureTimeout; self.consume = consume
    }
    func start(_ request: URLRequest, continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        if cancelled { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
        self.continuation = continuation
        if request.timeoutInterval.isInfinite {
            configuration.timeoutIntervalForRequest = .infinity
            configuration.timeoutIntervalForResource = .infinity
        } else {
            configuration.timeoutIntervalForResource = 60
        }
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil; configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.session = session
        let task = session.dataTask(with: request); self.task = task
        lock.unlock(); task.resume()
    }
    func cancel() { lock.withLock { cancelled = true }; finish(.failure(CancellationError())) }
    private func finish(_ result: Result<Void, Error>) {
        let state = lock.withLock { () -> (CheckedContinuation<Void, Error>?, URLSession?, DispatchSourceTimer?, Result<Void, Error>) in
            guard !ended else { return (nil, nil, nil, result) }
            // Cancellation may precede start; start will observe cancelled.
            guard continuation != nil else { return (nil, nil, nil, result) }
            ended = true
            let state = (continuation, session, rejectedResponseDeadline, cancelled ? .failure(CancellationError()) : result)
            continuation = nil; session = nil; task = nil; rejectedResponse = nil; rejectedResponseDeadline = nil
            return state
        }
        state.2?.cancel()
        state.1?.invalidateAndCancel()
        state.0?.resume(with: state.3)
    }
    private func rejectedResponseDeadlineReached() {
        let failure = lock.withLock { () -> ChatGPTProviderFailure? in
            // A cancelled timer may already have queued its callback. Terminal
            // state makes that callback inert and prevents a second completion.
            guard !ended, !cancelled, rejectedResponseDeadline != nil else { return nil }
            return rejectedResponse?.failure
        }
        if let failure { finish(.failure(failure)) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let response = response as? HTTPURLResponse, response.statusCode != 200 {
            let allow = lock.withLock { () -> Bool in
                guard !ended, !cancelled else { return false }
                guard rejectedResponse == nil else { return true }
                rejectedResponse = ChatGPTProviderFailureCapture(response: response)
                let deadline = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                deadline.setEventHandler { [weak self] in self?.rejectedResponseDeadlineReached() }
                deadline.schedule(deadline: .now() + errorBodyCaptureTimeout)
                rejectedResponseDeadline = deadline
                deadline.resume()
                return true
            }
            completionHandler(allow ? .allow : .cancel)
            return
        }
        do {
            try ChatGPTHTTP.validateResponse(response, streaming: dataTask.originalRequest?.url?.path.hasSuffix("/responses") == true)
        } catch {
            completionHandler(.cancel); finish(.failure(error)); return
        }
        completionHandler(lock.withLock { ended || cancelled } ? .cancel : .allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let rejection = lock.withLock { () -> (consume: Bool, failure: ChatGPTProviderFailure?) in
            guard !ended, !cancelled else { return (false, nil) }
            guard rejectedResponse != nil else { return (true, nil) }
            let full = rejectedResponse?.append(data) == true
            return (false, full ? rejectedResponse?.failure : nil)
        }
        if let failure = rejection.failure { finish(.failure(failure)) }
        guard rejection.consume else { return }
        do { try consume(data) } catch { finish(.failure(error)) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if error is CancellationError || (error as? URLError)?.code == .cancelled {
            finish(.failure(CancellationError()))
        } else if let failure = lock.withLock({ rejectedResponse?.failure }) {
            // Preserve the provider status and any complete structured details
            // even if its error body ends in a timeout or broken connection.
            finish(.failure(failure))
        } else if let error {
            finish(.failure(error))
        } else { finish(.success(())) }
    }
}
