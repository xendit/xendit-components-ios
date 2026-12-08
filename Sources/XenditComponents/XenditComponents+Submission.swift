//
//  XenditComponents+Submission.swift
//  XenditComponents
//
//  Created by Ahmad X on 03/05/2026.
//

import Combine
import Foundation

// MARK: - Payment submission

extension XenditComponents {

    func performSubmission(
        channel: SessionResponse.Channel,
        session: Session,
        parsedKey: ParsedSdkKey
    ) -> AnyPublisher<SubmissionResult, Error> {
        let channelCode = channel.channelCode
        let properties: [String: Any]
        do {
            properties = try XenditMapper.mapFormValues(
                formValues: stateStore.channelProperties,
                fields: channel.form,
                publicKey: parsedKey.publicKey,
                sessionId: session.id
            )
        } catch {
            return Fail(error: error).eraseToAnyPublisher()
        }

        switch session.sessionType {
        case .pay:
            let savePaymentMethod: Bool? = (session.allowSavePaymentMethod == .optional && channel.allowSave)
                ? stateStore.savePaymentMethod
                : nil
            let query = PaymentRequestQuery(
                sessionId: parsedKey.sessionAuthKey,
                channelCode: channelCode,
                channelProperties: properties,
                customer: nil,
                savePaymentMethod: savePaymentMethod
            )
            return checkoutAPI.createPaymentRequest(query: query)
                .map { SubmissionResult.paymentRequest($0) }
                .mapError { $0 as Error }
                .eraseToAnyPublisher()

        case .save, .subscription:
            let query = PaymentTokenQuery(
                sessionId: parsedKey.sessionAuthKey,
                channelCode: channelCode,
                channelProperties: properties
            )
            return checkoutAPI.createPaymentToken(query: query)
                .map { SubmissionResult.paymentToken($0) }
                .mapError { $0 as Error }
                .eraseToAnyPublisher()

        default:
            return Fail(error: URLError(.unsupportedURL)).eraseToAnyPublisher()
        }
    }

    func handleSubmissionResult(
        _ result: SubmissionResult,
        parsedKey: ParsedSdkKey
    ) -> AnyPublisher<Void, Error> {
        let tokenRequestId: String?
        let actions: [PaymentResponse.Action]

        switch result {
        case .paymentRequest(let pr):
            dispatch(.paymentRequestCreated(paymentRequestId: pr.paymentRequestId))
            lastPaymentRequestId = pr.paymentRequestId
            tokenRequestId = pr.sessionTokenRequestId
            actions = pr.actions
            attemptPRScope = telemetry?.appendAndPushScope(TelemetryEvents.attemptPR(success: true, paymentRequestId: pr.paymentRequestId))
            switch pr.status {
            case .succeeded, .authorized, .acceptingPayments, .failed, .canceled, .expired:
                return handleFinalPaymentRequestStatus(pr)
            case .requiresAction:
                handleRequiresAction(actions)
            case .pending, .unknown:
                break
            }

        case .paymentToken(let pt):
            dispatch(.paymentTokenCreated(paymentTokenId: pt.paymentTokenId))
            tokenRequestId = pt.sessionTokenRequestId
            actions = pt.actions
            attemptPRScope = telemetry?.appendAndPushScope(TelemetryEvents.attemptPT(success: true, paymentTokenId: pt.paymentTokenId))
            switch pt.status {
            case .active, .failed, .canceled, .expired:
                return handleFinalPaymentTokenStatus(pt)
            case .requiresAction, .pending:
                handleRequiresAction(actions)
            case .unknown:
                break
            }
        }

        return startSessionUpdates(parsedKey: parsedKey, tokenRequestId: tokenRequestId)
    }

    private func handleRequiresAction(_ actions: [PaymentResponse.Action]) {
        let action = actions.first(where: {
            if case .redirectCustomer = $0 { return true }
            if case .presentToCustomer(let d) = $0 { return !d.value.isEmpty }
            return false
        })
        if let action, let paymentAction = PaymentAction.from(action) {
            if paymentAction.isDeeplink, let url = URL(string: paymentAction.value) {
                stateStore.pendingDeeplinkUrl = url
            } else {
                stateStore.activeAction = paymentAction
            }
            dispatch(.actionBegin)
            actionTelemetryScope = telemetry?.appendAndPushScope(TelemetryEvents.actionBegin(success: true))
        } else {
            stateStore.awaitingPaymentAction = .emptyPaymentActions
        }
    }

