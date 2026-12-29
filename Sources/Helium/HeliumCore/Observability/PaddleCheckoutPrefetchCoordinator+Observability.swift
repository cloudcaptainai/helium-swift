import Foundation

extension PaddleCheckoutPrefetchCoordinator {

    enum PrefetchBanditStep {
        case success
        case alreadyEntitled(code: String, message: String)
        case failed(Error)
    }

    enum PrefetchBffStep {
        case success(rawBody: Data)
        case caBlocked(rawBody: Data)
        case nonUSBlocked(rawBody: Data)
        case failed(Error)
    }

    nonisolated static func trackPrefetchCancelled(
        priceId: String,
        scope: PaywallObservabilityScope,
        chainStartedAt: Date,
        isSecondTry: Bool = false
    ) {
        HeliumObservabilityManager.shared.track(
            PaddlePrefetchOutcomeFinalized(
                priceId: priceId,
                outcome: .cancelled,
                errorClass: nil,
                totalDurationMs: msSince(chainStartedAt),
                ipGeoCountry: nil,
                ipGeoRegion: nil,
                ipGeoPostal: nil,
                californiaDetected: nil,
                caConsentModalEnabled: nil,
                consentRequired: nil,
                isSecondTry: isSecondTry
            ),
            scope: scope
        )
    }

    nonisolated static func trackBanditCompletion(
        priceId: String,
        discountId: String?,
        scope: PaywallObservabilityScope,
        startedAt: Date,
        chainStartedAt: Date,
        result: PrefetchBanditStep,
        isSecondTry: Bool = false
    ) {
        let endpointCall: EndpointCallTelemetry
        let alreadyEntitledCode: String?
        let terminalOutcome: PaddlePrefetchOutcomeKind?
        let terminalErrorClass: String?

        switch result {
        case .success:
            endpointCall = EndpointCallTelemetry(
                durationMs: msSince(startedAt), success: true
            )
            alreadyEntitledCode = nil
            terminalOutcome = nil
            terminalErrorClass = nil
        case let .alreadyEntitled(code, message):
            endpointCall = EndpointCallTelemetry(
                durationMs: msSince(startedAt),
                success: false,
                errorClass: "PaddlePrefetchError.alreadyEntitled",
                errorMessage: message
            )
            alreadyEntitledCode = code
            terminalOutcome = .alreadyEntitled
            terminalErrorClass = nil
        case let .failed(error):
            if isCancellationError(error) {
                trackPrefetchCancelled(
                    priceId: priceId,
                    scope: scope,
                    chainStartedAt: chainStartedAt,
                    isSecondTry: isSecondTry
                )
                return
            }
            let decomposed = decomposeError(error)
            endpointCall = EndpointCallTelemetry(
                durationMs: msSince(startedAt),
                success: false,
                httpStatus: decomposed.httpStatus,
                errorClass: decomposed.errorClass,
                errorMessage: decomposed.errorMessage
            )
            alreadyEntitledCode = nil
            terminalOutcome = .failed
            terminalErrorClass = decomposed.errorClass
        }

        HeliumObservabilityManager.shared.track(
            PaddlePrefetchBanditCompleted(
                priceId: priceId,
                discountId: discountId,
                endpointCall: endpointCall,
                alreadyEntitledCode: alreadyEntitledCode,
                isSecondTry: isSecondTry
            ),
            scope: scope
        )

        if let terminalOutcome {
            HeliumObservabilityManager.shared.track(
                PaddlePrefetchOutcomeFinalized(
                    priceId: priceId,
                    outcome: terminalOutcome,
                    errorClass: terminalErrorClass,
                    totalDurationMs: msSince(chainStartedAt),
                    ipGeoCountry: nil,
                    ipGeoRegion: nil,
                    ipGeoPostal: nil,
                    californiaDetected: nil,
                    caConsentModalEnabled: nil,
                    consentRequired: nil,
                    isSecondTry: isSecondTry
                ),
                scope: scope
            )
        }
    }

