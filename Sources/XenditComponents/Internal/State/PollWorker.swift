//
//  PollWorker.swift
//  XenditComponents
//

import Combine
import Foundation

// MARK: - Polling Result

enum PollResult: Equatable {
    case sessionComplete
    case sessionExpired
    case sessionCanceled
    case paymentRequestCreated(id: String)
    case paymentRequestFailed(id: String, failureCode: PaymentRequestResponse.PaymentRequestFailureCode?)
    case paymentTokenCreated(id: String)
    case paymentTokenFailed(id: String, failureCode: PaymentTokenResponse.PaymentTokenFailureCode?)
    case requiresAction
    case pollFailed(errorCode: String, message: String)
    case continuePolling
}

// MARK: - Poll Worker

final class PollWorker: SessionUpdateWorker {
    typealias PollPublisherFactory = () -> AnyPublisher<PollResponse, APIClientError>

    static let defaultDelay: TimeInterval = 5.0

    private let pollPublisher: PollPublisherFactory
    private let delay: TimeInterval
    private let timerScheduler: StreamTimerScheduler
    private let onResult: (PollResult) -> Void

    private var activeCancellable: AnyCancellable?
    private var nextPollToken: StreamTimerToken?
    private var pollGeneration: UInt64 = 0
    private(set) var started = false
    private(set) var stopped = false

    var isRunning: Bool {
        started && !stopped
    }

    var summary: SessionUpdateSummary {
        SessionUpdateSummary(mode: .poll)
    }

    convenience init(
        checkoutAPI: CheckoutAPI,
        sessionAuthKey: String,
        tokenRequestId: String?,
        delay: TimeInterval = PollWorker.defaultDelay,
        timerScheduler: StreamTimerScheduler = DispatchQueueTimerScheduler(queue: .main),
        onResult: @escaping (PollResult) -> Void
    ) {
        self.init(
            pollPublisher: {
                checkoutAPI.pollSession(sessionAuthKey: sessionAuthKey, tokenRequestId: tokenRequestId)
            },
            delay: delay,
            timerScheduler: timerScheduler,
            onResult: onResult
        )
    }

    init(
        pollPublisher: @escaping PollPublisherFactory,
        delay: TimeInterval = PollWorker.defaultDelay,
        timerScheduler: StreamTimerScheduler = DispatchQueueTimerScheduler(queue: .main),
        onResult: @escaping (PollResult) -> Void
    ) {
        self.pollPublisher = pollPublisher
        self.delay = delay
        self.timerScheduler = timerScheduler
        self.onResult = onResult
    }

    deinit {
        stop()
    }

    func start() {
        guard !stopped, !started else { return }
        started = true
        poll()
    }

    func stop() {
        started = false
        stopped = true
        cancelInFlight()
    }

    func resumeIfActive() -> Bool {
        guard isRunning else { return false }
        poll()
        return true
    }

    private func cancelInFlight() {
        pollGeneration &+= 1
        activeCancellable?.cancel()
        activeCancellable = nil
        nextPollToken?.cancel()
        nextPollToken = nil
    }

    private func poll() {
        cancelInFlight()
        let expectedGeneration = pollGeneration

        let cancellable = pollPublisher()
            .sink(receiveCompletion: { [weak self] completion in
                guard let self,
                      self.isRunning,
                      self.pollGeneration == expectedGeneration else { return }
                if case .failure(let error) = completion {
                    let errorCode = error.errorCode
                    let message = error.backendError?.message ?? "An unexpected error occurred"
                    self.stop()
                    self.onResult(.pollFailed(errorCode: errorCode, message: message))
                }
            }, receiveValue: { [weak self] response in
                guard let self,
                      self.isRunning,
                      self.pollGeneration == expectedGeneration else { return }
                let result = Self.interpretPollResponse(response)
                switch result {
                case .continuePolling:
                    self.onResult(result)
                    guard self.isRunning, self.pollGeneration == expectedGeneration else { return }
                    self.scheduleNextPoll(generation: expectedGeneration)
                default:
                    self.stop()
                    self.onResult(result)
                }
            })

        if isRunning && pollGeneration == expectedGeneration {
            activeCancellable = cancellable
        } else {
            cancellable.cancel()
        }
    }

    private func scheduleNextPoll(generation expectedGeneration: UInt64) {
        nextPollToken?.cancel()
        nextPollToken = timerScheduler.schedule(after: delay) { [weak self] in
            guard let self,
                  self.isRunning,
                  self.pollGeneration == expectedGeneration else { return }
            self.poll()
        }
    }

    static func interpretPollResponse(_ response: PollResponse) -> PollResult {
        switch response.session.status {
        case .completed:
            return .sessionComplete
        case .expired:
            return .sessionExpired
        case .canceled:
            return .sessionCanceled
        case .active, .pending, .unknown:
            break
        }

        if let pt = response.paymentToken {
            switch pt.status {
            case .active:
                return .paymentTokenCreated(id: pt.paymentTokenId)
            case .failed, .canceled, .expired:
                return .paymentTokenFailed(id: pt.paymentTokenId, failureCode: pt.failureCode)
            case .unknown:
                return .requiresAction
            case .requiresAction, .pending:
                break
            }
        }

        if let pr = response.paymentRequest {
            switch pr.status {
            case .succeeded, .authorized, .acceptingPayments:
                return .paymentRequestCreated(id: pr.paymentRequestId)
            case .failed, .canceled, .expired:
                return .paymentRequestFailed(id: pr.paymentRequestId, failureCode: pr.failureCode)
            case .unknown:
                return .requiresAction
            case .requiresAction, .pending:
                break
            }
        }

        return .continuePolling
    }
}