    private func handleFinalPaymentRequestStatus(_ pr: PaymentRequestResponse) -> AnyPublisher<Void, Error> {
        stateStore.isSubmitting = false
        let strings = XenditStrings(locale: stateStore.session?.locale ?? "en")

        switch pr.status {
        case .succeeded, .authorized, .acceptingPayments:
            if let scope = attemptPRScope { telemetry?.popScope(scope); attemptPRScope = nil }
            if let scope = attemptTelemetryScope { telemetry?.popScope(scope); attemptTelemetryScope = nil }
            dispatch(.sessionComplete)

        case .failed:
            let failureCode = pr.failureCode?.rawValue
            telemetry?.append(TelemetryEvents.attemptError(success: false, errorCode: failureCode))
            if let scope = attemptPRScope { telemetry?.popScope(scope); attemptPRScope = nil }
            telemetry?.append(TelemetryEvents.attemptDiscard(success: false, failureCode: failureCode))
            if let scope = attemptTelemetryScope { telemetry?.popScope(scope); attemptTelemetryScope = nil }
            let failedMessage = pr.failureCode.flatMap { strings.failureMessage(forCode: $0.rawValue) }
                ?? strings.string(for: .paymentRequestStatusFailedSubtext)
            dispatch(.submissionEnd(.init(
                reason: "PAYMENT_REQUEST_FAILED",
                userErrorMessages: [
                    strings.string(for: .paymentRequestStatusFailedTitle),
                    failedMessage
                ],
                developerError: .init(type: .failure, code: failureCode ?? "UNKNOWN")
            )))

        case .canceled:
            telemetry?.append(TelemetryEvents.attemptError(success: false, errorCode: "PAYMENT_REQUEST_CANCELED"))
            if let scope = attemptPRScope { telemetry?.popScope(scope); attemptPRScope = nil }
            telemetry?.append(TelemetryEvents.attemptDiscard(success: false, failureCode: "PAYMENT_REQUEST_CANCELED"))
            if let scope = attemptTelemetryScope { telemetry?.popScope(scope); attemptTelemetryScope = nil }
            let canceledMessage = pr.failureCode.flatMap { strings.failureMessage(forCode: $0.rawValue) }
                ?? strings.string(for: .paymentRequestStatusCanceledSubtext)
            dispatch(.submissionEnd(.init(
                reason: "PAYMENT_REQUEST_CANCELED",
                userErrorMessages: [
                    strings.string(for: .paymentRequestStatusCanceledTitle),
                    canceledMessage
                ],
                developerError: .init(type: .failure, code: "PAYMENT_REQUEST_CANCELED")
            )))

        case .expired:
            telemetry?.append(TelemetryEvents.attemptError(success: false, errorCode: "PAYMENT_REQUEST_EXPIRED"))
            if let scope = attemptPRScope { telemetry?.popScope(scope); attemptPRScope = nil }
            telemetry?.append(TelemetryEvents.attemptDiscard(success: false, failureCode: "PAYMENT_REQUEST_EXPIRED"))
            if let scope = attemptTelemetryScope { telemetry?.popScope(scope); attemptTelemetryScope = nil }
            let expiredMessage = pr.failureCode.flatMap { strings.failureMessage(forCode: $0.rawValue) }
                ?? strings.string(for: .paymentRequestStatusExpiredSubtext)
            dispatch(.submissionEnd(.init(
                reason: "PAYMENT_REQUEST_EXPIRED",
                userErrorMessages: [
                    strings.string(for: .paymentRequestStatusExpiredTitle),
                    expiredMessage
                ],
                developerError: .init(type: .failure, code: "PAYMENT_REQUEST_EXPIRED")
            )))

        case .requiresAction, .pending, .unknown:
            break
        }

        return Just(()).setFailureType(to: Error.self).eraseToAnyPublisher()
    }

