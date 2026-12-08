//
//  SessionUpdateWorker.swift
//  XenditComponents
//

import Foundation

// MARK: - Stream Fallback Reason

/// Reasons a streaming session worker falls back to polling.
/// Raw values match `xendit-components-web`'s `StreamFallbackReason` for telemetry parity.
enum StreamFallbackReason: String, Equatable, CaseIterable {
    /// An `update` or `final` message had invalid JSON or failed to decode.
    case invalidMessage = "invalid_message"
    /// The server sent an `error` event other than `SESSION_STREAM_TIMEOUT`.
    case serverError = "server_error"
    /// EventSource gave up, e.g. a non-200 HTTP response or wrong Content-Type.
    case streamRefused = "stream_refused"
    /// The connection dropped `MAX_DROPS` times in a row.
    case tooManyDrops = "too_many_drops"
    /// The watchdog fired before any heartbeat was received.
    case noHeartbeat = "no_heartbeat"
}

// MARK: - Session Update Summary

/// Records how session updates were received for `CHECKOUT_END` telemetry metadata.
struct SessionUpdateSummary: Equatable {
    enum Mode: String, Equatable {
        case poll
        case stream
        case streamFallbackPoll = "stream_fallback_poll"
    }

    let mode: Mode
    let fallbackReason: StreamFallbackReason?

    init(mode: Mode, fallbackReason: StreamFallbackReason? = nil) {
        self.mode = mode
        self.fallbackReason = fallbackReason
    }
}

// MARK: - Worker Protocol

protocol SessionUpdateWorker: AnyObject {
    var isRunning: Bool { get }
    var summary: SessionUpdateSummary { get }
    func start()
    func stop()
}

// MARK: - Timer Scheduling Abstraction

protocol StreamTimerToken: AnyObject {
    func cancel()
}

protocol StreamTimerScheduler {
    func schedule(after delay: TimeInterval, action: @escaping () -> Void) -> StreamTimerToken
}

final class DispatchQueueTimerScheduler: StreamTimerScheduler {
    private final class WorkItemToken: StreamTimerToken {
        private let workItem: DispatchWorkItem
        init(_ workItem: DispatchWorkItem) {
            self.workItem = workItem
        }
        func cancel() {
            workItem.cancel()
        }
    }

    private let queue: DispatchQueue

    init(queue: DispatchQueue = .main) {
        self.queue = queue
    }

    func schedule(after delay: TimeInterval, action: @escaping () -> Void) -> StreamTimerToken {
        let item = DispatchWorkItem(block: action)
        queue.asyncAfter(deadline: .now() + max(0, delay), execute: item)
        return WorkItemToken(item)
    }
}

// MARK: - Poll Worker

final class PollWorker: SessionUpdateWorker {
    private let poller: SessionPoller
    private let checkoutAPI: CheckoutAPI
    private let sessionAuthKey: String
    private let tokenRequestId: String?
    private let onResult: (PollResult) -> Void

    private(set) var started = false
    private(set) var stopped = false

    var isRunning: Bool {
        started && !stopped && poller.isPolling
    }

    var summary: SessionUpdateSummary {
        SessionUpdateSummary(mode: .poll)
    }

    init(
        checkoutAPI: CheckoutAPI,
        sessionAuthKey: String,
        tokenRequestId: String?,
        poller: SessionPoller = SessionPoller(),
        onResult: @escaping (PollResult) -> Void
    ) {
        self.checkoutAPI = checkoutAPI
        self.sessionAuthKey = sessionAuthKey
        self.tokenRequestId = tokenRequestId
        self.poller = poller
        self.onResult = onResult
    }

    func start() {
        guard !stopped, !started else { return }
        started = true
        poller.startPolling(
            checkoutAPI: checkoutAPI,
            sessionAuthKey: sessionAuthKey,
            tokenRequestId: tokenRequestId,
            onResult: onResult
        )
    }

    func stop() {
        started = false
        stopped = true
        poller.stopPolling()
    }

    /// Cancels any delayed in-flight poll and kicks off a fresh poll request.
    func restart() {
        guard !stopped else { return }
        if !started {
            start()
            return
        }
        poller.stopPolling()
        poller.resumePolling()
    }
}

// MARK: - Factory (Experiment Gating)

enum SessionUpdateWorkerFactory {
    static let streamExperimentKey = "stream-session"

    static func isStreamingEnabled(experiments: [String: JSONValue]?) -> Bool {
        experiments?[streamExperimentKey] == .bool(true)
    }

    static func create(
        experiments: [String: JSONValue]?,
        checkoutAPI: CheckoutAPI,
        baseURL: URL,
        sessionAuthKey: String,
        tokenRequestId: String?,
        onResult: @escaping (PollResult) -> Void,
        onFallback: ((StreamFallbackReason) -> Void)? = nil
    ) -> SessionUpdateWorker {
        if isStreamingEnabled(experiments: experiments) {
            return StreamWorker(
                eventSourceFactory: {
                    checkoutAPI.streamSession(
                        baseURL: baseURL,
                        sessionAuthKey: sessionAuthKey,
                        tokenRequestId: tokenRequestId
                    )
                },
                fallbackWorkerFactory: { fallbackOnResult in
                    PollWorker(
                        checkoutAPI: checkoutAPI,
                        sessionAuthKey: sessionAuthKey,
                        tokenRequestId: tokenRequestId,
                        onResult: fallbackOnResult
                    )
                },
                onResult: onResult,
                onFallback: onFallback
            )
        } else {
            return PollWorker(
                checkoutAPI: checkoutAPI,
                sessionAuthKey: sessionAuthKey,
                tokenRequestId: tokenRequestId,
                onResult: onResult
            )
        }
    }
}
