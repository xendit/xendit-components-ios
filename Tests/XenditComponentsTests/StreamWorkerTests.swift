//
//  StreamWorkerTests.swift
//  XenditComponentsTests
//

import XCTest
import UIKit
@testable import XenditComponents

final class StreamWorkerTests: XCTestCase {

    // MARK: - Test Doubles

    private final class FakeEventSource: EventSourceProtocol {
        var readyState: EventSourceReadyState = .connecting
        var onEvent: ((EventSourceEvent) -> Void)?

        private(set) var connectCount = 0
        private(set) var closeCount = 0

        func connect() {
            connectCount += 1
        }

        func close() {
            closeCount += 1
            readyState = .closed
        }

        func emitOpen() {
            readyState = .open
            onEvent?(.open)
        }

        func emitHeartbeat(_ data: String = #"{"timestamp":"2026-04-04T00:00:00Z"}"#) {
            onEvent?(.message(SSEEvent(event: "heartbeat", data: data, id: nil)))
        }

        func emitUpdate(_ data: String) {
            onEvent?(.message(SSEEvent(event: "update", data: data, id: nil)))
        }

        func emitFinal(_ data: String) {
            onEvent?(.message(SSEEvent(event: "final", data: data, id: nil)))
        }

        func emitServerError(_ data: String) {
            onEvent?(.message(SSEEvent(event: "error", data: data, id: nil)))
        }

        func emitRawEvent(event: String, data: String) {
            onEvent?(.message(SSEEvent(event: event, data: data, id: nil)))
        }

        func emitDrop() {
            readyState = .connecting
            onEvent?(.connectionError(readyState: .connecting))
        }

        func emitRefused() {
            readyState = .closed
            onEvent?(.connectionError(readyState: .closed))
        }
    }

    private final class FakeTimerScheduler: StreamTimerScheduler {
        private final class Entry: StreamTimerToken {
            let id: Int
            let fireTime: TimeInterval
            var cancelled = false
            var fired = false
            let action: () -> Void

            init(id: Int, fireTime: TimeInterval, action: @escaping () -> Void) {
                self.id = id
                self.fireTime = fireTime
                self.action = action
            }

            func cancel() {
                cancelled = true
            }
        }

        private(set) var now: TimeInterval = 0
        private var nextId = 0
        private var entries: [Entry] = []

        var activeTimerCount: Int {
            entries.filter { !$0.cancelled && !$0.fired }.count
        }

        func schedule(after delay: TimeInterval, action: @escaping () -> Void) -> StreamTimerToken {
            nextId += 1
            let entry = Entry(id: nextId, fireTime: now + delay, action: action)
            entries.append(entry)
            return entry
        }

        func advance(by delta: TimeInterval) {
            let target = now + delta
            while true {
                let next = entries
                    .filter { !$0.cancelled && !$0.fired && $0.fireTime <= target }
                    .min { lhs, rhs in
                        if lhs.fireTime != rhs.fireTime {
                            return lhs.fireTime < rhs.fireTime
                        }
                        return lhs.id < rhs.id
                    }
                guard let entry = next else { break }
                now = entry.fireTime
                entry.fired = true
                entry.action()
            }
            now = target
        }
    }

    private final class FakeFallbackWorker: SessionUpdateWorker {
        let onResult: (PollResult) -> Void
        private(set) var startCount = 0
        private(set) var stopCount = 0
        private(set) var resumeCount = 0
        private(set) var isRunning = false

        var summary: SessionUpdateSummary {
            SessionUpdateSummary(mode: .poll)
        }

        init(onResult: @escaping (PollResult) -> Void) {
            self.onResult = onResult
        }

        func start() {
            startCount += 1
            isRunning = true
        }

        func stop() {
            stopCount += 1
            isRunning = false
        }

        func resumeIfActive() -> Bool {
            guard isRunning else { return false }
            resumeCount += 1
            return true
        }

        func emit(_ result: PollResult) {
            onResult(result)
        }
    }

    // MARK: - Fixtures