    private func handleFinalPaymentTokenStatus(_ pt: PaymentTokenResponse) -> AnyPublisher<Void, Error> {
        stateStore.isSubmitting = false
        let strings = XenditStrings(locale: stateStore.session?.locale ?? "en")

        switch pt.status {
        case .active:
            if let scope = attemptPRScope { telemetry?.popScope(scope); attemptPRScope = nil }
            if let scope = attemptTelemetryScope { telemetry?.popScope(scope); attemptTelemetryScope = nil }
            dispatch(.sessionComplete)

        case .failed, .canceled, .expired:
            let failureCode = pt.failureCode?.rawValue
            let reason = "PAYMENT_TOKEN_\(pt.status)"
            telemetry?.append(TelemetryEvents.attemptError(success: false, errorCode: failureCode ?? reason))
            if let scope = attemptPRScope { telemetry?.popScope(scope); attemptPRScope = nil }
            telemetry?.append(TelemetryEvents.attemptDiscard(success: false, failureCode: failureCode ?? reason))
            if let scope = attemptTelemetryScope { telemetry?.popScope(scope); attemptTelemetryScope = nil }
            let message = pt.failureCode.flatMap { strings.failureMessage(forCode: $0.rawValue) }
                ?? strings.string(for: .paymentTokenStatusFailedSubtext)
            dispatch(.submissionEnd(.init(
                reason: reason,
                userErrorMessages: [
                    strings.string(for: .paymentTokenStatusFailedTitle),
                    message
                ],
                developerError: .init(type: .failure, code: failureCode ?? "UNKNOWN")
            )))

        case .requiresAction, .pending, .unknown:
            break
        }

        return Just(()).setFailureType(to: Error.self).eraseToAnyPublisher()
    }

    // MARK: - Session Updates (Streaming / Polling)

    var isSessionUpdateRunning: Bool {
        sessionUpdateWorker?.isRunning ?? false
    }

    func stopSessionUpdates() {
        sessionUpdateWorker?.stop()
        sessionUpdateWorker = nil
    }

    func resumeSessionUpdates() {
        if let streamWorker = sessionUpdateWorker as? StreamWorker,
           streamWorker.isRunning,
           !streamWorker.isClosedOnFinal {
            if streamWorker.hasFallenBack {
                streamWorker.restartFallbackPolling()
            }
            return
        }
        if let pollWorker = sessionUpdateWorker as? PollWorker, !pollWorker.stopped {
            pollWorker.restart()
            return
        }
        guard let context = lastSessionUpdateContext else { return }
        startSessionUpdateWorker(
            parsedKey: context.parsedKey,
            tokenRequestId: context.tokenRequestId,
            onResult: context.onResult
        )
    }

    private func startSessionUpdates(
        parsedKey: ParsedSdkKey,
        tokenRequestId: String?
    ) -> AnyPublisher<Void, Error> {
        stateStore.isPolling = true
        return Future<Void, Error> { [weak self] promise in
            guard let self else {
                promise(.failure(URLError(.cancelled)))
                return
            }

            var didResolve = false
            let handleResult: (PollResult) -> Void = { [weak self] result in
                guard let self else { return }
                if case .continuePolling = result {
                    return
                }
                self.stopSessionUpdates()
                self.stateStore.isPolling = false
                self.handlePollResult(result)
                if !didResolve {
                    didResolve = true
                    promise(.success(()))
                }
            }

            self.lastSessionUpdateContext = SessionUpdateContext(
                parsedKey: parsedKey,
                tokenRequestId: tokenRequestId,
                onResult: handleResult
            )
            self.startSessionUpdateWorker(
                parsedKey: parsedKey,
                tokenRequestId: tokenRequestId,
                onResult: handleResult
            )
        }
        .eraseToAnyPublisher()
    }

    private func startSessionUpdateWorker(
        parsedKey: ParsedSdkKey,
        tokenRequestId: String?,
        onResult: @escaping (PollResult) -> Void
    ) {
        stopSessionUpdates()
        let worker = SessionUpdateWorkerFactory.create(
            experiments: stateStore.experiments,
            checkoutAPI: checkoutAPI,
            baseURL: parsedKey.baseURL,
            sessionAuthKey: parsedKey.sessionAuthKey,
            tokenRequestId: tokenRequestId,
            onResult: onResult,
            onFallback: { [weak self] reason in
                self?.sessionUpdateSummary = SessionUpdateSummary(
                    mode: .streamFallbackPoll,
                    fallbackReason: reason
                )
            }
        )
        sessionUpdateWorker = worker
        sessionUpdateSummary = worker.summary
        worker.start()
    }

