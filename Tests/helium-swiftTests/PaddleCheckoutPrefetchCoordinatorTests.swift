import XCTest
@testable import Helium

private final class EmptyPaddleEntitlementsSource: HeliumPaymentEntitlementsSource {
    init() {
        super.init(provider: .paddle)
    }

    override func purchasedHeliumProductIds() async -> Set<String> {
        []
    }
}

@MainActor
final class PaddleCheckoutPrefetchCoordinatorTests: XCTestCase {

    func testSamePricePrefetchIsSeparateForEachSurface() async throws {
        var info = makeTestPaywallInfo()
        info.paywallUUID = "primary"
        info.webSecondTryConfig = WebSecondTryConfig(
            paywallUUID: "second", paywallID: 42, paywallTemplateName: "Second", paywallVersionUUID: "version", bundleUrl: "https://example.com/b",
            productsOfferedPaddle: ["pro_x:pri_x"], productsOfferedStripe: [], showOn: ["dismissed"]
        )
        let testSession = makeTestSession(paywallInfo: info)
        MockURLProtocol.requestHandler = bothSucceedHandler()
        coordinator.prefetch(paywallSession: testSession, priceIds: ["pri_x"], paddleClientToken: "test_xyz", iosBundleId: nil)
        coordinator.prefetch(paywallSession: testSession, priceIds: ["pri_x"], paddleClientToken: "test_xyz", iosBundleId: nil, surface: .secondTry)
        let primary = await coordinator.awaitOutcome(sessionId: testSession.sessionId, priceId: "pri_x")
        let second = await coordinator.awaitOutcome(sessionId: testSession.sessionId, priceId: "pri_x", surface: .secondTry)
        guard case .ready = primary, case .ready = second else {
            XCTFail("Expected both surfaces to be ready")
            return
        }
        let calls = MockURLProtocol.capturedRequests.filter {
            ($0.url?.absoluteString ?? "").contains("paddle/create-transaction-for-paywall")
        }
        XCTAssertEqual(calls.count, 2)
        let paywallIds = try calls.map { request -> String in
            let data = try XCTUnwrap(request.httpBody)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let paywall = try XCTUnwrap(body["paywallInfo"] as? [String: Any])
            return try XCTUnwrap(paywall["paywallUUID"] as? String)
        }
        XCTAssertEqual(Set(paywallIds), ["primary", "second"])
    }

    func testSecondTryContextRequiresCompletedPrefetch() async throws {
        let key = "pro_second:pri_second"
        var info = makeTestPaywallInfo()
        info.webSecondTryConfig = WebSecondTryConfig(
            paywallUUID: "second", paywallID: 42, paywallTemplateName: "Second", paywallVersionUUID: "version", bundleUrl: "https://example.com/b",
            productsOfferedPaddle: [key], productsOfferedStripe: [], showOn: ["dismissed"]
        )
        let paywallSession = makeTestSession(paywallInfo: info)
        let manager = ExternalWebCheckoutManager(provider: .paddle, entitlementsSource: EmptyPaddleEntitlementsSource())
        let analytics = testAnalyticsDictionary(makeTestCheckoutAnalytics(session: paywallSession, provider: .paddle))
        let price = ServerProductPrice(
            id: "pro_second", priceId: "pri_second", formattedPrice: "$9.99", localizedTitle: "Test",
            localizedDescription: nil, currency: "USD", value: 9.99, currencySymbol: "$",
            duration: "Month", productType: "subscription", subscriptionPeriod: "month", subscription: nil,
            defaultDiscountId: nil
        )
        HeliumFetchedConfigManager.shared.setPreviewServerProducts(stripeProducts: nil, paddleProducts: [key: price], paddleClientToken: "test_xyz")
        XCTAssertNil(manager.readySecondTry(paywallSession: paywallSession, entitledBefore: [], analytics: analytics))
        configureSharedCheckoutFlow(session: paywallSession, priceIds: [], countryCode: "US")
        defer { cleanupSharedCheckoutFlow(session: paywallSession) }
        PaddleCheckoutPrefetchCoordinator.shared.prefetch(paywallSession: paywallSession, compositeKeys: [key], surface: .secondTry)
        let outcome = await PaddleCheckoutPrefetchCoordinator.shared.awaitOutcome(sessionId: paywallSession.sessionId, priceId: "pri_second", surface: .secondTry)
        guard case .ready = outcome else { return XCTFail("Expected ready outcome") }
        let second = try XCTUnwrap(manager.readySecondTry(paywallSession: paywallSession, entitledBefore: [], analytics: analytics))
        let context = try XCTUnwrap(second.context["perPaywallCtx"] as? [String: Any])
        XCTAssertEqual(context["initialPaddleProduct"] as? String, key)
        XCTAssertEqual(context["productsOfferedPaddle"] as? [String], [key])
        let bootstraps = try XCTUnwrap(context["paddleBootstraps"] as? [String: Any])
        XCTAssertNotNil(bootstraps["pri_second"])
        XCTAssertNil(manager.readySecondTry(paywallSession: paywallSession, entitledBefore: ["pro_second:pri_other"], analytics: analytics))
    }

    func testSecondTryRejectsMixedProviderProductsWithReadyPaddlePrefetch() async throws {
        let key = "pro_second:pri_second"
        var info = makeTestPaywallInfo()
        info.webSecondTryConfig = WebSecondTryConfig(
            paywallUUID: "second", paywallID: 42, paywallTemplateName: "Second", paywallVersionUUID: "version", bundleUrl: "https://example.com/b",
            productsOfferedPaddle: [key], productsOfferedStripe: ["prod_b:price_b"], showOn: ["dismissed"]
        )
        let session = makeTestSession(paywallInfo: info)
        let manager = ExternalWebCheckoutManager(provider: .paddle, entitlementsSource: EmptyPaddleEntitlementsSource())
        HeliumFetchedConfigManager.shared.setPreviewServerProducts(stripeProducts: nil, paddleProducts: [key: testPaddlePrice("pri_second")], paddleClientToken: "test_xyz")
        configureSharedCheckoutFlow(session: session, priceIds: [], countryCode: "US")
        defer { cleanupSharedCheckoutFlow(session: session) }
        PaddleCheckoutPrefetchCoordinator.shared.prefetch(paywallSession: session, compositeKeys: [key], surface: .secondTry)
        let outcome = await PaddleCheckoutPrefetchCoordinator.shared.awaitOutcome(sessionId: session.sessionId, priceId: "pri_second", surface: .secondTry)
        guard case .ready = outcome else { return XCTFail("Expected ready outcome") }
        let analytics = testAnalyticsDictionary(makeTestCheckoutAnalytics(session: session, provider: .paddle))
        XCTAssertNil(manager.readySecondTry(paywallSession: session, entitledBefore: [], analytics: analytics))
    }

    func testStripeSecondTryRejectsMixedProductsEvenWithReadyPaddlePrefetch() async throws {
        let paddleKey = "pro_second:pri_second"
        let stripeKey = "prod_second:price_second"
        var info = makeTestPaywallInfo()
        info.webSecondTryConfig = WebSecondTryConfig(
            paywallUUID: "second", paywallID: 42, paywallTemplateName: "Second", paywallVersionUUID: "version", bundleUrl: "https://example.com/b",
            productsOfferedPaddle: [paddleKey], productsOfferedStripe: [stripeKey], showOn: ["dismissed"]
        )
        let session = makeTestSession(paywallInfo: info)
        let manager = ExternalWebCheckoutManager(provider: .stripe, entitlementsSource: HeliumPaymentEntitlementsSource(provider: .stripe))
        HeliumFetchedConfigManager.shared.setPreviewServerProducts(stripeProducts: [stripeKey: testPaddlePrice("price_second")], paddleProducts: [paddleKey: testPaddlePrice("pri_second")], paddleClientToken: "test_xyz")
        configureSharedCheckoutFlow(session: session, priceIds: [], countryCode: "US")
        defer {
            cleanupSharedCheckoutFlow(session: session)
            HeliumFetchedConfigManager.reset()
        }
        PaddleCheckoutPrefetchCoordinator.shared.prefetch(paywallSession: session, compositeKeys: [paddleKey], surface: .secondTry)
        let outcome = await PaddleCheckoutPrefetchCoordinator.shared.awaitOutcome(sessionId: session.sessionId, priceId: "pri_second", surface: .secondTry)
        guard case .ready = outcome else { return XCTFail("Expected ready outcome") }
        let analytics = testAnalyticsDictionary(makeTestCheckoutAnalytics(session: session, provider: .stripe))
        XCTAssertNil(manager.readySecondTry(paywallSession: session, entitledBefore: [], analytics: analytics))

        info.webSecondTryConfig = WebSecondTryConfig(
            paywallUUID: "second", paywallID: 42, paywallTemplateName: "Second", paywallVersionUUID: "version", bundleUrl: "https://example.com/b",
            productsOfferedPaddle: [], productsOfferedStripe: [stripeKey], showOn: ["dismissed"]
        )
        let stripeOnly = makeTestSession(paywallInfo: info)
        XCTAssertNotNil(manager.readySecondTry(paywallSession: stripeOnly, entitledBefore: [], analytics: analytics))
    }

    func testSecondTryContextOmitsAlreadyEntitledProduct() async throws {
        let key = "pro_second:pri_second_owned"
        var info = makeTestPaywallInfo()
        info.webSecondTryConfig = WebSecondTryConfig(
            paywallUUID: "second", paywallID: 42, paywallTemplateName: "Second", paywallVersionUUID: "version", bundleUrl: "https://example.com/b",
            productsOfferedPaddle: [key], productsOfferedStripe: [], showOn: ["dismissed"]
        )
        let paywallSession = makeTestSession(paywallInfo: info)
        let manager = ExternalWebCheckoutManager(provider: .paddle, entitlementsSource: EmptyPaddleEntitlementsSource())
        HeliumFetchedConfigManager.shared.setPreviewServerProducts(stripeProducts: nil, paddleProducts: [key: testPaddlePrice("pri_second_owned")], paddleClientToken: "test_xyz")
        configureSharedCheckoutFlow(session: paywallSession, priceIds: [], alreadyEntitledPriceId: "pri_second_owned")
        defer { cleanupSharedCheckoutFlow(session: paywallSession) }
        PaddleCheckoutPrefetchCoordinator.shared.prefetch(paywallSession: paywallSession, compositeKeys: [key], surface: .secondTry)
        let outcome = await PaddleCheckoutPrefetchCoordinator.shared.awaitOutcome(sessionId: paywallSession.sessionId, priceId: "pri_second_owned", surface: .secondTry)
        guard case .alreadyEntitled = outcome else { return XCTFail("Expected already-entitled outcome") }
        XCTAssertNil(manager.readySecondTry(paywallSession: paywallSession, entitledBefore: [], analytics: testAnalyticsDictionary(makeTestCheckoutAnalytics(session: paywallSession, provider: .paddle))))
    }

    func testSecondTryContextOmitsFailedPrefetch() async throws {
        let key = "pro_second:pri_error"
        var info = makeTestPaywallInfo()
        info.webSecondTryConfig = WebSecondTryConfig(
            paywallUUID: "second", paywallID: 42, paywallTemplateName: "Second", paywallVersionUUID: "version", bundleUrl: "https://example.com/b",
            productsOfferedPaddle: [key], productsOfferedStripe: [], showOn: ["dismissed"]
        )
        let paywallSession = makeTestSession(paywallInfo: info)
        let manager = ExternalWebCheckoutManager(provider: .paddle, entitlementsSource: EmptyPaddleEntitlementsSource())
        HeliumFetchedConfigManager.shared.setPreviewServerProducts(stripeProducts: nil, paddleProducts: [key: testPaddlePrice("pri_error")], paddleClientToken: "test_xyz")
        configureSharedCheckoutFlow(session: paywallSession, priceIds: [])
        defer { cleanupSharedCheckoutFlow(session: paywallSession) }
        MockURLProtocol.requestHandler = { _ in throw NSError(domain: "test", code: 1) }
        PaddleCheckoutPrefetchCoordinator.shared.prefetch(paywallSession: paywallSession, compositeKeys: [key], surface: .secondTry)
        let outcome = await PaddleCheckoutPrefetchCoordinator.shared.awaitOutcome(sessionId: paywallSession.sessionId, priceId: "pri_error", surface: .secondTry)
        guard case .failed = outcome else { return XCTFail("Expected failed outcome") }
        XCTAssertNil(manager.readySecondTry(paywallSession: paywallSession, entitledBefore: [], analytics: testAnalyticsDictionary(makeTestCheckoutAnalytics(session: paywallSession, provider: .paddle))))
    }

    private var testSession: PaywallSession!

    private func testPaddlePrice(_ priceId: String) -> ServerProductPrice {
        ServerProductPrice(id: "pro_second", priceId: priceId, formattedPrice: "$9.99", localizedTitle: "Test",
                           localizedDescription: nil, currency: "USD", value: 9.99, currencySymbol: "$",
                           duration: "Month", productType: "subscription", subscriptionPeriod: "month", subscription: nil,
                           defaultDiscountId: nil)
    }