    private func makeHarness(
        watchdogInterval: TimeInterval = StreamWorker.defaultWatchdogInterval,
        onResultHook: ((PollResult, StreamWorker) -> Void)? = nil,
        onFallbackHook: ((StreamFallbackReason, StreamWorker) -> Void)? = nil
    ) -> (
        worker: StreamWorker,
        scheduler: FakeTimerScheduler,
        notificationCenter: NotificationCenter,
        getSources: () -> [FakeEventSource],
        getFallbackWorkers: () -> [FakeFallbackWorker],
        getResults: () -> [PollResult],
        getFallbacks: () -> [StreamFallbackReason]
    ) {
        let scheduler = FakeTimerScheduler()
        let notificationCenter = NotificationCenter()
        var sources: [FakeEventSource] = []
        var fallbackWorkers: [FakeFallbackWorker] = []
        var results: [PollResult] = []
        var fallbacks: [StreamFallbackReason] = []
        var workerRef: StreamWorker!

        let worker = StreamWorker(
            eventSourceFactory: {
                let source = FakeEventSource()
                sources.append(source)
                return source
            },
            fallbackWorkerFactory: { onResult in
                let fallback = FakeFallbackWorker(onResult: onResult)
                fallbackWorkers.append(fallback)
                return fallback
            },
            onResult: { result in
                results.append(result)
                onResultHook?(result, workerRef)
            },
            onFallback: { reason in
                fallbacks.append(reason)
                onFallbackHook?(reason, workerRef)
            },
            watchdogInterval: watchdogInterval,
            timerScheduler: scheduler,
            notificationCenter: notificationCenter
        )
        workerRef = worker

        return (
            worker,
            scheduler,
            notificationCenter,
            { sources },
            { fallbackWorkers },
            { results },
            { fallbacks }
        )
    }

    private func makePollResponseJSON(
        sessionStatus: String = "ACTIVE",
        created: String = "2026-04-04T12:00:00.000Z",
        paymentRequestJSON: String? = nil,
        paymentTokenJSON: String? = nil
    ) -> String {
        var extras = ""
        if let paymentRequestJSON {
            extras += ", \"payment_request\": \(paymentRequestJSON)"
        }
        if let paymentTokenJSON {
            extras += ", \"payment_token\": \(paymentTokenJSON)"
        }
        return """
        {
          "session": {
            "payment_session_id": "ps-123",
            "created": "\(created)",
            "updated": "\(created)",
            "status": "\(sessionStatus)",
            "reference_id": "ref-1",
            "currency": "IDR",
            "amount": 10000,
            "country": "ID",
            "expires_at": "2026-04-05T12:00:00.000Z",
            "session_type": "PAY",
            "mode": "COMPONENTS",
            "locale": "en",
            "components_configuration": { "origins": [] }
          }\(extras)
        }
        """
    }

    // MARK: - Lifecycle

    func testStartOpensStreamAndIsRunning() {
        let h = makeHarness()
        XCTAssertFalse(h.worker.isRunning)
        XCTAssertEqual(h.worker.summary, SessionUpdateSummary(mode: .stream))

        h.worker.start()

        XCTAssertTrue(h.worker.isRunning)
        XCTAssertEqual(h.getSources().count, 1)
        XCTAssertEqual(h.getSources()[0].connectCount, 1)
        XCTAssertEqual(h.scheduler.activeTimerCount, 1)
    }

    func testStartIsIdempotentWhileRunning() {
        let h = makeHarness()
        h.worker.start()
        h.worker.start()

        XCTAssertEqual(h.getSources().count, 1)
        XCTAssertEqual(h.getSources()[0].connectCount, 1)
    }

    func testStopClosesStreamClearsWatchdogAndPreventsRestart() {
        let h = makeHarness()
        h.worker.start()
        h.worker.stop()

        XCTAssertFalse(h.worker.isRunning)
        XCTAssertEqual(h.getSources()[0].closeCount, 1)
        XCTAssertEqual(h.scheduler.activeTimerCount, 0)

        // Calling start again on a stopped worker must not open a new stream.
        h.worker.start()
        XCTAssertFalse(h.worker.isRunning)
        XCTAssertEqual(h.getSources().count, 1)

        // Advancing time after stop must not trigger fallback.
        h.scheduler.advance(by: 60)
        XCTAssertTrue(h.getFallbacks().isEmpty)
    }

