import XCTest
import SwiftUI
import UIKit
@testable import Helium

private actor SuspendedPaywallEntitlementsSource: ThirdPartyEntitlementsSource {
    let started: XCTestExpectation
    private var continuation: CheckedContinuation<Set<String>, Never>?
    private var released = false
    private let products: Set<String>

    init(started: XCTestExpectation, products: Set<String> = []) {
        self.started = started
        self.products = products
    }

    func purchasedHeliumProductIds() async -> Set<String> {
        if released { return products }
        return await withCheckedContinuation {
            continuation = $0
            started.fulfill()
        }
    }

    func release() {
        released = true
        continuation?.resume(returning: products)
        continuation = nil
    }

    func hasAnyActiveSubscription() async -> Bool { false }
    func activeSubscriptions() async -> Set<String> { [] }
    nonisolated func invalidateCache() {}
}

private actor AllocatedPaywallEntitlementsSource: ThirdPartyEntitlementsSource {
    func purchasedHeliumProductIds() async -> Set<String> { ["com.test.product"] }
    func hasAnyActiveSubscription() async -> Bool { true }
    func activeSubscriptions() async -> Set<String> { ["com.test.product"] }
    nonisolated func invalidateCache() {}
}

final class PaywallSkipTests: HeliumTestCase {

    override func setUp() {
        super.setUp()
        ExperimentAllocationTracker.shared.reset()
    }

    override func tearDown() {
        ExperimentAllocationTracker.shared.reset()
        super.tearDown()
    }

