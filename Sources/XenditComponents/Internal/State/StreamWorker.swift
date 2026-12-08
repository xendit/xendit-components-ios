//
//  StreamWorker.swift
//  XenditComponents
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Streams session updates over Server-Sent Events and falls back to polling
/// on unrecoverable errors, parity-matched with `xendit-components-web`'s `StreamWorker`.
final class StreamWorker: SessionUpdateWorker {
    static let defaultWatchdogInterval: TimeInterval = 15.0
    static let maxDrops = 3
    static let streamTimeoutCode = "SESSION_STREAM_TIMEOUT"

    private struct StreamErrorData: Decodable {
        let errorCode: String?
        let message: String?

        enum CodingKeys: String, CodingKey {
            case errorCode = "error_code"
            case message
        }
    }

    private let eventSourceFactory: () -> EventSourceProtocol
    private let fallbackWorkerFactory: (@escaping (PollResult) -> Void) -> SessionUpdateWorker
    private let onResult: (PollResult) -> Void
    private let onFallback: ((StreamFallbackReason) -> Void)?
    private let watchdogInterval: TimeInterval
    private let timerScheduler: StreamTimerScheduler
    private let notificationCenter: NotificationCenter

    private(set) var started = false
    private(set) var stopped = false

    private var source: EventSourceProtocol?
    private var fallbackWorker: SessionUpdateWorker?
    private var fallbackReason: StreamFallbackReason?
    private var healthy = false
    private var drops = 0
    private var receivedFinal = false
    private var pausedForBackground = false
    private var watchdogToken: StreamTimerToken?
    private var watchdogGeneration: UInt64 = 0

    private var backgroundObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?

    var isRunning: Bool {
        started && !stopped
    }

    var hasFallenBack: Bool {
        fallbackWorker != nil
    }

    var isClosedOnFinal: Bool {
        receivedFinal
    }

    var summary: SessionUpdateSummary {
        if let fallbackReason {
            return SessionUpdateSummary(mode: .streamFallbackPoll, fallbackReason: fallbackReason)
        }
        return SessionUpdateSummary(mode: .stream)
    }

    init(
        eventSourceFactory: @escaping () -> EventSourceProtocol,
        fallbackWorkerFactory: @escaping (@escaping (PollResult) -> Void) -> SessionUpdateWorker,
        onResult: @escaping (PollResult) -> Void,
        onFallback: ((StreamFallbackReason) -> Void)? = nil,
        watchdogInterval: TimeInterval = StreamWorker.defaultWatchdogInterval,
        timerScheduler: StreamTimerScheduler = DispatchQueueTimerScheduler(queue: .main),
        notificationCenter: NotificationCenter = .default
    ) {
        self.eventSourceFactory = eventSourceFactory
        self.fallbackWorkerFactory = fallbackWorkerFactory
        self.onResult = onResult
        self.onFallback = onFallback
        self.watchdogInterval = watchdogInterval
        self.timerScheduler = timerScheduler
        self.notificationCenter = notificationCenter
    }

    deinit {
        removeLifecycleObservers()
        closeStream()
        fallbackWorker?.stop()
    }

    func start() {
        guard !stopped, !started else { return }
        started = true
        installLifecycleObservers()
        openStream()
    }

    func stop() {
        started = false
        stopped = true
        pausedForBackground = false
        removeLifecycleObservers()
        closeStream()
        fallbackWorker?.stop()
    }

    func restartFallbackPolling() {
        guard isRunning, let pollWorker = fallbackWorker as? PollWorker else { return }
        pollWorker.restart()
    }

    // MARK: - Stream Management

    private func openStream() {
        let source = eventSourceFactory()
        self.source = source
        self.healthy = false
        resetWatchdog()

        source.onEvent = { [weak self, weak source] event in
            guard let self, let source, self.source === source else { return }
            self.handleEvent(event, from: source)
        }
        source.connect()
    }

    private func closeStream() {
        watchdogGeneration &+= 1
        watchdogToken?.cancel()
        watchdogToken = nil
        source?.onEvent = nil
        source?.close()
        source = nil
    }

