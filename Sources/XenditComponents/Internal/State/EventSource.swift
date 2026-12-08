//
//  EventSource.swift
//  XenditComponents
//

import Foundation

// MARK: - EventSource Types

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

// MARK: - URLSessionEventSource

/// W3C EventSource-compatible SSE client built on `URLSessionDataDelegate`.
///
/// All delegate callbacks and state transitions execute serially on `delegateQueue`
/// (defaulting to `.main`).
final class URLSessionEventSource: EventSourceProtocol {
    static let defaultRetryInterval: TimeInterval = 3.0

    private final class DelegateProxy: NSObject, URLSessionDataDelegate {
        weak var owner: URLSessionEventSource?

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let owner else {
                completionHandler(.cancel)
                return
            }
            owner.handleResponse(response, for: dataTask, completionHandler: completionHandler)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            owner?.handleData(data, for: dataTask)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            owner?.handleCompletion(error: error, for: task)
        }
    }

    private let baseRequest: URLRequest?
    private let sessionConfiguration: URLSessionConfiguration
    private let defaultRetryInterval: TimeInterval
    private let timerScheduler: StreamTimerScheduler
    private let delegateQueue: OperationQueue

    private var session: URLSession?
    private var activeTask: URLSessionDataTask?
    private var parser = SSEParser()
    private var reconnectToken: StreamTimerToken?
    private var reconnectGeneration: UInt64 = 0

    private(set) var readyState: EventSourceReadyState = .connecting
    var onEvent: ((EventSourceEvent) -> Void)?

    init(
        request: URLRequest?,
        sessionConfiguration: URLSessionConfiguration = URLSessionEventSource.defaultSessionConfiguration(),
        defaultRetryInterval: TimeInterval = URLSessionEventSource.defaultRetryInterval,
        timerScheduler: StreamTimerScheduler = DispatchQueueTimerScheduler(queue: .main),
        delegateQueue: OperationQueue = .main
    ) {
        self.baseRequest = request
        self.sessionConfiguration = sessionConfiguration
        self.defaultRetryInterval = defaultRetryInterval
        self.timerScheduler = timerScheduler
        self.delegateQueue = delegateQueue
    }

    deinit {
        cancelReconnect()
        activeTask?.cancel()
        session?.invalidateAndCancel()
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
        guard readyState != .closed, activeTask == nil else { return }
        guard let baseRequest else {
            failPermanently()
            return
        }

        if session == nil {
            let proxy = DelegateProxy()
            proxy.owner = self
            session = URLSession(
                configuration: sessionConfiguration,
                delegate: proxy,
                delegateQueue: delegateQueue
            )
        }

        startTask(with: baseRequest)
    }

    func close() {
        guard readyState != .closed else { return }
        readyState = .closed
        cancelReconnect()
        onEvent = nil
        activeTask?.cancel()
        activeTask = nil
        session?.invalidateAndCancel()
        session = nil
    }

    // MARK: - Private

    private func startTask(with baseRequest: URLRequest) {
        cancelReconnect()

        var request = baseRequest
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        if request.value(forHTTPHeaderField: "Accept") == nil {
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        }
        if request.value(forHTTPHeaderField: "Cache-Control") == nil {
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        }
        if let lastEventId = parser.lastEventId, !lastEventId.isEmpty {
            request.setValue(lastEventId, forHTTPHeaderField: "Last-Event-ID")
        }

        parser.resetForReconnect()
        readyState = .connecting

        guard let task = session?.dataTask(with: request) else {
            failPermanently()
            return
        }
        activeTask = task
        task.resume()
    }

    private func handleResponse(
        _ response: URLResponse,
        for task: URLSessionDataTask,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard readyState != .closed, task === activeTask else {
            completionHandler(.cancel)
            return
        }

        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            completionHandler(.cancel)
            failPermanently()
            return
        }

        let rawContentType = httpResponse.value(forHTTPHeaderField: "Content-Type") ?? ""
        let mediaType = rawContentType
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        guard mediaType == "text/event-stream" else {
            completionHandler(.cancel)
            failPermanently()
            return
        }

        readyState = .open
        completionHandler(.allow)
        onEvent?(.open)
    }

    private func handleData(_ data: Data, for task: URLSessionDataTask) {
        guard readyState == .open, task === activeTask else { return }

        let events = parser.feed(data)
        for sseEvent in events {
            guard readyState != .closed, task === activeTask else { return }
            onEvent?(.message(sseEvent))
        }
    }

    private func handleCompletion(error: Error?, for task: URLSessionTask) {
        guard readyState != .closed, task === activeTask else { return }

        activeTask = nil
        readyState = .connecting
        onEvent?(.connectionError(readyState: .connecting))

        // Listener may have closed the EventSource synchronously (e.g. MAX_DROPS).
        guard readyState == .connecting, let baseRequest else { return }

        let delay: TimeInterval
        if let retryMs = parser.retryMilliseconds {
            delay = TimeInterval(retryMs) / 1000.0
        } else {
            delay = defaultRetryInterval
        }
        scheduleReconnect(after: delay, request: baseRequest)
    }

    private func scheduleReconnect(after delay: TimeInterval, request: URLRequest) {
        cancelReconnect()
        reconnectGeneration &+= 1
        let expectedGeneration = reconnectGeneration
        reconnectToken = timerScheduler.schedule(after: delay) { [weak self] in
            guard let self,
                  self.reconnectGeneration == expectedGeneration,
                  self.readyState == .connecting,
                  self.activeTask == nil else { return }
            self.startTask(with: request)
        }
    }

    private func cancelReconnect() {
        reconnectGeneration &+= 1
        reconnectToken?.cancel()
        reconnectToken = nil
    }

    private func failPermanently() {
        guard readyState != .closed else { return }
        readyState = .closed
        cancelReconnect()
        activeTask?.cancel()
        activeTask = nil
        session?.invalidateAndCancel()
        session = nil
        let handler = onEvent
        onEvent = nil
        handler?(.connectionError(readyState: .closed))
    }
}