    private func experimentConfig(shouldShow: Bool = false, hasNoPaywallArm: Bool? = nil, trigger: String = "checkout") throws -> HeliumFetchedConfig {
        let fixture = #"""
        {"shouldShow":false,"experimentID":"exp-flow","paywallID":0,"paywallUUID":"synthetic-arm","paywallVersionUUID":"","paywallTemplateName":"Your paywall","productsOffered":[],"productsOfferedIOS":[],"productsOfferedAndroid":[],"productsOfferedStripe":[],"productsOfferedPaddle":[],"webProductsOfferedStripe":[],"webProductsOfferedPaddle":[],"fallbackPaywallName":"","resolvedConfig":{},"additionalPaywallFields":{},"experimentInfo":{"experimentId":"exp-flow","experimentName":"A/A","experimentType":"A/B/n test","experimentMetadata":{},"experimentVersionId":"skip-version","audienceId":"1","audienceData":"{}","chosenVariantDetails":{"allocationId":"synthetic-arm","allocationName":"Your paywall","allocationIndex":0,"allocationMetadata":{"paywall_id":"synthetic-arm","percentage":50,"variant_type":"control","variant_name":"Your paywall","show_paywall":false}},"hashDetails":{"hashedUserId":"u1","hashedUserIdBucket1To100":42,"hashMethod":"HASH_USER_ID"}}}
        """#
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(fixture.utf8)) as? [String: Any])
        object["shouldShow"] = shouldShow
        if let hasNoPaywallArm, var experimentInfo = object["experimentInfo"] as? [String: Any] {
            experimentInfo["hasNoPaywallArm"] = hasNoPaywallArm
            object["experimentInfo"] = experimentInfo
        }
        var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(makeTestConfig(triggers: [:]))) as? [String: Any])
        envelope["triggerToPaywalls"] = [trigger: object]
        let data = try JSONSerialization.data(withJSONObject: envelope)
        return try JSONDecoder().decode(HeliumFetchedConfig.self, from: data)
    }

    private func configureFallbackView() throws {
        Helium.shared.markInitializedForTesting()
        var info = makeTestPaywallInfo(paywallName: "default_fallback_paywall", products: ["fallback.product"])
        info.resolvedConfig = AnyCodable([
            "baseStack": ["componentProps": ["bundleURL": "https://cdn.example.com/bundles/bundle_skip_test.html"]]
        ] as [String: Any])
        let config = makeTestConfig(
            triggers: [HeliumFallbackViewManager.defaultFallbackTrigger: info],
            bundles: ["skip_test": "<html>fallback</html>"]
        )
        HeliumFallbackViewManager.shared.injectFallbackConfigForTesting(config, json: try JSON(data: JSONEncoder().encode(config)))
        XCTAssertNotNil(HeliumPaywallPresenter.shared.upsellViewResultFor(trigger: "unassigned", presentationContext: .empty).viewAndSession)
    }

    func testSkipExperimentFlagSurvivesExperimentInfoRoundTrip() throws {
        for flag in [nil, false, true] as [Bool?] {
            let config = try experimentConfig(shouldShow: true, hasNoPaywallArm: flag)
            let info = try XCTUnwrap(config.extractExperimentInfo(trigger: "checkout"))
            let encoded = try JSONEncoder().encode(info)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            XCTAssertEqual(object["hasNoPaywallArm"] as? Bool, flag)
            let restored = try JSONDecoder().decode(ExperimentInfo.self, from: encoded)
            let restoredObject = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(restored)) as? [String: Any])
            XCTAssertEqual(restoredObject["hasNoPaywallArm"] as? Bool, flag)
        }
    }

    func testMissingProductDiagnosticsIncludeSkipEntries() throws {
        var config = try experimentConfig()
        var show = makeTestPaywallInfo(trigger: "show")
        show.productsOfferedIOS = []
        config.triggerToPaywalls["show"] = show
        config.triggerToPaywalls["with_products"] = makeTestPaywallInfo(trigger: "with_products")
        XCTAssertEqual(Set(config.getTriggersWithMissingProducts()), Set(["checkout", "show"]))
    }

    func testMissingProductDiagnosticsAreEmptyWithoutMissingProducts() {
        XCTAssertTrue(makeTestConfig(triggers: [:]).getTriggersWithMissingProducts().isEmpty)
        let config = makeTestConfig(triggers: ["show": makeTestPaywallInfo(trigger: "show")])
        XCTAssertTrue(config.getTriggersWithMissingProducts().isEmpty)
    }

    func testDeprecatedViewReturnsConfiguredFallbackForProductlessEntry() throws {
        try configureFallbackView()
        injectConfig(try experimentConfig())

        XCTAssertNotNil(Helium.shared.upsellViewForTrigger(trigger: "checkout"))
        let result = HeliumPaywallPresenter.shared.upsellViewResultFor(trigger: "checkout", presentationContext: .empty)
        XCTAssertNotNil(result.viewAndSession)
        XCTAssertTrue(result.isFallback)
        XCTAssertEqual(result.fallbackReason, .noProductsIOS)
        drainMainActor()

        let events = mockDelegate.receivedEvents
        XCTAssertEqual(events.filter { $0 is UserAllocatedEvent }.count, 0)
        XCTAssertEqual(events.filter { $0 is PaywallSkippedEvent }.count, 0)
        XCTAssertFalse(events.contains { $0 is PaywallOpenEvent || $0 is PaywallOpenFailedEvent || $0 is PaywallCloseEvent })
        XCTAssertFalse(Helium.shared.hidePaywall())
    }

    func testHoldoutInspectionPreservesContentAvailabilityWithoutAllocation() throws {
        try configureFallbackView()
        injectConfig(try experimentConfig())

        let result = Helium.shared.canShowPaywallFor(trigger: "checkout")
        XCTAssertTrue(result.canShow)
        XCTAssertEqual(result.isFallback, true)
        XCTAssertEqual(result.paywallUnavailableReason, .noProductsIOS)
        drainMainActor()
        XCTAssertFalse(mockDelegate.receivedEvents.contains { $0 is UserAllocatedEvent || $0 is PaywallSkippedEvent })
        XCTAssertFalse(Helium.shared.hidePaywall())
    }

    @MainActor
    func testModalSkipsConfigArrivingBeforePresentationBegins() throws {
        try configureFallbackView()
        XCTAssertNil(HeliumFetchedConfigManager.shared.getPaywallInfoForTrigger("checkout"))
        let dispatched = DispatchSemaphore(value: 0)
        let notShown = expectation(description: "Targeting holdout callback")
        DispatchQueue.global().async {
            Helium.shared.presentPaywall(
                trigger: "checkout", config: PaywallPresentationConfig(loadingBudget: 0),
                onPaywallNotShown: {
                    XCTAssertEqual($0, .targetingHoldout)
                    notShown.fulfill()
                }
            )
            dispatched.signal()
        }
        XCTAssertEqual(dispatched.wait(timeout: .now() + 5), .success)
        injectConfig(try experimentConfig())
        waitForEventDispatch {
            self.mockDelegate.receivedEvents.contains { $0 is PaywallSkippedEvent || $0 is PaywallOpenFailedEvent || $0 is PaywallOpenEvent }
        }
        drainMainActor()
        wait(for: [notShown], timeout: 2)

        let events = mockDelegate.receivedEvents
        XCTAssertEqual(events.filter { $0 is UserAllocatedEvent }.count, 1)
        XCTAssertEqual(events.filter { $0 is PaywallSkippedEvent }.count, 1)
        XCTAssertFalse(events.contains { $0 is PaywallOpenEvent || $0 is PaywallOpenFailedEvent || $0 is PaywallCloseEvent })
        XCTAssertFalse(Helium.shared.hidePaywall())
    }

    @MainActor
    func testLoadingTimeoutCannotRestartEntitlementDecision() throws {
        try configureFallbackView()
        let root = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        window.rootViewController = root
        window.makeKeyAndVisible()
        let started = expectation(description: "Download decision awaiting entitlement")
        let source = SuspendedPaywallEntitlementsSource(started: started)
        Helium.config.thirdPartyEntitlementsSource = source
        let presenter = HeliumPaywallPresenter.shared
        defer {
            _ = presenter.hideUpsell(animated: false)
            drainMainActor()
            window.isHidden = true
            window.rootViewController = nil
            Helium.config.thirdPartyEntitlementsSource = nil
            Task { await source.release() }
        }

        Helium.shared.presentPaywall(
            trigger: "checkout",
            config: PaywallPresentationConfig(presentFromViewController: root, dontShowIfAlreadyEntitled: true, loadingBudget: 1),
            onPaywallNotShown: { _ in }
        )
        waitForEventDispatch { root.presentedViewController is HeliumViewController }
        let loading = try XCTUnwrap(root.presentedViewController as? HeliumViewController)
        XCTAssertTrue(loading.isLoading)

        injectConfig(try experimentConfig(shouldShow: true, hasNoPaywallArm: true))
        NotificationCenter.default.post(name: NSNotification.Name("HeliumConfigDownloadComplete"), object: nil)
        wait(for: [started], timeout: 3)

        let released = expectation(description: "Release after loading timeout")
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await source.release()
            released.fulfill()
        }
        wait(for: [released], timeout: 4)
        waitForEventDispatch { self.mockDelegate.receivedEvents.contains { $0 is PaywallOpenEvent } }
        drainMainActor()

        let allocations = mockDelegate.receivedEvents.compactMap { $0 as? UserAllocatedEvent }
        XCTAssertEqual(allocations.map { $0.experimentInfo.experimentId }, ["exp-flow"])
        XCTAssertEqual(mockDelegate.receivedEvents.filter { $0 is PaywallOpenEvent }.count, 1)
        XCTAssertFalse(mockDelegate.receivedEvents.contains { $0 is PaywallSkippedEvent || $0 is PaywallOpenFailedEvent })
        XCTAssertTrue(root.presentedViewController === loading)
        XCTAssertFalse(loading.isLoading)
    }

    @MainActor
    func testModalUsesSkipConfigDownloadedWhileDecisionIsQueued() throws {
        try configureFallbackView()
        XCTAssertNil(HeliumFetchedConfigManager.shared.getPaywallInfoForTrigger("checkout"))
        let notShown = expectation(description: "Queued presentation skips")
        Helium.shared.presentPaywall(
            trigger: "checkout", config: PaywallPresentationConfig(loadingBudget: 0),
            onPaywallNotShown: {
                XCTAssertEqual($0, .targetingHoldout)
                notShown.fulfill()
            }
        )
        injectConfig(try experimentConfig())
        waitForEventDispatch {
            self.mockDelegate.receivedEvents.contains { $0 is PaywallSkippedEvent || $0 is PaywallOpenFailedEvent || $0 is PaywallOpenEvent }
        }
        drainMainActor()
        wait(for: [notShown], timeout: 2)

        let events = mockDelegate.receivedEvents
        XCTAssertEqual(events.filter { $0 is UserAllocatedEvent }.count, 1)
        XCTAssertEqual(events.filter { $0 is PaywallSkippedEvent }.count, 1)
        XCTAssertFalse(events.contains { $0 is PaywallOpenEvent || $0 is PaywallOpenFailedEvent || $0 is PaywallCloseEvent })
        XCTAssertFalse(Helium.shared.hidePaywall())
    }

    @MainActor
    func testModalSkipsConfigArrivingDuringEntitlementWait() throws {
        Helium.shared.markInitializedForTesting()
        injectConfig(try experimentConfig(shouldShow: true))
        let started = expectation(description: "Entitlement check started")
        let source = SuspendedPaywallEntitlementsSource(started: started)
        Helium.config.thirdPartyEntitlementsSource = source
        defer {
            Helium.config.thirdPartyEntitlementsSource = nil
            Task { await source.release() }
        }
        var reason: PaywallNotShownReason?
        Helium.shared.presentPaywall(
            trigger: "checkout",
            config: PaywallPresentationConfig(dontShowIfAlreadyEntitled: true),
            onPaywallNotShown: { reason = $0 }
        )
        wait(for: [started], timeout: 3)

        injectConfig(try experimentConfig())
        Task { await source.release() }
        waitForEventDispatch { reason != nil }
        drainMainActor()

        XCTAssertEqual(reason, .targetingHoldout)
        let events = mockDelegate.receivedEvents
        XCTAssertEqual(events.filter { $0 is UserAllocatedEvent }.count, 1)
        XCTAssertEqual(events.compactMap { ($0 as? PaywallSkippedEvent)?.skipReason }, [.targetingHoldout])
        XCTAssertFalse(events.contains { $0 is PaywallOpenEvent || $0 is PaywallOpenFailedEvent })
        XCTAssertFalse(Helium.shared.hidePaywall())
    }

    @MainActor
    func testLoadingSkipsConfigArrivingDuringEntitlementWait() throws {
        try configureFallbackView()
        let root = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        window.rootViewController = root
        window.makeKeyAndVisible()
        let started = expectation(description: "Download decision awaiting entitlement")
        let source = SuspendedPaywallEntitlementsSource(started: started)
        Helium.config.thirdPartyEntitlementsSource = source
        defer {
            _ = HeliumPaywallPresenter.shared.hideUpsell(animated: false)
            drainMainActor()
            window.isHidden = true
            window.rootViewController = nil
            Helium.config.thirdPartyEntitlementsSource = nil
            Task { await source.release() }
        }

        var reason: PaywallNotShownReason?
        Helium.shared.presentPaywall(
            trigger: "checkout",
            config: PaywallPresentationConfig(presentFromViewController: root, dontShowIfAlreadyEntitled: true, loadingBudget: 10),
            onPaywallNotShown: { reason = $0 }
        )
        waitForEventDispatch { root.presentedViewController is HeliumViewController }
        XCTAssertEqual((root.presentedViewController as? HeliumViewController)?.isLoading, true)

        injectConfig(try experimentConfig(shouldShow: true))
        NotificationCenter.default.post(name: NSNotification.Name("HeliumConfigDownloadComplete"), object: nil)
        wait(for: [started], timeout: 3)

        injectConfig(try experimentConfig())
        Task { await source.release() }
        waitForEventDispatch(timeout: 3) { reason != nil && root.presentedViewController == nil }
        drainMainActor()

        XCTAssertEqual(reason, .targetingHoldout)
        XCTAssertNil(root.presentedViewController)
        let events = mockDelegate.receivedEvents
        XCTAssertEqual(events.filter { $0 is UserAllocatedEvent }.count, 1)
        XCTAssertEqual(events.compactMap { ($0 as? PaywallSkippedEvent)?.skipReason }, [.targetingHoldout])
        XCTAssertFalse(events.contains { $0 is PaywallOpenEvent || $0 is PaywallOpenFailedEvent })
    }

    @MainActor
    func testRegularLoadingResolvesLatestAssignmentAndSessionAttribution() async throws {
        try await assertLoadingAssignmentAfterRefresh()
    }

    @MainActor
    private func assertLoadingAssignmentAfterRefresh() async throws {
        try configureFallbackView()
        let previousReadiness = Helium.config.enableWebApplePayReadiness
        Helium.config.enableWebApplePayReadiness = false
        ApplePayHelper.shared.setCanMakePaymentsForTesting(true)
        let configRequested = expectation(description: "Initial config requested")
        let bundleRequested = expectation(description: "Initial bundle download suspended")
        var requestCount = 0
        let server = try StalledConfigServer {
            requestCount += 1
            if requestCount == 1 { configRequested.fulfill() }
            if requestCount == 2 { bundleRequested.fulfill() }
        }
        defer {
            HeliumFetchedConfigManager.reset()
            server.stop()
            Helium.config.enableWebApplePayReadiness = previousReadiness
            ApplePayHelper.shared.setCanMakePaymentsForTesting(nil)
        }
        try await server.start()

        var initial = try experimentConfig(shouldShow: true, hasNoPaywallArm: false)
        initial.bundles = nil
        initial.triggerToPaywalls["checkout"]?.productsOfferedIOS = ["com.test.product"]
        initial.triggerToPaywalls["checkout"]?.resolvedConfig = AnyCodable([
            "baseStack": ["componentProps": ["bundleURL": "http://127.0.0.1:\(server.port)/bundle_\(UUID().uuidString).html"]]
        ] as [String: Any])
        HeliumFetchedConfigManager.shared.fetchConfig(endpoint: "http://127.0.0.1:\(server.port)/config", apiKey: "test_key") { _ in }
        await fulfillment(of: [configRequested], timeout: 10)
        server.respondToAll(with: try JSONEncoder().encode(initial))
        await fulfillment(of: [bundleRequested], timeout: 10)
        XCTAssertEqual(HeliumFetchedConfigManager.shared.downloadStatus, .inProgress)
        XCTAssertEqual(HeliumFetchedConfigManager.shared.downloadStep, .bundles)

        let root = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            _ = HeliumPaywallPresenter.shared.hideUpsell(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        Helium.shared.presentPaywall(
            trigger: "checkout", config: PaywallPresentationConfig(presentFromViewController: root, loadingBudget: 10),
            onPaywallNotShown: { reason in XCTFail("Original show assignment should render: \(reason)") }
        )
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            root.presentedViewController is HeliumViewController
        }, object: nil)], timeout: 3)
        let loading = try XCTUnwrap(root.presentedViewController as? HeliumViewController)
        XCTAssertTrue(loading.isLoading)
        XCTAssertEqual(mockDelegate.receivedEvents.filter { $0 is UserAllocatedEvent }.count, 0)

        var replacement = try experimentConfig(shouldShow: true)
        replacement.triggerToPaywalls["checkout"]?.experimentID = "experiment-B"
        replacement.triggerToPaywalls["checkout"]?.experimentInfo?["experimentId"] = JSON("experiment-B")
        replacement.triggerToPaywalls["checkout"]?.paywallUUID = "paywall-B"
        replacement.triggerToPaywalls["checkout"]?.productsOfferedIOS = ["com.test.product"]
        replacement.triggerToPaywalls["checkout"]?.resolvedConfig = AnyCodable([
            "baseStack": ["componentProps": ["bundleURL": "https://example.com/bundle_loading_assignment_B.html"]]
        ] as [String: Any])
        HeliumAssetManager.shared.writeBundles(bundles: ["loading_assignment_B": "<html><body>Paywall B</body></html>"])
        injectConfig(replacement)
        NotificationCenter.default.post(name: NSNotification.Name("HeliumConfigDownloadComplete"), object: nil)
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.mockDelegate.receivedEvents.contains { $0 is PaywallOpenEvent || $0 is PaywallSkippedEvent }
        }, object: nil)], timeout: 3)

        let expectedConfig = replacement
        let expectedInfo = try XCTUnwrap(expectedConfig.triggerToPaywalls["checkout"])
        XCTAssertEqual(mockDelegate.receivedEvents.compactMap { ($0 as? UserAllocatedEvent)?.experimentInfo.experimentId }, [expectedInfo.experimentID])
        XCTAssertEqual(mockDelegate.receivedEvents.filter { $0 is PaywallOpenEvent }.count, 1)
        XCTAssertFalse(mockDelegate.receivedEvents.contains { $0 is PaywallSkippedEvent || $0 is PaywallOpenFailedEvent })
        XCTAssertFalse(loading.isLoading)
        XCTAssertTrue(root.presentedViewController === loading)
        XCTAssertEqual(loading.paywallSession.paywallInfo?.paywallUUID, expectedInfo.paywallUUID)
        let open = try XCTUnwrap(mockDelegate.receivedEvents.compactMap { $0 as? PaywallOpenEvent }.first)
        let close = PaywallCloseEvent(triggerName: "checkout", paywallName: expectedInfo.paywallTemplateName, secondTry: false)
        for event: HeliumEvent in [open, close] {
            let logged = HeliumAnalyticsManager.shared.buildLoggedEvent(for: event, paywallSession: loading.paywallSession)
            XCTAssertEqual(logged.experimentID, expectedInfo.experimentID)
            XCTAssertEqual(logged.experimentInfo?.experimentId, expectedInfo.experimentID)
            XCTAssertEqual(logged.experimentInfo?.isEnrolled, true)
            XCTAssertEqual(logged.fetchedConfigId, expectedConfig.fetchedConfigID)
        }
        _ = HeliumPaywallPresenter.shared.hideUpsell(animated: false)
        await Task.yield()
    }

    func testSkipArmDecodesAndAllocatesBeforeSkip() throws {
        let config = try experimentConfig()
        injectConfig(config)
        var reason: PaywallNotShownReason?
        Helium.shared.presentPaywall(trigger: "checkout", onPaywallNotShown: { reason = $0 })
        waitForEventDispatch { self.mockDelegate.receivedEvents.contains { $0 is PaywallSkippedEvent } }
        let events = mockDelegate.receivedEvents
        let allocation = try XCTUnwrap(events.first as? UserAllocatedEvent)
        XCTAssertTrue(events.last is PaywallSkippedEvent)
        XCTAssertEqual(allocation.experimentInfo.chosenVariantDetails?.allocationId, "synthetic-arm")
        XCTAssertEqual(allocation.experimentInfo.chosenVariantDetails?.allocationMetadataDictionary?["show_paywall"] as? Bool, false)
        XCTAssertEqual(reason, .targetingHoldout)
        XCTAssertFalse(events.contains { $0 is PaywallOpenEvent || $0 is PaywallOpenFailedEvent || $0 is PaywallCloseEvent })
        let logged = HeliumAnalyticsManager.shared.buildLoggedEvent(for: allocation, paywallSession: nil)
        let context = testAnalyticsDictionary(logged)["contextTraits"] as? [String: Any]
        let application = context?["applicationInfo"] as? [String: Any]
        XCTAssertEqual(application?["environment"] as? String, AppReceiptsHelper.shared.getEnvironment())
    }

    func testShowDecisionEnrollmentDependsOnExperimentTypeWhenOpenFails() throws {
        Helium.shared.markInitializedForTesting()
        for hasNoPaywallArm in [false, true] {
            ExperimentAllocationTracker.shared.reset()
            let start = mockDelegate.receivedEvents.count
            injectConfig(try experimentConfig(shouldShow: true, hasNoPaywallArm: hasNoPaywallArm))
            Helium.shared.presentPaywall(trigger: "checkout", onPaywallNotShown: { _ in })
            waitForEventDispatch { self.mockDelegate.receivedEvents.dropFirst(start).contains { $0 is PaywallOpenFailedEvent } }
            let events = Array(mockDelegate.receivedEvents.dropFirst(start))
            XCTAssertTrue(events.contains { $0 is PaywallOpenFailedEvent })
            let allocations = events.compactMap { $0 as? UserAllocatedEvent }
            XCTAssertEqual(allocations.count, hasNoPaywallArm ? 1 : 0)
            if hasNoPaywallArm {
                let allocation = try XCTUnwrap(allocations.first)
                XCTAssertEqual(allocation.experimentInfo.experimentId, "exp-flow")
                XCTAssertEqual(allocation.experimentInfo.chosenVariantDetails?.allocationId, "synthetic-arm")
            }
        }
    }

    @MainActor
    func testEmbeddedEnrollmentAndOrderingForEachPresentationOutcome() throws {
        Helium.shared.markInitializedForTesting()
        for (hasNoPaywallArm, viewType) in [(false, .embedded), (false, .triggered), (true, .embedded), (true, .triggered)] as [(Bool, PaywallOpenViewType)] {
            for outcome in ["open", "fallback", "unavailable", "entitled"] {
                ExperimentAllocationTracker.shared.reset()
                HeliumFallbackViewManager.reset()
                if outcome == "fallback" { try configureFallbackView() }
                Helium.config.thirdPartyEntitlementsSource = outcome == "entitled" ? AllocatedPaywallEntitlementsSource() : nil
                defer { Helium.config.thirdPartyEntitlementsSource = nil }

                var config = try experimentConfig(shouldShow: true, hasNoPaywallArm: hasNoPaywallArm)
                if outcome == "open" || outcome == "entitled" {
                    config.triggerToPaywalls["checkout"]?.productsOfferedIOS = ["com.test.product"]
                }
                if outcome == "open" {
                    config.triggerToPaywalls["checkout"]?.resolvedConfig = AnyCodable([
                        "baseStack": ["componentProps": ["bundleURL": "https://example.com/bundle_allocation_order.html"]]
                    ] as [String: Any])
                    HeliumAssetManager.shared.writeBundles(bundles: ["allocation_order": "<html><body>Paywall</body></html>"])
                }
                injectConfig(config)
                let start = mockDelegate.receivedEvents.count
                let view = HeliumPaywall(
                    trigger: "checkout",
                    config: PaywallPresentationConfig(dontShowIfAlreadyEntitled: outcome == "entitled", loadingBudget: 10)
                ) { _ in Color.clear }
                drainMainActor()
                XCTAssertFalse(mockDelegate.receivedEvents.dropFirst(start).contains { $0 is UserAllocatedEvent })

                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
                window.rootViewController = UIHostingController(rootView: view.environment(
                    \.paywallPresentationState, HeliumPaywallPresentationState(viewType: viewType)
                ))
                window.makeKeyAndVisible()
                defer {
                    window.isHidden = true
                    window.rootViewController = nil
                }
                window.layoutIfNeeded()
                waitForEventDispatch {
                    self.mockDelegate.receivedEvents.dropFirst(start).contains {
                        $0 is PaywallOpenEvent || $0 is PaywallOpenFailedEvent || $0 is PaywallSkippedEvent
                    }
                }
                let events = Array(mockDelegate.receivedEvents.dropFirst(start))
                let shouldAllocate = !hasNoPaywallArm && outcome == "open"
                XCTAssertEqual(events.filter { $0 is UserAllocatedEvent }.count, shouldAllocate ? 1 : 0, "\(hasNoPaywallArm)/\(outcome)")
                let terminalIndex = try XCTUnwrap(events.firstIndex {
                    $0 is PaywallOpenEvent || $0 is PaywallOpenFailedEvent || $0 is PaywallSkippedEvent
                })
                if outcome == "unavailable" {
                    XCTAssertTrue(events[terminalIndex] is PaywallOpenFailedEvent)
                } else if outcome == "entitled" {
                    XCTAssertEqual((events[terminalIndex] as? PaywallSkippedEvent)?.skipReason, .alreadyEntitled)
                } else {
                    let open = try XCTUnwrap(events[terminalIndex] as? PaywallOpenEvent)
                    XCTAssertEqual(open.paywallUnavailableReason != nil, outcome == "fallback")
                }
                if shouldAllocate {
                    let allocationIndex = try XCTUnwrap(events.firstIndex { $0 is UserAllocatedEvent })
                    XCTAssertLessThan(allocationIndex, terminalIndex)
                }
            }
        }
    }

    @MainActor
    func testInlineSkipExperimentsDoNotAllocateAndStillReportHoldout() async throws {
        Helium.shared.markInitializedForTesting()
        defer { Helium.config.purchaseDelegate = mockDelegate }
        for viewType in [PaywallOpenViewType.embedded, .triggered] {
            for flag: Bool? in [nil, false, true] {
                let trigger = "inline-\(viewType)-\(String(describing: flag))"
                ExperimentAllocationTracker.shared.reset()
                injectConfig(try experimentConfig(hasNoPaywallArm: flag, trigger: trigger))
                let delegate = MockHeliumPaywallDelegate()
                Helium.config.purchaseDelegate = delegate
                let notShown = expectation(description: "Inline targeting holdout: \(trigger)")
                let disappeared = expectation(description: "Inline teardown: \(trigger)")
                let skipped = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    delegate.receivedEvents.contains { ($0 as? PaywallSkippedEvent)?.triggerName == trigger }
                }, object: nil)
                let content: (PaywallNotShownReason) -> AnyView = { reason in
                    AnyView(Color.clear.onAppear {
                        XCTAssertEqual(reason, .targetingHoldout)
                        notShown.fulfill()
                    }.onDisappear {
                        disappeared.fulfill()
                    })
                }
                let view = HeliumPaywall(
                    trigger: trigger, config: PaywallPresentationConfig(loadingBudget: 0),
                    whenPaywallNotShown: content
                ).environment(\.paywallPresentationState, HeliumPaywallPresentationState(viewType: viewType))
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
                let hosting = UIHostingController(rootView: AnyView(view))
                window.rootViewController = hosting
                window.makeKeyAndVisible()
                await fulfillment(of: [notShown, skipped], timeout: 3)
                hosting.rootView = AnyView(EmptyView())
                await fulfillment(of: [disappeared], timeout: 3)
                window.isHidden = true
                window.rootViewController = nil
                let events = delegate.receivedEvents
                let skippedEvents = events.compactMap { $0 as? PaywallSkippedEvent }.filter { $0.triggerName == trigger }
                XCTAssertEqual(skippedEvents.count, 1)
                XCTAssertFalse(events.contains { $0 is UserAllocatedEvent || $0 is PaywallOpenEvent || $0 is PaywallOpenFailedEvent })
            }
        }
    }

    @MainActor
    func testDeprecatedShowEnrollmentDependsOnExperimentType() throws {
        Helium.shared.markInitializedForTesting()
        for flag: Bool? in [nil, false, true] {
            ExperimentAllocationTracker.shared.reset()
            var config = try experimentConfig(shouldShow: true, hasNoPaywallArm: flag)
            config.triggerToPaywalls["checkout"]?.productsOfferedIOS = ["com.test.product"]
            config.triggerToPaywalls["checkout"]?.resolvedConfig = AnyCodable([
                "baseStack": ["componentProps": ["bundleURL": "https://example.com/bundle_deprecated_policy.html"]]
            ] as [String: Any])
            HeliumAssetManager.shared.writeBundles(bundles: ["deprecated_policy": "<html><body>Paywall</body></html>"])
            injectConfig(config)
            let start = mockDelegate.receivedEvents.count
            let view = try XCTUnwrap(Helium.shared.upsellViewForTrigger(trigger: "checkout"))
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
            window.rootViewController = UIHostingController(rootView: view)
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            waitForEventDispatch { self.mockDelegate.receivedEvents.dropFirst(start).contains { $0 is PaywallOpenEvent } }
            let events = Array(mockDelegate.receivedEvents.dropFirst(start))
            XCTAssertEqual(events.filter { $0 is PaywallOpenEvent }.count, 1)
            XCTAssertEqual(events.filter { $0 is UserAllocatedEvent }.count, flag == true ? 0 : 1)
        }
    }

    @MainActor
    func testSecondTryHoldoutKeepsParentVisibleWithoutCallingParentNotShown() throws {
        Helium.shared.markInitializedForTesting()
        for uuid: String? in [nil, "synthetic-arm"] {
            ExperimentAllocationTracker.shared.reset()
            var config = try experimentConfig(hasNoPaywallArm: true)
            config.triggerToPaywalls["checkout_second_try"] = config.triggerToPaywalls["checkout"]
            var parent = makeTestPaywallInfo(trigger: "checkout")
            parent.productsOfferedIOS = ["com.test.product"]
            parent.resolvedConfig = AnyCodable([
                "baseStack": ["componentProps": ["bundleURL": "https://example.com/bundle_second_try_holdout.html"]]
            ] as [String: Any])
            config.triggerToPaywalls["checkout"] = parent
            HeliumAssetManager.shared.writeBundles(bundles: ["second_try_holdout": "<html><body>Paywall</body></html>"])
            injectConfig(config)

            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
            let root = UIViewController()
            window.rootViewController = root
            window.makeKeyAndVisible()
            defer {
                _ = HeliumPaywallPresenter.shared.hideUpsell(animated: false)
                drainMainActor()
                window.isHidden = true
                window.rootViewController = nil
            }
            var notShownCount = 0
            var entitledCount = 0
            let parentStart = mockDelegate.receivedEvents.count
            Helium.shared.presentPaywall(
                trigger: "checkout",
                config: PaywallPresentationConfig(presentFromViewController: root),
                onEntitled: { _ in entitledCount += 1 },
                onPaywallNotShown: { _ in notShownCount += 1 }
            )
            waitForEventDispatch { self.mockDelegate.receivedEvents.dropFirst(parentStart).contains { $0 is PaywallOpenEvent } }
            let controller = try XCTUnwrap(root.presentedViewController as? HeliumViewController)
            let start = mockDelegate.receivedEvents.count
            HeliumActionsDelegate(paywallInfo: parent, paywallSession: controller.paywallSession, trigger: "checkout")
                .showSecondaryPaywall(uuid: uuid)
            waitForEventDispatch { self.mockDelegate.receivedEvents.dropFirst(start).contains { $0 is PaywallSkippedEvent } }
            drainMainActor()

            XCTAssertEqual(notShownCount, 0, "A second-try holdout must not invoke the visible parent's not-shown callback")
            XCTAssertEqual(entitledCount, 0)
            XCTAssertTrue(root.presentedViewController === controller)
            XCTAssertFalse(controller.isLoading)
            let events = Array(mockDelegate.receivedEvents.dropFirst(start))
            let allocations = events.compactMap { $0 as? UserAllocatedEvent }
            XCTAssertTrue(allocations.isEmpty)
            let skips = events.compactMap { $0 as? PaywallSkippedEvent }
            XCTAssertEqual(skips.count, 1)
            XCTAssertEqual(skips.first?.triggerName, "checkout_second_try")
            XCTAssertEqual(skips.first?.skipReason, .targetingHoldout)
            XCTAssertFalse(events.contains { $0 is PaywallOpenEvent || $0 is PaywallOpenFailedEvent || $0 is PaywallCloseEvent })
        }
    }

    @MainActor
    func testFlaggedSecondTryDoesNotAllocateForEitherEntryPoint() throws {
        Helium.shared.markInitializedForTesting()
        for modal in [false, true] {
            for (shouldShow, uuid) in [(false, nil), (false, "synthetic-arm"), (true, nil), (true, "synthetic-arm")] as [(Bool, String?)] {
                ExperimentAllocationTracker.shared.reset()
                var config = try experimentConfig(shouldShow: shouldShow, hasNoPaywallArm: true)
                config.triggerToPaywalls["checkout_second_try"] = config.triggerToPaywalls["checkout"]
                var parent = makeTestPaywallInfo(trigger: "checkout")
                parent.productsOfferedIOS = ["com.test.product"]
                parent.resolvedConfig = AnyCodable([
                    "baseStack": ["componentProps": ["bundleURL": "https://example.com/bundle_second_try_policy.html"]]
                ] as [String: Any])
                config.triggerToPaywalls["checkout"] = parent
                HeliumAssetManager.shared.writeBundles(bundles: ["second_try_policy": "<html><body>Paywall</body></html>"])
                injectConfig(config)
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
                let root = UIViewController()
                window.rootViewController = root
                window.makeKeyAndVisible()
                defer {
                    _ = HeliumPaywallPresenter.shared.hideUpsell(animated: false)
                    drainMainActor()
                    window.isHidden = true
                    window.rootViewController = nil
                }
                let session: PaywallSession
                if modal {
                    let start = mockDelegate.receivedEvents.count
                    Helium.shared.presentPaywall(trigger: "checkout", config: PaywallPresentationConfig(presentFromViewController: root), onPaywallNotShown: { _ in })
                    waitForEventDispatch { self.mockDelegate.receivedEvents.dropFirst(start).contains { $0 is PaywallOpenEvent } }
                    session = try XCTUnwrap(root.presentedViewController as? HeliumViewController).paywallSession
                } else {
                    session = makeTestSession(trigger: "checkout", paywallInfo: parent)
                }
                let start = mockDelegate.receivedEvents.count
                HeliumActionsDelegate(paywallInfo: parent, paywallSession: session, trigger: "checkout").showSecondaryPaywall(uuid: uuid)
                waitForEventDispatch {
                    self.mockDelegate.receivedEvents.dropFirst(start).contains { $0 is PaywallSkippedEvent || $0 is PaywallOpenFailedEvent }
                }
                let events = Array(mockDelegate.receivedEvents.dropFirst(start))
                XCTAssertEqual(events.filter { $0 is UserAllocatedEvent }.count, 0)
                XCTAssertEqual(events.filter { $0 is PaywallSkippedEvent }.count, shouldShow ? 0 : 1)
                XCTAssertEqual(events.filter { $0 is PaywallOpenFailedEvent }.count, shouldShow ? 1 : 0)
            }
        }
    }

    func testSecondTryOpenNeverEnrollsAndBasePresentationStillEnrolls() throws {
        for flagged in [false, true] {
            ExperimentAllocationTracker.shared.reset()
            let config = try experimentConfig(shouldShow: true, hasNoPaywallArm: flagged)
            injectConfig(config)
            let info = try XCTUnwrap(config.triggerToPaywalls["checkout"])
            var context = PaywallPresentationContext.empty
            context.isSecondTry = true
            context.isPresentPaywall = true
            let session = PaywallSession(trigger: "checkout", paywallInfo: info, fallbackType: .notFallback, presentationContext: context)
            let start = mockDelegate.receivedEvents.count
            XCTAssertFalse(ExperimentAllocationTracker.shared.recordDecision(trigger: "checkout", paywallInfo: info, presentationContext: context))
            HeliumActionsDelegate(paywallInfo: info, paywallSession: session, trigger: "checkout")
                .logImpression(viewType: .presented, fallbackReason: nil)
            waitForEventDispatch { self.mockDelegate.receivedEvents.dropFirst(start).contains { $0 is PaywallOpenEvent } }
            XCTAssertEqual(mockDelegate.receivedEvents.dropFirst(start).filter { $0 is UserAllocatedEvent }.count, 0)
            XCTAssertEqual(config.extractExperimentInfo(trigger: "checkout")?.isEnrolled, false)

            context.isSecondTry = false
            let baseSession = PaywallSession(trigger: "checkout", paywallInfo: info, fallbackType: .notFallback, presentationContext: context)
            let baseStart = mockDelegate.receivedEvents.count
            XCTAssertEqual(ExperimentAllocationTracker.shared.recordDecision(trigger: "checkout", paywallInfo: info, presentationContext: context), flagged)
            HeliumActionsDelegate(paywallInfo: info, paywallSession: baseSession, trigger: "checkout")
                .logImpression(viewType: .presented, fallbackReason: nil)
            waitForEventDispatch { self.mockDelegate.receivedEvents.dropFirst(baseStart).contains { $0 is PaywallOpenEvent } }
            XCTAssertEqual(mockDelegate.receivedEvents.dropFirst(baseStart).filter { $0 is UserAllocatedEvent }.count, 1)
            XCTAssertEqual(config.extractExperimentInfo(trigger: "checkout")?.isEnrolled, true)
        }
    }

    func testPresentedSkipArmWithoutFlagAllocatesBeforeSkip() throws {
        injectConfig(try experimentConfig(hasNoPaywallArm: false))
        Helium.shared.presentPaywall(trigger: "checkout", onPaywallNotShown: { _ in })
        waitForEventDispatch { self.mockDelegate.receivedEvents.contains { $0 is PaywallSkippedEvent } }
        let events = mockDelegate.receivedEvents
        let allocationIndex = try XCTUnwrap(events.firstIndex { $0 is UserAllocatedEvent })
        let skipIndex = try XCTUnwrap(events.firstIndex { $0 is PaywallSkippedEvent })
        XCTAssertLessThan(allocationIndex, skipIndex)
        XCTAssertEqual(events.filter { $0 is UserAllocatedEvent }.count, 1)
        XCTAssertFalse(events.contains { $0 is PaywallOpenEvent })
    }

    @MainActor
    func testPresentationConflictEnrollsBothArms() throws {
        var config = try experimentConfig(shouldShow: true, hasNoPaywallArm: true)
        var skipInfo = try XCTUnwrap(config.triggerToPaywalls["checkout"])
        skipInfo.shouldShow = false
        skipInfo.experimentID = "exp-skip"
        skipInfo.experimentInfo?["experimentId"] = JSON("exp-skip")
        config.triggerToPaywalls["skip"] = skipInfo
        var regularInfo = try XCTUnwrap(config.triggerToPaywalls["checkout"])
        regularInfo.experimentID = "exp-regular"
        regularInfo.experimentInfo?["experimentId"] = JSON("exp-regular")
        regularInfo.experimentInfo?["hasNoPaywallArm"] = JSON.null
        config.triggerToPaywalls["regular"] = regularInfo
        injectConfig(config)

        Helium.shared.presentPaywall(trigger: "already_presenting", onPaywallNotShown: { _ in })
        Helium.shared.presentPaywall(trigger: "checkout", onPaywallNotShown: { _ in })
        Helium.shared.presentPaywall(trigger: "regular", onPaywallNotShown: { _ in })
        Helium.shared.presentPaywall(trigger: "skip", onPaywallNotShown: { _ in })
        waitForEventDispatch {
            self.mockDelegate.receivedEvents.contains { ($0 as? PaywallOpenFailedEvent)?.paywallUnavailableReason == .alreadyPresented }
                && self.mockDelegate.receivedEvents.contains { $0 is PaywallSkippedEvent }
        }
        let triggers = mockDelegate.receivedEvents.compactMap { ($0 as? UserAllocatedEvent)?.trigger }
        XCTAssertEqual(Set(triggers), Set(["checkout", "skip"]))
        XCTAssertTrue(mockDelegate.receivedEvents.contains {
            guard let failure = $0 as? PaywallOpenFailedEvent else { return false }
            return failure.triggerName == "regular" && failure.paywallUnavailableReason == .alreadyPresented
        })
    }

    func testMalformedExperimentDoesNotBlockOtherTrigger() throws {
        var config = try experimentConfig()
        var broken = try XCTUnwrap(config.triggerToPaywalls["checkout"])
        broken.experimentID = "broken"
        broken.experimentInfo = JSON(["experimentId": "broken", "hashDetails": ["hashedUserIdBucket1To100": "invalid"], "chosenVariantDetails": ["allocationMetadata": ["nested": [false, true]]]])
        config.triggerToPaywalls["broken"] = broken
        let decoded = try JSONDecoder().decode(HeliumFetchedConfig.self, from: JSONEncoder().encode(config))
        injectConfig(decoded)
        Helium.shared.presentPaywall(trigger: "broken", onPaywallNotShown: { _ in })
        Helium.shared.presentPaywall(trigger: "checkout", onPaywallNotShown: { _ in })
        waitForEventDispatch { self.mockDelegate.receivedEvents.filter { $0 is PaywallSkippedEvent }.count == 2 }
        XCTAssertEqual(mockDelegate.receivedEvents.compactMap { ($0 as? UserAllocatedEvent)?.experimentInfo.experimentId }, ["exp-flow"])
    }

    func testAllocationTriggerListUsesRemoteConfigWithFallbackLoaded() throws {
        var remote = try experimentConfig(shouldShow: true, hasNoPaywallArm: true)
        remote.triggerToPaywalls["remote_alias"] = remote.triggerToPaywalls["checkout"]
        var bundled = remote
        bundled.triggerToPaywalls["bundle_only"] = remote.triggerToPaywalls["checkout"]
        HeliumFallbackViewManager.shared.injectFallbackConfigForTesting(bundled)
        injectConfig(remote)
        Helium.shared.presentPaywall(trigger: "checkout", onPaywallNotShown: { _ in })
        waitForEventDispatch { self.mockDelegate.receivedEvents.contains { $0 is UserAllocatedEvent } }
        let event = try XCTUnwrap(mockDelegate.receivedEvents.compactMap { $0 as? UserAllocatedEvent }.first)
        XCTAssertEqual(Set(event.experimentInfo.allTriggers ?? []), Set(["checkout", "remote_alias"]))
    }

    func testOpeningSkipExperimentWithoutDecisionDoesNotAllocate() throws {
        let config = try experimentConfig(shouldShow: true, hasNoPaywallArm: true)
        injectConfig(config)
        let info = try XCTUnwrap(config.triggerToPaywalls["checkout"])
        let session = makeTestSession(trigger: "checkout", paywallInfo: info)
        HeliumActionsDelegate(paywallInfo: info, paywallSession: session, trigger: "checkout")
            .logImpression(viewType: .embedded, fallbackReason: nil)
        waitForEventDispatch { self.mockDelegate.receivedEvents.contains { $0 is PaywallOpenEvent } }
        XCTAssertTrue(mockDelegate.receivedEvents.contains { $0 is PaywallOpenEvent })
        XCTAssertFalse(mockDelegate.receivedEvents.contains { $0 is UserAllocatedEvent })
    }

    func testRegularDecisionDoesNotAllocate() throws {
        let config = try experimentConfig(shouldShow: true)
        injectConfig(config)
        XCTAssertFalse(ExperimentAllocationTracker.shared.recordDecision(trigger: "checkout", paywallInfo: config.triggerToPaywalls["checkout"], presentationContext: presentPaywallContext()))
        drainMainActor()
        XCTAssertFalse(mockDelegate.receivedEvents.contains { $0 is UserAllocatedEvent })
        XCTAssertEqual(config.extractExperimentInfo(trigger: "checkout")?.isEnrolled, false)
    }

    @MainActor
    func testExperimentTypeControlsEnrollmentWhenAlreadyEntitled() throws {
        Helium.shared.markInitializedForTesting()
        for flag in [nil, false, true] as [Bool?] {
            ExperimentAllocationTracker.shared.reset()
            let eventStart = mockDelegate.receivedEvents.count
            var config = try experimentConfig(shouldShow: true, hasNoPaywallArm: flag)
            config.triggerToPaywalls["checkout"]?.productsOfferedIOS = ["entitled.product"]
            injectConfig(config)
            let started = expectation(description: "Entitlement check started")
            let source = SuspendedPaywallEntitlementsSource(started: started, products: ["entitled.product"])
            Helium.config.thirdPartyEntitlementsSource = source
            defer {
                Helium.config.thirdPartyEntitlementsSource = nil
                Task { await source.release() }
            }
            var reason: PaywallNotShownReason?
            Helium.shared.presentPaywall(
                trigger: "checkout",
                config: PaywallPresentationConfig(dontShowIfAlreadyEntitled: true),
                onPaywallNotShown: { reason = $0 }
            )
            wait(for: [started], timeout: 3)
            drainMainActor()
            XCTAssertEqual(mockDelegate.receivedEvents.dropFirst(eventStart).filter { $0 is UserAllocatedEvent }.count, flag == true ? 1 : 0)
            Task { await source.release() }
            waitForEventDispatch { reason != nil }
            XCTAssertEqual(reason, .alreadyEntitled)
            waitForEventDispatch { self.mockDelegate.receivedEvents.dropFirst(eventStart).contains { $0 is PaywallSkippedEvent } }
            let events = Array(mockDelegate.receivedEvents.dropFirst(eventStart))
            XCTAssertEqual(events.filter { $0 is UserAllocatedEvent }.count, flag == true ? 1 : 0)
            XCTAssertEqual(events.compactMap { ($0 as? PaywallSkippedEvent)?.skipReason }, [.alreadyEntitled])
            XCTAssertFalse(events.contains { $0 is PaywallOpenEvent || $0 is PaywallOpenFailedEvent })
        }
    }

    @MainActor
    func testRegularFallbackOpenDoesNotAllocate() throws {
        try configureFallbackView()
        injectConfig(try experimentConfig(shouldShow: true))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            _ = HeliumPaywallPresenter.shared.hideUpsell(animated: false)
            drainMainActor()
            window.isHidden = true
            window.rootViewController = nil
        }
        Helium.shared.presentPaywall(
            trigger: "checkout",
            config: PaywallPresentationConfig(presentFromViewController: root),
            onPaywallNotShown: { _ in }
        )
        waitForEventDispatch { self.mockDelegate.receivedEvents.contains { $0 is PaywallOpenEvent } }
        XCTAssertTrue(try XCTUnwrap(root.presentedViewController as? HeliumViewController).isFallback)
        XCTAssertEqual(mockDelegate.receivedEvents.filter { $0 is PaywallOpenEvent }.count, 1)
        XCTAssertFalse(mockDelegate.receivedEvents.contains { $0 is UserAllocatedEvent })
    }

    @MainActor
    func testRegularUnavailableModalDoesNotAllocate() throws {
        Helium.shared.markInitializedForTesting()
        injectConfig(try experimentConfig(shouldShow: true))
        var reason: PaywallNotShownReason?
        Helium.shared.presentPaywall(trigger: "checkout", onPaywallNotShown: { reason = $0 })
        waitForEventDispatch { reason != nil }
        XCTAssertEqual(reason, .error(unavailableReason: .noProductsIOS))
        XCTAssertEqual(mockDelegate.receivedEvents.compactMap { ($0 as? PaywallOpenFailedEvent)?.paywallUnavailableReason }, [.noProductsIOS])
        XCTAssertFalse(mockDelegate.receivedEvents.contains { $0 is UserAllocatedEvent || $0 is PaywallOpenEvent })
    }

    func testFirstOpenSessionEventsUseCurrentEnrollment() throws {
        let config = try experimentConfig(shouldShow: true)
        injectConfig(config)
        let info = try XCTUnwrap(config.triggerToPaywalls["checkout"])
        let session = makeTestSession(trigger: "checkout", paywallInfo: info)
        let actions = HeliumActionsDelegate(paywallInfo: info, paywallSession: session, trigger: "checkout")
        actions.logImpression(viewType: .embedded, fallbackReason: nil)
        waitForEventDispatch { self.mockDelegate.receivedEvents.contains { $0 is PaywallOpenEvent } }
        let allocation = try XCTUnwrap(mockDelegate.receivedEvents.compactMap { $0 as? UserAllocatedEvent }.first)
        let open = try XCTUnwrap(mockDelegate.receivedEvents.compactMap { $0 as? PaywallOpenEvent }.first)
        let close = PaywallCloseEvent(triggerName: "checkout", paywallName: info.paywallTemplateName, secondTry: false)
        for event: HeliumEvent in [open, close] {
            let logged = HeliumAnalyticsManager.shared.buildLoggedEvent(for: event, paywallSession: session)
            XCTAssertEqual(logged.experimentID, "exp-flow")
            XCTAssertEqual(logged.experimentInfo?.isEnrolled, true)
            XCTAssertNotNil(logged.experimentInfo?.enrolledAt)
            XCTAssertEqual(logged.experimentInfo?.enrolledAt, allocation.experimentInfo.enrolledAt)
            XCTAssertEqual(logged.experimentInfo?.enrolledTrigger, "checkout")
        }

    }

    func testSessionEventsUseCurrentConfigAfterRefreshAndRemoval() throws {
        let original = try experimentConfig(shouldShow: true)
        injectConfig(original)
        let info = try XCTUnwrap(original.triggerToPaywalls["checkout"])
        let session = makeTestSession(trigger: "checkout", paywallInfo: info)
        let events: [HeliumEvent] = [
            PaywallOpenEvent(triggerName: "checkout", paywallName: info.paywallTemplateName, viewType: .embedded, secondTry: false),
            PaywallCloseEvent(triggerName: "checkout", paywallName: info.paywallTemplateName, secondTry: false),
            UserAllocatedEvent(trigger: "checkout", experimentInfo: try XCTUnwrap(original.extractExperimentInfo(trigger: "checkout")))
        ]
        var replacement = try experimentConfig(shouldShow: true)
        replacement.triggerToPaywalls["checkout"]?.experimentID = "experiment-B"
        replacement.triggerToPaywalls["checkout"]?.experimentInfo?["experimentId"] = JSON("experiment-B")
        replacement.triggerToPaywalls["checkout"]?.modelID = "model-B"
        for config in [replacement, makeTestConfig(triggers: [:])] {
            injectConfig(config)
            for event in events {
                let logged = HeliumAnalyticsManager.shared.buildLoggedEvent(for: event, paywallSession: session)
                XCTAssertEqual(logged.experimentID, config.triggerToPaywalls["checkout"]?.experimentID)
                XCTAssertEqual(logged.experimentInfo?.experimentId, config.triggerToPaywalls["checkout"]?.experimentID)
                XCTAssertEqual(logged.modelID, config.triggerToPaywalls["checkout"]?.modelID)
                XCTAssertEqual(logged.fetchedConfigId, config.fetchedConfigID)
            }
        }
    }

    func testRegularOpenWithoutFetchedConfigDoesNotAllocate() throws {
        let config = try experimentConfig(shouldShow: true)
        injectConfig(config)
        let info = try XCTUnwrap(config.triggerToPaywalls["checkout"])
        let session = makeTestSession(trigger: "checkout", paywallInfo: info)
        HeliumFetchedConfigManager.reset()
        XCTAssertNil(HeliumFetchedConfigManager.shared.getConfig())
        HeliumActionsDelegate(paywallInfo: info, paywallSession: session, trigger: "checkout")
            .logImpression(viewType: .embedded, fallbackReason: nil)
        waitForEventDispatch { self.mockDelegate.receivedEvents.contains { $0 is PaywallOpenEvent } }
        XCTAssertEqual(mockDelegate.receivedEvents.filter { $0 is PaywallOpenEvent }.count, 1)
        XCTAssertFalse(mockDelegate.receivedEvents.contains { $0 is UserAllocatedEvent })
    }

    func testRegularOpenAllocatesOnceFromCurrentConfig() throws {
        let config = try experimentConfig(shouldShow: true)
        injectConfig(config)
        let info = try XCTUnwrap(config.triggerToPaywalls["checkout"])
        let session = makeTestSession(trigger: "checkout", paywallInfo: info)
        var replacement = try experimentConfig(shouldShow: true)
        replacement.triggerToPaywalls["checkout"]?.experimentID = "experiment-B"
        replacement.triggerToPaywalls["checkout"]?.experimentInfo?["experimentId"] = JSON("experiment-B")
        injectConfig(replacement)
        let actions = HeliumActionsDelegate(paywallInfo: info, paywallSession: session, trigger: "checkout")
        actions.logImpression(viewType: .embedded, fallbackReason: nil)
        actions.logImpression(viewType: .embedded, fallbackReason: nil)
        waitForEventDispatch { self.mockDelegate.receivedEvents.filter { $0 is PaywallOpenEvent }.count == 2 }
        let allocations = mockDelegate.receivedEvents.compactMap { $0 as? UserAllocatedEvent }
        XCTAssertEqual(allocations.count, 1)
        let allocation = try XCTUnwrap(allocations.first)
        XCTAssertEqual(allocation.experimentInfo.experimentId, "experiment-B")
        let logged = HeliumAnalyticsManager.shared.buildLoggedEvent(for: allocation, paywallSession: nil)
        XCTAssertEqual(logged.fetchedConfigId, replacement.fetchedConfigID)
        XCTAssertEqual(logged.experimentID, "experiment-B")
        let open = try XCTUnwrap(mockDelegate.receivedEvents.compactMap { $0 as? PaywallOpenEvent }.first)
        let loggedOpen = HeliumAnalyticsManager.shared.buildLoggedEvent(for: open, paywallSession: session)
        XCTAssertEqual(loggedOpen.fetchedConfigId, logged.fetchedConfigId)
        XCTAssertEqual(loggedOpen.experimentID, logged.experimentID)
    }

    @MainActor
    func testPresentPaywallSkipExperimentShowOpenDoesNotAllocateAgain() throws {
        Helium.shared.markInitializedForTesting()
        var config = try experimentConfig(shouldShow: true, hasNoPaywallArm: true)
        config.triggerToPaywalls["checkout"]?.productsOfferedIOS = ["com.test.product"]
        config.triggerToPaywalls["checkout"]?.resolvedConfig = AnyCodable([
            "baseStack": ["componentProps": ["bundleURL": "https://example.com/bundle_presented_policy.html"]]
        ] as [String: Any])
        HeliumAssetManager.shared.writeBundles(bundles: ["presented_policy": "<html><body>Paywall</body></html>"])
        injectConfig(config)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            _ = HeliumPaywallPresenter.shared.hideUpsell(animated: false)
            drainMainActor()
            window.isHidden = true
            window.rootViewController = nil
        }
        Helium.shared.presentPaywall(trigger: "checkout", config: PaywallPresentationConfig(presentFromViewController: root), onPaywallNotShown: { _ in })
        waitForEventDispatch { self.mockDelegate.receivedEvents.contains { $0 is PaywallOpenEvent } }
        XCTAssertEqual(mockDelegate.receivedEvents.filter { $0 is UserAllocatedEvent }.count, 1)
        XCTAssertEqual(mockDelegate.receivedEvents.filter { $0 is PaywallOpenEvent }.count, 1)
        let events = mockDelegate.receivedEvents
        XCTAssertLessThan(try XCTUnwrap(events.firstIndex { $0 is UserAllocatedEvent }), try XCTUnwrap(events.firstIndex { $0 is PaywallOpenEvent }))
    }

    func testInspectionDoesNotAllocate() throws {
        let config = try experimentConfig(shouldShow: true)
        injectConfig(config)
        _ = Helium.shared.getPaywallInfo(trigger: "checkout")
        _ = Helium.shared.canShowPaywallFor(trigger: "checkout")
        XCTAssertEqual(config.extractExperimentInfo(trigger: "checkout")?.experimentId, "exp-flow")
        drainMainActor()
        XCTAssertFalse(mockDelegate.receivedEvents.contains { $0 is UserAllocatedEvent })
    }

    func testSkipPaywallFiresSkippedEvent() {
        let paywallInfo = makeTestPaywallInfo(trigger: "skip_trigger", shouldShow: false)
        let config = makeTestConfig(triggers: ["skip_trigger": paywallInfo])
        injectConfig(config)

        let context = PaywallPresentationContext.empty
        let skipped = HeliumPaywallPresenter.shared.skipPaywallIfNeeded(trigger: "skip_trigger", presentationContext: context)
        XCTAssertTrue(skipped)

        waitForEventDispatch {
            self.mockDelegate.receivedEvents.contains { $0 is PaywallSkippedEvent }
        }

        // Check delegate received the event
        let skippedEvents = mockDelegate.receivedEvents.compactMap { $0 as? PaywallSkippedEvent }
        XCTAssertEqual(skippedEvents.count, 1)
        XCTAssertEqual(skippedEvents.first?.triggerName, "skip_trigger")
        XCTAssertFalse(mockDelegate.receivedEvents.contains { $0 is UserAllocatedEvent })
    }

    func testSkipPaywallCallsOnPaywallNotShown() {
        let paywallInfo = makeTestPaywallInfo(trigger: "skip_trigger", shouldShow: false)
        let config = makeTestConfig(triggers: ["skip_trigger": paywallInfo])
        injectConfig(config)

        var notShownReason: PaywallNotShownReason?
        let context = PaywallPresentationContext(
            config: PaywallPresentationConfig(),
            eventHandlers: nil,
            onEntitled: nil,
            onPaywallNotShown: { reason in notShownReason = reason }
        )

        let skipped = HeliumPaywallPresenter.shared.skipPaywallIfNeeded(trigger: "skip_trigger", presentationContext: context)
        XCTAssertTrue(skipped)
        XCTAssertEqual(notShownReason, .targetingHoldout)
    }

    func testNoSkipWhenShouldShowIsTrue() {
        let paywallInfo = makeTestPaywallInfo(trigger: "show_trigger", shouldShow: true)
        let config = makeTestConfig(triggers: ["show_trigger": paywallInfo])
        injectConfig(config)

        let skipped = HeliumPaywallPresenter.shared.skipPaywallIfNeeded(trigger: "show_trigger", presentationContext: .empty)
        XCTAssertFalse(skipped)
    }

    func testNoSkipWhenShouldShowIsNil() {
        let paywallInfo = makeTestPaywallInfo(trigger: "nil_trigger", shouldShow: nil)
        let config = makeTestConfig(triggers: ["nil_trigger": paywallInfo])
        injectConfig(config)

        let skipped = HeliumPaywallPresenter.shared.skipPaywallIfNeeded(trigger: "nil_trigger", presentationContext: .empty)
        XCTAssertFalse(skipped)
    }

    private func presentPaywallContext() -> PaywallPresentationContext {
        var context = makeTestContext()
        context.isPresentPaywall = true
        return context
    }
}