    func testPaywallOpenPrefetchesSecondTryOnlyForPaddlePrimaryAndPaddleOnlySecondTry() async throws {
        HeliumFetchedConfigManager.shared.setPreviewServerProducts(stripeProducts: nil, paddleProducts: [:], paddleClientToken: "test_xyz")
        MockURLProtocol.requestHandler = bothSucceedHandler()
        let lock = NSLock()
        var events: [any HeliumObservabilityEvent] = []
        HeliumObservabilityManager.shared.unitTestTrackObserver = { event in lock.withLock { events.append(event) } }
        defer { HeliumObservabilityManager.shared.unitTestTrackObserver = nil }
        let identity = HeliumIdentityManager.shared
        let previousTraits = identity.getUserTraits()
        identity.setCustomUserTraits(HeliumUserTraits(["cohort": "identified", "source": "account"]))
        defer { identity.setCustomUserTraits(previousTraits) }
        for (primaryPaddle, secondStripe, expectSecond) in [(true, false, true), (false, false, false), (true, true, false)] {
            var info = makeTestPaywallInfo()
            info.webProductsOfferedPaddle = primaryPaddle ? ["pro_a:pri_a"] : []
            info.webSecondTryConfig = WebSecondTryConfig(
                paywallUUID: "b", paywallVersionUUID: "v", bundleUrl: "https://example.com/b",
                productsOfferedPaddle: ["pro_b:pri_b"], productsOfferedStripe: secondStripe ? ["prod_b:price_b"] : [], showOn: ["dismissed"]
            )
            let session = makeTestSession(paywallInfo: info)
            defer { ActivePaywallSessions.remove(sessionId: session.sessionId) }
            ActivePaywallSessions.publishTraits(HeliumUserTraits.forPaywall(
                triggerName: session.trigger,
                presentationTraits: HeliumUserTraits(["cohort": "presentation", "score": 3, "invalid": Double.infinity])
            ), sessionId: session.sessionId)
            ActivePaywallSessions.markOpen(sessionId: session.sessionId)
            coordinator.startPrefetchIfReady(paywallSession: session)
            let result = await coordinator.awaitOutcome(sessionId: session.sessionId, priceId: "pri_b", surface: .secondTry)
            if expectSecond {
                guard case .ready = result else { return XCTFail("Expected second-try prefetch") }
                let primary = await coordinator.awaitOutcome(sessionId: session.sessionId, priceId: "pri_a")
                guard case .ready = primary else { return XCTFail("Expected primary prefetch") }
                let requests = MockURLProtocol.capturedRequests.filter {
                    $0.url?.path.hasSuffix("/paddle/create-transaction-for-paywall") == true
                }
                XCTAssertEqual(requests.count, 2)
                for request in requests {
                    let body = try XCTUnwrap(request.httpBody)
                    let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                    let traits = try XCTUnwrap(payload["customPaywallTraits"] as? [String: Any])
                    XCTAssertEqual(traits["trigger"] as? String, session.trigger)
                    XCTAssertNotNil(traits["hlm_hasActiveAppStoreSubscription"] as? Bool)
                    XCTAssertEqual(traits["cohort"] as? String, "presentation")
                    XCTAssertEqual(traits["source"] as? String, "account")
                    XCTAssertEqual(traits["score"] as? Int, 3)
                    XCTAssertNil(traits["invalid"])
                }
                let secondEvents = lock.withLock { events.filter { ($0.properties["priceId"] as? String) == "pri_b" || ($0.properties["priceIds"] as? [String]) == ["pri_b"] } }
                XCTAssertEqual(secondEvents.count, 4)
                XCTAssertTrue(secondEvents.allSatisfy { ($0.properties["isSecondTry"] as? Bool) == true })
            } else {
                guard case .notStarted = result else { return XCTFail("Unexpected second-try prefetch") }
            }
            await coordinator.cancelAllAndAwait()
        }
    }
    func testOpenAndPublishedTraitsStartPrefetchOnceInEitherOrder() async throws {
        HeliumFetchedConfigManager.shared.setPreviewServerProducts(stripeProducts: nil, paddleProducts: [:], paddleClientToken: "test_xyz")
        MockURLProtocol.requestHandler = bothSucceedHandler()

        for openFirst in [true, false] {
            let session = checkoutFlowSession(productKeys: ["pro_a:pri_a"])
            defer { ActivePaywallSessions.remove(sessionId: session.sessionId) }
            let traits = HeliumUserTraits(["cohort": openFirst ? "open_first" : "publish_first"])
            let publish = {
                ActivePaywallSessions.publishTraits(traits, sessionId: session.sessionId)
                self.coordinator.startPrefetchIfReady(paywallSession: session)
            }
            let open = {
                ActivePaywallSessions.markOpen(sessionId: session.sessionId)
                self.coordinator.startPrefetchIfReady(paywallSession: session)
            }

            if openFirst {
                open()
                XCTAssertNil(ActivePaywallSessions.traits(sessionId: session.sessionId))
            } else {
                publish()
            }

            let beforeBoth = await coordinator.awaitOutcome(sessionId: session.sessionId, priceId: "pri_a")
            guard case .notStarted = beforeBoth else { return XCTFail("Prefetch started without both signals") }

            if openFirst {
                publish()
            } else {
                ActivePaywallSessions.publishTraits(
                    HeliumUserTraits(["cohort": "must_not_replace_snapshot"]),
                    sessionId: session.sessionId
                )
                open()
            }
            coordinator.startPrefetchIfReady(paywallSession: session)

            let afterBoth = await coordinator.awaitOutcome(sessionId: session.sessionId, priceId: "pri_a")
            guard case .ready = afterBoth else { return XCTFail("Expected prefetch after both signals") }

            let requests = MockURLProtocol.capturedRequests.filter {
                $0.url?.path.hasSuffix("/paddle/create-transaction-for-paywall") == true
            }
            XCTAssertEqual(requests.count, 1)
            let body = try XCTUnwrap(try XCTUnwrap(requests.first).httpBody)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let sentTraits = try XCTUnwrap(payload["customPaywallTraits"] as? [String: Any])
            XCTAssertEqual(sentTraits["cohort"] as? String, openFirst ? "open_first" : "publish_first")

            coordinator.cancelForSession(sessionId: session.sessionId)
            MockURLProtocol.reset()
            MockURLProtocol.requestHandler = bothSucceedHandler()
        }
    }

    func testCloseBeforeTraitsArePublishedDoesNotStartPrefetch() async {
        HeliumFetchedConfigManager.shared.setPreviewServerProducts(stripeProducts: nil, paddleProducts: [:], paddleClientToken: "test_xyz")
        MockURLProtocol.requestHandler = bothSucceedHandler()
        let session = checkoutFlowSession(productKeys: ["pro_a:pri_a"])
        defer { ActivePaywallSessions.remove(sessionId: session.sessionId) }

        ActivePaywallSessions.markOpen(sessionId: session.sessionId)
        coordinator.startPrefetchIfReady(paywallSession: session)
        ActivePaywallSessions.remove(sessionId: session.sessionId)
        coordinator.cancelForSession(sessionId: session.sessionId)
        ActivePaywallSessions.publishTraits(HeliumUserTraits(["cohort": "late"]), sessionId: session.sessionId)
        coordinator.startPrefetchIfReady(paywallSession: session)

        let outcome = await coordinator.awaitOutcome(sessionId: session.sessionId, priceId: "pri_a")
        guard case .notStarted = outcome else { return XCTFail("Late publication started prefetch after close") }
    }

    private var testSessionId: String { testSession.sessionId }

    private var session: URLSession!
    private var banditClient: HeliumPaymentAPIClient!
    private var bffClient: PaddleBFFClient!
    private var coordinator: PaddleCheckoutPrefetchCoordinator!

    override func setUp() {
        super.setUp()

        resetPreviewConfiguration()
        testSession = makeTestSession()

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        session = URLSession(configuration: config)
        banditClient = HeliumPaymentAPIClient(urlSession: session)
        bffClient = PaddleBFFClient(urlSession: session)
        coordinator = PaddleCheckoutPrefetchCoordinator(
            banditClient: banditClient,
            bffClient: bffClient
        )

        Helium.lastApiKeyUsed = "test_api_key_for_coordinator"
        MockURLProtocol.reset()
    }

    override func tearDown() async throws {
        // Wait for in-flight prefetches to stop before resetting MockURLProtocol's
        // static state to avoid flaky cross-test request capture.
        await coordinator.cancelAllAndAwait()
        MockURLProtocol.reset()
        HeliumFetchedConfigManager.reset()
        resetPreviewConfiguration()
        Helium.lastApiKeyUsed = nil
        try await super.tearDown()
    }

    private func resetPreviewConfiguration() {
        let store = HeliumPreviewConfigurationStore.shared
        store.configureBeforeEachPreview = false
        store.forceExternalCheckoutSimulation = true
        store.forcePaddleCaConsentModal = false
        store.showCaliforniaConsentModal = false
        store.purchaseMode = .simulated
    }

    private func setPreviewPurchaseMode(_ mode: HeliumPreviewPurchaseMode) {
        let store = HeliumPreviewConfigurationStore.shared
        store.forceExternalCheckoutSimulation = false
        store.purchaseMode = mode
    }

    private func checkoutFlowSession(
        productKeys: [String],
        browserStyle: WebCheckoutBrowserStyle? = nil
    ) -> PaywallSession {
        var paywallInfo = makeTestPaywallInfo()
        paywallInfo.webProductsOfferedPaddle = productKeys
        paywallInfo.webCheckoutBrowserStyle = browserStyle
        paywallInfo.additionalPaywallFields = JSON([
            "webPaywallBundleUrl": "https://bundles.clickthrough.to/test.html",
        ])
        return makeTestSession(paywallInfo: paywallInfo)
    }

