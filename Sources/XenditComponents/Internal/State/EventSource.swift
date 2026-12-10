//
//  EventSource.swift
//  XenditComponents
//

import Foundation
import LDSwiftEventSource

// MARK: - EventSource Types

/// A single parsed Server-Sent Event frame.
struct SSEEvent: Equatable {
    let event: String
    let data: String
    let id: String?
}

enum EventSourceReadyState: Equatable {
    case connecting
    case open
    case closed
}

enum EventSourceEvent: Equatable {
    case open
    case message(SSEEvent)
    case connectionError(readyState: EventSourceReadyState)
}

protocol EventSourceProtocol: AnyObject {
    var readyState: EventSourceReadyState { get }
    var onEvent: ((EventSourceEvent) -> Void)? { get set }
    func connect()
    func close()
}

// MARK: - LDEventSourceAdapter

/// `EventSourceProtocol` adapter backed by `LDSwiftEventSource.EventSource`.
///
/// All `EventSourceProtocol` state transitions and `onEvent` callbacks are delivered
/// serially on `callbackQueue` (defaulting to `.main`).
final class LDEventSourceAdapter: EventSourceProtocol {
    static let defaultReconnectTime: TimeInterval = 1.0
    static let defaultMaxReconnectTime: TimeInterval = 30.0

    private final class HandlerProxy: EventHandler {
        weak var owner: LDEventSourceAdapter?

        func onOpened() {
            owner?.handleOpened()
        }

        func onClosed() {
            // `LDSwiftEventSource` invokes `onClosed()` after explicit `stop()` or
            // immediately following `onError(error:)` / `connectionErrorHandler`.
            // All relevant state transitions are handled in those paths.
        }

        func onMessage(eventType: String, messageEvent: MessageEvent) {
            owner?.handleMessage(eventType: eventType, messageEvent: messageEvent)
        }

        func onComment(comment: String) {
            // SSE comment lines are ignored.
        }

        func onError(error: Error) {
            owner?.handleTransientError(error)
        }
    }

    private let baseRequest: URLRequest?
    private let sessionConfiguration: URLSessionConfiguration
    private let reconnectTime: TimeInterval
    private let maxReconnectTime: TimeInterval
    private let callbackQueue: DispatchQueue

    private var eventSource: LDSwiftEventSource.EventSource?
    /// Weak reference to the active `HandlerProxy` so unit tests can assert that
    /// `LDSwiftEventSource`'s internal `URLSession` and `EventSourceDelegate`
    /// actually release after `close()`, `deinit`, or `UnsuccessfulResponseError`.
    private(set) weak var activeHandlerForTesting: AnyObject?

    private(set) var readyState: EventSourceReadyState = .connecting
    var onEvent: ((EventSourceEvent) -> Void)?

    init(
        request: URLRequest?,
        sessionConfiguration: URLSessionConfiguration = LDEventSourceAdapter.defaultSessionConfiguration(),
        reconnectTime: TimeInterval = LDEventSourceAdapter.defaultReconnectTime,
        maxReconnectTime: TimeInterval = LDEventSourceAdapter.defaultMaxReconnectTime,
        callbackQueue: DispatchQueue = .main
    ) {
        self.baseRequest = request
        self.sessionConfiguration = (sessionConfiguration.copy() as? URLSessionConfiguration) ?? sessionConfiguration
        self.reconnectTime = reconnectTime
        self.maxReconnectTime = maxReconnectTime
        self.callbackQueue = callbackQueue
    }

    deinit {
        eventSource?.stop()
    }

    static func defaultSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60 * 60 * 24
        config.waitsForConnectivity = false
        return config
    }

    func connect() {
        guard readyState != .closed, eventSource == nil else { return }
        guard let baseRequest,
              let url = baseRequest.url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            if callbackQueue === DispatchQueue.main && !Thread.isMainThread {
                callbackQueue.async { [weak self] in
                    self?.failPermanently()
                }
            } else {
                failPermanently()
            }
            return
        }

        let proxy = HandlerProxy()
        proxy.owner = self
        activeHandlerForTesting = proxy

        let config = makeEventSourceConfig(for: baseRequest, url: url, handler: proxy)

        readyState = .connecting
        let source = LDSwiftEventSource.EventSource(config: config)
        eventSource = source
        source.start()
    }

    func close() {
        guard readyState != .closed else { return }
        readyState = .closed
        onEvent = nil
        eventSource?.stop()
        eventSource = nil
    }

    // MARK: - Internal Configuration Helper

    func makeEventSourceConfig(
        for request: URLRequest,
        url: URL,
        handler: EventHandler
    ) -> LDSwiftEventSource.EventSource.Config {
        var config = LDSwiftEventSource.EventSource.Config(handler: handler, url: url)
        config.method = request.httpMethod ?? "GET"
        config.body = request.httpBody
        let safeReconnectTime = reconnectTime.isFinite ? max(0, reconnectTime) : Self.defaultReconnectTime
        let safeMaxReconnectTime = maxReconnectTime.isFinite
            ? max(maxReconnectTime, safeReconnectTime)
            : max(Self.defaultMaxReconnectTime, safeReconnectTime)
        config.reconnectTime = safeReconnectTime
        config.maxReconnectTime = safeMaxReconnectTime
        let requestTimeout = sessionConfiguration.timeoutIntervalForRequest
        if requestTimeout.isFinite && requestTimeout > 0 {
            config.idleTimeout = requestTimeout
        }
        config.urlSessionConfiguration = sessionConfiguration

        var headers = request.allHTTPHeaderFields ?? [:]
        if let lastEventIdKey = headers.keys.first(where: { $0.caseInsensitiveCompare("Last-Event-ID") == .orderedSame }),
           let initialLastEventId = headers.removeValue(forKey: lastEventIdKey) {
            config.lastEventId = initialLastEventId
        }
        config.headers = headers

        config.connectionErrorHandler = { [weak self] error in
            guard let self else { return .shutdown }
            if error is UnsuccessfulResponseError {
                self.callbackQueue.async { [weak self] in
                    self?.failPermanently()
                }
                return .shutdown
            }
            return .proceed
        }

        return config
    }

    // MARK: - Private

    private func handleOpened() {
        callbackQueue.async { [weak self] in
            guard let self, self.readyState != .closed else { return }
            self.readyState = .open
            self.onEvent?(.open)
        }
    }

    private func handleMessage(eventType: String, messageEvent: MessageEvent) {
        let id = messageEvent.lastEventId.isEmpty ? nil : messageEvent.lastEventId
        let sseEvent = SSEEvent(event: eventType, data: messageEvent.data, id: id)
        callbackQueue.async { [weak self] in
            guard let self, self.readyState != .closed else { return }
            self.onEvent?(.message(sseEvent))
        }
    }

    private func handleTransientError(_ error: Error) {
        callbackQueue.async { [weak self] in
            guard let self, self.readyState != .closed else { return }
            self.readyState = .connecting
            self.onEvent?(.connectionError(readyState: .connecting))
        }
    }

    private func failPermanently() {
        guard readyState != .closed else { return }
        readyState = .closed
        eventSource?.stop()
        eventSource = nil
        let handler = onEvent
        onEvent = nil
        handler?(.connectionError(readyState: .closed))
    }
}
