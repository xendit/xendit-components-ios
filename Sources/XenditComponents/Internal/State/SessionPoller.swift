//
//  SessionPoller.swift
//  XenditComponents
//
//  Created by Ahmad X on 03/05/2026.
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

// MARK: - Session Poller

final class SessionPoller {
    typealias PollPublisherFactory = () -> AnyPublisher<PollResponse, APIClientError>

    static let defaultDelay: TimeInterval = 5.0

    private var activeCancellable: AnyCancellable?
    private var nextPollToken: StreamTimerToken?
    private var pollGeneration: UInt64 = 0
    private let delay: TimeInterval
    private let timerScheduler: StreamTimerScheduler
    private(set) var isPolling = false

    private var lastPollPublisher: PollPublisherFactory?
    private var lastOnResult: ((PollResult) -> Void)?

    init(
        delay: TimeInterval = SessionPoller.defaultDelay,
        timerScheduler: StreamTimerScheduler = DispatchQueueTimerScheduler(queue: .main)
    ) {
        self.delay = delay
        self.timerScheduler = timerScheduler
    }

    deinit {
        stopPolling()
    }

    func startPolling(
        checkoutAPI: CheckoutAPI,
        sessionAuthKey: String,
        tokenRequestId: String?,
        onResult: @escaping (PollResult) -> Void
    ) {
        startPolling(
            pollPublisher: {
                checkoutAPI.pollSession(sessionAuthKey: sessionAuthKey, tokenRequestId: tokenRequestId)
            },
            onResult: onResult
        )
    }

    func startPolling(
        pollPublisher: @escaping PollPublisherFactory,
        onResult: @escaping (PollResult) -> Void
    ) {
        stopPolling()
        lastPollPublisher = pollPublisher
        lastOnResult = onResult
        isPolling = true

        poll(pollPublisher: pollPublisher, onResult: onResult)
    }

    func stopPolling() {
        pollGeneration &+= 1
        activeCancellable?.cancel()
        activeCancellable = nil
        nextPollToken?.cancel()
        nextPollToken = nil
        isPolling = false
    }

    func resumePolling() {
        guard !isPolling,
              let pollPublisher = lastPollPublisher,
              let onResult = lastOnResult else { return }
        isPolling = true
        poll(pollPublisher: pollPublisher, onResult: onResult)
    }

    private func poll(
        pollPublisher: @escaping PollPublisherFactory,
        onResult: @escaping (PollResult) -> Void
    ) {
        activeCancellable?.cancel()
        activeCancellable = nil
        nextPollToken?.cancel()
        nextPollToken = nil
        pollGeneration &+= 1
        let expectedGeneration = pollGeneration

        let cancellable = pollPublisher()
            .sink(receiveCompletion: { [weak self] completion in
                guard let self,
                      self.isPolling,
                      self.pollGeneration == expectedGeneration else { return }
                if case .failure(let error) = completion {
                    let errorCode = error.errorCode
                    let message = error.backendError?.message ?? "An unexpected error occurred"
                    self.stopPolling()
                    onResult(.pollFailed(errorCode: errorCode, message: message))
                }
            }, receiveValue: { [weak self] response in
                guard let self,
                      self.isPolling,
                      self.pollGeneration == expectedGeneration else { return }
                let result = Self.interpretPollResponse(response)
                switch result {
                case .continuePolling:
                    onResult(result)
                    guard self.isPolling, self.pollGeneration == expectedGeneration else { return }
                    self.scheduleNextPoll(
                        pollPublisher: pollPublisher,
                        onResult: onResult,
                        generation: expectedGeneration
                    )
                default:
                    self.stopPolling()
                    onResult(result)
                }
            })

        if isPolling && pollGeneration == expectedGeneration {
            activeCancellable = cancellable
        } else {
            cancellable.cancel()
        }
    }

    private func scheduleNextPoll(
        pollPublisher: @escaping PollPublisherFactory,
        onResult: @escaping (PollResult) -> Void,
        generation expectedGeneration: UInt64
    ) {
        nextPollToken?.cancel()
        nextPollToken = timerScheduler.schedule(after: delay) { [weak self] in
            guard let self,
                  self.isPolling,
                  self.pollGeneration == expectedGeneration else { return }
            self.poll(pollPublisher: pollPublisher, onResult: onResult)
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
