import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import VaultClassifierCore

/// The narrow HTTP seam used by research and API-key tagging. Request construction and
/// response parsing remain in the provider protocol types, while tests can
/// inject a transport that never reaches the network.
public protocol ProviderHTTPClient: Sendable {
    func send(
        plan: ProviderRequestPlan,
        body: Data?,
        credential: ProviderCredentialRecord,
        timeout: TimeInterval
    ) async throws -> (data: Data, response: HTTPURLResponse)
}

public struct URLSessionProviderHTTPClient: ProviderHTTPClient {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private let transport: Transport?

    public init(transport: Transport? = nil) {
        self.transport = transport
    }

    final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private func execute(_ request: URLRequest, rejectRedirects: Bool) async throws -> (Data, URLResponse) {
        if let transport { return try await transport(request) }
        if request.timeoutInterval.isInfinite || rejectRedirects {
            let configuration = URLSessionConfiguration.ephemeral
            if request.timeoutInterval.isInfinite {
                configuration.timeoutIntervalForRequest = .infinity
                configuration.timeoutIntervalForResource = .infinity
            }
            let session = URLSession(configuration: configuration, delegate: rejectRedirects ? NoRedirects() : nil, delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            return try await session.data(for: request)
        }
        return try await URLSession.shared.data(for: request)
    }

    public func send(
        plan: ProviderRequestPlan,
        body: Data?,
        credential: ProviderCredentialRecord,
        timeout: TimeInterval
    ) async throws -> (data: Data, response: HTTPURLResponse) {
        var request = URLRequest(url: plan.url)
        request.httpMethod = plan.method
        request.httpBody = body
        request.timeoutInterval = timeout
        plan.headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        try apply(credential: credential, to: &request, plan: plan)

        let (data, response) = try await execute(request, rejectRedirects: plan.rejectRedirects)
        guard let http = response as? HTTPURLResponse else {
            throw ProviderTestProtocolError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ProviderTestHTTPError.status(http.statusCode)
        }
        return (data, http)
    }

    private func apply(
        credential: ProviderCredentialRecord,
        to request: inout URLRequest,
        plan: ProviderRequestPlan
    ) throws {
        func value(_ preferred: ProviderCredentialField) throws -> String {
            guard let value = credential.values[preferred]
                ?? credential.values[.apiKey]
                ?? credential.values[.bearerToken],
                ProviderCredentialRecord.isValid(value)
            else {
                throw ProviderTestProtocolError.missingCredential
            }
            return value
        }

        switch plan.authentication {
        case .none:
            return
        case .bearerToken, .bearerTokenAndClientID:
            request.setValue(
                "Bearer \(try value(.bearerToken))",
                forHTTPHeaderField: plan.authenticationHeader ?? "Authorization"
            )
        case .apiKeyHeader:
            request.setValue(
                try value(.apiKey),
                forHTTPHeaderField: plan.authenticationHeader ?? "X-API-Key"
            )
        case .apiKeyQuery:
            guard let requestURL = request.url,
                  var components = URLComponents(url: requestURL, resolvingAgainstBaseURL: false)
            else {
                throw ProviderTestProtocolError.invalidResponse
            }
            components.queryItems = (components.queryItems ?? []) + [
                URLQueryItem(name: plan.authenticationHeader ?? "key", value: try value(.apiKey))
            ]
            guard let authenticatedURL = components.url else {
                throw ProviderTestProtocolError.invalidResponse
            }
            request.url = authenticatedURL
        case .awsSignatureV4:
            throw ProviderTestProtocolError.unsupportedProvider
        }
    }
}