    nonisolated static func trackBffCompletion(
        priceId: String,
        transactionId: String,
        scope: PaywallObservabilityScope,
        startedAt: Date,
        chainStartedAt: Date,
        result: PrefetchBffStep,
        caConsentModalEnabled: Bool,
        isSecondTry: Bool = false
    ) {
        let endpointCall: EndpointCallTelemetry
        let outcome: PaddlePrefetchOutcomeKind
        let errorClass: String?
        let ipGeo: (country: String?, region: String?, postal: String?)
        let californiaDetected: Bool?
        let consentRequired: String?

        switch result {
        case let .success(rawBody):
            endpointCall = EndpointCallTelemetry(
                durationMs: msSince(startedAt), success: true
            )
            outcome = .ready
            errorClass = nil
            ipGeo = ipGeoFields(in: rawBody)
            californiaDetected = PaddleCheckoutPrefetchCoordinator.californiaPostalCode(in: rawBody) != nil
            consentRequired = consentRequiredField(in: rawBody)
        case let .caBlocked(rawBody):
            endpointCall = EndpointCallTelemetry(
                durationMs: msSince(startedAt), success: true
            )
            outcome = .caBlocked
            errorClass = "PaddleCaliforniaBlocked"
            ipGeo = ipGeoFields(in: rawBody)
            californiaDetected = PaddleCheckoutPrefetchCoordinator.californiaPostalCode(in: rawBody) != nil
            consentRequired = consentRequiredField(in: rawBody)
        case let .nonUSBlocked(rawBody):
            endpointCall = EndpointCallTelemetry(
                durationMs: msSince(startedAt), success: true
            )
            outcome = .nonUSBlocked
            errorClass = "PaddleNonUSBuyerBlocked"
            ipGeo = ipGeoFields(in: rawBody)
            californiaDetected = false
            consentRequired = consentRequiredField(in: rawBody)
        case let .failed(error):
            if isCancellationError(error) {
                trackPrefetchCancelled(
                    priceId: priceId,
                    scope: scope,
                    chainStartedAt: chainStartedAt,
                    isSecondTry: isSecondTry
                )
                return
            }
            let decomposed = decomposeError(error)
            endpointCall = EndpointCallTelemetry(
                durationMs: msSince(startedAt),
                success: false,
                httpStatus: decomposed.httpStatus,
                errorClass: decomposed.errorClass,
                errorMessage: decomposed.errorMessage
            )
            outcome = .failed
            errorClass = decomposed.errorClass
            ipGeo = (nil, nil, nil)
            californiaDetected = nil
            consentRequired = nil
        }

        HeliumObservabilityManager.shared.track(
            PaddlePrefetchBffCompleted(
                priceId: priceId,
                transactionId: transactionId,
                endpointCall: endpointCall,
                outcome: outcome,
                isSecondTry: isSecondTry
            ),
            scope: scope
        )

        HeliumObservabilityManager.shared.track(
            PaddlePrefetchOutcomeFinalized(
                priceId: priceId,
                outcome: outcome,
                errorClass: errorClass,
                totalDurationMs: msSince(chainStartedAt),
                ipGeoCountry: ipGeo.country,
                ipGeoRegion: ipGeo.region,
                ipGeoPostal: ipGeo.postal,
                californiaDetected: californiaDetected,
                caConsentModalEnabled: caConsentModalEnabled,
                consentRequired: consentRequired,
                isSecondTry: isSecondTry
            ),
            scope: scope
        )
    }
}

/// Paddle's consent_required as sent: "true"/"false", or nil when absent/non-bool.
private func consentRequiredField(in rawBody: Data) -> String? {
    guard let parsed = (try? JSONSerialization.jsonObject(with: rawBody)) as? [String: Any],
          let data = parsed["data"] as? [String: Any],
          let consentRequired = data["consent_required"] as? Bool else {
        return nil
    }
    return consentRequired ? "true" : "false"
}

private func ipGeoFields(in rawBody: Data) -> (country: String?, region: String?, postal: String?) {
    guard let parsed = (try? JSONSerialization.jsonObject(with: rawBody)) as? [String: Any],
          let data = parsed["data"] as? [String: Any] else {
        return (nil, nil, nil)
    }
    return (
        PaddleCheckoutPrefetchCoordinator.normalizedCountryCode(in: data),
        data["ip_geo_region"] as? String,
        data["ip_geo_postal_code"] as? String
    )
}
