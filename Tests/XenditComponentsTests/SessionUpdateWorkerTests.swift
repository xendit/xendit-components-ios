//
//  SessionUpdateWorkerTests.swift
//  XenditComponentsTests
//

import Combine
import XCTest
@testable import XenditComponents

final class SessionUpdateWorkerTests: XCTestCase {

    // MARK: - Test Doubles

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

    private final class SpySessionUpdateWorker: SessionUpdateWorker {
        var isRunning = false
        var summary: SessionUpdateSummary { SessionUpdateSummary(mode: .stream) }
        private(set) var startCount = 0
        private(set) var stopCount = 0
        private(set) var resumeCount = 0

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
    }

    private func decodePollResponse(sessionStatus: String) throws -> PollResponse {
        let json = """
        {
          "session": {
            "payment_session_id": "ps-123",
            "created": "2026-04-04T12:00:00.000Z",
            "updated": "2026-04-04T12:00:00.000Z",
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
          }
        }
        """
        return try XCTUnwrap(PollResponse.decode(from: Data(json.utf8)))
    }

    // MARK: - Fixtures

    private func decodeSessionResponse(experimentsFragment: String?) throws -> SessionResponse.Response {
        let experimentsLine = experimentsFragment.map { ", \"experiments\": \($0)" } ?? ""
        let json = """
        {
          "session": {
            "payment_session_id": "ps-123",
            "created": "2026-04-04T12:00:00.000Z",
            "updated": "2026-04-04T12:00:00.000Z",
            "status": "ACTIVE",
            "reference_id": "ref-1",
            "currency": "IDR",
            "amount": 10000,
            "country": "ID",
            "expires_at": "2026-04-05T12:00:00.000Z",
            "session_type": "PAY",
            "mode": "COMPONENTS",
            "locale": "en",
            "components_configuration": { "origins": [] }
          }\(experimentsLine)
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .formatted(APIClient.dateTimeFormatter)
        return try decoder.decode(SessionResponse.Response.self, from: Data(json.utf8))
    }

    private func makeWorker(experiments: SessionResponse.Experiments?) -> SessionUpdateWorker {
        SessionUpdateWorkerFactory.create(
            experiments: experiments,
            checkoutAPI: CheckoutAPI(),
            baseURL: URL(string: "https://checkout-ui-gateway.xendit.co")!,
            sessionAuthKey: "ps-auth-1",
            tokenRequestId: nil,
            onResult: { _ in }
        )
    }

    // MARK: - SessionResponse.Response `experiments` Decoding

    func testDecodeExperimentsStreamSessionTrue() throws {
        let response = try decodeSessionResponse(experimentsFragment: #"{"stream-session": true}"#)
        XCTAssertEqual(response.experiments, SessionResponse.Experiments(streamSession: true))
        XCTAssertEqual(response.experiments?.streamSession, true)
        XCTAssertTrue(SessionUpdateWorkerFactory.isStreamingEnabled(experiments: response.experiments))
    }

    func testDecodeExperimentsStreamSessionFalse() throws {
        let response = try decodeSessionResponse(experimentsFragment: #"{"stream-session": false}"#)
        XCTAssertEqual(response.experiments, SessionResponse.Experiments(streamSession: false))
        XCTAssertEqual(response.experiments?.streamSession, false)
        XCTAssertFalse(SessionUpdateWorkerFactory.isStreamingEnabled(experiments: response.experiments))
    }

    func testDecodeExperimentsMissingOrNullOrEmpty() throws {
        let missing = try decodeSessionResponse(experimentsFragment: nil)
        XCTAssertNil(missing.experiments)
        XCTAssertFalse(SessionUpdateWorkerFactory.isStreamingEnabled(experiments: missing.experiments))

        let nullValue = try decodeSessionResponse(experimentsFragment: "null")
        XCTAssertNil(nullValue.experiments)
        XCTAssertFalse(SessionUpdateWorkerFactory.isStreamingEnabled(experiments: nullValue.experiments))

        let empty = try decodeSessionResponse(experimentsFragment: "{}")
        XCTAssertEqual(empty.experiments, SessionResponse.Experiments(streamSession: nil))
        XCTAssertNil(empty.experiments?.streamSession)
        XCTAssertFalse(SessionUpdateWorkerFactory.isStreamingEnabled(experiments: empty.experiments))
    }

    func testDecodeExperimentsHeterogeneousTypesDoesNotFail() throws {
        let fragment = """
        {
          "stream-session": true,
          "variant": "B",
          "threshold": 42,
          "ratio": 0.75,
          "tags": ["a", 1, true, null],
          "nested": { "enabled": false, "count": 3 },
          "unset": null
        }
        """
        let response = try decodeSessionResponse(experimentsFragment: fragment)

        XCTAssertEqual(response.experiments, SessionResponse.Experiments(streamSession: true))
        XCTAssertTrue(SessionUpdateWorkerFactory.isStreamingEnabled(experiments: response.experiments))
    }

    func testNonBooleanExperimentValuesAreNotCoercedToTrue() throws {
        let nonBoolValues = ["1", "0", "\"true\"", "\"false\"", "null", "[]", "{}"]

        for raw in nonBoolValues {
            let response = try decodeSessionResponse(experimentsFragment: "{\"stream-session\": \(raw)}")
            XCTAssertNil(
                response.experiments?.streamSession,
                "Expected \(raw) not to decode as Bool"
            )
            XCTAssertFalse(
                SessionUpdateWorkerFactory.isStreamingEnabled(experiments: response.experiments),
                "Expected streaming to be disabled for \(raw)"
            )
        }
    }

    // MARK: - Factory Experiment Gating

    func testFactoryCreatesStreamWorkerOnlyWhenExperimentIsBoolTrue() {
        let worker = makeWorker(experiments: SessionResponse.Experiments(streamSession: true))
        XCTAssertTrue(worker is StreamWorker)
        XCTAssertEqual(worker.summary, SessionUpdateSummary(mode: .stream))
    }

    func testFactoryCreatesPollWorkerForAllOtherExperimentValues() {
        let cases: [SessionResponse.Experiments?] = [
            nil,
            SessionResponse.Experiments(),
            SessionResponse.Experiments(streamSession: nil),
            SessionResponse.Experiments(streamSession: false)
        ]

        for experiments in cases {
            let worker = makeWorker(experiments: experiments)
            XCTAssertTrue(worker is PollWorker, "Expected PollWorker for experiments: \(String(describing: experiments))")
            XCTAssertEqual(worker.summary, SessionUpdateSummary(mode: .poll))
        }
    }

    // MARK: - Telemetry CHECKOUT_END Metadata

    @MainActor
    func testTelemetryEndWithoutSessionUpdateOmitsStreamMetadata() {
        let telemetry = SessionTelemetry()
        telemetry.append(TelemetryEvents.end(success: true, status: "succeeded"))

        let dict = telemetry.queue.first?.toDictionary()
        let metadata = dict?["metadata"] as? [String: Any]
        XCTAssertEqual(dict?["stage"] as? String, "CHECKOUT_END")
        XCTAssertEqual(dict?["success"] as? Bool, true)
        XCTAssertEqual(metadata?["status"] as? String, "succeeded")
        XCTAssertNil(metadata?["session_update"])
        XCTAssertNil(metadata?["stream_fallback_reason"])
    }

    @MainActor
    func testTelemetryEndWithPollMode() {
        let telemetry = SessionTelemetry()
        telemetry.append(TelemetryEvents.end(
            success: true,
            status: "succeeded",
            sessionUpdate: SessionUpdateSummary(mode: .poll)
        ))

        let metadata = telemetry.queue.first?.toDictionary()["metadata"] as? [String: Any]
        XCTAssertEqual(metadata?["status"] as? String, "succeeded")
        XCTAssertEqual(metadata?["session_update"] as? String, "poll")
        XCTAssertNil(metadata?["stream_fallback_reason"])
    }

    @MainActor
    func testTelemetryEndWithStreamMode() {
        let telemetry = SessionTelemetry()
        telemetry.append(TelemetryEvents.end(
            success: false,
            status: "expired",
            sessionUpdate: SessionUpdateSummary(mode: .stream)
        ))

        let metadata = telemetry.queue.first?.toDictionary()["metadata"] as? [String: Any]
        XCTAssertEqual(metadata?["status"] as? String, "expired")
        XCTAssertEqual(metadata?["session_update"] as? String, "stream")
        XCTAssertNil(metadata?["stream_fallback_reason"])
    }

    @MainActor
    func testTelemetryEndWithStreamFallbackPollIncludesReasonForAllReasons() {
        let expectedRawValues: [(StreamFallbackReason, String)] = [
            (.invalidMessage, "invalid_message"),
            (.serverError, "server_error"),
            (.streamRefused, "stream_refused"),
            (.tooManyDrops, "too_many_drops"),
            (.noHeartbeat, "no_heartbeat")
        ]
        XCTAssertEqual(StreamFallbackReason.allCases.count, expectedRawValues.count)

        for (reason, expectedRaw) in expectedRawValues {
            let telemetry = SessionTelemetry()
            telemetry.append(TelemetryEvents.end(
                success: true,
                status: "succeeded",
                sessionUpdate: SessionUpdateSummary(mode: .streamFallbackPoll, fallbackReason: reason)
            ))

            let metadata = telemetry.queue.first?.toDictionary()["metadata"] as? [String: Any]
            XCTAssertEqual(metadata?["status"] as? String, "succeeded")
            XCTAssertEqual(metadata?["session_update"] as? String, "stream_fallback_poll")
            XCTAssertEqual(metadata?["stream_fallback_reason"] as? String, expectedRaw)
        }
    }

    // MARK: - PollWorker Scheduling, Lifecycle & Immediate First Delivery

    func testPollWorkerDeliversFirstResponseImmediatelyWithoutDelay() throws {
        let scheduler = FakeTimerScheduler()
        let completedResponse = try decodePollResponse(sessionStatus: "COMPLETED")
        let subject = PassthroughSubject<PollResponse, APIClientError>()

        var requestCount = 0
        var results: [PollResult] = []

        let worker = PollWorker(
            pollPublisher: {
                requestCount += 1
                return subject.eraseToAnyPublisher()
            },
            delay: 5.0,
            timerScheduler: scheduler,
            onResult: { results.append($0) }
        )

        XCTAssertFalse(worker.isRunning)
        XCTAssertEqual(worker.summary, SessionUpdateSummary(mode: .poll))

        worker.start()

        XCTAssertEqual(requestCount, 1)
        XCTAssertTrue(worker.isRunning)
        XCTAssertEqual(scheduler.activeTimerCount, 0)

        // Response arrives at t=0 and must be delivered immediately with no 5s delay.
        subject.send(completedResponse)
        subject.send(completion: .finished)

        XCTAssertEqual(results, [.sessionComplete])
        XCTAssertFalse(worker.isRunning)
        XCTAssertEqual(scheduler.activeTimerCount, 0)
        XCTAssertEqual(scheduler.now, 0)
    }

    func testPollWorkerAppliesDelayBetweenPollsAndCancelsOnStop() throws {
        let scheduler = FakeTimerScheduler()
        let activeResponse = try decodePollResponse(sessionStatus: "ACTIVE")
        let completedResponse = try decodePollResponse(sessionStatus: "COMPLETED")

        var subjects: [PassthroughSubject<PollResponse, APIClientError>] = []
        var results: [PollResult] = []

        let worker = PollWorker(
            pollPublisher: {
                let subject = PassthroughSubject<PollResponse, APIClientError>()
                subjects.append(subject)
                return subject.eraseToAnyPublisher()
            },
            delay: 5.0,
            timerScheduler: scheduler,
            onResult: { results.append($0) }
        )

        worker.start()
        XCTAssertEqual(subjects.count, 1)

        // First response delivers immediately, then schedules next poll 5s later.
        subjects[0].send(activeResponse)
        subjects[0].send(completion: .finished)

        XCTAssertEqual(results, [.continuePolling])
        XCTAssertEqual(subjects.count, 1)
        XCTAssertEqual(scheduler.activeTimerCount, 1)

        // Just before 5s: second poll has not been dispatched yet.
        scheduler.advance(by: 4.9)
        XCTAssertEqual(subjects.count, 1)

        // At 5s: second poll is dispatched.
        scheduler.advance(by: 0.1)
        XCTAssertEqual(subjects.count, 2)
        XCTAssertEqual(scheduler.activeTimerCount, 0)

        // Second response completes immediately without another 5s wait.
        subjects[1].send(completedResponse)
        subjects[1].send(completion: .finished)

        XCTAssertEqual(results, [.continuePolling, .sessionComplete])
        XCTAssertFalse(worker.isRunning)
        XCTAssertEqual(scheduler.activeTimerCount, 0)

        // Stopping during an inter-poll wait must cancel the scheduled next poll.
        subjects.removeAll()
        results.removeAll()
        let secondWorker = PollWorker(
            pollPublisher: {
                let subject = PassthroughSubject<PollResponse, APIClientError>()
                subjects.append(subject)
                return subject.eraseToAnyPublisher()
            },
            delay: 5.0,
            timerScheduler: scheduler,
            onResult: { results.append($0) }
        )
        secondWorker.start()
        subjects[0].send(activeResponse)
        subjects[0].send(completion: .finished)
        XCTAssertEqual(scheduler.activeTimerCount, 1)

        secondWorker.stop()
        XCTAssertFalse(secondWorker.isRunning)
        XCTAssertEqual(scheduler.activeTimerCount, 0)

        scheduler.advance(by: 10.0)
        XCTAssertEqual(subjects.count, 1)
    }

    func testPollWorkerResumeIfActiveCancelsDelayAndPollsImmediately() throws {
        let scheduler = FakeTimerScheduler()
        let activeResponse = try decodePollResponse(sessionStatus: "ACTIVE")
        let completedResponse = try decodePollResponse(sessionStatus: "COMPLETED")

        var subjects: [PassthroughSubject<PollResponse, APIClientError>] = []
        var results: [PollResult] = []

        let worker = PollWorker(
            pollPublisher: {
                let subject = PassthroughSubject<PollResponse, APIClientError>()
                subjects.append(subject)
                return subject.eraseToAnyPublisher()
            },
            delay: 5.0,
            timerScheduler: scheduler,
            onResult: { results.append($0) }
        )

        // Unstarted worker is not active.
        XCTAssertFalse(worker.resumeIfActive())
        XCTAssertEqual(subjects.count, 0)

        worker.start()
        subjects[0].send(activeResponse)
        subjects[0].send(completion: .finished)
        XCTAssertEqual(scheduler.activeTimerCount, 1)

        // Resuming during inter-poll delay cancels timer and polls immediately.
        XCTAssertTrue(worker.resumeIfActive())

        XCTAssertEqual(subjects.count, 2)
        XCTAssertEqual(scheduler.activeTimerCount, 0)

        subjects[1].send(completedResponse)
        subjects[1].send(completion: .finished)
        XCTAssertEqual(results, [.continuePolling, .sessionComplete])
        XCTAssertFalse(worker.isRunning)
        XCTAssertFalse(worker.resumeIfActive())
    }

    func testPollWorkerResumeIfActiveCancelsInFlightPollAndIgnoresStaleResponse() throws {
        let scheduler = FakeTimerScheduler()
        let activeResponse = try decodePollResponse(sessionStatus: "ACTIVE")
        let completedResponse = try decodePollResponse(sessionStatus: "COMPLETED")

        var subjects: [PassthroughSubject<PollResponse, APIClientError>] = []
        var results: [PollResult] = []

        let worker = PollWorker(
            pollPublisher: {
                let subject = PassthroughSubject<PollResponse, APIClientError>()
                subjects.append(subject)
                return subject.eraseToAnyPublisher()
            },
            delay: 5.0,
            timerScheduler: scheduler,
            onResult: { results.append($0) }
        )

        worker.start()
        XCTAssertEqual(subjects.count, 1)

        XCTAssertTrue(worker.resumeIfActive())
        XCTAssertEqual(subjects.count, 2)

        // Late emission from superseded first request must be ignored.
        subjects[0].send(activeResponse)
        subjects[0].send(completion: .finished)
        XCTAssertTrue(results.isEmpty)

        subjects[1].send(completedResponse)
        subjects[1].send(completion: .finished)
        XCTAssertEqual(results, [.sessionComplete])
        XCTAssertFalse(worker.isRunning)
    }

    func testPollWorkerStartIsIdempotentAndDoesNotRestartAfterStop() {
        let scheduler = FakeTimerScheduler()
        var requestCount = 0

        let worker = PollWorker(
            pollPublisher: {
                requestCount += 1
                return Empty(completeImmediately: false).eraseToAnyPublisher()
            },
            delay: 5.0,
            timerScheduler: scheduler,
            onResult: { _ in }
        )

        worker.start()
        worker.start()
        XCTAssertEqual(requestCount, 1)

        worker.stop()
        XCTAssertFalse(worker.isRunning)

        worker.start()
        XCTAssertEqual(requestCount, 1)
        XCTAssertFalse(worker.isRunning)
        XCTAssertFalse(worker.resumeIfActive())
    }

    func testPollWorkerDeliversFailureImmediatelyWithoutDelay() {
        let scheduler = FakeTimerScheduler()
        var results: [PollResult] = []

        let worker = PollWorker(
            pollPublisher: {
                Fail(error: APIClientError(.noInternet)).eraseToAnyPublisher()
            },
            delay: 5.0,
            timerScheduler: scheduler,
            onResult: { results.append($0) }
        )

        worker.start()

        XCTAssertEqual(results.count, 1)
        if case .pollFailed = results[0] {
            // Expected
        } else {
            XCTFail("Expected .pollFailed, got \(results[0])")
        }
        XCTAssertFalse(worker.isRunning)
        XCTAssertEqual(scheduler.activeTimerCount, 0)
    }

    func testPollWorkerStopInsideContinuePollingPreventsNextPoll() throws {
        let scheduler = FakeTimerScheduler()
        let activeResponse = try decodePollResponse(sessionStatus: "ACTIVE")
        var requestCount = 0
        var workerRef: PollWorker?

        let worker = PollWorker(
            pollPublisher: {
                requestCount += 1
                return Just(activeResponse)
                    .setFailureType(to: APIClientError.self)
                    .eraseToAnyPublisher()
            },
            delay: 5.0,
            timerScheduler: scheduler,
            onResult: { result in
                if case .continuePolling = result {
                    workerRef?.stop()
                }
            }
        )
        workerRef = worker

        worker.start()

        XCTAssertEqual(requestCount, 1)
        XCTAssertFalse(worker.isRunning)
        XCTAssertEqual(scheduler.activeTimerCount, 0)
        scheduler.advance(by: 10.0)
        XCTAssertEqual(requestCount, 1)
    }

    func testPollWorkerDeallocationCancelsPendingTimerWithoutRetainCycle() throws {
        let scheduler = FakeTimerScheduler()
        let activeResponse = try decodePollResponse(sessionStatus: "ACTIVE")
        weak var weakWorker: PollWorker?

        do {
            let worker = PollWorker(
                pollPublisher: {
                    Just(activeResponse)
                        .setFailureType(to: APIClientError.self)
                        .eraseToAnyPublisher()
                },
                delay: 5.0,
                timerScheduler: scheduler,
                onResult: { _ in }
            )
            weakWorker = worker
            worker.start()
            XCTAssertEqual(scheduler.activeTimerCount, 1)
        }

        XCTAssertNil(weakWorker)
        XCTAssertEqual(scheduler.activeTimerCount, 0)
    }

    // MARK: - PollResponse Date Decoding

    func testPollResponseDecodeRejectsInvalidDateString() {
        let json = """
        {
          "session": {
            "payment_session_id": "ps-123",
            "created": "not-a-date",
            "updated": "2026-04-04T12:00:00.000Z",
            "status": "ACTIVE",
            "reference_id": "ref-1",
            "currency": "IDR",
            "amount": 10000,
            "country": "ID",
            "expires_at": "2026-04-05T12:00:00.000Z",
            "session_type": "PAY",
            "mode": "COMPONENTS",
            "locale": "en",
            "components_configuration": { "origins": [] }
          }
        }
        """
        XCTAssertNil(PollResponse.decode(from: Data(json.utf8)))
    }

    // MARK: - XenditComponents Submission / Action Telemetry Guards

    @MainActor
    func testHandlePollResultContinuePollingDoesNotEndActionOrCloseActionScope() {
        let sdk = XenditComponents(componentsSdkKey: "test-key")
        let telemetry = SessionTelemetry()
        sdk.telemetry = telemetry

        let actionScope = telemetry.appendAndPushScope(TelemetryEvents.actionBegin(success: true))
        sdk.actionTelemetryScope = actionScope

        var receivedEvents: [String] = []
        sdk.addEventListener { event in
            switch event {
            case .actionEnd:
                receivedEvents.append("actionEnd")
            case .sessionComplete:
                receivedEvents.append("sessionComplete")
            default:
                receivedEvents.append("other")
            }
        }

        // Non-terminal update must not close action scope, emit CHECKOUT_ACTION_CLOSE, or dispatch .actionEnd.
        sdk.handlePollResult(.continuePolling)

        XCTAssertTrue(sdk.actionTelemetryScope === actionScope)
        XCTAssertTrue(telemetry.scope === actionScope)
        XCTAssertEqual(telemetry.queue.map(\.stage), ["CHECKOUT_ACTION_BEGIN"])
        XCTAssertTrue(receivedEvents.isEmpty)

        // Terminal result subsequently closes action scope and dispatches .actionEnd + .sessionComplete.
        sdk.handlePollResult(.sessionComplete)

        XCTAssertNil(sdk.actionTelemetryScope)
        XCTAssertFalse(telemetry.scope === actionScope)
        XCTAssertEqual(telemetry.queue.map(\.stage), ["CHECKOUT_ACTION_BEGIN", "CHECKOUT_ACTION_CLOSE", "CHECKOUT_END"])
        XCTAssertEqual(receivedEvents, ["actionEnd", "sessionComplete"])
    }

    @MainActor
    func testStopSessionUpdatesStopsAndClearsActiveWorker() {
        let sdk = XenditComponents(componentsSdkKey: "test-key")
        let spy = SpySessionUpdateWorker()
        spy.start()
        sdk.sessionUpdateWorker = spy

        XCTAssertTrue(spy.isRunning)

        sdk.stopSessionUpdates()

        XCTAssertEqual(spy.stopCount, 1)
        XCTAssertFalse(spy.isRunning)
        XCTAssertNil(sdk.sessionUpdateWorker)
    }

    @MainActor
    func testResumeSessionUpdatesDelegatesToActiveWorkerWithoutReplacingIt() {
        let sdk = XenditComponents(componentsSdkKey: "test-key")
        let spy = SpySessionUpdateWorker()
        spy.start()
        sdk.sessionUpdateWorker = spy

        sdk.resumeSessionUpdates()

        XCTAssertEqual(spy.resumeCount, 1)
        XCTAssertEqual(spy.stopCount, 0)
        XCTAssertTrue(sdk.sessionUpdateWorker === spy)
    }

    @MainActor
    func testResumeSessionUpdatesRecreatesWorkerWhenCurrentWorkerIsInactive() {
        let sdk = XenditComponents(componentsSdkKey: "test-key")
        let spy = SpySessionUpdateWorker() // not running -> resumeIfActive() returns false
        sdk.sessionUpdateWorker = spy
        sdk.lastSessionUpdateContext = SessionUpdateContext(
            parsedKey: ParsedSdkKey(
                sessionAuthKey: "ps-auth-1",
                hostId: "sd",
                publicKey: "xnd_public_development_test",
                signature: "sig-1"
            ),
            tokenRequestId: nil,
            onResult: { _ in }
        )

        sdk.resumeSessionUpdates()
        defer { sdk.stopSessionUpdates() }

        XCTAssertEqual(spy.resumeCount, 0)
        XCTAssertEqual(spy.stopCount, 1)
        XCTAssertFalse(sdk.sessionUpdateWorker === spy)
        XCTAssertTrue(sdk.sessionUpdateWorker is PollWorker)
    }
}
