import XCTest
@testable import Helium

final class ExternalPurchaseTokenRegistrarTests: XCTestCase {
    private let externalPurchaseId = "62B55FE4-1996-4231-B8A3-706DF761E425"

    func testDecodesStandardAndUnpaddedBase64URLTokens() {
        let encoded = makeToken()
        let expected = ExternalPurchaseTokenClaims(externalPurchaseId: externalPurchaseId, tokenCreationDate: 1_760_000_000_000)
        XCTAssertEqual(ExternalPurchaseTokenClaims.decode(encoded), expected)

        let base64URL = encoded.replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))
        XCTAssertNotEqual(encoded, base64URL)
        XCTAssertEqual(ExternalPurchaseTokenClaims.decode(base64URL), expected)
    }

    func testSkipsInvalidTokensAndAllowsMissingCreationDate() {
        XCTAssertNil(ExternalPurchaseTokenClaims.decode(" "))
        XCTAssertNil(ExternalPurchaseTokenClaims.decode("not a token"))
        let invalidId = Data(#"{"externalPurchaseId":"   "}"#.utf8).base64EncodedString()
        XCTAssertNil(ExternalPurchaseTokenClaims.decode(invalidId))

        let sandboxId = "SANDBOX" + externalPurchaseId
        let encoded = Data(#"{"externalPurchaseId":" \#(sandboxId) "}"#.utf8).base64EncodedString()
        let decoded = ExternalPurchaseTokens(acquisition: invalidId, services: encoded).decoded
        XCTAssertEqual(decoded.map(\.type), [.services])
        XCTAssertEqual(decoded.first?.claims.externalPurchaseId, sandboxId)
        XCTAssertNil(decoded.first?.claims.tokenCreationDate)
    }

    @MainActor
    func testContinuedFetchRegistersLateTokenWithOriginalTransactionIds() async throws {
        try await withRegistrar { registrar, makeRegistrar in
            let registered = expectation(description: "Late token registered with original transaction")
            MockURLProtocol.requestHandler = { request in
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
                XCTAssertEqual(body["paddleTransactionIds"] as? [String], ["txn_original"])
                XCTAssertEqual(body["paywallSessionId"] as? String, "original-session")
                registered.fulfill()
                return (try XCTUnwrap(HTTPURLResponse(
                    url: try XCTUnwrap(request.url), statusCode: 204, httpVersion: nil, headerFields: nil
                )), Data())
            }
            let manager = ExternalPurchaseLinkManager(
                provider: StubExternalPurchaseProvider(
                    eligible: true, tokensByType: ["SERVICES": makeToken()], tokenDelaysMs: ["SERVICES": 500]
                ),
                storeCountryCodeProvider: { "DE" },
                tokenFetchTimeoutMs: 50
            )
            let result = try await manager.authorizeLinkOut(browserStyle: .externalBrowser, onContinue: {
                self.recordPendingFetch(with: registrar)
            })
            XCTAssertEqual(result, .continued(
                storeCountryCode: "DE", tokens: ExternalPurchaseTokens(acquisition: nil, services: nil), tokenFetchTimedOut: true
            ))
            XCTAssertTrue(registrar.recoverPendingTokenFetches(using: manager).isEmpty)
            await fulfillment(of: [registered], timeout: 3)
            XCTAssertTrue(makeRegistrar().recoverPendingTokenFetches(using: manager).isEmpty)
        }
    }

    @MainActor
    func testRecoveryLinksTokenMintedAfterCheckoutUnlessExpiredAtCheckout() async throws {
        try await withRegistrar { registrar, makeRegistrar in
            _ = recordPendingFetch(with: registrar)
            let now = Int64(Date().timeIntervalSince1970 * 1_000)
            let mintedAfterCheckout = makeRecoveryToken(creation: now + 10_000, expiration: now + 60_000)
            let expiredAtCheckout = makeRecoveryToken(
                externalPurchaseId: "274B8A00-BCBD-4F9A-8C9E-613F2945BB34",
                creation: now - 60_000, expiration: now - 10_000
            )
            let provider = StubExternalPurchaseProvider(
                eligible: true, tokensByType: ["ACQUISITION": mintedAfterCheckout, "SERVICES": expiredAtCheckout]
            )
            let manager = ExternalPurchaseLinkManager(provider: provider, storeCountryCodeProvider: { "DE" })
            let registered = expectation(description: "Both recovered tokens registered")
            registered.expectedFulfillmentCount = 2
            MockURLProtocol.requestHandler = { request in
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
                if body["tokenType"] as? String == "ACQUISITION" {
                    XCTAssertEqual(body["paddleTransactionIds"] as? [String], ["txn_original"])
                    XCTAssertEqual(body["paywallSessionId"] as? String, "original-session")
                } else {
                    XCTAssertNil(body["paddleTransactionIds"])
                    XCTAssertNil(body["paywallSessionId"])
                }
                registered.fulfill()
                return (try XCTUnwrap(HTTPURLResponse(
                    url: try XCTUnwrap(request.url), statusCode: 204, httpVersion: nil, headerFields: nil
                )), Data())
            }

            let relaunched = makeRegistrar()
            Helium.lastApiKeyUsed = "test_other_api_key"
            XCTAssertTrue(relaunched.recoverPendingTokenFetches(using: manager).isEmpty)
            XCTAssertTrue(provider.recordedCalls.isEmpty)
            Helium.lastApiKeyUsed = "test_sdk_api_key"
            let tasks = relaunched.recoverPendingTokenFetches(using: manager)
            XCTAssertEqual(tasks.count, 2)
            XCTAssertTrue(relaunched.recoverPendingTokenFetches(using: manager).isEmpty)
            for task in tasks { await task.value }
            await fulfillment(of: [registered], timeout: 3)
            XCTAssertTrue(makeRegistrar().recoverPendingTokenFetches(using: manager).isEmpty)
        }
    }

    @MainActor
    func testRecoveryCoalescesEachTokenTypeAndRegistersAllRetainedTransactions() async throws {
        try await withRegistrar { registrar, makeRegistrar in
            for index in 0..<22 {
                _ = recordPendingFetch(with: registrar, transactionId: "txn_\(index)")
            }

            let retainedIds = (2..<22).map { "txn_\($0)" }
            let registered = expectation(description: "Recovered token links all retained transactions")
            MockURLProtocol.requestHandler = { request in
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
                let transactionIds = try XCTUnwrap(body["paddleTransactionIds"] as? [String])
                XCTAssertTrue(Set(transactionIds).isSubset(of: Set(retainedIds)))
                if transactionIds == retainedIds { registered.fulfill() }
                return (try XCTUnwrap(HTTPURLResponse(
                    url: try XCTUnwrap(request.url), statusCode: 204, httpVersion: nil, headerFields: nil
                )), Data())
            }

            let provider = StubExternalPurchaseProvider(eligible: true, tokensByType: ["ACQUISITION": makeToken()])
            let manager = ExternalPurchaseLinkManager(provider: provider, storeCountryCodeProvider: { "DE" })
            let relaunched = makeRegistrar()
            let tasks = relaunched.recoverPendingTokenFetches(using: manager)
            XCTAssertEqual(tasks.count, 2)
            XCTAssertTrue(relaunched.recoverPendingTokenFetches(using: manager).isEmpty)
            for task in tasks { await task.value }
            XCTAssertEqual(provider.recordedCalls.sorted(), ["token(ACQUISITION)", "token(SERVICES)"])
            XCTAssertTrue(makeRegistrar().recoverPendingTokenFetches(using: manager).isEmpty)
            await fulfillment(of: [registered], timeout: 3)
        }
    }

    @MainActor
    func testEmptyResultClearsTypeAndErrorKeepsOnlyUnresolvedTypeForRecovery() async throws {
        try await withRegistrar { registrar, makeRegistrar in
            let finish = recordPendingFetch(with: registrar)
            finish(.acquisition, .success(nil))
            finish(.services, .failure(URLError(.notConnectedToInternet)))
            let provider = StubExternalPurchaseProvider(eligible: true)
            let manager = ExternalPurchaseLinkManager(provider: provider, storeCountryCodeProvider: { "DE" })
            let tasks = makeRegistrar().recoverPendingTokenFetches(using: manager)
            XCTAssertEqual(tasks.count, 1)
            for task in tasks { await task.value }
            XCTAssertEqual(provider.recordedCalls, ["token(SERVICES)"])
            XCTAssertTrue(MockURLProtocol.capturedRequests.isEmpty)
            XCTAssertTrue(makeRegistrar().recoverPendingTokenFetches(using: manager).isEmpty)
        }
    }

    @MainActor
    private func recordPendingFetch(
        with registrar: ExternalPurchaseTokenRegistrar,
        transactionId: String = "txn_original"
    ) -> ExternalPurchaseLinkManager.TokenFetchCompletion {
        registrar.recordPendingTokenFetch(
            bundleId: "com.example.app", environment: "sandbox", userId: "user", persistentId: "persistent",
            paywallSessionId: "original-session", paddleTransactionIds: [transactionId], apiKey: "test_sdk_api_key"
        )
    }

    private func makeRecoveryToken(externalPurchaseId: String? = nil, creation: Int64, expiration: Int64) -> String {
        let id = externalPurchaseId ?? self.externalPurchaseId
        let payload = #"{"externalPurchaseId":"\#(id)","tokenCreationDate":\#(creation),"tokenExpirationDate":\#(expiration)}"#
        return Data(payload.utf8).base64EncodedString()
    }

    @MainActor
    func testRegistrationSendsOptionalAuthorizationFromOnLaunch() async throws {
        let originalConfig = HeliumFetchedConfigManager.shared.fetchedConfig
        let originalConfigJSON = HeliumFetchedConfigManager.shared.fetchedConfigJSON
        defer {
            if let originalConfig {
                HeliumFetchedConfigManager.shared.injectConfigForTesting(originalConfig, json: originalConfigJSON)
            } else {
                HeliumFetchedConfigManager.reset()
            }
        }
        try await withRegistrar { registrar, _ in
            stubStatus(204)
            let token = try XCTUnwrap(ExternalPurchaseTokens(acquisition: makeToken(), services: nil).decoded.first)
            let registrationTokens: [String?] = [nil, "test_signed_registration_token", " "]
            for registrationToken in registrationTokens {
                var response: [String: Any] = [
                    "triggerToPaywalls": [:],
                    "segmentBrowserWriteKey": "",
                    "segmentAnalyticsEndpoint": "",
                    "fetchedConfigID": UUID().uuidString
                ]
                response["externalPurchaseRegistrationToken"] = registrationToken
                let data = try JSONSerialization.data(withJSONObject: response)
                let config = try JSONDecoder().decode(HeliumFetchedConfig.self, from: data)
                HeliumFetchedConfigManager.shared.injectConfigForTesting(config)

                let task = try XCTUnwrap(register(token, with: registrar).first)
                await task.value
                let requestData = try XCTUnwrap(MockURLProtocol.capturedRequests.last?.httpBody)
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: requestData) as? [String: Any])
                if let registrationToken, registrationToken != " " {
                    XCTAssertEqual(body["registrationToken"] as? String, registrationToken)
                } else {
                    XCTAssertNil(body["registrationToken"])
                }
                XCTAssertEqual(body["apiKey"] as? String, "test_sdk_api_key")
            }
            XCTAssertEqual(MockURLProtocol.capturedRequests.count, 3)
        }
    }

    @MainActor
    func testRetryRequestedWhileRegistrationIsInFlightRunsAfterTransientFailure() async throws {
        try await withRegistrar { registrar, _ in
            let retried = expectation(description: "Registration retried after transient failure")
            MockURLProtocol.requestHandler = { request in
                let isInitialRequest = MockURLProtocol.capturedRequests.count == 1
                let response = try XCTUnwrap(HTTPURLResponse(
                    url: try XCTUnwrap(request.url),
                    statusCode: isInitialRequest ? 503 : 204,
                    httpVersion: nil,
                    headerFields: nil
                ))
                if !isInitialRequest { retried.fulfill() }
                return (response, Data())
            }
            let token = try XCTUnwrap(ExternalPurchaseTokens(acquisition: makeToken(), services: nil).decoded.first)
            let initial = try XCTUnwrap(register(token, with: registrar).first)
            XCTAssertNil(registrar.retryPendingRegistrations())
            await initial.value
            await fulfillment(of: [retried], timeout: 2)
            XCTAssertEqual(MockURLProtocol.capturedRequests.count, 2)
        }
    }

    @MainActor
    func testForegroundRetryDuringPassResendsEarlierFailureAfterLaterSuccess() async throws {
        try await withRegistrar { registrar, makeRegistrar in
            stubStatus(503)
            let tokens = ExternalPurchaseTokens(
                acquisition: makeToken(),
                services: makeToken(externalPurchaseId: "3A4E8215-B624-49C0-B7E4-87D03B3EB06E")
            ).decoded
            let uploads = registrar.register(
                tokens, bundleId: "com.example.app", environment: "sandbox", userId: "user",
                persistentId: "persistent", paywallSessionId: nil, apiKey: "test_sdk_api_key"
            )
            XCTAssertEqual(uploads.count, 2)
            for upload in uploads { await upload.value }
            MockURLProtocol.reset()

            let servicesInFlight = expectation(description: "Services retry reached the server")
            let releaseServices = DispatchSemaphore(value: 0)
            let acquisitionSucceeded = expectation(description: "Acquisition succeeded in the follow-up pass")
            var outcomes: [String] = []
            HeliumObservabilityManager.shared.unitTestTrackObserver = {
                guard let event = $0 as? ExternalPurchaseTokenRegistrationCompleted else { return }
                outcomes.append("\(event.tokenType.rawValue):\(event.outcome.rawValue)")
                if event.tokenType == .acquisition && event.outcome == .succeeded {
                    acquisitionSucceeded.fulfill()
                }
            }
            defer { HeliumObservabilityManager.shared.unitTestTrackObserver = nil }

            MockURLProtocol.requestHandler = { request in
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
                let tokenType = try XCTUnwrap(body["tokenType"] as? String)
                let status = tokenType == "ACQUISITION" && MockURLProtocol.capturedRequests.count == 1 ? 503 : 204
                if tokenType == "SERVICES" {
                    servicesInFlight.fulfill()
                    XCTAssertEqual(releaseServices.wait(timeout: .now() + 5), .success)
                }
                let response = try XCTUnwrap(HTTPURLResponse(
                    url: try XCTUnwrap(request.url), statusCode: status, httpVersion: nil, headerFields: nil
                ))
                return (response, Data())
            }

            let restarted = makeRegistrar()
            let pass = try XCTUnwrap(restarted.retryPendingRegistrations())
            await fulfillment(of: [servicesInFlight], timeout: 5)
            XCTAssertEqual(outcomes, ["ACQUISITION:queued_retry"])
            restarted.retryPendingRegistrations()
            releaseServices.signal()
            await pass.value
            await fulfillment(of: [acquisitionSucceeded], timeout: 5)
            XCTAssertEqual(outcomes, ["ACQUISITION:queued_retry", "SERVICES:succeeded", "ACQUISITION:succeeded"])
        }
    }

    @MainActor
    func testDuplicateRegistrationSendsMergedIdsAfterInFlightSuccess() async throws {
        try await withRegistrar { registrar, _ in
            let updated = expectation(description: "Merged registration sent")
            MockURLProtocol.requestHandler = { request in
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
                if body["paddleTransactionIds"] as? [String] == ["txn_first", "txn_second", "txn_third"] {
                    updated.fulfill()
                }
                let response = try XCTUnwrap(HTTPURLResponse(
                    url: try XCTUnwrap(request.url), statusCode: 204, httpVersion: nil, headerFields: nil
                ))
                return (response, Data())
            }
            let token = try XCTUnwrap(ExternalPurchaseTokens(acquisition: makeToken(), services: nil).decoded.first)
            let initial = try XCTUnwrap(register(token, with: registrar, paddleTransactionIds: ["txn_first"]).first)
            XCTAssertTrue(register(token, with: registrar, paddleTransactionIds: [" txn_second ", "txn_first", "", "txn_second", "txn_third"]).isEmpty)
            await initial.value
            await fulfillment(of: [updated], timeout: 2)
            let bodies = try MockURLProtocol.capturedRequests.map { request in
                try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            }
            XCTAssertEqual(bodies.compactMap { $0["paddleTransactionIds"] as? [String] }, [
                ["txn_first"], ["txn_first", "txn_second", "txn_third"]
            ])
        }
    }

    @MainActor
    func testDuplicatePendingRegistrationPersistsNewIdsWhenResendFails() async throws {
        try await withRegistrar { registrar, makeRegistrar in
            let token = try XCTUnwrap(ExternalPurchaseTokens(acquisition: makeToken(), services: nil).decoded.first)
            stubStatus(503)
            let initial = try XCTUnwrap(register(token, with: registrar, paddleTransactionIds: ["txn_first"]).first)
            await initial.value
            XCTAssertTrue(register(token, with: registrar, paddleTransactionIds: [" ", "txn_first"]).isEmpty)
            let updated = try XCTUnwrap(register(token, with: registrar, paddleTransactionIds: ["txn_second"]).first)
            await updated.value

            stubStatus(204)
            let retry = try XCTUnwrap(makeRegistrar().retryPendingRegistrations())
            await retry.value
            let bodies = try MockURLProtocol.capturedRequests.map { request in
                try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            }
            XCTAssertEqual(bodies.compactMap { $0["paddleTransactionIds"] as? [String] }, [
                ["txn_first"], ["txn_first", "txn_second"], ["txn_first", "txn_second"]
            ])
            XCTAssertNil(makeRegistrar().retryPendingRegistrations())
        }
    }

    @MainActor
    func testRegistrationSendsPayloadAndRemovesOnEmpty204() async throws {
        try await withRegistrar { registrar, _ in
            stubStatus(204)
            let token = try XCTUnwrap(ExternalPurchaseTokens(acquisition: makeToken(), services: nil).decoded.first)
            let tasks = register(token, with: registrar)
            XCTAssertTrue(MockURLProtocol.capturedRequests.isEmpty)
            XCTAssertTrue(register(token, with: registrar).isEmpty)

            let task = try XCTUnwrap(tasks.first)
            await task.value
            let request = try XCTUnwrap(MockURLProtocol.capturedRequests.first)
            XCTAssertEqual(MockURLProtocol.capturedRequests.count, 1)
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/apple/external-purchase-tokens")
            let data = try XCTUnwrap(request.httpBody)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(body["apiKey"] as? String, "test_sdk_api_key")
            XCTAssertEqual(body["externalPurchaseId"] as? String, externalPurchaseId)
            XCTAssertEqual(body["token"] as? String, token.token)
            XCTAssertEqual(body["tokenType"] as? String, "ACQUISITION")
            XCTAssertEqual(body["tokenCreationDate"] as? Int64, 1_760_000_000_000)
            XCTAssertEqual(body["bundleId"] as? String, "com.example.app")
            XCTAssertEqual(body["environment"] as? String, "sandbox")
            XCTAssertEqual(body["userId"] as? String, "user")
            XCTAssertEqual(body["persistentId"] as? String, "persistent")
            XCTAssertEqual(body["paywallSessionId"] as? String, "session")
            XCTAssertNil(body["paddleTransactionIds"])
            XCTAssertNil(registrar.retryPendingRegistrations())
        }
    }

    @MainActor
    func testRegistrationRetainsServerAndRateLimitFailuresAcrossInstances() async throws {
        try await withRegistrar { registrar, makeRegistrar in
            var events: [ExternalPurchaseTokenRegistrationCompleted] = []
            HeliumObservabilityManager.shared.unitTestTrackObserver = {
                if let event = $0 as? ExternalPurchaseTokenRegistrationCompleted { events.append(event) }
            }
            defer { HeliumObservabilityManager.shared.unitTestTrackObserver = nil }

            let token = try XCTUnwrap(ExternalPurchaseTokens(acquisition: nil, services: makeToken()).decoded.first)
            stubStatus(503)
            let transactionIds = ["txn_primary", "txn_second_try"]
            let initial = try XCTUnwrap(register(token, with: registrar, paddleTransactionIds: transactionIds).first)
            await initial.value

            stubStatus(429)
            let restarted = makeRegistrar()
            Helium.lastApiKeyUsed = "another_sdk_api_key"
            XCTAssertNil(restarted.retryPendingRegistrations())
            Helium.lastApiKeyUsed = "test_sdk_api_key"
            let retry = try XCTUnwrap(restarted.retryPendingRegistrations())
            await retry.value

            stubStatus(200)
            let final = makeRegistrar()
            let secondRetry = try XCTUnwrap(final.retryPendingRegistrations())
            await secondRetry.value
            let bodies = try MockURLProtocol.capturedRequests.map { request in
                try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? NSDictionary)
            }
            XCTAssertEqual(bodies.count, 3)
            let first = try XCTUnwrap(bodies.first)
            XCTAssertEqual(first["paddleTransactionIds"] as? [String], transactionIds)
            XCTAssertTrue(bodies.dropFirst().allSatisfy { $0.isEqual(first) })
            XCTAssertNil(makeRegistrar().retryPendingRegistrations())
            XCTAssertEqual(events.map(\.name), Array(repeating: "external_purchase_token_registration_completed", count: 3))
            XCTAssertEqual(events.map { $0.tags.map(\.rawValue).sorted() }, Array(repeating: ["web_checkout"], count: 3))
            XCTAssertEqual(events.map { $0.properties as NSDictionary }, [
                ["tokenType": "SERVICES", "outcome": "queued_retry", "httpStatus": 503, "isRetry": false, "transactionIdCount": 2],
                ["tokenType": "SERVICES", "outcome": "queued_retry", "httpStatus": 429, "isRetry": true, "transactionIdCount": 2],
                ["tokenType": "SERVICES", "outcome": "succeeded", "httpStatus": 200, "isRetry": true, "transactionIdCount": 2],
            ] as [NSDictionary])
        }
    }

    @MainActor
    func testRegistrationRetriesUnauthorizedRequestAfterRestart() async throws {
        try await withRegistrar { registrar, makeRegistrar in
            stubStatus(401)
            let token = try XCTUnwrap(ExternalPurchaseTokens(acquisition: makeToken(), services: nil).decoded.first)
            let task = try XCTUnwrap(register(token, with: registrar).first)
            await task.value

            stubStatus(200)
            let retry = try XCTUnwrap(makeRegistrar().retryPendingRegistrations())
            await retry.value
            XCTAssertEqual(MockURLProtocol.capturedRequests.count, 2)
            XCTAssertNil(makeRegistrar().retryPendingRegistrations())
        }
    }

    @MainActor
    func testRegistrationDropsRejectedRequestsAndSkipsEmptyAttempts() async throws {
        try await withRegistrar { registrar, makeRegistrar in
            var events: [ExternalPurchaseTokenRegistrationCompleted] = []
            HeliumObservabilityManager.shared.unitTestTrackObserver = {
                if let event = $0 as? ExternalPurchaseTokenRegistrationCompleted { events.append(event) }
            }
            defer { HeliumObservabilityManager.shared.unitTestTrackObserver = nil }

            stubStatus(422)
            XCTAssertTrue(registrar.register(
                [], bundleId: "com.example.app", environment: "sandbox", userId: "user",
                persistentId: "persistent", paywallSessionId: nil, apiKey: "test_sdk_api_key"
            ).isEmpty)
            XCTAssertTrue(MockURLProtocol.capturedRequests.isEmpty)
            XCTAssertTrue(events.isEmpty)

            let token = try XCTUnwrap(ExternalPurchaseTokens(acquisition: makeToken(), services: nil).decoded.first)
            let task = try XCTUnwrap(register(token, with: registrar).first)
            await task.value
            XCTAssertEqual(MockURLProtocol.capturedRequests.count, 1)
            XCTAssertNil(makeRegistrar().retryPendingRegistrations())

            stubStatus(400)
            let badRequest = try XCTUnwrap(register(token, with: registrar).first)
            await badRequest.value
            XCTAssertEqual(MockURLProtocol.capturedRequests.count, 2)
            XCTAssertNil(makeRegistrar().retryPendingRegistrations())
            XCTAssertEqual(events.map { $0.properties as NSDictionary }, [
                ["tokenType": "ACQUISITION", "outcome": "dropped", "httpStatus": 422, "isRetry": false, "transactionIdCount": 0],
                ["tokenType": "ACQUISITION", "outcome": "dropped", "httpStatus": 400, "isRetry": false, "transactionIdCount": 0],
            ] as [NSDictionary])
        }
    }

    @MainActor
    func testRegistrationTransportFailureOmitsHTTPStatus() async throws {
        try await withRegistrar { registrar, _ in
            var events: [ExternalPurchaseTokenRegistrationCompleted] = []
            HeliumObservabilityManager.shared.unitTestTrackObserver = {
                if let event = $0 as? ExternalPurchaseTokenRegistrationCompleted { events.append(event) }
            }
            defer { HeliumObservabilityManager.shared.unitTestTrackObserver = nil }

            MockURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
            let token = try XCTUnwrap(ExternalPurchaseTokens(acquisition: makeToken(), services: nil).decoded.first)
            let task = try XCTUnwrap(register(token, with: registrar).first)
            await task.value

            XCTAssertEqual(events.map { $0.properties as NSDictionary }, [
                ["tokenType": "ACQUISITION", "outcome": "queued_retry", "isRetry": false, "transactionIdCount": 0],
            ] as [NSDictionary])
        }
    }

    private func makeToken(externalPurchaseId: String? = nil) -> String {
        let externalPurchaseId = externalPurchaseId ?? self.externalPurchaseId
        let payload = #"{"externalPurchaseId":"\#(externalPurchaseId)","tokenCreationDate":1760000000000,"signature":"???"}"#
        return Data(payload.utf8).base64EncodedString()
    }

    private func stubStatus(_ statusCode: Int) {
        MockURLProtocol.requestHandler = { request in
            let response = try XCTUnwrap(HTTPURLResponse(
                url: try XCTUnwrap(request.url), statusCode: statusCode, httpVersion: nil, headerFields: nil
            ))
            return (response, Data())
        }
    }

    @MainActor
    private func register(
        _ token: DecodedExternalPurchaseToken,
        with registrar: ExternalPurchaseTokenRegistrar,
        paddleTransactionIds: [String]? = nil
    ) -> [Task<Void, Never>] {
        registrar.register(
            [token], bundleId: "com.example.app", environment: "sandbox", userId: "user",
            persistentId: "persistent", paywallSessionId: "session",
            paddleTransactionIds: paddleTransactionIds, apiKey: "test_sdk_api_key"
        )
    }

    @MainActor
    private func withRegistrar(
        _ run: (ExternalPurchaseTokenRegistrar, () -> ExternalPurchaseTokenRegistrar) async throws -> Void
    ) async throws {
        let suiteName = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: config)
        let client = HeliumPaymentAPIClient(urlSession: session)
        let originalKey = Helium.lastApiKeyUsed
        Helium.lastApiKeyUsed = "test_sdk_api_key"
        MockURLProtocol.reset()
        defer {
            session.invalidateAndCancel()
            defaults.removePersistentDomain(forName: suiteName)
            Helium.lastApiKeyUsed = originalKey
            MockURLProtocol.reset()
        }
        let storage = HeliumStorage(defaults: defaults)
        let makeRegistrar = { ExternalPurchaseTokenRegistrar(storage: storage, client: client) }
        try await run(makeRegistrar(), makeRegistrar)
    }
}