    func handlePollResult(_ result: PollResult) {
        if case .continuePolling = result {
            return
        }
        if let scope = actionTelemetryScope {
            telemetry?.append(TelemetryEvents.actionClose(success: true))
            telemetry?.popScope(scope)
            actionTelemetryScope = nil
        }
        dispatch(.actionEnd)
        let locale = stateStore.session?.locale ?? "en"
        let strings = XenditStrings(locale: locale)

        switch result {
        case .sessionComplete, .paymentRequestCreated, .paymentTokenCreated:
            if let scope = attemptPRScope { telemetry?.popScope(scope); attemptPRScope = nil }
            if let scope = attemptTelemetryScope { telemetry?.popScope(scope); attemptTelemetryScope = nil }
            dispatch(.sessionComplete)
        case .sessionExpired:
            if let scope = attemptPRScope { telemetry?.popScope(scope); attemptPRScope = nil }
            if let scope = attemptTelemetryScope { telemetry?.popScope(scope); attemptTelemetryScope = nil }
            dispatch(.sessionExpired)
        case .sessionCanceled:
            if let scope = attemptPRScope { telemetry?.popScope(scope); attemptPRScope = nil }
            if let scope = attemptTelemetryScope { telemetry?.popScope(scope); attemptTelemetryScope = nil }
            dispatch(.sessionCanceled)

        case .paymentRequestFailed(_, let failureCode):
            let code = failureCode?.rawValue
            telemetry?.append(TelemetryEvents.attemptDiscard(success: false, failureCode: code))
            if let scope = attemptPRScope { telemetry?.popScope(scope); attemptPRScope = nil }
            if let scope = attemptTelemetryScope { telemetry?.popScope(scope); attemptTelemetryScope = nil }
            let message = failureCode.flatMap { strings.failureMessage(forCode: $0.rawValue) }
                ?? strings.string(for: .paymentRequestStatusFailedSubtext)
            dispatch(.submissionEnd(.init(
                reason: "PAYMENT_REQUEST_FAILED",
                userErrorMessages: [
                    strings.string(for: .paymentRequestStatusFailedTitle),
                    message
                ],
                developerError: .init(type: .failure, code: code ?? "UNKNOWN")
            )))

        case .paymentTokenFailed(_, let failureCode):
            let code = failureCode?.rawValue
            telemetry?.append(TelemetryEvents.attemptDiscard(success: false, failureCode: code))
            if let scope = attemptPRScope { telemetry?.popScope(scope); attemptPRScope = nil }
            if let scope = attemptTelemetryScope { telemetry?.popScope(scope); attemptTelemetryScope = nil }
            let message = failureCode.flatMap { strings.failureMessage(forCode: $0.rawValue) }
                ?? strings.string(for: .paymentRequestStatusFailedSubtext)
            dispatch(.submissionEnd(.init(
                reason: "PAYMENT_TOKEN_FAILED",
                userErrorMessages: [
                    strings.string(for: .paymentTokenStatusFailedTitle),
                    message
                ],
                developerError: .init(type: .failure, code: code ?? "UNKNOWN")
            )))

        case .continuePolling:
            break

        case .requiresAction:
            break

        case .pollFailed(let errorCode, let message):
            telemetry?.append(TelemetryEvents.attemptDiscard(success: false, failureCode: errorCode))
            if let scope = attemptPRScope { telemetry?.popScope(scope); attemptPRScope = nil }
            if let scope = attemptTelemetryScope { telemetry?.popScope(scope); attemptTelemetryScope = nil }
            dispatch(.submissionEnd(.init(
                reason: "POLL_FAILED",
                userErrorMessages: [
                    strings.string(for: .paymentRequestStatusFailedTitle),
                    message
                ],
                developerError: .init(type: .failure, code: errorCode)
            )))
        }
    }

    // MARK: - Simulate payment

    func simulatePaymentIfNeeded() -> AnyPublisher<Void, Error> {
        guard stateStore.session?.sessionType == .pay else { return Result.success(()).publisher.eraseToAnyPublisher() }
        guard parsedKey?.hostId != "pl" else { return Result.success(()).publisher.eraseToAnyPublisher() }
        guard let key = parsedKey,
              let prId = lastPaymentRequestId,
              let channelCode = stateStore.currentChannel?.channelCode else { return Result.success(()).publisher.eraseToAnyPublisher() }
        return Future<Void, Error> { [weak self] promise in
            guard let self else {
                promise(.failure(URLError(.cancelled)))
                return
            }
            checkoutAPI.simulatePayment(
                sessionAuthKey: key.sessionAuthKey,
                paymentRequestId: prId,
                channelCode: channelCode
            ).sink(receiveCompletion: { _ in
                promise(.success(()))
            }, receiveValue: { _ in }
            )
        }
        .eraseToAnyPublisher()
    }
}