    // MARK: - Message Delivery

    func testDeliverUpdateResetsWatchdogAndKeepsStreamOpen() {
        let h = makeHarness()
        h.worker.start()
        let source = h.getSources()[0]
        source.emitOpen()

        h.scheduler.advance(by: 10)
        source.emitUpdate(makePollResponseJSON(sessionStatus: "ACTIVE"))

        XCTAssertEqual(h.getResults(), [.continuePolling])
        XCTAssertEqual(source.closeCount, 0)
        XCTAssertTrue(h.getFallbacks().isEmpty)

        // Watchdog was reset at t=10, so at t=20 (10s later) it still has not fired.
        h.scheduler.advance(by: 10)
        XCTAssertTrue(h.getFallbacks().isEmpty)

        // At t=25 (15s after update, still no heartbeat), watchdog fires -> no_heartbeat.
        h.scheduler.advance(by: 5)
        XCTAssertEqual(h.getFallbacks(), [.noHeartbeat])
    }

    func testDeliverUpdateSupportsVariousISO8601DateFormats() {
        let h = makeHarness()
        h.worker.start()
        let source = h.getSources()[0]

        let dateFormats = [
            "2026-04-04T12:00:00.000Z",
            "2026-04-04T12:00:00Z",
            "2026-04-04T12:00:00.123456Z",
            "2026-04-04T19:00:00+07:00"
        ]

        for dateStr in dateFormats {
            source.emitUpdate(makePollResponseJSON(sessionStatus: "ACTIVE", created: dateStr))
        }

        XCTAssertEqual(h.getResults().count, dateFormats.count)
        XCTAssertTrue(h.getFallbacks().isEmpty)
    }

    func testDeliverUpdateInterpretsPaymentRequestAndTokenStatuses() {
        let h = makeHarness()
        h.worker.start()
        let source = h.getSources()[0]

        let prSucceeded = #"{"payment_request_id":"pr-1","status":"SUCCEEDED","channel_code":"CARDS","actions":[]}"#
        let prFailed = #"{"payment_request_id":"pr-2","status":"FAILED","channel_code":"CARDS","failure_code":"CARD_DECLINED","actions":[]}"#
        let ptActive = #"{"payment_token_id":"pt-1","status":"ACTIVE","channel_code":"CARDS","actions":[]}"#
        let ptFailed = #"{"payment_token_id":"pt-2","status":"FAILED","channel_code":"CARDS","failure_code":"INVALID_ACCOUNT_DETAILS","actions":[]}"#

        source.emitUpdate(makePollResponseJSON(paymentRequestJSON: prSucceeded))
        source.emitUpdate(makePollResponseJSON(paymentRequestJSON: prFailed))
        source.emitUpdate(makePollResponseJSON(paymentTokenJSON: ptActive))
        source.emitUpdate(makePollResponseJSON(paymentTokenJSON: ptFailed))

        XCTAssertEqual(h.getResults(), [
            .paymentRequestCreated(id: "pr-1"),
            .paymentRequestFailed(id: "pr-2", failureCode: .cardDeclined),
            .paymentTokenCreated(id: "pt-1"),
            .paymentTokenFailed(id: "pt-2", failureCode: .invalidAccountDetails)
        ])
    }

