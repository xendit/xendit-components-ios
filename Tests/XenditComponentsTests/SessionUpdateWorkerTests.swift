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

        func start() {
            startCount += 1
            isRunning = true
        }

        func stop() {
            stopCount += 1
            isRunning = false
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

    private func makeWorker(experiments: [String: JSONValue]?) -> SessionUpdateWorker {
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
        XCTAssertEqual(response.experiments?["stream-session"], .bool(true))
        XCTAssertTrue(SessionUpdateWorkerFactory.isStreamingEnabled(experiments: response.experiments))
    }

    func testDecodeExperimentsStreamSessionFalse() throws {
        let response = try decodeSessionResponse(experimentsFragment: #"{"stream-session": false}"#)
        XCTAssertEqual(response.experiments?["stream-session"], .bool(false))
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
        XCTAssertEqual(empty.experiments, [:])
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

        XCTAssertEqual(response.experiments?["stream-session"], .bool(true))
        XCTAssertEqual(response.experiments?["variant"], .string("B"))
        XCTAssertEqual(response.experiments?["threshold"], .int(42))
        XCTAssertEqual(response.experiments?["ratio"], .double(0.75))
        XCTAssertEqual(response.experiments?["tags"], .array([.string("a"), .int(1), .bool(true), .null]))
        XCTAssertEqual(response.experiments?["nested"], .object(["enabled": .bool(false), "count": .int(3)]))
        XCTAssertEqual(response.experiments?["unset"], .null)
        XCTAssertTrue(SessionUpdateWorkerFactory.isStreamingEnabled(experiments: response.experiments))
    }

    func testNonBooleanExperimentValuesAreNotCoercedToTrue() throws {
        let nonBoolValues = ["1", "0", "\"true\"", "\"false\"", "null", "[]", "{}"]

        for raw in nonBoolValues {
            let response = try decodeSessionResponse(experimentsFragment: "{\"stream-session\": \(raw)}")
            XCTAssertNil(
                response.experiments?["stream-session"]?.boolValue,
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
        let worker = makeWorker(experiments: ["stream-session": .bool(true)])
        XCTAssertTrue(worker is StreamWorker)
        XCTAssertEqual(worker.summary, SessionUpdateSummary(mode: .stream))
    }

    func testFactoryCreatesPollWorkerForAllOtherExperimentValues() {
        let cases: [[String: JSONValue]?] = [
            nil,
            [:],
            ["stream-session": .bool(false)],
            ["stream-session": .string("true")],
            ["stream-session": .int(1)],
            ["stream-session": .double(1.0)],
            ["stream-session": .null],
            ["other-experiment": .bool(true)]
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

    // MARK: - SessionPoller Scheduling & Immediate First Delivery

    func testSessionPollerDeliversFirstResponseImmediatelyWithoutDelay() throws {
        let scheduler = FakeTimerScheduler()
        let poller = SessionPoller(delay: 5.0, timerScheduler: scheduler)
        let completedResponse = try decodePollResponse(sessionStatus: "COMPLETED")
        let subject = PassthroughSubject<PollResponse, APIClientError>()

        var requestCount = 0
        var results: [PollResult] = []

        poller.startPolling(
            pollPublisher: {
                requestCount += 1
                return subject.eraseToAnyPublisher()
            },
            onResult: { results.append($0) }
        )

        XCTAssertEqual(requestCount, 1)
        XCTAssertTrue(poller.isPolling)
        XCTAssertEqual(scheduler.activeTimerCount, 0)

        // Response arrives at t=0 and must be delivered immediately with no 5s delay.
        subject.send(completedResponse)
        subject.send(completion: .finished)

        XCTAssertEqual(results, [.sessionComplete])
        XCTAssertFalse(poller.isPolling)
        XCTAssertEqual(scheduler.activeTimerCount, 0)
        XCTAssertEqual(scheduler.now, 0)
    }

    func testSessionPollerAppliesDelayBetweenPollsAndCancelsOnStop() throws {
        let scheduler = FakeTimerScheduler()
        let poller = SessionPoller(delay: 5.0, timerScheduler: scheduler)
        let activeResponse = try decodePollResponse(sessionStatus: "ACTIVE")
        let completedResponse = try decodePollResponse(sessionStatus: "COMPLETED")

        var subjects: [PassthroughSubject<PollResponse, APIClientError>] = []
        var results: [PollResult] = []

        poller.startPolling(
            pollPublisher: {
                let subject = PassthroughSubject<PollResponse, APIClientError>()
                subjects.append(subject)
                return subject.eraseToAnyPublisher()
            },
            onResult: { results.append($0) }
        )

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
        XCTAssertFalse(poller.isPolling)
        XCTAssertEqual(scheduler.activeTimerCount, 0)

        // Stopping during an inter-poll wait must cancel the scheduled next poll.
        subjects.removeAll()
        results.removeAll()
        poller.startPolling(
            pollPublisher: {
                let subject = PassthroughSubject<PollResponse, APIClientError>()
                subjects.append(subject)
                return subject.eraseToAnyPublisher()
            },
            onResult: { results.append($0) }
        )
        subjects[0].send(activeResponse)
        subjects[0].send(completion: .finished)
        XCTAssertEqual(scheduler.activeTimerCount, 1)

        poller.stopPolling()
        XCTAssertFalse(poller.isPolling)
        XCTAssertEqual(scheduler.activeTimerCount, 0)

        scheduler.advance(by: 10.0)
        XCTAssertEqual(subjects.count, 1)
    }

    func testSessionPollerResumeCancelsDelayAndPollsImmediately() throws {
        let scheduler = FakeTimerScheduler()
        let poller = SessionPoller(delay: 5.0, timerScheduler: scheduler)
        let activeResponse = try decodePollResponse(sessionStatus: "ACTIVE")
        let completedResponse = try decodePollResponse(sessionStatus: "COMPLETED")

        var subjects: [PassthroughSubject<PollResponse, APIClientError>] = []
        var results: [PollResult] = []

        poller.startPolling(
            pollPublisher: {
                let subject = PassthroughSubject<PollResponse, APIClientError>()
                subjects.append(subject)
                return subject.eraseToAnyPublisher()
            },
            onResult: { results.append($0) }
        )

        subjects[0].send(activeResponse)
        subjects[0].send(completion: .finished)
        XCTAssertEqual(scheduler.activeTimerCount, 1)

        // Simulate PollWorker.restart() (stop + resume) during inter-poll delay.
        poller.stopPolling()
        poller.resumePolling()

        XCTAssertEqual(subjects.count, 2)
        XCTAssertEqual(scheduler.activeTimerCount, 0)

        subjects[1].send(completedResponse)
        subjects[1].send(completion: .finished)
        XCTAssertEqual(results, [.continuePolling, .sessionComplete])
    }

    func testSessionPollerDeliversFailureImmediatelyWithoutDelay() {
        let scheduler = FakeTimerScheduler()
        let poller = SessionPoller(delay: 5.0, timerScheduler: scheduler)
        var results: [PollResult] = []

        poller.startPolling(
            pollPublisher: {
                Fail(error: APIClientError(.noInternet)).eraseToAnyPublisher()
            },
            onResult: { results.append($0) }
        )

        XCTAssertEqual(results.count, 1)
        if case .pollFailed = results[0] {
            // Expected
        } else {
            XCTFail("Expected .pollFailed, got \(results[0])")
        }
        XCTAssertFalse(poller.isPolling)
        XCTAssertEqual(scheduler.activeTimerCount, 0)
    }

    func testSessionPollerStopInsideContinuePollingPreventsNextPoll() throws {
        let scheduler = FakeTimerScheduler()
        let poller = SessionPoller(delay: 5.0, timerScheduler: scheduler)
        let activeResponse = try decodePollResponse(sessionStatus: "ACTIVE")
        var requestCount = 0

        poller.startPolling(
            pollPublisher: {
                requestCount += 1
                return Just(activeResponse)
                    .setFailureType(to: APIClientError.self)
                    .eraseToAnyPublisher()
            },
            onResult: { result in
                if case .continuePolling = result {
                    poller.stopPolling()
                }
            }
        )

        XCTAssertEqual(requestCount, 1)
        XCTAssertFalse(poller.isPolling)
        XCTAssertEqual(scheduler.activeTimerCount, 0)
        scheduler.advance(by: 10.0)
        XCTAssertEqual(requestCount, 1)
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

        XCTAssertTrue(sdk.isSessionUpdateRunning)

        sdk.stopSessionUpdates()

        XCTAssertEqual(spy.stopCount, 1)
        XCTAssertFalse(sdk.isSessionUpdateRunning)
        XCTAssertNil(sdk.sessionUpdateWorker)
    }
}