// MARK: - Apple Pay submission

extension XenditComponents {
    func performApplePaySubmission(
        channel: SessionResponse.Channel,
        channelProperties: [String: Any],
        parsedKey: ParsedSdkKey
    ) -> AnyPublisher<SubmissionResult, Error> {
        let query = PaymentRequestQuery(
            sessionId: parsedKey.sessionAuthKey,
            channelCode: channel.channelCode,
            channelProperties: channelProperties
        )
        return checkoutAPI.createPaymentRequest(query: query)
            .map { SubmissionResult.paymentRequest($0) }
            .mapError { $0 as Error }
            .eraseToAnyPublisher()
    }

    func submitApplePay(channelProperties: [String: Any]) {
        let strings = XenditStrings(locale: stateStore.session?.locale ?? "en")

        func failWith(_ code: String) {
            dispatch(.submissionEnd(.init(
                reason: "APPLE_PAY_FAILED",
                userErrorMessages: [
                    strings.string(for: .applePayErrorsUnknownErrorTitle),
                    strings.string(for: .applePayErrorsUnknownErrorMessage)
                ],
                developerError: .init(type: .failure, code: code)
            )))
        }

        guard let channel = stateStore.channels.first(where: {
            $0.pmType == .cards &&
            $0.isInAmountRange(for: .pay, amount: stateStore.session?.amount ?? 0)
        }) else {
            return failWith("APPLE_PAY_NO_CARDS_CHANNEL")
        }
        guard let parsedKey, stateStore.session != nil else {
            return failWith("APPLE_PAY_NOT_INITIALIZED")
        }

        stateStore.isSubmitting = true
        dispatch(.submissionBegin)

        performApplePaySubmission(channel: channel, channelProperties: channelProperties, parsedKey: parsedKey)
            .flatMap { [weak self] result -> AnyPublisher<Void, Error> in
                guard let self else { return Fail(error: URLError(.cancelled)).eraseToAnyPublisher() }
                return self.handleSubmissionResult(result, parsedKey: parsedKey)
            }
            .handleEvents(receiveCompletion: { [weak self] completion in
                guard case .failure(let error) = completion else { return }
                self?.stateStore.isSubmitting = false
                if let clientError = error as? APIClientError, clientError.type == .noInternet {
                    self?.dispatch(.submissionEnd(.init(
                        reason: "REQUEST_FAILED",
                        userErrorMessages: [
                            strings.string(for: .networkErrorTitle),
                            strings.string(for: .networkErrorSubtext)
                        ],
                        developerError: .init(type: .networkError, code: clientError.errorCode)
                    )))
                } else if let clientError = error as? APIClientError,
                          let backendError = clientError.backendError {
                    if let content = backendError.errorContent {
                        self?.dispatch(.submissionEnd(.init(
                            reason: "REQUEST_FAILED",
                            userErrorMessages: [content.title, content.message1, content.message2].compactMap { $0 },
                            developerError: .init(type: .failure, code: backendError.code)
                        )))
                    } else {
                        self?.dispatch(.submissionEnd(.init(
                            reason: "REQUEST_FAILED",
                            userErrorMessages: [strings.string(for: .defaultErrorTitle), backendError.message],
                            developerError: .init(type: .failure, code: backendError.code)
                        )))
                    }
                } else {
                    self?.dispatch(.submissionEnd(.init(
                        reason: "REQUEST_FAILED",
                        userErrorMessages: [
                            strings.string(for: .applePayErrorsUnknownErrorTitle),
                            strings.string(for: .applePayErrorsUnknownErrorMessage)
                        ],
                        developerError: .init(type: .networkError, code: "NETWORK_ERROR")
                    )))
                }
            })
            .receive(on: DispatchQueue.main)
            .sink(receiveCompletion: { _ in }, receiveValue: { _ in })
            .store(in: &cancellables)
    }
}

// MARK: - SubmissionResult

enum SubmissionResult {
    case paymentRequest(PaymentRequestResponse)
    case paymentToken(PaymentTokenResponse)
}

// MARK: - SessionUpdateContext

struct SessionUpdateContext {
    let parsedKey: ParsedSdkKey
    let tokenRequestId: String?
    let onResult: (PollResult) -> Void
}