    func testPaymentTokenTakesPrecedenceOverPaymentRequestWhenBothPresent() {
        let h = makeHarness()
        h.worker.start()
        let source = h.getSources()[0]

        let prSucceeded = #"{"payment_request_id":"pr-1","status":"SUCCEEDED","channel_code":"CARDS","actions":[]}"#
        let ptActive = #"{"payment_token_id":"pt-1","status":"ACTIVE","channel_code":"CARDS","actions":[]}"#
        let ptFailed = #"{"payment_token_id":"pt-2","status":"FAILED","channel_code":"CARDS","failure_code":"INVALID_ACCOUNT_DETAILS","actions":[]}"#
        let ptPending = #"{"payment_token_id":"pt-3","status":"PENDING","channel_code":"CARDS","actions":[]}"#

        source.emitUpdate(makePollResponseJSON(paymentRequestJSON: prSucceeded, paymentTokenJSON: ptActive))
        source.emitUpdate(makePollResponseJSON(paymentRequestJSON: prSucceeded, paymentTokenJSON: ptFailed))
        source.emitUpdate(makePollResponseJSON(paymentRequestJSON: prSucceeded, paymentTokenJSON: ptPending))
        source.emitUpdate(makePollResponseJSON(sessionStatus: "COMPLETED", paymentRequestJSON: prSucceeded, paymentTokenJSON: ptActive))

        XCTAssertEqual(h.getResults(), [
            .paymentTokenCreated(id: "pt-1"),
            .paymentTokenFailed(id: "pt-2", failureCode: .invalidAccountDetails),
            .paymentRequestCreated(id: "pr-1"),
            .sessionComplete
        ])
    }

    func testDeliverFinalClosesStreamAndClearsWatchdog() {
        let h = makeHarness()
        h.worker.start()
        let source = h.getSources()[0]
        source.emitOpen()

        source.emitFinal(makePollResponseJSON(sessionStatus: "COMPLETED"))

        XCTAssertEqual(h.getResults(), [.sessionComplete])
        XCTAssertEqual(source.closeCount, 1)
        XCTAssertEqual(h.scheduler.activeTimerCount, 0)
        XCTAssertTrue(h.getFallbacks().isEmpty)

        // Advancing watchdog past 15s must NOT fall back or reopen after final.
        h.scheduler.advance(by: 60)
        XCTAssertEqual(h.getSources().count, 1)
        XCTAssertTrue(h.getFallbacks().isEmpty)
    }

    func testUnknownSSEEventsAreIgnored() {
        let h = makeHarness()
        h.worker.start()
        let source = h.getSources()[0]

        h.scheduler.advance(by: 10)
        source.emitRawEvent(event: "custom_event", data: "{}")
        source.emitRawEvent(event: "message", data: "{}")

        // Watchdog should NOT have been reset by unknown events -> fires at t=15.
        h.scheduler.advance(by: 5)
        XCTAssertEqual(h.getFallbacks(), [.noHeartbeat])
    }

    // MARK: - Fallback: invalid_message

    func testInvalidJsonOnUpdateFallsBackWithInvalidMessage() {
        let h = makeHarness()
        h.worker.start()
        let source = h.getSources()[0]

        source.emitUpdate("{not-json")

        XCTAssertEqual(h.getFallbacks(), [.invalidMessage])
        XCTAssertEqual(source.closeCount, 1)
        XCTAssertEqual(h.getFallbackWorkers().count, 1)
        XCTAssertEqual(h.getFallbackWorkers()[0].startCount, 1)
        XCTAssertEqual(h.worker.summary, SessionUpdateSummary(mode: .streamFallbackPoll, fallbackReason: .invalidMessage))
    }

    func testInvalidJsonOnFinalFallsBackWithInvalidMessage() {
        let h = makeHarness()
        h.worker.start()
        let source = h.getSources()[0]

        source.emitFinal("corrupt")

        XCTAssertEqual(h.getFallbacks(), [.invalidMessage])
        XCTAssertEqual(h.getFallbackWorkers().count, 1)
        XCTAssertEqual(h.getFallbackWorkers()[0].startCount, 1)
    }

