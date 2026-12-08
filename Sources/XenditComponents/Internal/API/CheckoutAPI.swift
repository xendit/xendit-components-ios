//
//  CheckoutAPI.swift
//  XenditComponents
//
//  Created by Ahmad X on 08/04/2026.
//

import Combine
import Foundation

final class CheckoutAPI {
    private let client = APIClient.shared
    private let sdkVersion = XenditComponents.sdkVersion

    init() {}

    func fetchSession(sessionAuthKey: String) -> AnyPublisher<SessionResponse.Response, APIClientError> {
        client.get(
            .path("/api/sessions/\(sessionAuthKey)"),
            queries: ["components_version": sdkVersion]
        )
    }

    func createPaymentRequest(query: PaymentRequestQuery) -> AnyPublisher<PaymentRequestResponse, APIClientError> {
        client.post(
            .path("/api/sessions/payment_requests?components_version=\(sdkVersion)"),
            json: query.json
        )
    }

    func createPaymentToken(query: PaymentTokenQuery) -> AnyPublisher<PaymentTokenResponse, APIClientError> {
        client.post(
            .path("/api/sessions/payment_tokens?components_version=\(sdkVersion)"),
            json: query.json
        )
    }

    func pollSession(sessionAuthKey: String, tokenRequestId: String? = nil) -> AnyPublisher<PollResponse, APIClientError> {
        var queries: [String: Any] = [:]
        if let tokenRequestId = tokenRequestId {
            queries["token_request_id"] = tokenRequestId
        }
        queries["components_version"] = sdkVersion

        return client.get(
            .path("/api/sessions/\(sessionAuthKey)/poll"),
            queries: queries
        )
    }

    func makeStreamRequest(
        baseURL: URL? = nil,
        sessionAuthKey: String,
        tokenRequestId: String? = nil,
        config: APIClient.Config = APIClient.shared.config
    ) -> URLRequest? {
        guard let resolvedBase = baseURL ?? URL(string: client.settings.apiUrl),
              var components = URLComponents(url: resolvedBase, resolvingAgainstBaseURL: false) else {
            return nil
        }

        let basePath = components.path.hasSuffix("/")
            ? String(components.path.dropLast())
            : components.path
        components.path = "\(basePath)\(config.apiVersion)/api/sessions/\(sessionAuthKey)/stream"

        var queryItems: [URLQueryItem] = []
        if let tokenRequestId, !tokenRequestId.isEmpty {
            queryItems.append(URLQueryItem(name: "token_request_id", value: tokenRequestId))
        }
        queryItems.append(URLQueryItem(name: "components_version", value: sdkVersion))
        components.queryItems = queryItems

        guard let url = components.url else {
            return nil
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        let rawVersion = config.appVersion.flatMap { $0.isEmpty ? nil : $0 } ?? sdkVersion
        let version = rawVersion.hasPrefix("v") ? String(rawVersion.dropFirst()) : rawVersion
        request.setValue(version, forHTTPHeaderField: "x-ios-components-version")

        if let hostId = config.bundleHostId, !hostId.isEmpty {
            request.setValue("ios:\(hostId)", forHTTPHeaderField: "x-merchant-app-id")
        }

        return request
    }

    func streamSession(
        baseURL: URL? = nil,
        sessionAuthKey: String,
        tokenRequestId: String? = nil
    ) -> EventSourceProtocol {
        let request = makeStreamRequest(
            baseURL: baseURL,
            sessionAuthKey: sessionAuthKey,
            tokenRequestId: tokenRequestId
        )
        return URLSessionEventSource(request: request)
    }

    func getCardInfo(sessionAuthKey: String, query: CardInfoQuery) -> AnyPublisher<CardInfoResponse, APIClientError> {
        client.post(
            .path("/api/sessions/\(sessionAuthKey)/card_info?components_version=\(sdkVersion)"),
            json: query.json
        )
    }
    
    func simulatePayment(
        sessionAuthKey: String,
        paymentRequestId: String,
        channelCode: String
    ) -> AnyPublisher<APIResponse.Empty, APIClientError> {
        client.post(
            .path("/api/sessions/\(sessionAuthKey)/payment_requests/\(paymentRequestId)/simulate?components_version=\(sdkVersion)"),
            json: ["channel_code": channelCode]
        )
    }

    //NOTE: Fetch this when full PAN only
    func getPaymentOptions(sessionAuthKey: String, query: PaymentOptionsQuery) -> AnyPublisher<PaymentOptionsResponse, APIClientError> {
        client.post(
            .path("/api/sessions/\(sessionAuthKey)/payment_options?components_version=\(sdkVersion)"),
            json: query.json
        )
    }
}