    private func configureSharedCheckoutFlow(
        session: PaywallSession,
        priceIds: [String],
        alreadyEntitledPriceId: String? = nil,
        countryCode: Any = "MX"
    ) {
        URLProtocol.registerClass(MockURLProtocol.self)
        MockURLProtocol.reset()
        Helium.lastApiKeyUsed = "test_api_key_for_checkout_flow"
        Helium.config.enableExternalWebCheckout(
            redirectURL: "myapp://checkout/return",
            paymentProcessors: .all
        )
        MockURLProtocol.requestHandler = { request in
            let response: HTTPURLResponse
            let body: Data
            if request.url?.path.hasSuffix("paddle/create-transaction-for-paywall") == true {
                let requestBody = try XCTUnwrap(request.httpBody)
                let payload = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: requestBody) as? [String: Any]
                )
                let priceId = try XCTUnwrap(payload["priceId"] as? String)
                if priceId == alreadyEntitledPriceId {
                    response = HTTPURLResponse(
                        url: try XCTUnwrap(request.url),
                        statusCode: 409,
                        httpVersion: nil,
                        headerFields: nil
                    )!
                    body = self.banditDuplicateBody().data(using: .utf8)!
                } else {
                    response = HTTPURLResponse(
                        url: try XCTUnwrap(request.url),
                        statusCode: 200,
                        httpVersion: nil,
                        headerFields: nil
                    )!
                    body = self.banditSuccessBody(transactionId: "txn_\(priceId)")
                        .data(using: .utf8)!
                }
                return (response, body)
            }
            if request.url?.path.hasSuffix("/transaction-checkout") == true {
                let requestBody = try XCTUnwrap(request.httpBody)
                let payload = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: requestBody) as? [String: Any]
                )
                let data = try XCTUnwrap(payload["data"] as? [String: Any])
                let transactionId = try XCTUnwrap(data["transaction_id"] as? String)
                response = HTTPURLResponse(
                    url: try XCTUnwrap(request.url),
                    statusCode: 201,
                    httpVersion: nil,
                    headerFields: nil
                )!
                body = try self.bffBody(
                    checkoutId: "che_\(transactionId)",
                    transactionId: transactionId,
                    countryCode: countryCode
                ).data(using: .utf8)!
                return (response, body)
            }
            throw NSError(domain: "test", code: 0)
        }

        ActivePaywallSessions.markOpen(sessionId: session.sessionId)
        PaddleCheckoutPrefetchCoordinator.shared.prefetch(
            paywallSession: session,
            priceIds: priceIds,
            paddleClientToken: "live_xyz",
            iosBundleId: nil
        )
    }

    private func cleanupSharedCheckoutFlow(session: PaywallSession) {
        ActivePaywallSessions.remove(sessionId: session.sessionId)
        PaddleCheckoutPrefetchCoordinator.shared.cancelForSession(sessionId: session.sessionId)
        MockURLProtocol.reset()
        URLProtocol.unregisterClass(MockURLProtocol.self)
        Helium.config.clearExternalWebCheckoutForTesting()
        Helium.lastApiKeyUsed = nil
    }

    // MARK: - Response stubs

    private func banditSuccessBody(transactionId: String, knownCustomer: Bool = true) -> String {
        return """
        {
            "transactionId": "\(transactionId)",
            "paddleCustomerId": "ctm_test",
            "isKnownCustomer": \(knownCustomer),
            "requestId": "req_\(transactionId)"
        }
        """
    }

    private func banditDuplicateBody() -> String {
        return """
        {
            "error": {
                "type": "request_error",
                "code": "duplicate_subscription",
                "detail": "You already have an active subscription for this product"
            }
        }
        """
    }

    private func bffSuccessBody(checkoutId: String, transactionId: String) -> String {
        return """
        {
            "data": {
                "id": "\(checkoutId)",
                "transaction_id": "\(transactionId)",
                "status": "draft",
                "ip_geo_country_code": "US"
            }
        }
        """
    }

    private func bffBody(
        checkoutId: String,
        transactionId: String,
        countryCode: Any = "US",
        includesCountryCode: Bool = true,
        postalCode: String? = nil
    ) throws -> String {
        var data: [String: Any] = [
            "id": checkoutId,
            "transaction_id": transactionId,
            "status": "draft",
        ]
        if includesCountryCode {
            data["ip_geo_country_code"] = countryCode
        }
        if let postalCode {
            data["ip_geo_postal_code"] = postalCode
        }
        let body = try JSONSerialization.data(withJSONObject: ["data": data])
        return String(data: body, encoding: .utf8)!
    }

    private func prefetchOutcome(
        body: String,
        trigger: String = "test_trigger",
        priceId: String,
        paddleClientToken: String = "live_xyz"
    ) async -> PaddlePrefetchOutcome {
        let session = makeTestSession(trigger: trigger)
        MockURLProtocol.requestHandler = { request in
            let url = request.url!.absoluteString
            if url.contains("/paddle/create-transaction-for-paywall") {
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, self.banditSuccessBody(transactionId: "txn_country").data(using: .utf8)!)
            } else if url.contains("/transaction-checkout") {
                let response = HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!
                return (response, body.data(using: .utf8)!)
            }
            throw NSError(domain: "test", code: 0)
        }
        coordinator.prefetch(
            paywallSession: session,
            priceIds: [priceId],
            paddleClientToken: paddleClientToken,
            iosBundleId: nil
        )
        return await coordinator.awaitOutcome(sessionId: session.sessionId, priceId: priceId)
    }

    private func makeBandit(transactionId: String = "txn_x") -> PaddleCreateTransactionForPaywallResponse {
        return PaddleCreateTransactionForPaywallResponse(
            transactionId: transactionId,
            paddleCustomerId: nil,
            isKnownCustomer: false,
            requestId: "req_x"
        )
    }

    private func makePaddle() -> PaddleTransactionCheckoutResult {
        return PaddleTransactionCheckoutResult(
            rawBody: "{}".data(using: .utf8)!,
            checkoutId: "che_x",
            transactionId: "txn_x"
        )
    }

    private func bothSucceedHandler(transactionId: String = "txn_for_pri_x") -> ((URLRequest) throws -> (HTTPURLResponse, Data?)) {
        return { request in
            let url = request.url!.absoluteString
            if url.contains("/paddle/create-transaction-for-paywall") {
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, self.banditSuccessBody(transactionId: transactionId).data(using: .utf8)!)
            } else if url.contains("/transaction-checkout") {
                let response = HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!
                return (response, self.bffSuccessBody(checkoutId: "che_session_x", transactionId: transactionId).data(using: .utf8)!)
            }
            throw NSError(domain: "PaddleCheckoutPrefetchCoordinatorTests", code: 0,
                          userInfo: [NSLocalizedDescriptionKey: "Unexpected URL: \(url)"])
        }
    }

    // MARK: - Happy path

    func testAwaitOutcome_returnsReady_whenBothCallsSucceed() async throws {
        MockURLProtocol.requestHandler = bothSucceedHandler()

        coordinator.prefetch(
            paywallSession: testSession,
            priceIds: ["pri_x"],
            paddleClientToken: "live_xyz",
            iosBundleId: "com.example.test"
        )

        let outcome = await coordinator.awaitOutcome(sessionId: testSessionId, priceId: "pri_x")

        guard case .ready(let bandit, let paddle) = outcome else {
            XCTFail("Expected .ready, got \(outcome)")
            return
        }
        XCTAssertEqual(bandit.transactionId, "txn_for_pri_x")
        XCTAssertEqual(bandit.paddleCustomerId, "ctm_test")
        XCTAssertTrue(bandit.isKnownCustomer)
        XCTAssertEqual(paddle.checkoutId, "che_session_x")
        XCTAssertEqual(paddle.transactionId, "txn_for_pri_x")
        XCTAssertGreaterThan(paddle.rawBody.count, 0)
    }

    /// With the consent modal enabled, a CA-range ip_geo postal resolves
    /// `.ready` and the postal survives into the bundle ctx bootstrap.
    func testAwaitOutcome_returnsReady_whenBFFReportsCaliforniaPostal() async throws {
        HeliumFetchedConfigManager.shared.setFeatureFlagsForTesting(JSON(["caConsentModalEnabled": true]))
        MockURLProtocol.requestHandler = { request in
            let url = request.url!.absoluteString
            if url.contains("/paddle/create-transaction-for-paywall") {
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, self.banditSuccessBody(transactionId: "txn_ca").data(using: .utf8)!)
            } else if url.contains("/transaction-checkout") {
                let body = """
                {
                    "data": {
                        "id": "che_ca",
                        "transaction_id": "txn_ca",
                        "status": "draft",
                        "ip_geo_country_code": " us ",
                        "ip_geo_postal_code": "90210"
                    }
                }
                """
                let response = HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!
                return (response, body.data(using: .utf8)!)
            }
            throw NSError(domain: "test", code: 0)
        }

        coordinator.prefetch(paywallSession: testSession, priceIds: ["pri_ca"], paddleClientToken: "live_xyz", iosBundleId: nil)
        let outcome = await coordinator.awaitOutcome(sessionId: testSessionId, priceId: "pri_ca")

        guard case .ready(_, let paddle) = outcome else {
            XCTFail("California buyers must resolve .ready when the consent modal is enabled; got \(outcome)")
            return
        }
        XCTAssertEqual(paddle.checkoutId, "che_ca")
        let map = try XCTUnwrap(
            PaddleCheckoutPrefetchCoordinator.encodeBootstrapsToCtx(outcomesByPriceId: ["pri_ca": outcome])
        )
        let data = try XCTUnwrap(
            ((map["pri_ca"] as? [String: Any])?["paddleCheckoutResponse"] as? [String: Any])?["data"] as? [String: Any]
        )
        XCTAssertEqual(data["ip_geo_postal_code"] as? String, "90210")
    }

    // MARK: - California ip_geo block

    func testAwaitOutcome_blocksCaliforniaPostal_whenModalFlagOff() async throws {
        // caConsentModalEnabled defaults off, so a CA ip_geo postal is blocked.
        MockURLProtocol.requestHandler = { request in
            let url = request.url!.absoluteString
            if url.contains("/paddle/create-transaction-for-paywall") {
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, self.banditSuccessBody(transactionId: "txn_ca").data(using: .utf8)!)
            } else if url.contains("/transaction-checkout") {
                let body = """
                { "data": { "id": "che_ca", "transaction_id": "txn_ca", "status": "draft", "ip_geo_country_code": "US", "ip_geo_postal_code": "90210" } }
                """
                let response = HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!
                return (response, body.data(using: .utf8)!)
            }
            throw NSError(domain: "test", code: 0)
        }

        coordinator.prefetch(paywallSession: testSession, priceIds: ["pri_ca"], paddleClientToken: "live_xyz", iosBundleId: nil)
        let outcome = await coordinator.awaitOutcome(sessionId: testSessionId, priceId: "pri_ca")

        guard case .failed(let error) = outcome else {
            XCTFail("CA buyer must be blocked when the consent modal is off; got \(outcome)")
            return
        }
        let caError = try XCTUnwrap(error as? PaddleCaliforniaBlocked)
        XCTAssertEqual(caError.postalCode, "90210")
    }

    func testCaliforniaPostalCode_acceptsNormalizedUSCountry() throws {
        let body = try bffBody(
            checkoutId: "che_ca",
            transactionId: "txn_ca",
            countryCode: " us ",
            postalCode: "90210"
        ).data(using: .utf8)!

        XCTAssertEqual(
            PaddleCheckoutPrefetchCoordinator.californiaPostalCode(in: body),
            "90210"
        )
    }

    func testAwaitOutcome_doesNotBlock_whenNonCaliforniaPostal_andFlagOff() async throws {
        // Flag off, but a non-CA ip_geo postal is never blocked.
        MockURLProtocol.requestHandler = { request in
            let url = request.url!.absoluteString
            if url.contains("/paddle/create-transaction-for-paywall") {
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, self.banditSuccessBody(transactionId: "txn_ny").data(using: .utf8)!)
            } else if url.contains("/transaction-checkout") {
                let body = """
                { "data": { "id": "che_ny", "transaction_id": "txn_ny", "status": "draft", "ip_geo_country_code": "US", "ip_geo_postal_code": "10001" } }
                """
                let response = HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!
                return (response, body.data(using: .utf8)!)
            }
            throw NSError(domain: "test", code: 0)
        }

        coordinator.prefetch(paywallSession: testSession, priceIds: ["pri_ny"], paddleClientToken: "live_xyz", iosBundleId: nil)
        let outcome = await coordinator.awaitOutcome(sessionId: testSessionId, priceId: "pri_ny")

        guard case .ready = outcome else {
            XCTFail("non-California buyer must resolve .ready; got \(outcome)")
            return
        }
    }

    func testAwaitOutcome_allowsOnlyNormalizedUSCountryAndBlocksMissingOrNonUSCountry() async throws {
        for (priceId, countryCode, shouldPass) in [
            ("pri_us", "US", true),
            ("pri_lowercase", " us ", true),
            ("pri_mx", "MX", false),
        ] {
            let body = try bffBody(
                checkoutId: "che_\(priceId)",
                transactionId: "txn_country",
                countryCode: countryCode
            )
            let outcome = await prefetchOutcome(body: body, priceId: priceId)
            if shouldPass {
                guard case .ready = outcome else {
                    XCTFail("\(countryCode) must be allowed; got \(outcome)")
                    continue
                }
            } else {
                guard case .failed(let error) = outcome else {
                    XCTFail("\(countryCode) must be blocked; got \(outcome)")
                    continue
                }
                XCTAssertEqual((error as? PaddleNonUSBuyerBlocked)?.countryCode, countryCode)
            }
        }

        let missingBody = try bffBody(
            checkoutId: "che_missing",
            transactionId: "txn_country",
            includesCountryCode: false
        )
        let missingOutcome = await prefetchOutcome(body: missingBody, priceId: "pri_missing")
        guard case .failed(let missingError) = missingOutcome else {
            XCTFail("Missing country must be blocked; got \(missingOutcome)")
            return
        }
        guard let missingBlocked = missingError as? PaddleNonUSBuyerBlocked else {
            XCTFail("Missing country must fail with PaddleNonUSBuyerBlocked; got \(missingError)")
            return
        }
        XCTAssertNil(missingBlocked.countryCode)

        let nullBody = try bffBody(
            checkoutId: "che_null",
            transactionId: "txn_country",
            countryCode: NSNull()
        )
        let nullOutcome = await prefetchOutcome(body: nullBody, priceId: "pri_null")
        guard case .failed(let nullError) = nullOutcome else {
            XCTFail("Null country must be blocked; got \(nullOutcome)")
            return
        }
        guard let nullBlocked = nullError as? PaddleNonUSBuyerBlocked else {
            XCTFail("Null country must fail with PaddleNonUSBuyerBlocked; got \(nullError)")
            return
        }
        XCTAssertNil(nullBlocked.countryCode)
    }

    func testAwaitOutcome_blocksEUCountryByDefault_whenSupportedCountriesAbsentOrEmpty() async throws {
        for (priceId, countryCode) in [
            ("pri_de_off", "DE"),
            ("pri_fr_off", "FR"),
            ("pri_no_off", "NO"),
        ] {
            let body = try bffBody(
                checkoutId: "che_\(priceId)",
                transactionId: "txn_country",
                countryCode: countryCode
            )
            let outcome = await prefetchOutcome(body: body, priceId: priceId)
            guard case .failed(let error) = outcome else {
                XCTFail("\(countryCode) must be blocked when paddleSupportedCountries is absent; got \(outcome)")
                continue
            }
            XCTAssertEqual((error as? PaddleNonUSBuyerBlocked)?.countryCode, countryCode)
        }

        var emptyConfig = makeTestConfig(triggers: [:])
        emptyConfig.paddleSupportedCountries = []
        injectConfig(emptyConfig)
        let deBody = try bffBody(checkoutId: "che_de_empty", transactionId: "txn_country", countryCode: "DE")
        let deOutcome = await prefetchOutcome(body: deBody, priceId: "pri_de_empty")
        guard case .failed(let deError) = deOutcome else {
            XCTFail("DE must be blocked when paddleSupportedCountries is empty; got \(deOutcome)")
            return
        }
        XCTAssertEqual((deError as? PaddleNonUSBuyerBlocked)?.countryCode, "DE")

        let usBody = try bffBody(checkoutId: "che_us_empty", transactionId: "txn_country", countryCode: "US")
        let usOutcome = await prefetchOutcome(body: usBody, priceId: "pri_us_empty")
        guard case .ready = usOutcome else {
            XCTFail("US must remain allowed when paddleSupportedCountries is empty; got \(usOutcome)")
            return
        }
    }

    func testAwaitOutcome_allowsServerSentSupportedCountriesAndBlocksOthers() async throws {
        var config = makeTestConfig(triggers: [:])
        config.paddleSupportedCountries = ["us", " de ", "FR", "NO", "  ", "INVALID"]
        injectConfig(config)

        for (priceId, countryCode, shouldPass) in [
            ("pri_us_on", "US", true),
            ("pri_de_on", " de ", true),
            ("pri_fr_on", "FR", true),
            ("pri_no_on", "NO", true),
            ("pri_it_on", "IT", false),
            ("pri_mx_on", "MX", false),
            ("pri_jp_on", "JP", false),
        ] {
            let body = try bffBody(
                checkoutId: "che_\(priceId)",
                transactionId: "txn_country",
                countryCode: countryCode
            )
            let outcome = await prefetchOutcome(body: body, priceId: priceId)
            if shouldPass {
                guard case .ready = outcome else {
                    XCTFail("\(countryCode) must be allowed when present in paddleSupportedCountries; got \(outcome)")
                    continue
                }
            } else {
                guard case .failed(let error) = outcome else {
                    XCTFail("\(countryCode) must be blocked when absent from paddleSupportedCountries; got \(outcome)")
                    continue
                }
                XCTAssertEqual((error as? PaddleNonUSBuyerBlocked)?.countryCode, countryCode)
            }
        }

        let missingBody = try bffBody(
            checkoutId: "che_missing_on",
            transactionId: "txn_country",
            includesCountryCode: false
        )
        let missingOutcome = await prefetchOutcome(body: missingBody, priceId: "pri_missing_on")
        guard case .failed(let missingError) = missingOutcome else {
            XCTFail("Missing country must still be blocked when paddleSupportedCountries is set; got \(missingOutcome)")
            return
        }
        XCTAssertNil((missingError as? PaddleNonUSBuyerBlocked)?.countryCode)
    }

    func testNormalizedPaddleSupportedCountries_andOnLaunchDecoding() throws {
        XCTAssertEqual(PaddleCheckoutPrefetchCoordinator.normalizedSupportedCountries(nil), ["US"])
        XCTAssertEqual(PaddleCheckoutPrefetchCoordinator.normalizedSupportedCountries([]), ["US"])
        XCTAssertEqual(PaddleCheckoutPrefetchCoordinator.normalizedSupportedCountries(["", "  ", "USA", "12"]), ["US"])
        XCTAssertEqual(
            PaddleCheckoutPrefetchCoordinator.normalizedSupportedCountries(["us", " de ", "fr", "bad"]),
            ["US", "DE", "FR"]
        )
        XCTAssertEqual(
            WebCheckoutError.nonUSBuyerBlocked(countryCode: "GB").localizedDescription,
            "Paddle checkout is not available in this country (detected IP country GB)."
        )

        let id = UUID().uuidString
        let jsonWithCountries = """
        {
            "triggerToPaywalls": {},
            "segmentBrowserWriteKey": "k",
            "segmentAnalyticsEndpoint": "e",
            "fetchedConfigID": "\(id)",
            "paddleSupportedCountries": ["US", "DE", "FR"]
        }
        """.data(using: .utf8)!
        let decodedWith = try JSONDecoder().decode(HeliumFetchedConfig.self, from: jsonWithCountries)
        XCTAssertEqual(decodedWith.paddleSupportedCountries, ["US", "DE", "FR"])

        let jsonWithoutCountries = """
        {
            "triggerToPaywalls": {},
            "segmentBrowserWriteKey": "k",
            "segmentAnalyticsEndpoint": "e",
            "fetchedConfigID": "\(id)"
        }
        """.data(using: .utf8)!
        let decodedWithout = try JSONDecoder().decode(HeliumFetchedConfig.self, from: jsonWithoutCountries)
        XCTAssertNil(decodedWithout.paddleSupportedCountries)
    }

    func testAwaitOutcome_previewRunAllowsNonUSCountry() async throws {
        setPreviewPurchaseMode(.simulated)
        let nonUSBody = try bffBody(
            checkoutId: "che_preview_mx",
            transactionId: "txn_country",
            countryCode: "MX"
        )
        let previewOutcome = await prefetchOutcome(
            body: nonUSBody,
            trigger: "helium_preview_trigger",
            priceId: "pri_preview_mx"
        )
        guard case .ready = previewOutcome else {
            XCTFail("Preview checkout must allow non-US country; got \(previewOutcome)")
            return
        }
    }

    func testAwaitOutcome_realModePreviewBlocksNonUSCountry() async throws {
        setPreviewPurchaseMode(.real)
        let body = try bffBody(
            checkoutId: "che_real_preview_mx",
            transactionId: "txn_country",
            countryCode: "MX"
        )

        let outcome = await prefetchOutcome(
            body: body,
            trigger: "helium_preview_trigger",
            priceId: "pri_real_preview_mx"
        )

        guard case .failed(let error) = outcome else {
            XCTFail("Real-mode preview must block a non-US country; got \(outcome)")
            return
        }
        let blocked = try XCTUnwrap(error as? PaddleNonUSBuyerBlocked)
        XCTAssertEqual(blocked.countryCode, "MX")
    }

    func testAwaitOutcome_sandboxCheckoutSkipsNonUSBlock_liveCheckoutStaysBlocked() async throws {
        let sandboxBody = try bffBody(
            checkoutId: "che_sandbox_mx",
            transactionId: "txn_country",
            countryCode: "MX"
        )
        let sandboxOutcome = await prefetchOutcome(body: sandboxBody, priceId: "pri_sandbox_mx", paddleClientToken: "test_xyz")
        guard case .ready = sandboxOutcome else {
            XCTFail("Sandbox checkout must allow a non-US country; got \(sandboxOutcome)")
            return
        }

        let liveBody = try bffBody(
            checkoutId: "che_live_mx",
            transactionId: "txn_country",
            countryCode: "MX"
        )
        let liveOutcome = await prefetchOutcome(body: liveBody, priceId: "pri_live_mx")
        guard case .failed(let error) = liveOutcome else {
            XCTFail("Live checkout must block a non-US country; got \(liveOutcome)")
            return
        }
        XCTAssertEqual(try XCTUnwrap(error as? PaddleNonUSBuyerBlocked).countryCode, "MX")
    }

    func testAwaitOutcome_sandboxCheckoutSkipsCaliforniaBlock_liveCheckoutStaysBlocked() async throws {
        let sandboxBody = try bffBody(
            checkoutId: "che_sandbox_ca",
            transactionId: "txn_country",
            postalCode: "90210"
        )
        let sandboxOutcome = await prefetchOutcome(body: sandboxBody, priceId: "pri_sandbox_ca", paddleClientToken: "test_xyz")
        guard case .ready = sandboxOutcome else {
            XCTFail("Sandbox checkout must allow a California postal; got \(sandboxOutcome)")
            return
        }

        let liveBody = try bffBody(
            checkoutId: "che_live_ca",
            transactionId: "txn_country",
            postalCode: "90210"
        )
        let liveOutcome = await prefetchOutcome(body: liveBody, priceId: "pri_live_ca")
        guard case .failed(let error) = liveOutcome else {
            XCTFail("Live checkout must block a California postal; got \(liveOutcome)")
            return
        }
        XCTAssertEqual(try XCTUnwrap(error as? PaddleCaliforniaBlocked).postalCode, "90210")
    }

    func testAwaitOutcome_normalizesBlockedCountryCodeAndOmitsBlankCountries() async throws {
        for (priceId, countryCode) in [
            ("pri_normalized_mx", " mx "),
            ("pri_empty_country", ""),
            ("pri_whitespace_country", "   "),
        ] {
            let body = try bffBody(
                checkoutId: "che_\(priceId)",
                transactionId: "txn_country",
                countryCode: countryCode
            )
            let outcome = await prefetchOutcome(body: body, priceId: priceId)

            guard case .failed(let error) = outcome else {
                XCTFail("\(countryCode.debugDescription) must be blocked; got \(outcome)")
                continue
            }
            let blocked = try XCTUnwrap(error as? PaddleNonUSBuyerBlocked)
            if priceId == "pri_normalized_mx" {
                XCTAssertEqual(blocked.countryCode, "MX")
            } else {
                XCTAssertNil(blocked.countryCode)
                XCTAssertEqual(
                    blocked.localizedDescription,
                    "Paddle prefetch blocked for unsupported buyer country (country unavailable)"
                )
            }
        }
    }

    func testStartCheckoutFlowSurfacesNonUSBlockBeforeNotReady() async throws {
        let productKey = "pro_nonus:pri_nonus_checkout"
        let session = checkoutFlowSession(productKeys: [productKey])
        configureSharedCheckoutFlow(session: session, priceIds: ["pri_nonus_checkout"])
        defer { cleanupSharedCheckoutFlow(session: session) }
        let manager = ExternalWebCheckoutManager(
            provider: .paddle,
            entitlementsSource: EmptyPaddleEntitlementsSource()
        )

        do {
            _ = try await manager.startCheckoutFlow(
                for: productKey,
                triggerName: session.trigger,
                paywallSession: session
            )
            XCTFail("A non-US prefetch outcome must block checkout")
        } catch {
            guard let checkoutError = error as? WebCheckoutError else {
                XCTFail("Expected WebCheckoutError; got \(error)")
                return
            }
            guard case .nonUSBuyerBlocked(let countryCode) = checkoutError else {
                XCTFail("Expected nonUSBuyerBlocked, not \(checkoutError)")
                return
            }
            XCTAssertEqual(countryCode, "MX")
        }
    }

    func testStartCheckoutFlowEntitledTappedProductShortCircuitsNonUSBlock() async throws {
        let entitledProductKey = "pro_entitled:pri_entitled"
        let nonUSProductKey = "pro_nonus:pri_nonus_checkout"
        let session = checkoutFlowSession(productKeys: [entitledProductKey, nonUSProductKey])
        configureSharedCheckoutFlow(
            session: session,
            priceIds: ["pri_entitled", "pri_nonus_checkout"],
            alreadyEntitledPriceId: "pri_entitled"
        )
        defer { cleanupSharedCheckoutFlow(session: session) }
        let manager = ExternalWebCheckoutManager(
            provider: .paddle,
            entitlementsSource: EmptyPaddleEntitlementsSource()
        )

        let outcome = try await manager.startCheckoutFlow(
            for: entitledProductKey,
            triggerName: session.trigger,
            paywallSession: session
        )
        guard case .preCheckResolved = outcome else {
            XCTFail("The tapped already-entitled product must resolve before the non-US block")
            return
        }

        let nonUSOutcome = await PaddleCheckoutPrefetchCoordinator.shared.awaitOutcome(
            sessionId: session.sessionId,
            priceId: "pri_nonus_checkout"
        )
        guard case .failed(let error) = nonUSOutcome else {
            XCTFail("The other offered product must have a non-US prefetch failure; got \(nonUSOutcome)")
            return
        }
        XCTAssertTrue(error is PaddleNonUSBuyerBlocked)
    }

    func testStartCheckoutFlowDoesNotShortCircuitWhenAnotherOfferedProductIsUnowned() async throws {
        HeliumFetchedConfigManager.shared.setFeatureFlagsForTesting(JSON(["a2wAlreadyOwnedAllWebProducts": true]))
        let entitledProductKey = "pro_entitled:pri_entitled"
        let nonUSProductKey = "pro_nonus:pri_nonus_checkout"
        let session = checkoutFlowSession(productKeys: [entitledProductKey, nonUSProductKey])
        configureSharedCheckoutFlow(
            session: session,
            priceIds: ["pri_entitled", "pri_nonus_checkout"],
            alreadyEntitledPriceId: "pri_entitled"
        )
        defer { cleanupSharedCheckoutFlow(session: session) }
        let manager = ExternalWebCheckoutManager(
            provider: .paddle,
            entitlementsSource: EmptyPaddleEntitlementsSource()
        )

        do {
            _ = try await manager.startCheckoutFlow(
                for: entitledProductKey,
                triggerName: session.trigger,
                paywallSession: session
            )
            XCTFail("An unowned offered product must prevent the all-offered short-circuit")
        } catch {
            XCTAssertEqual((error as? WebCheckoutError)?.caseName, "nonUSBuyerBlocked")
        }
    }

    func testStartCheckoutFlowPrefetchesTappedPriceOutsideOfferedProductsWhenFlagIsEnabled() async throws {
        HeliumFetchedConfigManager.shared.setFeatureFlagsForTesting(JSON(["a2wAlreadyOwnedAllWebProducts": true]))
        HeliumFetchedConfigManager.shared.setPreviewServerProducts(
            stripeProducts: nil,
            paddleProducts: nil,
            paddleClientToken: "live_xyz"
        )
        let session = checkoutFlowSession(
            productKeys: ["pro_offered:pri_offered"],
            browserStyle: .inAppWebView
        )
        configureSharedCheckoutFlow(
            session: session,
            priceIds: ["pri_offered"],
            countryCode: "US"
        )
        defer { cleanupSharedCheckoutFlow(session: session) }
        let manager = ExternalWebCheckoutManager(
            provider: .paddle,
            entitlementsSource: EmptyPaddleEntitlementsSource()
        )

        do {
            _ = try await manager.startCheckoutFlow(
                for: "pro_tapped:pri_tapped",
                triggerName: session.trigger,
                paywallSession: session
            )
        } catch {
            XCTAssertEqual((error as? WebCheckoutError)?.caseName, "failedToOpenEnrichedURL")
        }

        let tappedOutcome = await PaddleCheckoutPrefetchCoordinator.shared.awaitOutcome(
            sessionId: session.sessionId,
            priceId: "pri_tapped"
        )
        guard case .ready = tappedOutcome else {
            XCTFail("The tapped price must be prefetched even when it is not offered; got \(tappedOutcome)")
            return
        }
        let bootstraps = try XCTUnwrap(PaddleCheckoutPrefetchCoordinator.encodeBootstrapsToCtx(
            outcomesByPriceId: ["pri_tapped": tappedOutcome]
        ))
        XCTAssertNotNil(bootstraps["pri_tapped"])
    }

    func testStartCheckoutFlowBlocksKickoutAndPreservesBanditFailureMessage() async throws {
        let productKey = "pro_eu:pri_eu_tax"
        let session = checkoutFlowSession(productKeys: [productKey])
        ActivePaywallSessions.markOpen(sessionId: session.sessionId)
        URLProtocol.registerClass(MockURLProtocol.self)
        MockURLProtocol.reset()
        Helium.lastApiKeyUsed = "test_api_key_for_checkout_flow"
        Helium.config.enableExternalWebCheckout(
            redirectURL: "myapp://checkout/return",
            paymentProcessors: .all
        )
        defer { cleanupSharedCheckoutFlow(session: session) }

        let banditRejectionBody = """
        {
          "error": {
            "type": "request_error",
            "code": "paddle_eu_tax_not_inclusive",
            "detail": "Paddle App-to-Web checkout in the EU requires VAT-inclusive pricing."
          },
          "meta": {
            "requestId": "req_eu_tax_1"
          }
        }
        """
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix("paddle/create-transaction-for-paywall") == true {
                let response = HTTPURLResponse(
                    url: try XCTUnwrap(request.url),
                    statusCode: 422,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (response, banditRejectionBody.data(using: .utf8)!)
            }
            throw NSError(domain: "test", code: 0, userInfo: [
                NSLocalizedDescriptionKey: "Unexpected request after Bandit rejection: \(request.url?.absoluteString ?? "")",
            ])
        }

        PaddleCheckoutPrefetchCoordinator.shared.prefetch(
            paywallSession: session,
            priceIds: ["pri_eu_tax"],
            paddleClientToken: "live_xyz",
            iosBundleId: nil
        )
        let manager = ExternalWebCheckoutManager(
            provider: .paddle,
            entitlementsSource: EmptyPaddleEntitlementsSource()
        )

        do {
            _ = try await manager.startCheckoutFlow(
                for: productKey,
                triggerName: session.trigger,
                paywallSession: session
            )
            XCTFail("Bandit create-transaction rejection must block checkout")
        } catch {
            guard let checkoutError = error as? WebCheckoutError else {
                XCTFail("Expected WebCheckoutError; got \(error)")
                return
            }
            guard case .paddlePrefetchNotReady(let priceIds, let failureReason) = checkoutError else {
                XCTFail("Expected paddlePrefetchNotReady, not \(checkoutError)")
                return
            }
            XCTAssertEqual(priceIds, ["pri_eu_tax"])
            let reason = try XCTUnwrap(failureReason)
            XCTAssertTrue(reason.contains("paddle_eu_tax_not_inclusive"))
            XCTAssertTrue(reason.contains("VAT-inclusive pricing"))
            XCTAssertTrue(reason.contains("req_eu_tax_1"))

            let failedEvent = PurchaseFailedEvent(
                productId: productKey,
                offerIdentifier: nil,
                triggerName: session.trigger,
                paywallName: "test_paywall",
                error: checkoutError,
                paymentProcessor: .paddle,
                secondTry: false
            )
            let payload = HeliumAnalyticsMapper.mapToAnalyticsPayload(failedEvent)
            XCTAssertEqual(payload["type"] as? String, "subscriptionFailed")
            XCTAssertEqual(payload["paymentProcessor"] as? String, "paddle")
            let errorDescription = try XCTUnwrap(payload["errorDescription"] as? String)
            XCTAssertTrue(errorDescription.contains("paddle_eu_tax_not_inclusive"))
            XCTAssertTrue(errorDescription.contains("VAT-inclusive pricing"))
            XCTAssertTrue(errorDescription.contains("req_eu_tax_1"))
        }

        let bffCalls = MockURLProtocol.capturedRequests.filter {
            ($0.url?.absoluteString ?? "").contains("/transaction-checkout")
        }
        XCTAssertTrue(bffCalls.isEmpty, "Paddle BFF must not be called when Bandit rejects create-transaction")
    }

    func testStartCheckoutFlowBlocksWhenTappedPriceOutsideOfferedProductsFails() async throws {
        HeliumFetchedConfigManager.shared.setFeatureFlagsForTesting(JSON(["a2wAlreadyOwnedAllWebProducts": true]))
        HeliumFetchedConfigManager.shared.setPreviewServerProducts(
            stripeProducts: nil,
            paddleProducts: nil,
            paddleClientToken: "live_xyz"
        )
        let session = checkoutFlowSession(productKeys: [])
        ActivePaywallSessions.markOpen(sessionId: session.sessionId)
        URLProtocol.registerClass(MockURLProtocol.self)
        MockURLProtocol.reset()
        Helium.lastApiKeyUsed = "test_api_key_for_checkout_flow"
        Helium.config.enableExternalWebCheckout(
            redirectURL: "myapp://checkout/return",
            paymentProcessors: .all
        )
        defer { cleanupSharedCheckoutFlow(session: session) }

        let banditRejectionBody = """
        {
          "error": {
            "type": "request_error",
            "code": "paddle_eu_tax_not_inclusive",
            "detail": "Price is tax-exclusive for EU checkout."
          },
          "meta": {
            "requestId": "req_eu_tax_2"
          }
        }
        """
        MockURLProtocol.requestHandler = { request in
            if request.url?.path.hasSuffix("paddle/create-transaction-for-paywall") == true {
                let response = HTTPURLResponse(
                    url: try XCTUnwrap(request.url),
                    statusCode: 422,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (response, banditRejectionBody.data(using: .utf8)!)
            }
            throw NSError(domain: "test", code: 0)
        }

        let manager = ExternalWebCheckoutManager(
            provider: .paddle,
            entitlementsSource: EmptyPaddleEntitlementsSource()
        )

        do {
            _ = try await manager.startCheckoutFlow(
                for: "pro_tapped:pri_tapped_eu",
                triggerName: session.trigger,
                paywallSession: session
            )
            XCTFail("A failed tapped-price prefetch must block checkout even when webProductsOfferedPaddle is empty")
        } catch {
            guard let checkoutError = error as? WebCheckoutError,
                  case .paddlePrefetchNotReady(let priceIds, let failureReason) = checkoutError else {
                XCTFail("Expected paddlePrefetchNotReady; got \(error)")
                return
            }
            XCTAssertEqual(priceIds, ["pri_tapped_eu"])
            XCTAssertTrue(failureReason?.contains("paddle_eu_tax_not_inclusive") == true)
        }
    }

    func testNotReadyPriceIdsIgnoresAwaitTimeoutForNonOfferedTappedPrice() {
        let timeoutOutcome: PaddlePrefetchOutcome = .failed(
            error: PaddlePrefetchAwaitTimeout(priceId: "pri_tapped", timeout: 3.0)
        )
        let nonOfferedTimeout = ExternalWebCheckoutManager.notReadyPriceIds(
            allPriceIds: [],
            tappedPriceId: "pri_tapped",
            outcomes: ["pri_tapped": timeoutOutcome]
        )
        XCTAssertTrue(nonOfferedTimeout.isEmpty)

        let serverRejection: PaddlePrefetchOutcome = .failed(
            error: HeliumPaymentAPIError.serverError(statusCode: 422, message: "paddle_eu_tax_not_inclusive")
        )
        let nonOfferedRejection = ExternalWebCheckoutManager.notReadyPriceIds(
            allPriceIds: [],
            tappedPriceId: "pri_tapped",
            outcomes: ["pri_tapped": serverRejection]
        )
        XCTAssertEqual(nonOfferedRejection, ["pri_tapped"])
    }

    func testPrefetchFailureReasonTruncatesOversizedRawBody() throws {
        let oversizedBody = String(repeating: "<html>502 Bad Gateway</html>", count: 80)
        let error = HeliumPaymentAPIError.serverError(statusCode: 502, message: oversizedBody)
        let reason = try XCTUnwrap(ExternalWebCheckoutManager.prefetchFailureReason(
            in: ["pri_big": .failed(error: error)],
            tappedPriceId: "pri_big",
            notReadyPriceIds: ["pri_big"]
        ))
        XCTAssertEqual(reason, truncatedForObservability(error.errorDescription))
        XCTAssertTrue(reason.hasPrefix("Helium Payment API error (502):"))
        XCTAssertTrue(reason.hasSuffix("…(truncated)"))
        XCTAssertLessThan(reason.count, oversizedBody.count)
    }

    // MARK: - alreadyEntitled

    func testAwaitOutcome_returnsAlreadyEntitled_whenBanditReturns409Duplicate_andSkipsBFFCall() async throws {
        MockURLProtocol.requestHandler = { request in
            let url = request.url!.absoluteString
            if url.contains("/paddle/create-transaction-for-paywall") {
                let response = HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: nil)!
                return (response, self.banditDuplicateBody().data(using: .utf8)!)
            }
            throw NSError(domain: "test", code: 0,
                          userInfo: [NSLocalizedDescriptionKey: "BFF was called after bandit 409 — should have short-circuited"])
        }

        coordinator.prefetch(paywallSession: testSession, priceIds: ["pri_x"], paddleClientToken: "live_xyz", iosBundleId: nil)
        let outcome = await coordinator.awaitOutcome(sessionId: testSessionId, priceId: "pri_x")

        guard case .alreadyEntitled(let code, let message, _) = outcome else {
            XCTFail("Expected .alreadyEntitled, got \(outcome)")
            return
        }
        XCTAssertEqual(code, "duplicate_subscription")
        XCTAssertTrue(message.contains("already have an active subscription"))

        let bffCalls = MockURLProtocol.capturedRequests.filter {
            ($0.url?.absoluteString ?? "").contains("/transaction-checkout")
        }
        XCTAssertEqual(bffCalls.count, 0, "BFF should not be called when bandit returns 409 duplicate_subscription")
    }

    // MARK: - failed paths

    func testAwaitOutcome_returnsFailed_whenBanditReturns500() async throws {
        MockURLProtocol.requestHandler = { request in
            let url = request.url!.absoluteString
            if url.contains("/paddle/create-transaction-for-paywall") {
                let response = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
                return (response, "{\"error\":{\"code\":\"internal\"}}".data(using: .utf8)!)
            }
            throw NSError(domain: "test", code: 0)
        }

        coordinator.prefetch(paywallSession: testSession, priceIds: ["pri_x"], paddleClientToken: "live_xyz", iosBundleId: nil)
        let outcome = await coordinator.awaitOutcome(sessionId: testSessionId, priceId: "pri_x")

        guard case .failed = outcome else {
            XCTFail("Expected .failed, got \(outcome)")
            return
        }
    }

    func testAwaitOutcome_returnsFailed_whenBFFReturns401() async throws {
        MockURLProtocol.requestHandler = { request in
            let url = request.url!.absoluteString
            if url.contains("/paddle/create-transaction-for-paywall") {
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, self.banditSuccessBody(transactionId: "txn_x").data(using: .utf8)!)
            } else if url.contains("/transaction-checkout") {
                let response = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
                return (response, "{\"errors\":[{\"code\":\"unauthorized\"}]}".data(using: .utf8)!)
            }
            throw NSError(domain: "test", code: 0)
        }

        coordinator.prefetch(paywallSession: testSession, priceIds: ["pri_x"], paddleClientToken: "live_xyz", iosBundleId: nil)
        let outcome = await coordinator.awaitOutcome(sessionId: testSessionId, priceId: "pri_x")

        guard case .failed = outcome else {
            XCTFail("Expected .failed, got \(outcome)")
            return
        }
    }

    // MARK: - cache misses

    func testAwaitOutcome_returnsNotStarted_whenNoPrefetchWasCalled() async {
        let outcome = await coordinator.awaitOutcome(sessionId: testSessionId, priceId: "pri_unknown")

        guard case .notStarted = outcome else {
            XCTFail("Expected .notStarted for priceId never prefetched, got \(outcome)")
            return
        }
    }

    func testAwaitOutcome_returnsNotStarted_forPriceIdNotInPrefetchSet() async throws {
        MockURLProtocol.requestHandler = bothSucceedHandler()

        coordinator.prefetch(paywallSession: testSession, priceIds: ["pri_x"], paddleClientToken: "live_xyz", iosBundleId: nil)

        let outcome = await coordinator.awaitOutcome(sessionId: testSessionId, priceId: "pri_y_not_prefetched")

        guard case .notStarted = outcome else {
            XCTFail("Expected .notStarted for priceId outside the prefetched set, got \(outcome)")
            return
        }
    }

    func testAwaitOutcome_returnsNotStarted_whenSessionIdDoesNotMatch() async throws {
        MockURLProtocol.requestHandler = bothSucceedHandler()

        let sessionA = makeTestSession()
        let sessionB = makeTestSession()

        coordinator.prefetch(paywallSession: sessionA, priceIds: ["pri_x"], paddleClientToken: "live_xyz", iosBundleId: nil)

        let outcome = await coordinator.awaitOutcome(sessionId: sessionB.sessionId, priceId: "pri_x")

        guard case .notStarted = outcome else {
            XCTFail("Different session id should be a cache miss; got \(outcome)")
            return
        }
    }

    // MARK: - cancellation

    func testCancelAll_clearsCache_subsequentAwaitsReturnNotStarted() async throws {
        MockURLProtocol.requestHandler = bothSucceedHandler()

        coordinator.prefetch(paywallSession: testSession, priceIds: ["pri_x"], paddleClientToken: "live_xyz", iosBundleId: nil)
        coordinator.cancelAll()

        let outcome = await coordinator.awaitOutcome(sessionId: testSessionId, priceId: "pri_x")

        guard case .notStarted = outcome else {
            XCTFail("After cancelAll, awaitOutcome should return .notStarted (cache cleared)")
            return
        }
    }

    // MARK: - Timeout on awaitOutcome

    /// Asserts elapsed wall-clock, not just outcome kind — a buggy impl
    /// that waits on the task would still eventually return `.failed`.
    func testAwaitOutcome_timesOut_whenInflightTaskExceedsBudget() async throws {
        MockURLProtocol.requestHandler = { _ in
            Thread.sleep(forTimeInterval: 2.0)
            let response = HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, "{}".data(using: .utf8)!)
        }

        coordinator.prefetch(paywallSession: testSession, priceIds: ["pri_slow"], paddleClientToken: "live_xyz", iosBundleId: nil)

        let start = Date()
        let outcome = await coordinator.awaitOutcome(sessionId: testSessionId, priceId: "pri_slow", timeout: 0.1)
        let elapsed = Date().timeIntervalSince(start)

        guard case .failed = outcome else {
            XCTFail("Expected .failed (timeout) when the in-flight task exceeds the budget; got \(outcome)")
            return
        }

        XCTAssertLessThan(
            elapsed,
            1.0,
            "awaitOutcome with timeout=0.1s should return in well under 1s even if the underlying task hasn't completed; took \(elapsed)s — timeout isn't actually firing"
        )
    }

    func testAwaitOutcome_returnsRealOutcome_whenTaskCompletesWithinBudget() async throws {
        MockURLProtocol.requestHandler = { request in
            let url = request.url!.absoluteString
            if url.contains("/paddle/create-transaction-for-paywall") {
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, self.banditSuccessBody(transactionId: "txn_fast").data(using: .utf8)!)
            } else if url.contains("/transaction-checkout") {
                let response = HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!
                return (response, self.bffSuccessBody(checkoutId: "che_fast", transactionId: "txn_fast").data(using: .utf8)!)
            }
            throw NSError(domain: "test", code: 0)
        }

        coordinator.prefetch(paywallSession: testSession, priceIds: ["pri_fast"], paddleClientToken: "live_xyz", iosBundleId: nil)

        let outcome = await coordinator.awaitOutcome(sessionId: testSessionId, priceId: "pri_fast", timeout: 5.0)

        guard case .ready = outcome else {
            XCTFail("Expected .ready when task completes within timeout; got \(outcome)")
            return
        }
    }

    // MARK: - collectPrefetchOutcomes

    func testCollectPrefetchOutcomes_returnsAllOutcomesForAllPriceIds() async throws {
        MockURLProtocol.requestHandler = bothSucceedHandler()

        coordinator.prefetch(
            paywallSession: testSession,
            priceIds: ["pri_a", "pri_b", "pri_c"],
            paddleClientToken: "live_xyz",
            iosBundleId: nil
        )

        let outcomes = await coordinator.collectPrefetchOutcomes(
            sessionId: testSessionId,
            priceIds: ["pri_a", "pri_b", "pri_c"]
        )

        XCTAssertEqual(outcomes.count, 3)
        for priceId in ["pri_a", "pri_b", "pri_c"] {
            guard case .ready = outcomes[priceId] else {
                XCTFail("Expected \(priceId) to be .ready, got \(String(describing: outcomes[priceId]))")
                return
            }
        }
    }

    func testCollectPrefetchOutcomes_handlesEmptyPriceIds() async throws {
        let outcomes = await coordinator.collectPrefetchOutcomes(
            sessionId: testSessionId,
            priceIds: []
        )
        XCTAssertEqual(outcomes.count, 0)
    }

    func testCollectPrefetchOutcomes_handlesSinglePriceId() async throws {
        MockURLProtocol.requestHandler = bothSucceedHandler()

        coordinator.prefetch(
            paywallSession: testSession,
            priceIds: ["pri_only"],
            paddleClientToken: "live_xyz",
            iosBundleId: nil
        )

        let outcomes = await coordinator.collectPrefetchOutcomes(
            sessionId: testSessionId,
            priceIds: ["pri_only"]
        )

        XCTAssertEqual(outcomes.count, 1)
        guard case .ready = outcomes["pri_only"] else {
            XCTFail("Expected pri_only to be .ready")
            return
        }
    }

    // MARK: - Per-session cancellation

    func testCancelForSession_removesEntriesOwnedByThatSessionOnly() async throws {
        MockURLProtocol.requestHandler = bothSucceedHandler()

        let sessionA = makeTestSession()
        let sessionB = makeTestSession()

        coordinator.prefetch(paywallSession: sessionA, priceIds: ["pri_shared", "pri_a_only"], paddleClientToken: "live_xyz", iosBundleId: nil)
        coordinator.prefetch(paywallSession: sessionB, priceIds: ["pri_shared", "pri_b_only"], paddleClientToken: "live_xyz", iosBundleId: nil)

        coordinator.cancelForSession(sessionId: sessionA.sessionId)

        let aShared = await coordinator.awaitOutcome(sessionId: sessionA.sessionId, priceId: "pri_shared", timeout: 5.0)
        let aOnly = await coordinator.awaitOutcome(sessionId: sessionA.sessionId, priceId: "pri_a_only", timeout: 5.0)
        let bShared = await coordinator.awaitOutcome(sessionId: sessionB.sessionId, priceId: "pri_shared", timeout: 5.0)
        let bOnly = await coordinator.awaitOutcome(sessionId: sessionB.sessionId, priceId: "pri_b_only", timeout: 5.0)

        guard case .notStarted = aShared else {
            XCTFail("session_a/pri_shared should have been wiped by cancelForSession(session_a); got \(aShared)")
            return
        }
        guard case .notStarted = aOnly else {
            XCTFail("session_a/pri_a_only should have been wiped; got \(aOnly)")
            return
        }
        guard case .ready = bShared else {
            XCTFail("session_b/pri_shared should be untouched by cancelForSession(session_a); got \(bShared)")
            return
        }
        guard case .ready = bOnly else {
            XCTFail("session_b/pri_b_only should be untouched; got \(bOnly)")
            return
        }
    }

    func testPrefetch_suppressesFailureTelemetryOnCancelledBanditAndBffRequests() async throws {
        let lock = NSLock()
        var events: [any HeliumObservabilityEvent] = []
        HeliumObservabilityManager.shared.unitTestTrackObserver = { event in
            lock.withLock { events.append(event) }
        }
        defer { HeliumObservabilityManager.shared.unitTestTrackObserver = nil }

        MockURLProtocol.requestHandler = { _ in
            throw NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        }
        let banditSession = makeTestSession()
        coordinator.prefetch(paywallSession: banditSession, priceIds: ["pri_cancel_bandit"], paddleClientToken: "live_xyz", iosBundleId: nil)
        let banditOutcome = await coordinator.awaitOutcome(sessionId: banditSession.sessionId, priceId: "pri_cancel_bandit")
        guard case .failed = banditOutcome else {
            XCTFail("Expected .failed outcome on cancelled bandit request; got \(banditOutcome)")
            return
        }

        MockURLProtocol.requestHandler = { request in
            let url = request.url!.absoluteString
            if url.contains("/paddle/create-transaction-for-paywall") {
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, self.banditSuccessBody(transactionId: "txn_cancel_bff").data(using: .utf8)!)
            }
            throw NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        }
        let bffSession = makeTestSession()
        coordinator.prefetch(paywallSession: bffSession, priceIds: ["pri_cancel_bff"], paddleClientToken: "live_xyz", iosBundleId: nil)
        let bffOutcome = await coordinator.awaitOutcome(sessionId: bffSession.sessionId, priceId: "pri_cancel_bff")
        guard case .failed = bffOutcome else {
            XCTFail("Expected .failed outcome on cancelled BFF request; got \(bffOutcome)")
            return
        }

        let captured = lock.withLock { events }
        let failedBandit = captured
            .compactMap { $0 as? PaddlePrefetchBanditCompleted }
            .filter { !$0.endpointCall.success }
        let failedBff = captured
            .compactMap { $0 as? PaddlePrefetchBffCompleted }
            .filter { !$0.endpointCall.success }
        let finalized = captured.compactMap { $0 as? PaddlePrefetchOutcomeFinalized }

        XCTAssertTrue(failedBandit.isEmpty, "Cancelled bandit prefetch must not emit failed bandit telemetry")
        XCTAssertTrue(failedBff.isEmpty, "Cancelled BFF prefetch must not emit failed BFF telemetry")
        XCTAssertEqual(finalized.count, 2, "Cancelled prefetches should emit terminal cancelled outcome_finalized events")
        XCTAssertTrue(finalized.allSatisfy { $0.outcome == .cancelled && $0.errorClass == nil })
    }

    func testPrefetch_stillEmitsFailureTelemetryOnNonCancellationNetworkErrors() async throws {
        let lock = NSLock()
        var events: [any HeliumObservabilityEvent] = []
        HeliumObservabilityManager.shared.unitTestTrackObserver = { event in
            lock.withLock { events.append(event) }
        }
        defer { HeliumObservabilityManager.shared.unitTestTrackObserver = nil }

        MockURLProtocol.requestHandler = { _ in
            throw NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        }
        let session = makeTestSession()
        coordinator.prefetch(paywallSession: session, priceIds: ["pri_timeout"], paddleClientToken: "live_xyz", iosBundleId: nil)
        let outcome = await coordinator.awaitOutcome(sessionId: session.sessionId, priceId: "pri_timeout")
        guard case .failed = outcome else {
            XCTFail("Expected .failed outcome on timed out request; got \(outcome)")
            return
        }

        let captured = lock.withLock { events }
        let failedBandit = captured
            .compactMap { $0 as? PaddlePrefetchBanditCompleted }
            .filter { $0.priceId == "pri_timeout" && !$0.endpointCall.success }
        let finalized = captured
            .compactMap { $0 as? PaddlePrefetchOutcomeFinalized }
            .filter { $0.priceId == "pri_timeout" && $0.outcome == .failed }

        XCTAssertEqual(failedBandit.count, 1)
        XCTAssertEqual(finalized.count, 1)
    }

    func testCancelForSession_cancelsInFlightBanditWithoutFailureTelemetryOrBffCall() async throws {
        let lock = NSLock()
        var events: [any HeliumObservabilityEvent] = []
        HeliumObservabilityManager.shared.unitTestTrackObserver = { event in
            lock.withLock { events.append(event) }
        }
        defer { HeliumObservabilityManager.shared.unitTestTrackObserver = nil }

        let banditStarted = DispatchSemaphore(value: 0)
        let releaseBandit = DispatchSemaphore(value: 0)
        defer { releaseBandit.signal() }

        MockURLProtocol.requestHandler = { request in
            let url = request.url!.absoluteString
            if url.contains("/paddle/create-transaction-for-paywall") {
                banditStarted.signal()
                _ = releaseBandit.wait(timeout: .now() + 5.0)
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, self.banditSuccessBody(transactionId: "txn_dismissed").data(using: .utf8)!)
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!
            return (response, self.bffSuccessBody(checkoutId: "che_dismissed", transactionId: "txn_dismissed").data(using: .utf8)!)
        }

        let session = makeTestSession()
        coordinator.prefetch(paywallSession: session, priceIds: ["pri_dismissed"], paddleClientToken: "live_xyz", iosBundleId: nil)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                _ = banditStarted.wait(timeout: .now() + 5.0)
                continuation.resume()
            }
        }

        coordinator.cancelForSession(sessionId: session.sessionId)
        releaseBandit.signal()

        try await Task.sleep(nanoseconds: 150_000_000)

        let captured = lock.withLock { events }
        let failedBandit = captured
            .compactMap { $0 as? PaddlePrefetchBanditCompleted }
            .filter { $0.priceId == "pri_dismissed" && !$0.endpointCall.success }
        let bffEvents = captured
            .compactMap { $0 as? PaddlePrefetchBffCompleted }
            .filter { $0.priceId == "pri_dismissed" }
        let finalized = captured
            .compactMap { $0 as? PaddlePrefetchOutcomeFinalized }
            .filter { $0.priceId == "pri_dismissed" }

        XCTAssertTrue(failedBandit.isEmpty, "Dismissed session must not emit failed bandit telemetry")
        XCTAssertTrue(bffEvents.isEmpty, "Dismissed session must not start BFF after bandit cancellation")
        XCTAssertEqual(finalized.count, 1, "Dismissed session should emit a terminal cancelled outcome_finalized event")
        XCTAssertEqual(finalized.first?.outcome, .cancelled)
        XCTAssertNil(finalized.first?.errorClass)

        let bffRequests = MockURLProtocol.capturedRequests.filter {
            $0.url?.absoluteString.contains("/transaction-checkout") == true
        }
        XCTAssertTrue(bffRequests.isEmpty, "Dismissed session must not issue a BFF network request")
    }

    func testStartCheckoutFlow_dismissalWhileAwaitingPrefetchReturnsCancelledWithoutFailureTelemetry() async throws {
        let lock = NSLock()
        var events: [any HeliumObservabilityEvent] = []
        HeliumObservabilityManager.shared.unitTestTrackObserver = { event in
            lock.withLock { events.append(event) }
        }
        defer { HeliumObservabilityManager.shared.unitTestTrackObserver = nil }

        let productKey = "pro_dismiss:pri_dismiss_await"
        let session = checkoutFlowSession(productKeys: [productKey])
        ActivePaywallSessions.markOpen(sessionId: session.sessionId)
        URLProtocol.registerClass(MockURLProtocol.self)
        MockURLProtocol.reset()
        Helium.lastApiKeyUsed = "test_api_key_for_checkout_flow"
        Helium.config.enableExternalWebCheckout(
            redirectURL: "myapp://checkout/return",
            paymentProcessors: .all
        )
        defer { cleanupSharedCheckoutFlow(session: session) }

        let banditStarted = DispatchSemaphore(value: 0)
        let releaseBandit = DispatchSemaphore(value: 0)
        defer { releaseBandit.signal() }

        MockURLProtocol.requestHandler = { _ in
            banditStarted.signal()
            _ = releaseBandit.wait(timeout: .now() + 5.0)
            throw NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        }

        PaddleCheckoutPrefetchCoordinator.shared.prefetch(
            paywallSession: session,
            priceIds: ["pri_dismiss_await"],
            paddleClientToken: "live_xyz",
            iosBundleId: nil
        )

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                _ = banditStarted.wait(timeout: .now() + 5.0)
                continuation.resume()
            }
        }

        let manager = ExternalWebCheckoutManager(
            provider: .paddle,
            entitlementsSource: EmptyPaddleEntitlementsSource()
        )
        let checkoutTask = Task { @MainActor in
            try await manager.startCheckoutFlow(
                for: productKey,
                triggerName: session.trigger,
                paywallSession: session
            )
        }

        try await Task.sleep(nanoseconds: 50_000_000)

        ActivePaywallSessions.remove(sessionId: session.sessionId)
        PaddleCheckoutPrefetchCoordinator.shared.cancelForSession(sessionId: session.sessionId)
        releaseBandit.signal()

        let outcome = try await checkoutTask.value
        XCTAssertEqual(outcome, .cancelled, "Dismissing while awaiting prefetch must cancel checkout instead of throwing paddlePrefetchNotReady")

        let captured = lock.withLock { events }
        let flowResolved = captured.compactMap { $0 as? WebCheckoutFlowResolved }
        XCTAssertEqual(flowResolved.count, 1)
        XCTAssertEqual(flowResolved.first?.outcome, .cancelled)
        XCTAssertNil(flowResolved.first?.errorClass)
        XCTAssertNil(flowResolved.first?.errorMessage)

        let awaitResolved = captured.compactMap { $0 as? PaddlePrefetchAwaitResolved }
        XCTAssertTrue(awaitResolved.isEmpty, "Dismissed session must not emit PaddlePrefetchAwaitResolved with failedCount")

        let finalized = captured
            .compactMap { $0 as? PaddlePrefetchOutcomeFinalized }
            .filter { $0.priceId == "pri_dismiss_await" }
        XCTAssertEqual(finalized.count, 1)
        XCTAssertEqual(finalized.first?.outcome, .cancelled)
        XCTAssertNil(finalized.first?.errorClass)
    }

    // MARK: - Bootstrap encoding for ctx

    func testTransactionIdsByPriceReadsOnlyNonBlankBanditIds() {
        let bootstraps: [String: Any] = [
            "pri_valid": ["banditResponse": ["transactionId": " txn_checkout "]],
            "pri_blank": ["banditResponse": ["transactionId": "  "]],
            "pri_missing": ["paddleCheckoutResponse": ["transaction_id": "txn_ignored"]],
        ]
        XCTAssertEqual(PaddleCheckoutPrefetchCoordinator.transactionIdsByPrice(from: bootstraps), ["pri_valid": "txn_checkout"])
        XCTAssertTrue(PaddleCheckoutPrefetchCoordinator.transactionIdsByPrice(from: nil).isEmpty)
    }

    private func paddleResponseFixtureWithCruft(
        checkoutId: String = "che_x",
        transactionId: String = "txn_test"
    ) throws -> Data {
        let dict: [String: Any] = [
            "data": [
                "id": checkoutId,
                "transaction_id": transactionId,
                "status": "draft",
                "currency_code": "USD",
                "ip_geo_country_code": "US",
                "ip_geo_postal_code": "94102",
                "consent_required": true,
                "customer": ["id": "ctm_x", "email": "u@e.com"],
                "seller": ["name": "Helium"],
                "items": [
                    [
                        "billing_cycle": ["interval": "month", "frequency": 1],
                        "trial_period": ["interval": "day", "frequency": 7],
                        "price": ["unit_price": ["amount": "499", "currency_code": "USD"]],
                        "id": "txnitm_x",
                        "quantity": ["max_quantity": 999_999, "min_quantity": 1, "current": 1],
                        "totals": ["subtotal": 0, "discount": 0, "tax": 0, "total": 0],
                        "recurring_totals": ["subtotal": 4.99, "total": 4.99],
                        "product": ["id": "pro_x", "name": "Plan", "description": "A plan"],
                        "price_id": "pri_x",
                        "tax_rate": 0,
                    ]
                ],
                "recurring_totals": [
                    "total": 4.99,
                    "subtotal": 4.99, "discount": 0, "credit": 0, "tax": 0, "balance": 4.99,
                ],
                "totals": [
                    "total": 0,
                    "subtotal": 0, "discount": 0, "credit": 0, "tax": 0, "balance": 0,
                ],
                "discount": [
                    "id": "disc_x",
                    "type": "percentage",
                    "amount": "10",
                    "recur": true,
                    "maximum_recurring_intervals": NSNull(),
                ],
                "payments": [
                    "methods_available": [
                        [
                            "type": "PI_APPLE_PAY",
                            "stripe_options": ["api_key": "pk_test_xxx", "country_code": "US"],
                            "weight": 3,
                            "options": ["api_key": "pk_test_xxx", "country_code": "US"],
                            "seller_friendly_name": "apple-pay",
                            "can_be_saved": false,
                            "one_click": true,
                        ],
                        [
                            "type": "CARD",
                            "tokenex_options": ["public_key": "BIG_KEY"],
                            "stripe_options": ["api_key": "pk_test_card", "country_code": "GB"],
                        ],
                        ["type": "PAYPAL", "weight": 2, "options": []],
                    ],
                    "enable_saved_payment_methods": false,
                    "is_payment_processing": false,
                ],
                "settings": [
                    "feature_flags": ["coupon": false, "customer_name": true],
                    "styles": ["theme": "light"],
                    "marketing_consent_message": "Pages of legal text...",
                ],
                "experimentation": [
                    "ld": ["flag1": "value", "flag2": "value", "flag3": "value"],
                    "ab": ["test1": "control", "test2": "control"],
                ],
                "custom_data": ["helium_org_id": "x"],
                "type": "transaction-checkout",
                "is_free": false,
                "environment": "sandbox",
                "created_at": "2026-05-07T02:53:11+00:00",
                "ip_geo_region": "California",
                "source_page": "https://x.com",
                "messages": [],
                "subscription": ["current_billing_period_ends_at": NSNull()],
            ]
        ]
        return try JSONSerialization.data(withJSONObject: dict)
    }

    func testEncodeBootstrapsToCtx_keysMapByPriceId() throws {
        let bandit1 = PaddleCreateTransactionForPaywallResponse(
            transactionId: "txn_a", paddleCustomerId: "ctm_a", isKnownCustomer: true, requestId: "req_a")
        let paddle1 = PaddleTransactionCheckoutResult(
            rawBody: try paddleResponseFixtureWithCruft(checkoutId: "che_a", transactionId: "txn_a"),
            checkoutId: "che_a", transactionId: "txn_a")

        let bandit2 = PaddleCreateTransactionForPaywallResponse(
            transactionId: "txn_b", paddleCustomerId: nil, isKnownCustomer: false, requestId: "req_b")
        let paddle2 = PaddleTransactionCheckoutResult(
            rawBody: try paddleResponseFixtureWithCruft(checkoutId: "che_b", transactionId: "txn_b"),
            checkoutId: "che_b", transactionId: "txn_b")

        let outcomes: [String: PaddlePrefetchOutcome] = [
            "pri_a": .ready(bandit: bandit1, paddle: paddle1),
            "pri_b": .ready(bandit: bandit2, paddle: paddle2),
        ]

        let map = try XCTUnwrap(PaddleCheckoutPrefetchCoordinator.encodeBootstrapsToCtx(outcomesByPriceId: outcomes))

        XCTAssertEqual(Set(map.keys), ["pri_a", "pri_b"])
        let aBootstrap = try XCTUnwrap(map["pri_a"] as? [String: Any])
        let bBootstrap = try XCTUnwrap(map["pri_b"] as? [String: Any])

        XCTAssertNil(aBootstrap["priceId"], "Inner bootstrap shouldn't repeat priceId — the map key is the priceId")
        XCTAssertEqual((aBootstrap["banditResponse"] as? [String: Any])?["transactionId"] as? String, "txn_a")
        XCTAssertEqual((bBootstrap["banditResponse"] as? [String: Any])?["transactionId"] as? String, "txn_b")
    }

    func testEncodeBootstrapsToCtx_skipsNonReadyOutcomes() throws {
        let bandit = PaddleCreateTransactionForPaywallResponse(
            transactionId: "txn_x", paddleCustomerId: nil, isKnownCustomer: false, requestId: "req_x")
        let paddle = PaddleTransactionCheckoutResult(
            rawBody: try paddleResponseFixtureWithCruft(),
            checkoutId: "che_x", transactionId: "txn_x")

        let outcomes: [String: PaddlePrefetchOutcome] = [
            "pri_ready": .ready(bandit: bandit, paddle: paddle),
            "pri_entitled": .alreadyEntitled(code: "duplicate_subscription", message: "x", existingSubscriptionId: nil),
            "pri_failed": .failed(error: NSError(domain: "x", code: 0)),
            "pri_notstarted": .notStarted,
        ]

        let map = try XCTUnwrap(PaddleCheckoutPrefetchCoordinator.encodeBootstrapsToCtx(outcomesByPriceId: outcomes))

        XCTAssertEqual(Set(map.keys), ["pri_ready"], "Only .ready outcomes belong in the bootstrap map")
    }

    func testEncodeBootstrapsToCtx_returnsNilWhenNoReadyOutcomes() {
        let allFailed: [String: PaddlePrefetchOutcome] = [
            "pri_a": .failed(error: NSError(domain: "x", code: 0)),
            "pri_b": .notStarted,
        ]
        XCTAssertNil(PaddleCheckoutPrefetchCoordinator.encodeBootstrapsToCtx(outcomesByPriceId: allFailed))
        XCTAssertNil(PaddleCheckoutPrefetchCoordinator.encodeBootstrapsToCtx(outcomesByPriceId: [:]))
    }

    func testEncodeBootstrapsToCtx_tellsTheBundleWhichPaddleAccountAnswered() throws {
        let sandboxPaddle = PaddleTransactionCheckoutResult(
            rawBody: "{}".data(using: .utf8)!, checkoutId: "che_s", transactionId: "txn_s", sandbox: true)
        let bootstraps = try XCTUnwrap(PaddleCheckoutPrefetchCoordinator.encodeBootstrapsToCtx(
            outcomesByPriceId: [
                "pri_sandbox": .ready(bandit: makeBandit(), paddle: sandboxPaddle),
                "pri_live": .ready(bandit: makeBandit(), paddle: makePaddle()),
            ]
        ))

        XCTAssertEqual((bootstraps["pri_sandbox"] as? [String: Any])?["sandbox"] as? Bool, true)
        XCTAssertEqual((bootstraps["pri_live"] as? [String: Any])?["sandbox"] as? Bool, false)
    }

    func testEncodeBootstrapsToCtx_passesThroughBanditTransactionDataAndOmitsItWhenAbsent() throws {
        let transactionData = try JSONSerialization.data(withJSONObject: ["planChange": ["type": "upgrade"]])
        let withTransactionData = PaddleCreateTransactionForPaywallResponse(
            transactionId: "txn_with_context",
            paddleCustomerId: nil,
            isKnownCustomer: false,
            requestId: "req_with_context",
            banditTransactionData: transactionData
        )
        let withoutTransactionData = makeBandit(transactionId: "txn_without_context")
        let paddle = makePaddle()
        let bootstraps = try XCTUnwrap(PaddleCheckoutPrefetchCoordinator.encodeBootstrapsToCtx(
            outcomesByPriceId: [
                "pri_with_context": .ready(bandit: withTransactionData, paddle: paddle),
                "pri_without_context": .ready(bandit: withoutTransactionData, paddle: paddle),
            ]
        ))
        let withTransactionDataBootstrap = try XCTUnwrap(bootstraps["pri_with_context"] as? [String: Any])
        let withTransactionDataBandit = try XCTUnwrap(
            withTransactionDataBootstrap["banditResponse"] as? [String: Any]
        )
        let withoutTransactionDataBootstrap = try XCTUnwrap(bootstraps["pri_without_context"] as? [String: Any])
        let withoutTransactionDataBandit = try XCTUnwrap(
            withoutTransactionDataBootstrap["banditResponse"] as? [String: Any]
        )
        let transactionDataObject = try XCTUnwrap(
            withTransactionDataBandit["banditTransactionData"] as? [String: Any]
        )
        let planChange = try XCTUnwrap(transactionDataObject["planChange"] as? [String: Any])

        XCTAssertEqual(planChange["type"] as? String, "upgrade")
        XCTAssertNil(withoutTransactionDataBandit["banditTransactionData"])
    }

    func testEncodeBootstrapsToCtx_keepsOnlyBundleNeededFieldsInPaddleResponse() throws {
        let bandit = PaddleCreateTransactionForPaywallResponse(
            transactionId: "txn_test", paddleCustomerId: "ctm_x", isKnownCustomer: true, requestId: "req_test")
        let paddle = PaddleTransactionCheckoutResult(
            rawBody: try paddleResponseFixtureWithCruft(),
            checkoutId: "che_x",
            transactionId: "txn_test",
            paddleCheckoutContext: "signed-context-value"
        )

        let map = try XCTUnwrap(
            PaddleCheckoutPrefetchCoordinator.encodeBootstrapsToCtx(
                outcomesByPriceId: ["pri_x": .ready(bandit: bandit, paddle: paddle)])
        )
        let bootstrap = try XCTUnwrap(map["pri_x"] as? [String: Any])
        XCTAssertEqual(bootstrap["paddleCheckoutContext"] as? String, "signed-context-value")
        let response = try XCTUnwrap(bootstrap["paddleCheckoutResponse"] as? [String: Any])
        let data = try XCTUnwrap(response["data"] as? [String: Any])

        XCTAssertEqual(data["id"] as? String, "che_x")
        XCTAssertEqual(data["transaction_id"] as? String, "txn_test")
        XCTAssertEqual(data["status"] as? String, "draft")
        XCTAssertEqual(data["currency_code"] as? String, "USD")
        XCTAssertEqual(data["ip_geo_country_code"] as? String, "US")
        XCTAssertEqual(data["ip_geo_postal_code"] as? String, "94102")
        XCTAssertEqual(data["created_at"] as? String, "2026-05-07T02:53:11+00:00")
        XCTAssertEqual(data["consent_required"] as? Bool, true)

        let customer = try XCTUnwrap(data["customer"] as? [String: Any])
        XCTAssertEqual(customer["email"] as? String, "u@e.com")

        let seller = try XCTUnwrap(data["seller"] as? [String: Any])
        XCTAssertEqual(seller["name"] as? String, "Helium")

        let items = try XCTUnwrap(data["items"] as? [[String: Any]])
        XCTAssertEqual(items.count, 1)
        let item = items[0]
        let billing = try XCTUnwrap(item["billing_cycle"] as? [String: Any])
        XCTAssertEqual(billing["interval"] as? String, "month")
        XCTAssertEqual(billing["frequency"] as? Int, 1)
        let trial = try XCTUnwrap(item["trial_period"] as? [String: Any])
        XCTAssertEqual(trial["interval"] as? String, "day")
        XCTAssertEqual(trial["frequency"] as? Int, 7)
        let unitPrice = try XCTUnwrap((item["price"] as? [String: Any])?["unit_price"] as? [String: Any])
        XCTAssertEqual(unitPrice["amount"] as? String, "499")
        XCTAssertEqual(unitPrice["currency_code"] as? String, "USD")
        XCTAssertEqual(item["tax_rate"] as? Double, 0)

        let recurring = try XCTUnwrap(data["recurring_totals"] as? [String: Any])
        XCTAssertEqual(recurring["total"] as? Double, 4.99)
        XCTAssertEqual(recurring["subtotal"] as? Double, 4.99)
        let totals = try XCTUnwrap(data["totals"] as? [String: Any])
        XCTAssertEqual(totals["total"] as? Double, 0)
        XCTAssertEqual(totals["subtotal"] as? Double, 0)

        let discount = try XCTUnwrap(data["discount"] as? [String: Any])
        XCTAssertEqual(discount["id"] as? String, "disc_x")
        XCTAssertEqual(discount["recur"] as? Bool, true)

        let payments = try XCTUnwrap(data["payments"] as? [String: Any])
        let methods = try XCTUnwrap(payments["methods_available"] as? [[String: Any]])
        XCTAssertEqual(methods.count, 1, "Non-Apple-Pay methods must be filtered out")
        XCTAssertEqual(methods[0]["type"] as? String, "PI_APPLE_PAY")
        let stripeOpts = try XCTUnwrap(methods[0]["stripe_options"] as? [String: Any])
        XCTAssertEqual(stripeOpts["api_key"] as? String, "pk_test_xxx")
        XCTAssertEqual(stripeOpts["country_code"] as? String, "US")
    }

    func testEncodeBootstrapsToCtx_dropsLargeUnusedFields() throws {
        let bandit = PaddleCreateTransactionForPaywallResponse(
            transactionId: "txn_x", paddleCustomerId: nil, isKnownCustomer: false, requestId: "req_x")
        let paddle = PaddleTransactionCheckoutResult(
            rawBody: try paddleResponseFixtureWithCruft(),
            checkoutId: "che_x", transactionId: "txn_x")

        let map = try XCTUnwrap(
            PaddleCheckoutPrefetchCoordinator.encodeBootstrapsToCtx(
                outcomesByPriceId: ["pri_x": .ready(bandit: bandit, paddle: paddle)])
        )
        let data = try XCTUnwrap(
            ((map["pri_x"] as? [String: Any])?["paddleCheckoutResponse"] as? [String: Any])?["data"] as? [String: Any]
        )

        for key in [
            "experimentation",
            "settings",
            "custom_data",
            "type", "is_free", "environment",
            "ip_geo_region", "source_page", "messages", "subscription",
        ] {
            XCTAssertNil(data[key], "Field `\(key)` should be dropped by the trim")
        }

        let item = try XCTUnwrap((data["items"] as? [[String: Any]])?.first)
        for key in ["id", "quantity", "totals", "recurring_totals", "product", "price_id"] {
            XCTAssertNil(item[key], "items[].\(key) should be dropped by the trim")
        }
        XCTAssertNotNil(item["tax_rate"], "items[].tax_rate must be preserved for localized VAT calculation")
        let price = try XCTUnwrap(item["price"] as? [String: Any])
        XCTAssertEqual(Set(price.keys), ["unit_price"], "items[].price should only contain unit_price")

        let methods = try XCTUnwrap((data["payments"] as? [String: Any])?["methods_available"] as? [[String: Any]])
        XCTAssertEqual(Set(methods[0].keys), ["type", "stripe_options"],
                       "Apple Pay entry should be trimmed to {type, stripe_options} only")
    }

    // MARK: - Already-entitled encoding for non-tapped products

    func testEncodeAlreadyEntitledToCtx_returnsMapKeyedByPriceId() throws {
        let outcomes: [String: PaddlePrefetchOutcome] = [
            "pri_yearly": .alreadyEntitled(code: "duplicate_subscription", message: "You already own yearly", existingSubscriptionId: nil),
            "pri_lifetime": .alreadyEntitled(code: "duplicate_subscription", message: "You already own lifetime", existingSubscriptionId: nil),
        ]

        let map = try XCTUnwrap(PaddleCheckoutPrefetchCoordinator.encodeAlreadyEntitledToCtx(outcomesByPriceId: outcomes))

        XCTAssertEqual(Set(map.keys), ["pri_yearly", "pri_lifetime"])
        let yearly = try XCTUnwrap(map["pri_yearly"] as? [String: Any])
        XCTAssertEqual(yearly["code"] as? String, "duplicate_subscription")
        XCTAssertEqual(yearly["message"] as? String, "You already own yearly")
        let lifetime = try XCTUnwrap(map["pri_lifetime"] as? [String: Any])
        XCTAssertEqual(lifetime["message"] as? String, "You already own lifetime")
    }

    func testEncodeAlreadyEntitledToCtx_skipsNonEntitledOutcomes() throws {
        let bandit = makeBandit()
        let paddle = makePaddle()
        let outcomes: [String: PaddlePrefetchOutcome] = [
            "pri_entitled": .alreadyEntitled(code: "duplicate_subscription", message: "x", existingSubscriptionId: nil),
            "pri_ready": .ready(bandit: bandit, paddle: paddle),
            "pri_failed": .failed(error: NSError(domain: "x", code: 0)),
            "pri_notstarted": .notStarted,
        ]

        let map = try XCTUnwrap(PaddleCheckoutPrefetchCoordinator.encodeAlreadyEntitledToCtx(outcomesByPriceId: outcomes))

        XCTAssertEqual(Set(map.keys), ["pri_entitled"], "Only .alreadyEntitled outcomes belong in the entitled map")
    }

    func testEncodeAlreadyEntitledToCtx_includesExistingSubscriptionIdWhenPresent() throws {
        let outcomes: [String: PaddlePrefetchOutcome] = [
            "pri_yearly": .alreadyEntitled(
                code: "duplicate_subscription",
                message: "You already own yearly",
                existingSubscriptionId: "sub_01k_abc"
            ),
        ]

        let map = try XCTUnwrap(PaddleCheckoutPrefetchCoordinator.encodeAlreadyEntitledToCtx(outcomesByPriceId: outcomes))

        let yearly = try XCTUnwrap(map["pri_yearly"] as? [String: Any])
        XCTAssertEqual(yearly["existingSubscriptionId"] as? String, "sub_01k_abc")
    }

    func testEncodeAlreadyEntitledToCtx_omitsExistingSubscriptionIdWhenNil() throws {
        let outcomes: [String: PaddlePrefetchOutcome] = [
            "pri_yearly": .alreadyEntitled(
                code: "duplicate_subscription",
                message: "You already own yearly",
                existingSubscriptionId: nil
            ),
        ]

        let map = try XCTUnwrap(PaddleCheckoutPrefetchCoordinator.encodeAlreadyEntitledToCtx(outcomesByPriceId: outcomes))

        let yearly = try XCTUnwrap(map["pri_yearly"] as? [String: Any])
        XCTAssertNil(yearly["existingSubscriptionId"], "Field absent when SDK didn't extract an id")
    }

    func testEncodeAlreadyEntitledToCtx_returnsNilWhenNoEntitledOutcomes() {
        let allReady: [String: PaddlePrefetchOutcome] = [
            "pri_a": .ready(bandit: makeBandit(), paddle: makePaddle()),
        ]
        XCTAssertNil(PaddleCheckoutPrefetchCoordinator.encodeAlreadyEntitledToCtx(outcomesByPriceId: allReady))
        XCTAssertNil(PaddleCheckoutPrefetchCoordinator.encodeAlreadyEntitledToCtx(outcomesByPriceId: [:]))
    }

    // MARK: - Tapped-product short-circuit decision

    func testTappedShortCircuit_whenTappedIsAlreadyEntitled_returnsCodeAndMessage() {
        let outcomes: [String: PaddlePrefetchOutcome] = [
            "pri_tapped": .alreadyEntitled(code: "duplicate_subscription", message: "You already own this", existingSubscriptionId: nil),
            "pri_other": .ready(bandit: makeBandit(), paddle: makePaddle()),
        ]
        let result = PaddleCheckoutPrefetchCoordinator.tappedShortCircuit(
            in: outcomes, tappedPriceId: "pri_tapped"
        )
        XCTAssertEqual(result?.code, "duplicate_subscription")
        XCTAssertEqual(result?.message, "You already own this")
    }

    func testTappedShortCircuit_whenOnlyOtherPriceIdIsAlreadyEntitled_doesNotShortCircuit() {
        let outcomes: [String: PaddlePrefetchOutcome] = [
            "pri_tapped": .ready(bandit: makeBandit(), paddle: makePaddle()),
            "pri_other": .alreadyEntitled(code: "duplicate_subscription", message: "You own yearly", existingSubscriptionId: nil),
        ]
        let result = PaddleCheckoutPrefetchCoordinator.tappedShortCircuit(
            in: outcomes, tappedPriceId: "pri_tapped"
        )
        XCTAssertNil(result, "Other priceIds being alreadyEntitled must not block the tapped purchase")
    }

    func testTappedShortCircuit_whenTappedIsReady_returnsNil() {
        let outcomes: [String: PaddlePrefetchOutcome] = [
            "pri_tapped": .ready(bandit: makeBandit(), paddle: makePaddle()),
        ]
        XCTAssertNil(PaddleCheckoutPrefetchCoordinator.tappedShortCircuit(
            in: outcomes, tappedPriceId: "pri_tapped"
        ))
    }

    func testTappedShortCircuit_whenTappedIsMissingFromMap_returnsNil() {
        let outcomes: [String: PaddlePrefetchOutcome] = [
            "pri_other": .alreadyEntitled(code: "duplicate_subscription", message: "x", existingSubscriptionId: nil),
        ]
        XCTAssertNil(PaddleCheckoutPrefetchCoordinator.tappedShortCircuit(
            in: outcomes, tappedPriceId: "pri_tapped"
        ))
    }

    /// Only `duplicate_subscription` is restorable; `trial_already_used` is not.
    func testTappedShortCircuit_whenTappedIsTrialAlreadyUsed_returnsNil() {
        let outcomes: [String: PaddlePrefetchOutcome] = [
            "pri_tapped": .alreadyEntitled(
                code: "trial_already_used",
                message: "You've already used your free trial",
                existingSubscriptionId: nil
            ),
        ]
        XCTAssertNil(PaddleCheckoutPrefetchCoordinator.tappedShortCircuit(
            in: outcomes, tappedPriceId: "pri_tapped"
        ),
        "trial_already_used must NOT short-circuit")
    }

    func testTappedShortCircuit_whenTappedIsFailed_returnsNil() {
        let outcomes: [String: PaddlePrefetchOutcome] = [
            "pri_tapped": .failed(error: NSError(domain: "x", code: 0)),
        ]
        XCTAssertNil(PaddleCheckoutPrefetchCoordinator.tappedShortCircuit(
            in: outcomes, tappedPriceId: "pri_tapped"
        ))
    }

    func testAllOfferedShortCircuitRequiresTappedAndEveryOfferedPriceAndPrefersTappedPrice() {
        let siblingPriceOutcomes: [String: PaddlePrefetchOutcome] = [
            "pri_sibling": .alreadyEntitled(code: "duplicate_subscription", message: "sibling", existingSubscriptionId: nil),
            "pri_other": .alreadyEntitled(code: "duplicate_subscription", message: "other", existingSubscriptionId: nil),
        ]

        let offeredKeys = ["pro_a:pri_current", "pro_a:pri_sibling", "pro_b:pri_other"]
        XCTAssertNil(PaddleCheckoutPrefetchCoordinator.allOfferedShortCircuit(
            in: siblingPriceOutcomes,
            offeredProductKeys: offeredKeys,
            tappedProductKey: "pro_a:pri_tapped"
        ))

        var completePriceOutcomes = siblingPriceOutcomes
        completePriceOutcomes["pri_current"] = .alreadyEntitled(
            code: "duplicate_subscription",
            message: "current",
            existingSubscriptionId: nil
        )
        let offeredResult = PaddleCheckoutPrefetchCoordinator.allOfferedShortCircuit(
            in: completePriceOutcomes,
            offeredProductKeys: offeredKeys,
            tappedProductKey: "pro_a:pri_tapped"
        )
        XCTAssertNil(offeredResult)

        var tappedPriceOutcomes = completePriceOutcomes
        tappedPriceOutcomes["pri_tapped"] = .alreadyEntitled(
            code: "duplicate_subscription",
            message: "tapped",
            existingSubscriptionId: nil
        )
        let tappedResult = PaddleCheckoutPrefetchCoordinator.allOfferedShortCircuit(
            in: tappedPriceOutcomes,
            offeredProductKeys: offeredKeys,
            tappedProductKey: "pro_a:pri_tapped"
        )
        XCTAssertEqual(tappedResult?.code, "duplicate_subscription")
        XCTAssertEqual(tappedResult?.message, "tapped")
    }

    func testAllOfferedShortCircuitRequiresEverySameProductPriceAndRestorableOutcome() {
        let weekly = "pro_a:pri_weekly"
        let annual = "pro_a:pri_annual"
        let weeklyDuplicateAndAnnualReady: [String: PaddlePrefetchOutcome] = [
            "pri_weekly": .alreadyEntitled(
                code: "duplicate_subscription",
                message: "weekly",
                existingSubscriptionId: nil
            ),
            "pri_annual": .ready(bandit: makeBandit(), paddle: makePaddle()),
        ]
        XCTAssertNil(
            PaddleCheckoutPrefetchCoordinator.allOfferedShortCircuit(
                in: weeklyDuplicateAndAnnualReady,
                offeredProductKeys: [weekly, annual],
                tappedProductKey: weekly
            )
        )

        XCTAssertNil(
            PaddleCheckoutPrefetchCoordinator.allOfferedShortCircuit(
                in: [
                    "pri_trial": .alreadyEntitled(
                        code: "trial_already_used",
                        message: "trial",
                        existingSubscriptionId: nil
                    ),
                    "pri_annual": .alreadyEntitled(
                        code: "duplicate_subscription",
                        message: "annual",
                        existingSubscriptionId: nil
                    ),
                ],
                offeredProductKeys: ["pro_a:pri_trial", annual],
                tappedProductKey: annual
            )
        )

        let multiPriceOutcomes: [String: PaddlePrefetchOutcome] = [
            "pri_trial": .alreadyEntitled(
                code: "duplicate_subscription",
                message: "trial",
                existingSubscriptionId: nil
            ),
            "pri_annual": .alreadyEntitled(
                code: "duplicate_subscription",
                message: "tapped",
                existingSubscriptionId: nil
            ),
        ]
        let multiPriceResult = PaddleCheckoutPrefetchCoordinator.allOfferedShortCircuit(
            in: multiPriceOutcomes,
            offeredProductKeys: ["pro_a:pri_trial", annual],
            tappedProductKey: annual
        )
        XCTAssertEqual(multiPriceResult?.message, "tapped")

        XCTAssertNil(
            PaddleCheckoutPrefetchCoordinator.allOfferedShortCircuit(
                in: [
                    "pri_annual": .alreadyEntitled(
                        code: "duplicate_subscription",
                        message: "annual",
                        existingSubscriptionId: nil
                    ),
                ],
                offeredProductKeys: ["malformed", annual],
                tappedProductKey: annual
            )
        )

        XCTAssertNotNil(PaddleCheckoutPrefetchCoordinator.allOfferedShortCircuit(
            in: [
                "pri_tapped": .alreadyEntitled(
                    code: "duplicate_subscription",
                    message: "tapped",
                    existingSubscriptionId: nil
                ),
            ],
            offeredProductKeys: [],
            tappedProductKey: "pro_a:pri_tapped"
        ))
    }

    // MARK: - Composite key extraction

    func testExtractPriceIds_extractsPriPrefixedSuffixesFromCompositeKeys() {
        let composites = [
            "pro_01abc:pri_01xyz",
            "pro_01def:pri_01def_yearly",
        ]
        let priceIds = PaddleCheckoutPrefetchCoordinator.extractPriceIds(from: composites)
        XCTAssertEqual(priceIds, ["pri_01xyz", "pri_01def_yearly"])
    }

    func testExtractPriceId_rejectsKeyWithNoColon() {
        XCTAssertNil(
            PaddleCheckoutPrefetchCoordinator.extractPriceId(from: "pri_just_a_priceid"),
            "A key without a colon is not a composite key, even if it starts with `pri_`."
        )
    }

    func testExtractPriceId_rejectsKeyWithMultipleColons() {
        XCTAssertNil(
            PaddleCheckoutPrefetchCoordinator.extractPriceId(from: "pro_x:extra:pri_y")
        )
    }

    func testExtractPriceIds_skipsMalformedCompositeKeys() {
        let composites = [
            "pro_01abc:pri_valid",
            "no_colon_here",
            "pro_01def:NOT_pri_prefixed",
            "",
            ":pri_orphan",
            "pro_x:extra:pri_y",
        ]
        let priceIds = PaddleCheckoutPrefetchCoordinator.extractPriceIds(from: composites)
        XCTAssertEqual(priceIds, ["pri_valid"])
    }

    func testExtractPriceIds_returnsEmptyForEmptyInput() {
        XCTAssertEqual(PaddleCheckoutPrefetchCoordinator.extractPriceIds(from: []), [])
    }

    // MARK: - Parallel prefetch

    func testPrefetch_runsMultiplePriceIdsInParallel() async throws {
        MockURLProtocol.requestHandler = { request in
            let url = request.url!.absoluteString
            if url.contains("/paddle/create-transaction-for-paywall") {
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, self.banditSuccessBody(transactionId: "txn_some").data(using: .utf8)!)
            } else if url.contains("/transaction-checkout") {
                let response = HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!
                return (response, self.bffSuccessBody(checkoutId: "che_some", transactionId: "txn_some").data(using: .utf8)!)
            }
            throw NSError(domain: "test", code: 0)
        }

        coordinator.prefetch(
            paywallSession: testSession,
            priceIds: ["pri_a", "pri_b"],
            paddleClientToken: "live_xyz",
            iosBundleId: nil
        )

        let outcomeA = await coordinator.awaitOutcome(sessionId: testSessionId, priceId: "pri_a")
        let outcomeB = await coordinator.awaitOutcome(sessionId: testSessionId, priceId: "pri_b")

        guard case .ready = outcomeA else {
            XCTFail("Expected .ready for pri_a, got \(outcomeA)")
            return
        }
        guard case .ready = outcomeB else {
            XCTFail("Expected .ready for pri_b, got \(outcomeB)")
            return
        }

        let urls = MockURLProtocol.capturedRequests.compactMap { $0.url?.absoluteString }
        let banditCalls = urls.filter { $0.contains("/paddle/create-transaction-for-paywall") }
        let bffCalls = urls.filter { $0.contains("/transaction-checkout") && !$0.contains("/paddle/create-transaction-for-paywall") }
        XCTAssertEqual(banditCalls.count, 2, "Expected 2 bandit calls (one per priceId)")
        XCTAssertEqual(bffCalls.count, 2, "Expected 2 BFF calls (one per priceId)")
    }
}