    func testMissingSessionFieldFallsBackWithInvalidMessage() {
        let h = makeHarness()
        h.worker.start()
        let source = h.getSources()[0]

        source.emitUpdate(#"{"payment_request": null}"#)

        XCTAssertEqual(h.getFallbacks(), [.invalidMessage])
        XCTAssertEqual(h.getFallbackWorkers().count, 1)
    }

    // MARK: - Fallback: server_error

    func testServerErrorNonTimeoutFallsBackWithServerError() {
        let h = makeHarness()
        h.worker.start()
        let source = h.getSources()[0]

        source.emitServerError(#"{"error_code":"INTERNAL_ERROR","message":"boom"}"#)

        XCTAssertEqual(h.getFallbacks(), [.serverError])
        XCTAssertEqual(source.closeCount, 1)
        XCTAssertEqual(h.getFallbackWorkers().count, 1)
        XCTAssertEqual(h.getFallbackWorkers()[0].startCount, 1)
    }

    func testServerErrorInvalidJsonFallsBackWithServerError() {
        let h = makeHarness()
        h.worker.start()
        let source = h.getSources()[0]

        source.emitServerError("not json")

        XCTAssertEqual(h.getFallbacks(), [.serverError])
        XCTAssertEqual(h.getFallbackWorkers().count, 1)
    }

    func testServerErrorSessionStreamTimeoutDoesNotFallBack() {
        let h = makeHarness()
        h.worker.start()
        let source = h.getSources()[0]
        source.emitOpen()
        source.emitHeartbeat()

        source.emitServerError(#"{"error_code":"SESSION_STREAM_TIMEOUT","message":"timeout"}"#)

        XCTAssertTrue(h.getFallbacks().isEmpty)
        XCTAssertEqual(source.closeCount, 0)
        XCTAssertTrue(h.getFallbackWorkers().isEmpty)
    }

    // MARK: - Fallback: stream_refused

    func testStreamRefusedFallsBackImmediately() {
        let h = makeHarness()
        h.worker.start()
        let source = h.getSources()[0]

        source.emitRefused()

        XCTAssertEqual(h.getFallbacks(), [.streamRefused])
        XCTAssertEqual(h.getFallbackWorkers().count, 1)
        XCTAssertEqual(h.getFallbackWorkers()[0].startCount, 1)
        XCTAssertEqual(h.worker.summary, SessionUpdateSummary(mode: .streamFallbackPoll, fallbackReason: .streamRefused))
    }

    // MARK: - Fallback: too_many_drops

    func testThreeConsecutiveDropsFallBackWithTooManyDrops() {
        let h = makeHarness()
        h.worker.start()
        let source = h.getSources()[0]

        source.emitDrop()
        XCTAssertTrue(h.getFallbacks().isEmpty)

        source.emitDrop()
        XCTAssertTrue(h.getFallbacks().isEmpty)

        source.emitDrop()
        XCTAssertEqual(h.getFallbacks(), [.tooManyDrops])
        XCTAssertEqual(source.closeCount, 1)
        XCTAssertEqual(h.getFallbackWorkers().count, 1)
        XCTAssertEqual(h.getFallbackWorkers()[0].startCount, 1)
    }

    func testHeartbeatResetsDropCounter() {
        let h = makeHarness()
        h.worker.start()
        let source = h.getSources()[0]

        source.emitDrop()
        source.emitDrop()
        XCTAssertTrue(h.getFallbacks().isEmpty)

        // Heartbeat resets consecutive drop count back to 0.
        source.emitOpen()
        source.emitHeartbeat()

        source.emitDrop()
        source.emitDrop()
        XCTAssertTrue(h.getFallbacks().isEmpty)

        source.emitDrop()
        XCTAssertEqual(h.getFallbacks(), [.tooManyDrops])
    }

    func testOpenResetsWatchdogButDoesNotMarkHealthyOrResetDrops() {
        let h = makeHarness()
        h.worker.start()
        let source = h.getSources()[0]

        source.emitDrop()
        source.emitDrop()

        // open resets watchdog, NOT drops and NOT healthy.
        h.scheduler.advance(by: 10)
        source.emitOpen()

        h.scheduler.advance(by: 10)
        XCTAssertTrue(h.getFallbacks().isEmpty)

        // 3rd drop still triggers too_many_drops despite intervening open.
        source.emitDrop()
        XCTAssertEqual(h.getFallbacks(), [.tooManyDrops])
    }

    func testThreeCyclesOfOpenUpdateDropWithoutHeartbeatTriggerTooManyDrops() {
        let h = makeHarness()
        h.worker.start()
        let source = h.getSources()[0]
        let activePayload = makePollResponseJSON(sessionStatus: "ACTIVE")

        for cycle in 1...3 {
            source.emitOpen()
            source.emitUpdate(activePayload)
            source.emitDrop()

            if cycle < 3 {
                XCTAssertTrue(h.getFallbacks().isEmpty, "Unexpected fallback on cycle \(cycle)")
                XCTAssertTrue(h.getFallbackWorkers().isEmpty)
            }
        }

        XCTAssertEqual(h.getResults(), [.continuePolling, .continuePolling, .continuePolling])
        XCTAssertEqual(h.getFallbacks(), [.tooManyDrops])
        XCTAssertEqual(source.closeCount, 1)
        XCTAssertEqual(h.getFallbackWorkers().count, 1)
        XCTAssertEqual(h.getFallbackWorkers()[0].startCount, 1)
        XCTAssertEqual(h.worker.summary, SessionUpdateSummary(mode: .streamFallbackPoll, fallbackReason: .tooManyDrops))
    }

    // MARK: - Watchdog & no_heartbeat

    func testWatchdogBeforeHeartbeatFallsBackWithNoHeartbeat() {
        let h = makeHarness()
        h.worker.start()

        h.scheduler.advance(by: 14.9)
        XCTAssertTrue(h.getFallbacks().isEmpty)

        h.scheduler.advance(by: 0.1)
        XCTAssertEqual(h.getFallbacks(), [.noHeartbeat])
        XCTAssertEqual(h.getSources()[0].closeCount, 1)
        XCTAssertEqual(h.getFallbackWorkers().count, 1)
    }

    func testWatchdogAfterHeartbeatReopensStreamInsteadOfFallback() {
        let h = makeHarness()
        h.worker.start()
        let firstSource = h.getSources()[0]
        firstSource.emitOpen()
        firstSource.emitHeartbeat()

        // 15s silence on a previously healthy stream reopens a fresh stream.
        h.scheduler.advance(by: 15.0)

        XCTAssertTrue(h.getFallbacks().isEmpty)
        XCTAssertEqual(firstSource.closeCount, 1)
        XCTAssertEqual(h.getSources().count, 2)
        XCTAssertEqual(h.getSources()[1].connectCount, 1)
    }

    func testWatchdogAfterHealthyReopenWithoutHeartbeatFallsBackWithNoHeartbeat() {
        let h = makeHarness()
        h.worker.start()
        h.getSources()[0].emitHeartbeat()

        // First 15s: healthy -> reopen stream #2 (healthy becomes false).
        h.scheduler.advance(by: 15.0)
        XCTAssertEqual(h.getSources().count, 2)
        XCTAssertTrue(h.getFallbacks().isEmpty)

        // Second 15s with no heartbeat on stream #2 -> no_heartbeat fallback.
        h.scheduler.advance(by: 15.0)
        XCTAssertEqual(h.getFallbacks(), [.noHeartbeat])
        XCTAssertEqual(h.getSources()[1].closeCount, 1)
        XCTAssertEqual(h.getFallbackWorkers().count, 1)
    }

    func testWatchdogAfterHealthyReopenWithNewHeartbeatStaysHealthy() {
        let h = makeHarness()
        h.worker.start()
        h.getSources()[0].emitHeartbeat()

        h.scheduler.advance(by: 15.0)
        XCTAssertEqual(h.getSources().count, 2)

        h.getSources()[1].emitHeartbeat()
        h.scheduler.advance(by: 15.0)

        // Still healthy -> opens stream #3 instead of falling back.
        XCTAssertEqual(h.getSources().count, 3)
        XCTAssertTrue(h.getFallbacks().isEmpty)
    }

    func testDropClearsHealthyFlagSoWatchdogFallsBackWithNoHeartbeat() {
        let h = makeHarness()
        h.worker.start()
        let source = h.getSources()[0]
        source.emitHeartbeat()

        // Drop clears healthy and resets watchdog.
        h.scheduler.advance(by: 10)
        source.emitDrop()

        h.scheduler.advance(by: 10)
        XCTAssertTrue(h.getFallbacks().isEmpty)

        h.scheduler.advance(by: 5)
        XCTAssertEqual(h.getFallbacks(), [.noHeartbeat])
    }

    // MARK: - Stale EventSource & Fallback Delegation

    func testStaleEventSourceEventsAreIgnoredAfterReopen() {
        let h = makeHarness()
        h.worker.start()
        let firstSource = h.getSources()[0]
        firstSource.emitHeartbeat()

        // Watchdog reopens -> second source becomes active.
        h.scheduler.advance(by: 15.0)
        XCTAssertEqual(h.getSources().count, 2)

        // Stale events on firstSource must be completely ignored.
        firstSource.emitRefused()
        firstSource.emitUpdate(makePollResponseJSON(sessionStatus: "COMPLETED"))
        firstSource.emitServerError(#"{"error_code":"ERR"}"#)

        XCTAssertTrue(h.getResults().isEmpty)
        XCTAssertTrue(h.getFallbacks().isEmpty)
    }

    func testFallbackWorkerForwardsResultsAndStopsWhenStreamWorkerStops() {
        let h = makeHarness()
        h.worker.start()
        h.getSources()[0].emitRefused()

        let fallback = h.getFallbackWorkers()[0]
        XCTAssertTrue(fallback.isRunning)

        fallback.emit(.sessionComplete)
        XCTAssertEqual(h.getResults(), [.sessionComplete])

        h.worker.stop()
        XCTAssertEqual(fallback.stopCount, 1)
        XCTAssertFalse(fallback.isRunning)
        // Summary persists after stop for CHECKOUT_END telemetry.
        XCTAssertEqual(h.worker.summary, SessionUpdateSummary(mode: .streamFallbackPoll, fallbackReason: .streamRefused))
    }

    func testStopInsideOnFallbackPreventsStartingFallbackWorker() {
        let h = makeHarness(onFallbackHook: { _, worker in
            worker.stop()
        })
        h.worker.start()
        h.getSources()[0].emitRefused()

        XCTAssertEqual(h.getFallbacks(), [.streamRefused])
        XCTAssertTrue(h.getFallbackWorkers().isEmpty)
        XCTAssertFalse(h.worker.isRunning)
    }

    // MARK: - iOS App Lifecycle (Background / Foreground)

    func testBackgroundPausesWatchdogAndClosesStreamWithoutCountingDrop() {
        let h = makeHarness()
        h.worker.start()
        let firstSource = h.getSources()[0]
        firstSource.emitOpen()

        // 2 drops before backgrounding (one away from MAX_DROPS).
        firstSource.emitDrop()
        firstSource.emitDrop()

        h.notificationCenter.post(name: UIApplication.didEnterBackgroundNotification, object: nil)

        XCTAssertEqual(firstSource.closeCount, 1)
        XCTAssertEqual(h.scheduler.activeTimerCount, 0)
        XCTAssertTrue(h.getFallbacks().isEmpty)
        XCTAssertTrue(h.worker.isRunning)

        // Long time spent in background must NOT trigger no_heartbeat or reopen.
        h.scheduler.advance(by: 120)
        XCTAssertTrue(h.getFallbacks().isEmpty)
        XCTAssertEqual(h.getSources().count, 1)
    }

    func testForegroundReopensStreamCleanlyWithFreshWatchdog() {
        let h = makeHarness()
        h.worker.start()
        let firstSource = h.getSources()[0]
        firstSource.emitHeartbeat()

        h.notificationCenter.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(firstSource.closeCount, 1)

        h.scheduler.advance(by: 60)

        h.notificationCenter.post(name: UIApplication.willEnterForegroundNotification, object: nil)

        XCTAssertEqual(h.getSources().count, 2)
        XCTAssertEqual(h.getSources()[1].connectCount, 1)
        XCTAssertEqual(h.scheduler.activeTimerCount, 1)
        XCTAssertTrue(h.getFallbacks().isEmpty)

        // Fresh watchdog fires after 15s if reopened stream gets no heartbeat.
        h.scheduler.advance(by: 15.0)
        XCTAssertEqual(h.getFallbacks(), [.noHeartbeat])
    }

    func testForegroundDoesNotReopenWhenStoppedWhileBackgrounded() {
        let h = makeHarness()
        h.worker.start()

        h.notificationCenter.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        h.worker.stop()
        h.notificationCenter.post(name: UIApplication.willEnterForegroundNotification, object: nil)

        XCTAssertEqual(h.getSources().count, 1)
        XCTAssertFalse(h.worker.isRunning)
    }

    func testForegroundDoesNotReopenAfterFallback() {
        let h = makeHarness()
        h.worker.start()
        h.getSources()[0].emitRefused()
        XCTAssertEqual(h.getFallbackWorkers().count, 1)

        h.notificationCenter.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        h.notificationCenter.post(name: UIApplication.willEnterForegroundNotification, object: nil)

        XCTAssertEqual(h.getSources().count, 1)
        XCTAssertTrue(h.getFallbackWorkers()[0].isRunning)
    }

    func testForegroundDoesNotReopenAfterFinalEvent() {
        let h = makeHarness()
        h.worker.start()
        h.getSources()[0].emitFinal(makePollResponseJSON(sessionStatus: "COMPLETED"))
        XCTAssertEqual(h.getSources()[0].closeCount, 1)

        h.notificationCenter.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        h.notificationCenter.post(name: UIApplication.willEnterForegroundNotification, object: nil)

        XCTAssertEqual(h.getSources().count, 1)
        XCTAssertTrue(h.getFallbacks().isEmpty)
    }

    func testBackgroundAndForegroundIgnoredBeforeStart() {
        let h = makeHarness()

        h.notificationCenter.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        h.notificationCenter.post(name: UIApplication.willEnterForegroundNotification, object: nil)

        XCTAssertTrue(h.getSources().isEmpty)
        XCTAssertFalse(h.worker.isRunning)
    }

    func testDeallocationCleansUpWithoutRetainCycle() {
        let scheduler = FakeTimerScheduler()
        let notificationCenter = NotificationCenter()
        var capturedSource: FakeEventSource?
        weak var weakWorker: StreamWorker?

        do {
            let worker = StreamWorker(
                eventSourceFactory: {
                    let source = FakeEventSource()
                    capturedSource = source
                    return source
                },
                fallbackWorkerFactory: { FakeFallbackWorker(onResult: $0) },
                onResult: { _ in },
                timerScheduler: scheduler,
                notificationCenter: notificationCenter
            )
            weakWorker = worker
            worker.start()
            XCTAssertEqual(capturedSource?.closeCount, 0)
            XCTAssertEqual(scheduler.activeTimerCount, 1)
        }

        XCTAssertNil(weakWorker)
        XCTAssertEqual(capturedSource?.closeCount, 1)
        XCTAssertEqual(scheduler.activeTimerCount, 0)
    }

    // MARK: - resumeIfActive()

    func testResumeIfActiveReturnsTrueWithoutReopeningWhenStreamIsActive() {
        let h = makeHarness()
        XCTAssertFalse(h.worker.resumeIfActive())

        h.worker.start()
        XCTAssertTrue(h.worker.resumeIfActive())
        XCTAssertEqual(h.getSources().count, 1)
        XCTAssertEqual(h.getSources()[0].closeCount, 0)
        XCTAssertTrue(h.getFallbacks().isEmpty)
    }

    func testResumeIfActiveDelegatesToFallbackWorkerWhenFallenBack() {
        let h = makeHarness()
        h.worker.start()
        h.getSources()[0].emitRefused()

        let fallback = h.getFallbackWorkers()[0]
        XCTAssertEqual(fallback.resumeCount, 0)
        XCTAssertTrue(h.worker.resumeIfActive())
        XCTAssertEqual(fallback.resumeCount, 1)

        // If the fallback worker itself stopped, resumeIfActive returns false.
        fallback.stop()
        XCTAssertFalse(h.worker.resumeIfActive())
        XCTAssertEqual(fallback.resumeCount, 1)
    }

    func testResumeIfActiveReturnsFalseAfterFinalOrStop() {
        let finalHarness = makeHarness()
        finalHarness.worker.start()
        finalHarness.getSources()[0].emitFinal(makePollResponseJSON(sessionStatus: "COMPLETED"))
        XCTAssertFalse(finalHarness.worker.resumeIfActive())

        let stoppedHarness = makeHarness()
        stoppedHarness.worker.start()
        stoppedHarness.worker.stop()
        XCTAssertFalse(stoppedHarness.worker.resumeIfActive())
    }
}
