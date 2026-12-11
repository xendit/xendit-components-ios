//
//  EventSourceTests.swift
//  XenditComponentsTests
//

import LDSwiftEventSource
import XCTest
@testable import XenditComponents

final class EventSourceTests: XCTestCase {

    // MARK: - MockURLProtocol

    private final class MockStreamURLProtocol: URLProtocol {
        struct Behavior {
            let sendResponse: Bool
            let statusCode: Int
            let headers: [String: String]
            let chunks: [Data]
            let finishWithError: Error?
            let finishDelay: TimeInterval
            let keepOpen: Bool

            init(
                sendResponse: Bool = true,
                statusCode: Int = 200,
                headers: [String: String] = ["Content-Type": "text/event-stream; charset=utf-8"],
                chunks: [Data] = [],
                finishWithError: Error? = nil,
                finishDelay: TimeInterval = 0,
                keepOpen: Bool = false
            ) {
                self.sendResponse = sendResponse
                self.statusCode = statusCode
                self.headers = headers
                self.chunks = chunks
                self.finishWithError = finishWithError
                self.finishDelay = finishDelay
                self.keepOpen = keepOpen
            }
        }

        private static let lock = NSLock()
        private static var handlers: [String: (URLRequest, Int) -> Behavior] = [:]
        private static var recordedRequests: [String: [URLRequest]] = [:]

        static let testIdHeader = "X-Test-Stream-ID"

        private var isStopped = false
        private let stateLock = NSLock()

        static func register(testId: String, handler: @escaping (URLRequest, Int) -> Behavior) {
            lock.lock()
            handlers[testId] = handler
            recordedRequests[testId] = []
            lock.unlock()
        }

        static func unregister(testId: String) {
            lock.lock()
            handlers.removeValue(forKey: testId)
            recordedRequests.removeValue(forKey: testId)
            lock.unlock()
        }

        static func requests(for testId: String) -> [URLRequest] {
            lock.lock()
            defer { lock.unlock() }
            return recordedRequests[testId] ?? []
        }

        override class func canInit(with request: URLRequest) -> Bool {
            request.value(forHTTPHeaderField: testIdHeader) != nil
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            guard let testId = request.value(forHTTPHeaderField: Self.testIdHeader) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }

            let behavior: Behavior?
            Self.lock.lock()
            let attempt = Self.recordedRequests[testId, default: []].count
            Self.recordedRequests[testId, default: []].append(request)
            let handler = Self.handlers[testId]
            Self.lock.unlock()

            behavior = handler?(request, attempt)
            guard let behavior else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
                return
            }

            if behavior.sendResponse,
               let response = HTTPURLResponse(
                   url: request.url!,
                   statusCode: behavior.statusCode,
                   httpVersion: "HTTP/1.1",
                   headerFields: behavior.headers
               ) {
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            }

            for chunk in behavior.chunks {
                client?.urlProtocol(self, didLoad: chunk)
            }