    private func handleEvent(_ event: EventSourceEvent, from source: EventSourceProtocol) {
        switch event {
        case .open:
            resetWatchdog()

        case .message(let sseEvent):
            switch sseEvent.event {
            case "heartbeat":
                healthy = true
                drops = 0
                resetWatchdog()
            case "update":
                deliver(data: sseEvent.data, isFinal: false)
            case "final":
                deliver(data: sseEvent.data, isFinal: true)
            case "error":
                handleServerError(data: sseEvent.data)
            default:
                break
            }

        case .connectionError(let readyState):
            handleDrop(source: source, readyState: readyState)
        }
    }

    private func deliver(data: String, isFinal: Bool) {
        resetWatchdog()

        guard let rawData = data.data(using: .utf8),
              let response = PollResponse.decode(from: rawData) else {
            switchToFallback(.invalidMessage)
            return
        }

        let result = SessionPoller.interpretPollResponse(response)
        onResult(result)

        if isFinal && !stopped {
            receivedFinal = true
            closeStream()
        }
    }

    private func handleServerError(data: String) {
        let errorData = data.data(using: .utf8)
            .flatMap { try? JSONDecoder().decode(StreamErrorData.self, from: $0) }
        if errorData?.errorCode != Self.streamTimeoutCode {
            switchToFallback(.serverError)
        }
    }

    private func handleDrop(source: EventSourceProtocol, readyState: EventSourceReadyState) {
        if readyState == .closed || source.readyState == .closed {
            switchToFallback(.streamRefused)
            return
        }

        healthy = false
        resetWatchdog()
        drops += 1
        if drops >= Self.maxDrops {
            switchToFallback(.tooManyDrops)
        }
    }

    private func resetWatchdog() {
        watchdogToken?.cancel()
        watchdogGeneration &+= 1
        let expectedGeneration = watchdogGeneration
        watchdogToken = timerScheduler.schedule(after: watchdogInterval) { [weak self] in
            guard let self, self.watchdogGeneration == expectedGeneration else { return }
            self.handleWatchdogTimeout()
        }
    }

    private func handleWatchdogTimeout() {
        guard isRunning, fallbackWorker == nil, !receivedFinal, !pausedForBackground else { return }
        if healthy {
            closeStream()
            openStream()
        } else {
            switchToFallback(.noHeartbeat)
        }
    }

    private func switchToFallback(_ reason: StreamFallbackReason) {
        guard !stopped, fallbackWorker == nil else { return }
        fallbackReason = reason
        pausedForBackground = false
        removeLifecycleObservers()
        closeStream()
        onFallback?(reason)

        guard !stopped else { return }
        let fallback = fallbackWorkerFactory(onResult)
        fallbackWorker = fallback
        fallback.start()
    }

    // MARK: - App Lifecycle (Background / Foreground)

    private func installLifecycleObservers() {
        #if canImport(UIKit)
        guard backgroundObserver == nil, foregroundObserver == nil else { return }

        backgroundObserver = notificationCenter.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            let work: () -> Void = { self?.handleDidEnterBackground() }
            if Thread.isMainThread {
                work()
            } else {
                DispatchQueue.main.async(execute: work)
            }
        }

        foregroundObserver = notificationCenter.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            let work: () -> Void = { self?.handleWillEnterForeground() }
            if Thread.isMainThread {
                work()
            } else {
                DispatchQueue.main.async(execute: work)
            }
        }
        #endif
    }

    private func removeLifecycleObservers() {
        if let observer = backgroundObserver {
            notificationCenter.removeObserver(observer)
            backgroundObserver = nil
        }
        if let observer = foregroundObserver {
            notificationCenter.removeObserver(observer)
            foregroundObserver = nil
        }
    }

    private func handleDidEnterBackground() {
        guard isRunning, fallbackWorker == nil, !receivedFinal, !pausedForBackground else { return }
        pausedForBackground = true
        closeStream()
    }

    private func handleWillEnterForeground() {
        guard pausedForBackground else { return }
        pausedForBackground = false
        guard isRunning, !stopped, fallbackWorker == nil, !receivedFinal else { return }
        openStream()
    }
}