            if !behavior.keepOpen {
                let complete = { [weak self] in
                    guard let self else { return }
                    self.stateLock.lock()
                    let stopped = self.isStopped
                    self.stateLock.unlock()
                    guard !stopped else { return }

                    if let error = behavior.finishWithError {
                        self.client?.urlProtocol(self, didFailWithError: error)
                    } else {
                        self.client?.urlProtocolDidFinishLoading(self)
                    }
                }

                if behavior.finishDelay > 0 {
                    DispatchQueue.global().asyncAfter(deadline: .now() + behavior.finishDelay, execute: complete)
                } else {
                    complete()
                }
            }
        }

        override func stopLoading() {
            stateLock.lock()
            isStopped = true
            stateLock.unlock()
        }
    }

    private final class NoOpEventHandler: EventHandler {
        func onOpened() {}
        func onClosed() {}
        func onMessage(eventType: String, messageEvent: MessageEvent) {}
        func onComment(comment: String) {}
        func onError(error: Error) {}
    }

    // MARK: - Helpers

    private var activeTestIds: [String] = []

    override func tearDown() {
        for id in activeTestIds {
            MockStreamURLProtocol.unregister(testId: id)
        }
        activeTestIds.removeAll()
        super.tearDown()
    }

    private func makeTestSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockStreamURLProtocol.self]
        return config
    }

    private func makeTestRequest(testId: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://example.test/api/sessions/ps-123/stream")!)
        request.setValue(testId, forHTTPHeaderField: MockStreamURLProtocol.testIdHeader)
        return request
    }

    private func registerMock(_ handler: @escaping (URLRequest, Int) -> MockStreamURLProtocol.Behavior) -> String {
        let testId = UUID().uuidString
        activeTestIds.append(testId)
        MockStreamURLProtocol.register(testId: testId, handler: handler)
        return testId
    }

    // MARK: - Request Construction Tests (CheckoutAPI)

    @MainActor
    func testMakeStreamRequestWithTokenRequestIdAndHeaders() {
        let api = CheckoutAPI()
        let config = APIClient.Config(appVersion: "v1.2.0", bundleHostId: "com.example.merchant")
        let expectedVersion = XenditComponents.sdkVersion
        let request = api.makeStreamRequest(
            baseURL: URL(string: "https://checkout-ui-gateway.xendit.co")!,
            sessionAuthKey: "ps-auth-123",
            tokenRequestId: "tr-999",
            config: config
        )

        XCTAssertNotNil(request)
        XCTAssertEqual(request?.httpMethod, "GET")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "Accept"), "text/event-stream")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "Cache-Control"), "no-cache")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "x-ios-components-version"), "1.2.0")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "x-merchant-app-id"), "ios:com.example.merchant")
        XCTAssertNil(request?.value(forHTTPHeaderField: "Content-Type"))

        let components = request?.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        XCTAssertEqual(components?.scheme, "https")
        XCTAssertEqual(components?.host, "checkout-ui-gateway.xendit.co")
        XCTAssertEqual(components?.path, "/api/sessions/ps-auth-123/stream")

        let queryDict = Dictionary(
            uniqueKeysWithValues: (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )
        XCTAssertEqual(queryDict["token_request_id"], "tr-999")
        XCTAssertEqual(queryDict["components_version"], expectedVersion)
    }

    func testMakeStreamRequestWithoutOrWithEmptyTokenRequestId() {
        let api = CheckoutAPI()
        let baseURL = URL(string: "https://checkout-ui-gateway.xendit.co")!

        for tokenId in [nil, ""] {
            let request = api.makeStreamRequest(
                baseURL: baseURL,
                sessionAuthKey: "ps-auth-123",
                tokenRequestId: tokenId
            )
            let components = request?.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
            let queryNames = Set((components?.queryItems ?? []).map(\.name))
            XCTAssertFalse(queryNames.contains("token_request_id"))
            XCTAssertTrue(queryNames.contains("components_version"))
        }
    }

    // MARK: - Session Configuration & Header Preservation Tests

    func testDefaultSessionConfigurationSharesSharedCookieStorage() {
        let config = LDEventSourceAdapter.defaultSessionConfiguration()
        XCTAssertTrue(config.httpCookieStorage === HTTPCookieStorage.shared)
        XCTAssertTrue(config.httpShouldSetCookies)
        XCTAssertEqual(config.requestCachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        XCTAssertNil(config.urlCache)
        XCTAssertEqual(config.timeoutIntervalForRequest, 60)
        XCTAssertEqual(config.timeoutIntervalForResource, 60 * 60 * 24)
        XCTAssertFalse(config.waitsForConnectivity)
    }

    func testEventSourceConfigPreservesSessionConfigurationHeadersAndLastEventId() throws {
        let api = CheckoutAPI()
        let apiConfig = APIClient.Config(appVersion: "v1.2.0", bundleHostId: "com.example.merchant")
        var request = try XCTUnwrap(api.makeStreamRequest(
            baseURL: URL(string: "https://checkout-ui-gateway.xendit.co")!,
            sessionAuthKey: "ps-auth-123",
            tokenRequestId: "tr-1",
            config: apiConfig
        ))
        request.setValue("evt-initial", forHTTPHeaderField: "Last-Event-ID")

        let adapter = LDEventSourceAdapter(request: request)
        let ldConfig = adapter.makeEventSourceConfig(
            for: request,
            url: try XCTUnwrap(request.url),
            handler: NoOpEventHandler()
        )

        let resolvedSessionConfig = ldConfig.urlSessionConfiguration
        XCTAssertTrue(resolvedSessionConfig.httpCookieStorage === HTTPCookieStorage.shared)
        XCTAssertTrue(resolvedSessionConfig.httpShouldSetCookies)
        XCTAssertEqual(resolvedSessionConfig.requestCachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        XCTAssertNil(resolvedSessionConfig.urlCache)
        XCTAssertEqual(resolvedSessionConfig.timeoutIntervalForRequest, 60)
        XCTAssertEqual(resolvedSessionConfig.timeoutIntervalForResource, 60 * 60 * 24)
        XCTAssertFalse(resolvedSessionConfig.waitsForConnectivity)

        XCTAssertEqual(ldConfig.headers["x-ios-components-version"], "1.2.0")
        XCTAssertEqual(ldConfig.headers["x-merchant-app-id"], "ios:com.example.merchant")
        XCTAssertEqual(ldConfig.lastEventId, "evt-initial")
        XCTAssertNil(ldConfig.headers["Last-Event-ID"])
    }

    func testWireRequestPreservesSDKHeadersAcrossReconnect() throws {
        let testId = registerMock { _, attempt in
            if attempt == 0 {
                return MockStreamURLProtocol.Behavior(
                    statusCode: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    chunks: [Data("retry: 50\nevent: heartbeat\ndata: {}\n\n".utf8)],
                    finishWithError: nil,
                    keepOpen: false
                )
            } else {
                return MockStreamURLProtocol.Behavior(
                    statusCode: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    chunks: [Data("event: update\ndata: {}\n\n".utf8)],
                    keepOpen: true
                )
            }
        }

        let api = CheckoutAPI()
        let apiConfig = APIClient.Config(appVersion: "v2.0.0", bundleHostId: "com.example.merchant")
        var request = try XCTUnwrap(api.makeStreamRequest(
            baseURL: URL(string: "https://example.test")!,
            sessionAuthKey: "ps-headers",
            tokenRequestId: nil,
            config: apiConfig
        ))
        request.setValue(testId, forHTTPHeaderField: MockStreamURLProtocol.testIdHeader)

        let source = LDEventSourceAdapter(
            request: request,
            sessionConfiguration: makeTestSessionConfiguration(),
            reconnectTime: 0.05
        )
        defer { source.close() }

        let exp = expectation(description: "Receives update after reconnect")
        source.onEvent = { event in
            if case .message(let sse) = event, sse.event == "update" {
                exp.fulfill()
            }
        }
        source.connect()

        wait(for: [exp], timeout: 3.0)

        let recorded = MockStreamURLProtocol.requests(for: testId)
        XCTAssertEqual(recorded.count, 2)
        for req in recorded {
            XCTAssertEqual(req.value(forHTTPHeaderField: "Accept"), "text/event-stream")
            XCTAssertEqual(req.value(forHTTPHeaderField: "Cache-Control"), "no-cache")
            XCTAssertEqual(req.value(forHTTPHeaderField: "x-ios-components-version"), "2.0.0")
            XCTAssertEqual(req.value(forHTTPHeaderField: "x-merchant-app-id"), "ios:com.example.merchant")
        }
    }

    // MARK: - EventSource Adapter Tests

    func testConnectOpensAndDeliversChunkedEventsOnMainThread() {
        let testId = registerMock { _, _ in
            MockStreamURLProtocol.Behavior(
                statusCode: 200,
                headers: ["Content-Type": "text/event-stream; charset=utf-8"],
                chunks: [
                    Data(": keep-alive comment\n\nevent: heartbeat\ndata: {\"timestamp\":\"t1\"}\n\n".utf8),
                    Data("event: update\nda".utf8),
                    Data("ta: {\"ok\":true}\n\ndata: default-event\n\nevent: error\ndata: {\"error_code\":\"SESSION_STREAM_TIMEOUT\"}\n\n".utf8)
                ],
                keepOpen: true
            )
        }

        let source = LDEventSourceAdapter(
            request: makeTestRequest(testId: testId),
            sessionConfiguration: makeTestSessionConfiguration(),
            reconnectTime: 0.05
        )
        defer { source.close() }

        var events: [EventSourceEvent] = []
        let expectation = expectation(description: "Receive open + 4 SSE messages")

        source.onEvent = { event in
            XCTAssertTrue(Thread.isMainThread, "EventSourceProtocol callbacks must run on the main thread")
            events.append(event)
            if events.count == 5 {
                expectation.fulfill()
            }
        }
        source.connect()

        wait(for: [expectation], timeout: 3.0)

        XCTAssertEqual(source.readyState, .open)
        XCTAssertEqual(events, [
            .open,
            .message(SSEEvent(event: "heartbeat", data: "{\"timestamp\":\"t1\"}", id: nil)),
            .message(SSEEvent(event: "update", data: "{\"ok\":true}", id: nil)),
            .message(SSEEvent(event: "message", data: "default-event", id: nil)),
            .message(SSEEvent(event: "error", data: "{\"error_code\":\"SESSION_STREAM_TIMEOUT\"}", id: nil))
        ])

        let recorded = MockStreamURLProtocol.requests(for: testId)
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded[0].value(forHTTPHeaderField: "Accept"), "text/event-stream")
        XCTAssertEqual(recorded[0].value(forHTTPHeaderField: "Cache-Control"), "no-cache")
    }

    func testNon2xxAnd204StatusRefusesStreamAndDoesNotReconnect() {
        for status in [204, 401, 404, 500] {
            let testId = registerMock { _, _ in
                MockStreamURLProtocol.Behavior(
                    statusCode: status,
                    headers: ["Content-Type": "text/event-stream"]
                )
            }

            let source = LDEventSourceAdapter(
                request: makeTestRequest(testId: testId),
                sessionConfiguration: makeTestSessionConfiguration(),
                reconnectTime: 0.05
            )

            var events: [EventSourceEvent] = []
            let exp = expectation(description: "Refused for status \(status)")
            source.onEvent = { event in
                XCTAssertTrue(Thread.isMainThread)
                events.append(event)
                exp.fulfill()
            }
            source.connect()

            wait(for: [exp], timeout: 2.0)

            XCTAssertEqual(source.readyState, .closed)
            XCTAssertEqual(events, [.connectionError(readyState: .closed)])

            // Wait past retry interval to prove no reconnect is attempted.
            let noReconnectExp = expectation(description: "No reconnect for status \(status)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { noReconnectExp.fulfill() }
            wait(for: [noReconnectExp], timeout: 1.0)
            XCTAssertEqual(MockStreamURLProtocol.requests(for: testId).count, 1)
        }
    }

    func testTransientDropReconnectsAndSendsLastEventID() {
        let testId = registerMock { _, attempt in
            if attempt == 0 {
                return MockStreamURLProtocol.Behavior(
                    statusCode: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    chunks: [
                        Data("id: evt-42\nretry: 50\nevent: heartbeat\ndata: {}\n\n".utf8)
                    ],
                    finishWithError: URLError(.networkConnectionLost),
                    finishDelay: 0.05,
                    keepOpen: false
                )
            } else {
                return MockStreamURLProtocol.Behavior(
                    statusCode: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    chunks: [
                        Data("event: final\ndata: {\"done\":true}\n\n".utf8)
                    ],
                    keepOpen: true
                )
            }
        }

        let source = LDEventSourceAdapter(
            request: makeTestRequest(testId: testId),
            sessionConfiguration: makeTestSessionConfiguration(),
            reconnectTime: 5.0 // server retry: 50ms must override this
        )
        defer { source.close() }

        var events: [EventSourceEvent] = []
        let exp = expectation(description: "Reconnect and receive final event")

        source.onEvent = { event in
            XCTAssertTrue(Thread.isMainThread)
            events.append(event)
            if case .message(let sse) = event, sse.event == "final" {
                exp.fulfill()
            }
        }
        source.connect()

        wait(for: [exp], timeout: 3.0)

        XCTAssertEqual(events, [
            .open,
            .message(SSEEvent(event: "heartbeat", data: "{}", id: "evt-42")),
            .connectionError(readyState: .connecting),
            .open,
            .message(SSEEvent(event: "final", data: "{\"done\":true}", id: "evt-42"))
        ])

        let recorded = MockStreamURLProtocol.requests(for: testId)
        XCTAssertEqual(recorded.count, 2)
        guard recorded.count == 2 else { return }
        XCTAssertNil(recorded[0].value(forHTTPHeaderField: "Last-Event-ID"))
        XCTAssertEqual(recorded[1].value(forHTTPHeaderField: "Last-Event-ID"), "evt-42")
    }

    func testCleanEOFReconnectsAndSendsLastEventID() {
        let testId = registerMock { _, attempt in
            if attempt == 0 {
                return MockStreamURLProtocol.Behavior(
                    statusCode: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    chunks: [
                        Data("id: evt-eof\nretry: 50\nevent: error\ndata: {\"error_code\":\"SESSION_STREAM_TIMEOUT\",\"message\":\"timeout\"}\n\n".utf8)
                    ],
                    finishWithError: nil,
                    keepOpen: false
                )
            } else {
                return MockStreamURLProtocol.Behavior(
                    statusCode: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    chunks: [
                        Data("event: heartbeat\ndata: {}\n\n".utf8)
                    ],
                    keepOpen: true
                )
            }
        }

        let source = LDEventSourceAdapter(
            request: makeTestRequest(testId: testId),
            sessionConfiguration: makeTestSessionConfiguration(),
            reconnectTime: 5.0
        )
        defer { source.close() }

        var events: [EventSourceEvent] = []
        let exp = expectation(description: "Reconnect after clean EOF")

        source.onEvent = { event in
            XCTAssertTrue(Thread.isMainThread)
            events.append(event)
            if case .message(let sse) = event, sse.event == "heartbeat" {
                exp.fulfill()
            }
        }
        source.connect()

        wait(for: [exp], timeout: 3.0)

        XCTAssertEqual(events, [
            .open,
            .message(SSEEvent(
                event: "error",
                data: "{\"error_code\":\"SESSION_STREAM_TIMEOUT\",\"message\":\"timeout\"}",
                id: "evt-eof"
            )),
            .connectionError(readyState: .connecting),
            .open,
            .message(SSEEvent(event: "heartbeat", data: "{}", id: "evt-eof"))
        ])

        let recorded = MockStreamURLProtocol.requests(for: testId)
        XCTAssertEqual(recorded.count, 2)
        guard recorded.count == 2 else { return }
        XCTAssertEqual(recorded[1].value(forHTTPHeaderField: "Last-Event-ID"), "evt-eof")
    }

    func testImmediateNetworkErrorBeforeResponseReconnects() {
        let testId = registerMock { _, attempt in
            if attempt == 0 {
                return MockStreamURLProtocol.Behavior(
                    sendResponse: false,
                    finishWithError: URLError(.notConnectedToInternet),
                    keepOpen: false
                )
            } else {
                return MockStreamURLProtocol.Behavior(
                    statusCode: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    chunks: [Data("event: heartbeat\ndata: {}\n\n".utf8)],
                    keepOpen: true
                )
            }
        }

        let source = LDEventSourceAdapter(
            request: makeTestRequest(testId: testId),
            sessionConfiguration: makeTestSessionConfiguration(),
            reconnectTime: 0.05
        )
        defer { source.close() }

        var events: [EventSourceEvent] = []
        let exp = expectation(description: "Reconnects after offline error")
        source.onEvent = { event in
            XCTAssertTrue(Thread.isMainThread)
            events.append(event)
            if case .message = event {
                exp.fulfill()
            }
        }
        source.connect()

        wait(for: [exp], timeout: 3.0)

        XCTAssertEqual(events, [
            .connectionError(readyState: .connecting),
            .open,
            .message(SSEEvent(event: "heartbeat", data: "{}", id: nil))
        ])
        XCTAssertEqual(MockStreamURLProtocol.requests(for: testId).count, 2)
    }

    // MARK: - StreamWorker End-to-End Integration Tests

    func testStreamWorkerWithLDEventSourceAdapterEndToEnd() {
        let completedSessionJSON = """
        {"session":{"payment_session_id":"ps-e2e","created":"2026-04-04T12:00:00.000Z","updated":"2026-04-04T12:00:00.000Z","status":"COMPLETED","reference_id":"ref-1","currency":"IDR","amount":50000,"country":"ID","expires_at":"2026-04-05T12:00:00.000Z","session_type":"PAY","mode":"COMPONENTS","locale":"en","components_configuration":{"origins":[]}}}
        """
        let testId = registerMock { _, _ in
            MockStreamURLProtocol.Behavior(
                statusCode: 200,
                headers: ["Content-Type": "text/event-stream"],
                chunks: [
                    Data("event: heartbeat\ndata: {\"timestamp\":\"2026-04-04T12:00:00Z\"}\n\n".utf8),
                    Data("event: final\ndata: \(completedSessionJSON)\n\n".utf8)
                ],
                keepOpen: true
            )
        }

        var results: [PollResult] = []
        var fallbacks: [StreamFallbackReason] = []
        let exp = expectation(description: "StreamWorker receives sessionComplete over LDEventSourceAdapter")

        let worker = StreamWorker(
            eventSourceFactory: {
                LDEventSourceAdapter(
                    request: self.makeTestRequest(testId: testId),
                    sessionConfiguration: self.makeTestSessionConfiguration(),
                    reconnectTime: 0.05
                )
            },
            fallbackWorkerFactory: { _ in
                XCTFail("Should not fall back on healthy SSE stream")
                return PollWorker(
                    checkoutAPI: CheckoutAPI(),
                    sessionAuthKey: "ps-e2e",
                    tokenRequestId: nil,
                    onResult: { _ in }
                )
            },
            onResult: { result in
                results.append(result)
                exp.fulfill()
            },
            onFallback: { reason in
                fallbacks.append(reason)
            }
        )
        defer { worker.stop() }

        worker.start()
        wait(for: [exp], timeout: 3.0)

        XCTAssertEqual(results, [.sessionComplete])
        XCTAssertTrue(fallbacks.isEmpty)
        XCTAssertEqual(worker.summary, SessionUpdateSummary(mode: .stream))
    }

    func testStreamWorkerRecoversFromSessionStreamTimeoutAndEOFEndToEnd() {
        let completedSessionJSON = """
        {"session":{"payment_session_id":"ps-timeout","created":"2026-04-04T12:00:00.000Z","updated":"2026-04-04T12:00:00.000Z","status":"COMPLETED","reference_id":"ref-1","currency":"IDR","amount":50000,"country":"ID","expires_at":"2026-04-05T12:00:00.000Z","session_type":"PAY","mode":"COMPONENTS","locale":"en","components_configuration":{"origins":[]}}}
        """
        let testId = registerMock { _, attempt in
            if attempt == 0 {
                return MockStreamURLProtocol.Behavior(
                    statusCode: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    chunks: [
                        Data("retry: 50\nevent: heartbeat\ndata: {}\n\nevent: error\ndata: {\"error_code\":\"SESSION_STREAM_TIMEOUT\",\"message\":\"timeout\"}\n\n".utf8)
                    ],
                    finishWithError: nil,
                    keepOpen: false
                )
            } else {
                return MockStreamURLProtocol.Behavior(
                    statusCode: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    chunks: [
                        Data("event: heartbeat\ndata: {}\n\nevent: final\ndata: \(completedSessionJSON)\n\n".utf8)
                    ],
                    keepOpen: true
                )
            }
        }

        var results: [PollResult] = []
        var fallbacks: [StreamFallbackReason] = []
        let exp = expectation(description: "StreamWorker reconnects after SESSION_STREAM_TIMEOUT and completes")

        let worker = StreamWorker(
            eventSourceFactory: {
                LDEventSourceAdapter(
                    request: self.makeTestRequest(testId: testId),
                    sessionConfiguration: self.makeTestSessionConfiguration(),
                    reconnectTime: 5.0
                )
            },
            fallbackWorkerFactory: { _ in
                XCTFail("SESSION_STREAM_TIMEOUT should reconnect without falling back")
                return PollWorker(
                    checkoutAPI: CheckoutAPI(),
                    sessionAuthKey: "ps-timeout",
                    tokenRequestId: nil,
                    onResult: { _ in }
                )
            },
            onResult: { result in
                results.append(result)
                exp.fulfill()
            },
            onFallback: { reason in
                fallbacks.append(reason)
            }
        )
        defer { worker.stop() }

        worker.start()
        wait(for: [exp], timeout: 3.0)

        XCTAssertEqual(results, [.sessionComplete])
        XCTAssertTrue(fallbacks.isEmpty)
        XCTAssertEqual(worker.summary, SessionUpdateSummary(mode: .stream))
        XCTAssertEqual(MockStreamURLProtocol.requests(for: testId).count, 2)
    }

    func testStreamWorkerFallsBackOnHTTP500RefusalEndToEnd() {
        let testId = registerMock { _, _ in
            MockStreamURLProtocol.Behavior(
                statusCode: 500,
                headers: ["Content-Type": "application/json"]
            )
        }

        final class SpyFallbackWorker: SessionUpdateWorker {
            var isRunning = false
            var summary: SessionUpdateSummary { SessionUpdateSummary(mode: .poll) }
            private(set) var started = false
            func start() { started = true; isRunning = true }
            func stop() { isRunning = false }
            func resumeIfActive() -> Bool { isRunning }
        }

        var fallbacks: [StreamFallbackReason] = []
        var createdFallback: SpyFallbackWorker?
        let exp = expectation(description: "Falls back with stream_refused on HTTP 500")

        let worker = StreamWorker(
            eventSourceFactory: {
                LDEventSourceAdapter(
                    request: self.makeTestRequest(testId: testId),
                    sessionConfiguration: self.makeTestSessionConfiguration()
                )
            },
            fallbackWorkerFactory: { _ in
                let spy = SpyFallbackWorker()
                createdFallback = spy
                return spy
            },
            onResult: { _ in },
            onFallback: { reason in
                fallbacks.append(reason)
                exp.fulfill()
            }
        )
        defer { worker.stop() }

        worker.start()
        wait(for: [exp], timeout: 3.0)

        XCTAssertEqual(fallbacks, [.streamRefused])
        XCTAssertEqual(createdFallback?.started, true)
        XCTAssertEqual(worker.summary, SessionUpdateSummary(mode: .streamFallbackPoll, fallbackReason: .streamRefused))
    }

    func testStreamWorkerFallsBackOnTooManyDropsEndToEnd() {
        let testId = registerMock { _, _ in
            MockStreamURLProtocol.Behavior(
                sendResponse: false,
                finishWithError: URLError(.networkConnectionLost),
                keepOpen: false
            )
        }

        final class SpyFallbackWorker: SessionUpdateWorker {
            var isRunning = false
            var summary: SessionUpdateSummary { SessionUpdateSummary(mode: .poll) }
            private(set) var started = false
            func start() { started = true; isRunning = true }
            func stop() { isRunning = false }
            func resumeIfActive() -> Bool { isRunning }
        }

        var fallbacks: [StreamFallbackReason] = []
        var createdFallback: SpyFallbackWorker?
        let exp = expectation(description: "Falls back with too_many_drops after 3 transient failures")

        let worker = StreamWorker(
            eventSourceFactory: {
                LDEventSourceAdapter(
                    request: self.makeTestRequest(testId: testId),
                    sessionConfiguration: self.makeTestSessionConfiguration(),
                    reconnectTime: 0.05,
                    maxReconnectTime: 0.25
                )
            },
            fallbackWorkerFactory: { _ in
                let spy = SpyFallbackWorker()
                createdFallback = spy
                return spy
            },
            onResult: { _ in },
            onFallback: { reason in
                fallbacks.append(reason)
                exp.fulfill()
            }
        )
        defer { worker.stop() }

        worker.start()
        wait(for: [exp], timeout: 3.0)

        XCTAssertEqual(fallbacks, [.tooManyDrops])
        XCTAssertEqual(createdFallback?.started, true)
        XCTAssertEqual(worker.summary, SessionUpdateSummary(mode: .streamFallbackPoll, fallbackReason: .tooManyDrops))

        let requestCountAtFallback = MockStreamURLProtocol.requests(for: testId).count
        XCTAssertEqual(requestCountAtFallback, StreamWorker.maxDrops)

        // Ensure stopped adapter does not keep reconnecting after fallback.
        let settleExp = expectation(description: "No further reconnects after tooManyDrops")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { settleExp.fulfill() }
        wait(for: [settleExp], timeout: 1.0)
        XCTAssertEqual(MockStreamURLProtocol.requests(for: testId).count, requestCountAtFallback)
    }

    // MARK: - Lifecycle & Edge Case Tests

    func testDeallocatesWithoutRetainCycle() {
        let testId = registerMock { _, _ in
            MockStreamURLProtocol.Behavior(
                statusCode: 200,
                headers: ["Content-Type": "text/event-stream"],
                chunks: [Data("event: heartbeat\ndata: {}\n\n".utf8)],
                keepOpen: true
            )
        }

        weak var weakSource: LDEventSourceAdapter?
        weak var weakHandler: AnyObject?
        let openedExp = expectation(description: "Opened")

        do {
            let source = LDEventSourceAdapter(
                request: makeTestRequest(testId: testId),
                sessionConfiguration: makeTestSessionConfiguration()
            )
            weakSource = source
            source.onEvent = { event in
                if case .open = event {
                    openedExp.fulfill()
                }
            }
            source.connect()
            weakHandler = source.activeHandlerForTesting
            XCTAssertNotNil(weakHandler)
            wait(for: [openedExp], timeout: 2.0)
            // Intentionally drop strong reference without calling close()
        }

        XCTAssertNil(weakSource)

        // `LDSwiftEventSource`'s `stop()` invalidates `URLSession` asynchronously on its delegateQueue;
        // verify the underlying `EventSourceDelegate` and `HandlerProxy` actually deallocate.
        let deallocPredicate = NSPredicate { _, _ in weakHandler == nil }
        let deallocExp = expectation(for: deallocPredicate, evaluatedWith: nil)
        wait(for: [deallocExp], timeout: 2.0)
        XCTAssertNil(weakHandler)
    }

    func testExplicitCloseEmitsNoErrorAndPreventsReconnect() {
        let testId = registerMock { _, _ in
            MockStreamURLProtocol.Behavior(
                statusCode: 200,
                headers: ["Content-Type": "text/event-stream"],
                chunks: [Data("event: heartbeat\ndata: {}\n\n".utf8)],
                keepOpen: true
            )
        }

        let source = LDEventSourceAdapter(
            request: makeTestRequest(testId: testId),
            sessionConfiguration: makeTestSessionConfiguration(),
            reconnectTime: 0.05
        )

        var events: [EventSourceEvent] = []
        let gotHeartbeat = expectation(description: "Got heartbeat")
        source.onEvent = { event in
            events.append(event)
            if case .message = event {
                gotHeartbeat.fulfill()
            }
        }
        source.connect()

        wait(for: [gotHeartbeat], timeout: 2.0)

        source.close()
        XCTAssertEqual(source.readyState, .closed)

        let waitExp = expectation(description: "No post-close events")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { waitExp.fulfill() }
        wait(for: [waitExp], timeout: 1.0)

        XCTAssertEqual(events.count, 2) // only .open and heartbeat
        XCTAssertEqual(MockStreamURLProtocol.requests(for: testId).count, 1)
    }

    func testClosingInsideMessageCallbackStopsRemainingEventsInSameChunk() {
        let testId = registerMock { _, _ in
            MockStreamURLProtocol.Behavior(
                statusCode: 200,
                headers: ["Content-Type": "text/event-stream"],
                chunks: [
                    Data("event: final\ndata: first\n\nevent: update\ndata: second\n\n".utf8)
                ],
                keepOpen: true
            )
        }

        let source = LDEventSourceAdapter(
            request: makeTestRequest(testId: testId),
            sessionConfiguration: makeTestSessionConfiguration()
        )

        var receivedMessages: [SSEEvent] = []
        let exp = expectation(description: "Received first event")
        source.onEvent = { event in
            if case .message(let sse) = event {
                receivedMessages.append(sse)
                source.close()
                exp.fulfill()
            }
        }
        source.connect()

        wait(for: [exp], timeout: 2.0)

        // Drain main queue so any queued second-event block executes and is verified to be ignored.
        let drainExp = expectation(description: "Drain main queue")
        DispatchQueue.main.async { drainExp.fulfill() }
        wait(for: [drainExp], timeout: 1.0)

        XCTAssertEqual(receivedMessages, [SSEEvent(event: "final", data: "first", id: nil)])
        XCTAssertEqual(source.readyState, .closed)
    }

    func testNilRequestRefusesImmediately() {
        let source = LDEventSourceAdapter(request: nil)
        var events: [EventSourceEvent] = []
        source.onEvent = { events.append($0) }

        source.connect()

        XCTAssertEqual(source.readyState, .closed)
        XCTAssertEqual(events, [.connectionError(readyState: .closed)])
    }

    func testRequestWithNilURLRefusesImmediately() {
        var request = URLRequest(url: URL(string: "https://example.test/stream")!)
        request.url = nil
        let source = LDEventSourceAdapter(request: request)
        var events: [EventSourceEvent] = []
        source.onEvent = { events.append($0) }

        source.connect()

        XCTAssertEqual(source.readyState, .closed)
        XCTAssertEqual(events, [.connectionError(readyState: .closed)])
    }

    func testCheckoutAPIStreamSessionReturnsLDEventSourceAdapter() {
        let api = CheckoutAPI()
        let source = api.streamSession(
            baseURL: URL(string: "https://checkout-ui-gateway.xendit.co")!,
            sessionAuthKey: "ps-auth-123",
            tokenRequestId: "tr-1"
        )
        XCTAssertTrue(source is LDEventSourceAdapter)
        XCTAssertEqual(source.readyState, .connecting)
        source.close()
        XCTAssertEqual(source.readyState, .closed)
    }

    func testConnectIsIdempotentAndNoOpAfterClose() {
        let testId = registerMock { _, _ in
            MockStreamURLProtocol.Behavior(
                statusCode: 200,
                headers: ["Content-Type": "text/event-stream"],
                chunks: [Data("event: heartbeat\ndata: {}\n\n".utf8)],
                keepOpen: true
            )
        }

        let source = LDEventSourceAdapter(
            request: makeTestRequest(testId: testId),
            sessionConfiguration: makeTestSessionConfiguration()
        )

        let openedExp = expectation(description: "Opened once")
        var openCount = 0
        source.onEvent = { event in
            if case .open = event {
                openCount += 1
                openedExp.fulfill()
            }
        }

        source.connect()
        source.connect() // duplicate call must be ignored

        wait(for: [openedExp], timeout: 2.0)

        source.close()
        source.connect() // call after close must be ignored

        let settleExp = expectation(description: "Settle")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { settleExp.fulfill() }
        wait(for: [settleExp], timeout: 1.0)

        XCTAssertEqual(openCount, 1)
        XCTAssertEqual(MockStreamURLProtocol.requests(for: testId).count, 1)
        XCTAssertEqual(source.readyState, .closed)
    }

    func testCloseBeforeConnectPreventsConnection() {
        let testId = registerMock { _, _ in
            XCTFail("Should never issue a request when closed before connect")
            return MockStreamURLProtocol.Behavior(statusCode: 200, keepOpen: true)
        }

        let source = LDEventSourceAdapter(
            request: makeTestRequest(testId: testId),
            sessionConfiguration: makeTestSessionConfiguration()
        )

        var events: [EventSourceEvent] = []
        source.onEvent = { events.append($0) }

        source.close()
        source.connect()

        XCTAssertEqual(source.readyState, .closed)
        XCTAssertTrue(events.isEmpty)
        XCTAssertTrue(MockStreamURLProtocol.requests(for: testId).isEmpty)
    }

    func testNonHTTPURLRefusesImmediatelyWithoutCrashing() {
        let nonHTTPURLs = [
            URL(string: "file:///etc/hosts")!,
            URL(string: "data:text/plain,hello")!,
            URL(string: "ftp://example.test/stream")!
        ]

        for url in nonHTTPURLs {
            let source = LDEventSourceAdapter(request: URLRequest(url: url))
            var events: [EventSourceEvent] = []
            source.onEvent = { events.append($0) }

            source.connect()

            XCTAssertEqual(source.readyState, .closed, "Expected .closed for \(url)")
            XCTAssertEqual(events, [.connectionError(readyState: .closed)], "Expected refused error for \(url)")
        }
    }

    func testInvalidRequestFromBackgroundThreadDeliversFailureOnMainThread() {
        let source = LDEventSourceAdapter(request: nil)
        let exp = expectation(description: "Delivers refusal on main thread")
        var events: [EventSourceEvent] = []
        source.onEvent = { event in
            XCTAssertTrue(Thread.isMainThread, "Failure callback must run on main thread")
            events.append(event)
            exp.fulfill()
        }

        DispatchQueue.global(qos: .userInitiated).async {
            source.connect()
        }

        wait(for: [exp], timeout: 2.0)
        XCTAssertEqual(source.readyState, .closed)
        XCTAssertEqual(events, [.connectionError(readyState: .closed)])
    }

    func testInvalidReconnectTimesAreSanitizedWithoutCrashing() throws {
        let url = URL(string: "https://example.test/stream")!
        let request = URLRequest(url: url)

        let negativeAdapter = LDEventSourceAdapter(
            request: request,
            reconnectTime: -5.0,
            maxReconnectTime: -1.0
        )
        let negativeConfig = negativeAdapter.makeEventSourceConfig(for: request, url: url, handler: NoOpEventHandler())
        XCTAssertEqual(negativeConfig.reconnectTime, 0)
        XCTAssertEqual(negativeConfig.maxReconnectTime, 0)

        let nonFiniteAdapter = LDEventSourceAdapter(
            request: request,
            reconnectTime: .nan,
            maxReconnectTime: .infinity
        )
        let nonFiniteConfig = nonFiniteAdapter.makeEventSourceConfig(for: request, url: url, handler: NoOpEventHandler())
        XCTAssertEqual(nonFiniteConfig.reconnectTime, LDEventSourceAdapter.defaultReconnectTime)
        XCTAssertEqual(nonFiniteConfig.maxReconnectTime, LDEventSourceAdapter.defaultMaxReconnectTime)

        // Verify a negative reconnectTime actually survives a real drop and reconnect without trapping.
        let testId = registerMock { _, attempt in
            if attempt == 0 {
                return MockStreamURLProtocol.Behavior(
                    sendResponse: false,
                    finishWithError: URLError(.networkConnectionLost),
                    keepOpen: false
                )
            } else {
                return MockStreamURLProtocol.Behavior(
                    statusCode: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    chunks: [Data("event: heartbeat\ndata: {}\n\n".utf8)],
                    keepOpen: true
                )
            }
        }
        let liveAdapter = LDEventSourceAdapter(
            request: makeTestRequest(testId: testId),
            sessionConfiguration: makeTestSessionConfiguration(),
            reconnectTime: -1.0,
            maxReconnectTime: -1.0
        )
        defer { liveAdapter.close() }

        let exp = expectation(description: "Reconnects cleanly with sanitized zero delay")
        liveAdapter.onEvent = { event in
            if case .message = event {
                exp.fulfill()
            }
        }
        liveAdapter.connect()
        wait(for: [exp], timeout: 2.0)
    }

    func testUnderlyingSessionAndDelegateDeallocateAfterHTTP500Shutdown() {
        let testId = registerMock { _, _ in
            MockStreamURLProtocol.Behavior(
                statusCode: 500,
                headers: ["Content-Type": "application/json"]
            )
        }

        // Keep `source` strongly retained for the entire test to prove `failPermanently()`
        // stops and invalidates `LDSwiftEventSource`'s internal `URLSession` on its own.
        let source = LDEventSourceAdapter(
            request: makeTestRequest(testId: testId),
            sessionConfiguration: makeTestSessionConfiguration()
        )
        let refusedExp = expectation(description: "Refused on HTTP 500")
        source.onEvent = { event in
            if case .connectionError(readyState: .closed) = event {
                refusedExp.fulfill()
            }
        }
        source.connect()
        weak var weakHandler: AnyObject?
        weakHandler = source.activeHandlerForTesting
        XCTAssertNotNil(weakHandler)

        wait(for: [refusedExp], timeout: 2.0)

        let deallocPredicate = NSPredicate { _, _ in weakHandler == nil }
        let deallocExp = expectation(for: deallocPredicate, evaluatedWith: nil)
        wait(for: [deallocExp], timeout: 2.0)
        XCTAssertNil(weakHandler)
        XCTAssertEqual(source.readyState, .closed)
    }

    func testUnderlyingSessionAndDelegateDeallocateAfterExplicitClose() {
        let testId = registerMock { _, _ in
            MockStreamURLProtocol.Behavior(
                statusCode: 200,
                headers: ["Content-Type": "text/event-stream"],
                chunks: [Data("event: heartbeat\ndata: {}\n\n".utf8)],
                keepOpen: true
            )
        }

        let source = LDEventSourceAdapter(
            request: makeTestRequest(testId: testId),
            sessionConfiguration: makeTestSessionConfiguration()
        )
        let openedExp = expectation(description: "Opened")
        source.onEvent = { event in
            if case .open = event {
                openedExp.fulfill()
            }
        }
        source.connect()
        weak var weakHandler: AnyObject?
        weakHandler = source.activeHandlerForTesting
        XCTAssertNotNil(weakHandler)

        wait(for: [openedExp], timeout: 2.0)
        source.close()

        let deallocPredicate = NSPredicate { _, _ in weakHandler == nil }
        let deallocExp = expectation(for: deallocPredicate, evaluatedWith: nil)
        wait(for: [deallocExp], timeout: 2.0)
        XCTAssertNil(weakHandler)
    }

    func testHTTP500AfterOpenAndTransientDropRefusesAndStopsReconnecting() {
        let testId = registerMock { _, attempt in
            if attempt == 0 {
                return MockStreamURLProtocol.Behavior(
                    statusCode: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    chunks: [Data("retry: 50\nevent: heartbeat\ndata: {}\n\n".utf8)],
                    finishWithError: URLError(.networkConnectionLost),
                    finishDelay: 0.03,
                    keepOpen: false
                )
            } else {
                return MockStreamURLProtocol.Behavior(
                    statusCode: 500,
                    headers: ["Content-Type": "application/json"]
                )
            }
        }

        let source = LDEventSourceAdapter(
            request: makeTestRequest(testId: testId),
            sessionConfiguration: makeTestSessionConfiguration(),
            reconnectTime: 0.05
        )
        defer { source.close() }

        var events: [EventSourceEvent] = []
        let closedExp = expectation(description: "Refused on HTTP 500 during reconnect")
        source.onEvent = { event in
            XCTAssertTrue(Thread.isMainThread)
            events.append(event)
            if case .connectionError(readyState: .closed) = event {
                closedExp.fulfill()
            }
        }
        source.connect()

        wait(for: [closedExp], timeout: 3.0)

        XCTAssertEqual(source.readyState, .closed)
        XCTAssertEqual(events, [
            .open,
            .message(SSEEvent(event: "heartbeat", data: "{}", id: nil)),
            .connectionError(readyState: .connecting),
            .connectionError(readyState: .closed)
        ])

        let settleExp = expectation(description: "No further reconnect after HTTP 500")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { settleExp.fulfill() }
        wait(for: [settleExp], timeout: 1.0)
        XCTAssertEqual(MockStreamURLProtocol.requests(for: testId).count, 2)
    }

    func testRapidConnectCloseAndDropStressCycles() {
        let testId = registerMock { _, attempt in
            switch attempt % 3 {
            case 0:
                return MockStreamURLProtocol.Behavior(
                    statusCode: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    chunks: [
                        Data("event: heartbeat\ndata: {\"i\":1}\n\n".utf8),
                        Data("event: update\ndata: {\"i\":2}\n\n".utf8)
                    ],
                    finishWithError: URLError(.networkConnectionLost),
                    finishDelay: 0.01,
                    keepOpen: false
                )
            case 1:
                return MockStreamURLProtocol.Behavior(
                    statusCode: 500,
                    headers: ["Content-Type": "application/json"]
                )
            default:
                return MockStreamURLProtocol.Behavior(
                    statusCode: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    chunks: [Data("event: heartbeat\ndata: {}\n\n".utf8)],
                    keepOpen: true
                )
            }
        }

        var weakHandlers: [() -> AnyObject?] = []
        for idx in 0..<15 {
            let source = LDEventSourceAdapter(
                request: makeTestRequest(testId: testId),
                sessionConfiguration: makeTestSessionConfiguration(),
                reconnectTime: 0.01,
                maxReconnectTime: 0.05
            )
            source.onEvent = { [weak source] event in
                XCTAssertTrue(Thread.isMainThread)
                if idx.isMultiple(of: 2), case .message = event {
                    source?.close()
                }
            }
            source.connect()
            weak var handler: AnyObject?
            handler = source.activeHandlerForTesting
            weakHandlers.append { handler }

            if idx.isMultiple(of: 3) {
                source.close()
            }
            // Remaining instances drop out of scope without explicit close() to stress `deinit` races.
        }

        let allDeallocated = NSPredicate { _, _ in
            weakHandlers.allSatisfy { $0() == nil }
        }
        let exp = expectation(for: allDeallocated, evaluatedWith: nil)
        wait(for: [exp], timeout: 5.0)
        XCTAssertTrue(weakHandlers.allSatisfy { $0() == nil })
    }
}
