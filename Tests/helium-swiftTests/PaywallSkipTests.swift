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

    private func experimentConfig(shouldShow: Bool = false, hasNoPaywallArm: Bool? = nil) throws -> HeliumFetchedConfig {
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
        envelope["triggerToPaywalls"] = ["checkout": object]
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

    func testDeprecatedViewSkipsInsteadOfReturningConfiguredFallback() throws {
        try configureFallbackView()
        injectConfig(try experimentConfig())

        XCTAssertNil(Helium.shared.upsellViewForTrigger(trigger: "checkout"))
        XCTAssertNil(HeliumPaywallPresenter.shared.upsellViewResultFor(trigger: "checkout", presentationContext: .empty).viewAndSession)
        drainMainActor()

        let events = mockDelegate.receivedEvents
        XCTAssertEqual(events.filter { $0 is UserAllocatedEvent }.count, 0)
        XCTAssertEqual(events.filter { $0 is PaywallSkippedEvent }.count, 1)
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

    func testAllocationSerializationKeepsDecisionSnapshotAfterRefreshOrRemoval() throws {
        var configA = try experimentConfig(shouldShow: true, hasNoPaywallArm: true)
        var infoA = try XCTUnwrap(configA.triggerToPaywalls["checkout"])
        infoA.paywallID = 101
        infoA.paywallUUID = "decision-paywall-A"
        configA.triggerToPaywalls["checkout"] = infoA
        injectConfig(configA)
        ExperimentAllocationTracker.shared.recordDecision(trigger: "checkout", paywallInfo: infoA, presentationContext: presentPaywallContext())
        waitForEventDispatch { self.mockDelegate.receivedEvents.contains { $0 is UserAllocatedEvent } }
        let allocation = try XCTUnwrap(mockDelegate.receivedEvents.compactMap { $0 as? UserAllocatedEvent }.first)

        var infoB = infoA
        infoB.paywallID = 202
        infoB.paywallUUID = "refreshed-paywall-B"
        infoB.experimentID = "refreshed-experiment"
        var experimentB = try XCTUnwrap(infoB.experimentInfo)
        experimentB["experimentId"] = JSON("refreshed-experiment")
        experimentB["chosenVariantDetails"]["allocationId"] = JSON("refreshed-arm-B")
        infoB.experimentInfo = experimentB

        for config in [makeTestConfig(triggers: ["checkout": infoB]), makeTestConfig(triggers: [:])] {
            injectConfig(config)
            let payload = testAnalyticsDictionary(HeliumAnalyticsManager.shared.buildLoggedEvent(for: allocation, paywallSession: nil))
            XCTAssertEqual(payload["fetchedConfigId"] as? String, configA.fetchedConfigID.uuidString)
            XCTAssertEqual(payload["experimentID"] as? String, "exp-flow")
            XCTAssertEqual(payload["paywallID"] as? Int, 101)
            XCTAssertEqual(payload["paywallUUID"] as? String, "decision-paywall-A")
            let experiment = try XCTUnwrap(payload["experimentInfo"] as? [String: Any])
            XCTAssertEqual(experiment["experimentId"] as? String, "exp-flow")
            let variant = try XCTUnwrap(experiment["chosenVariantDetails"] as? [String: Any])
            XCTAssertEqual(variant["allocationId"] as? String, "synthetic-arm")
            XCTAssertEqual(experiment["isEnrolled"] as? Bool, true)
            let context = try XCTUnwrap(payload["contextTraits"] as? [String: Any])
            let application = try XCTUnwrap(context["applicationInfo"] as? [String: Any])
            XCTAssertEqual(application["environment"] as? String, AppReceiptsHelper.shared.getEnvironment())
            XCTAssertNil(payload["heliumPaywallSessionId"])
        }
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
    func testLoadingTimeoutCannotReplaceDownloadDecisionDuringEntitlementCheck() throws {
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
        var replacement = try experimentConfig()
        replacement.triggerToPaywalls["checkout"]?.experimentID = "experiment-B"
        replacement.triggerToPaywalls["checkout"]?.experimentInfo?["experimentId"] = JSON("experiment-B")
        injectConfig(replacement)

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
        XCTAssertFalse(mockDelegate.receivedEvents.contains { $0 is PaywallSkippedEvent || $0 is PaywallOpenFailedEvent })
        XCTAssertFalse(loading.isLoading)
        XCTAssertTrue(root.presentedViewController === loading)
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
    func testRegularLoadingResolvesLatestAssignmentAndSessionAttribution() async throws {
        try await assertLoadingAssignmentAfterRefresh(hasNoPaywallArm: false)
    }

    @MainActor
    func testInitialModalAssignmentSurvivesBundleDownloadAndConfigRefresh() async throws {
        try await assertLoadingAssignmentAfterRefresh(hasNoPaywallArm: true)
    }

    @MainActor
    private func assertLoadingAssignmentAfterRefresh(hasNoPaywallArm: Bool) async throws {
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

        var initial = try experimentConfig(shouldShow: true, hasNoPaywallArm: hasNoPaywallArm)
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
        XCTAssertEqual(loading.initialDecisionSnapshot != nil, hasNoPaywallArm)
        XCTAssertEqual(mockDelegate.receivedEvents.filter { $0 is UserAllocatedEvent }.count, hasNoPaywallArm ? 1 : 0)

        var replacement = try experimentConfig(shouldShow: !hasNoPaywallArm)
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

        let expectedConfig = hasNoPaywallArm ? initial : replacement
        let expectedInfo = try XCTUnwrap(expectedConfig.triggerToPaywalls["checkout"])
        XCTAssertEqual(mockDelegate.receivedEvents.compactMap { ($0 as? UserAllocatedEvent)?.experimentInfo.experimentId }, [expectedInfo.experimentID])
        XCTAssertEqual(mockDelegate.receivedEvents.filter { $0 is PaywallOpenEvent }.count, 1)
        XCTAssertFalse(mockDelegate.receivedEvents.contains { $0 is PaywallSkippedEvent || $0 is PaywallOpenFailedEvent })
        XCTAssertFalse(loading.isLoading)
        XCTAssertTrue(root.presentedViewController === loading)
        XCTAssertEqual(loading.paywallSession.paywallInfo?.paywallUUID, expectedInfo.paywallUUID)
        XCTAssertEqual(loading.paywallSession.allocationSnapshot?.fetchedConfigId, expectedConfig.fetchedConfigID)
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
        for viewType in [PaywallOpenViewType.embedded, .triggered] {
            for flag: Bool? in [nil, false, true] {
                ExperimentAllocationTracker.shared.reset()
                injectConfig(try experimentConfig(hasNoPaywallArm: flag))
                let start = mockDelegate.receivedEvents.count
                let notShown = expectation(description: "Inline targeting holdout")
                let content: (PaywallNotShownReason) -> AnyView = { reason in
                    AnyView(Color.clear.onAppear {
                        XCTAssertEqual(reason, .targetingHoldout)
                        notShown.fulfill()
                    })
                }
                let view = HeliumPaywall(
                    trigger: "checkout", config: PaywallPresentationConfig(loadingBudget: 0),
                    whenPaywallNotShown: content
                ).environment(\.paywallPresentationState, HeliumPaywallPresentationState(viewType: viewType))
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
                window.rootViewController = UIHostingController(rootView: view)
                window.makeKeyAndVisible()
                defer {
                    window.rootViewController?.dismiss(animated: false)
                    window.isHidden = true
                    window.rootViewController = nil
                }
                await fulfillment(of: [notShown], timeout: 3)
                waitForEventDispatch { self.mockDelegate.receivedEvents.dropFirst(start).contains { $0 is PaywallSkippedEvent } }
                let events = Array(mockDelegate.receivedEvents.dropFirst(start))
                XCTAssertEqual(events.filter { $0 is PaywallSkippedEvent }.count, 1)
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
    func testSecondTryEnrollmentFollowsPresentationEntryPoint() throws {
        Helium.shared.markInitializedForTesting()
        for modal in [false, true] {
            for shouldShow in [false, true] {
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
                HeliumActionsDelegate(paywallInfo: parent, paywallSession: session, trigger: "checkout").showSecondaryPaywall(uuid: nil)
                waitForEventDispatch {
                    self.mockDelegate.receivedEvents.dropFirst(start).contains { $0 is PaywallSkippedEvent || $0 is PaywallOpenFailedEvent }
                }
                let events = Array(mockDelegate.receivedEvents.dropFirst(start))
                XCTAssertEqual(events.filter { $0 is UserAllocatedEvent }.count, modal ? 1 : 0)
                XCTAssertEqual(events.filter { $0 is PaywallSkippedEvent }.count, shouldShow ? 0 : 1)
                XCTAssertEqual(events.filter { $0 is PaywallOpenFailedEvent }.count, shouldShow ? 1 : 0)
            }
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

    func testMalformedStoredEntryPreservesOtherEnrollment() throws {
        let config = try experimentConfig()
        injectConfig(config)
        let info = try XCTUnwrap(config.extractExperimentInfo(trigger: "checkout"))
        let valid = StoredAllocation(from: info, trigger: "checkout")
        var entry = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(valid)) as? [String: Any])
        entry["enrolledAt"] = 12345.0
        let persistentId = HeliumIdentityManager.shared.getHeliumPersistentId()
        let data = try JSONSerialization.data(withJSONObject: [
            "\(persistentId)_exp-flow": entry,
            "\(persistentId)_broken": ["allocationIndex": "not-an-index"]
        ])
        UserDefaults.standard.set(data, forKey: "heliumExperimentAllocations")
        ExperimentAllocationTracker.shared.loadStoredAllocations()
        XCTAssertEqual(config.extractExperimentInfo(trigger: "checkout")?.enrolledAt, Date(timeIntervalSinceReferenceDate: 12345))
        ExperimentAllocationTracker.shared.recordDecision(trigger: "checkout", paywallInfo: config.triggerToPaywalls["checkout"], presentationContext: presentPaywallContext())
        drainMainActor()
        XCTAssertFalse(mockDelegate.receivedEvents.contains { $0 is UserAllocatedEvent })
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

    func testMalformedStoredEntryRecoversEnrollmentFromBackup() throws {
        let config = try experimentConfig()
        injectConfig(config)
        let tracker = ExperimentAllocationTracker.shared
        tracker.recordDecision(trigger: "checkout", paywallInfo: config.triggerToPaywalls["checkout"], presentationContext: presentPaywallContext())
        waitForEventDispatch { self.mockDelegate.receivedEvents.contains { $0 is UserAllocatedEvent } }
        let enrolledAt = try XCTUnwrap(config.extractExperimentInfo(trigger: "checkout")?.enrolledAt)
        let original = try XCTUnwrap(UserDefaults.standard.data(forKey: "heliumExperimentAllocations"))
        let fileURL = try XCTUnwrap(heliumAppSupportDirectory).appendingPathComponent("helium_experiment_allocations.json")
        waitForEventDispatch { (try? Data(contentsOf: fileURL)) == original }
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
        let persistentId = HeliumIdentityManager.shared.getHeliumPersistentId()
        let malformed = try JSONSerialization.data(withJSONObject: [
            "\(persistentId)_exp-flow": ["allocationIndex": "invalid"]
        ])
        UserDefaults.standard.set(malformed, forKey: "heliumExperimentAllocations")
        tracker.loadStoredAllocations()
        XCTAssertEqual(config.extractExperimentInfo(trigger: "checkout")?.enrolledAt, enrolledAt)
        tracker.recordDecision(trigger: "checkout", paywallInfo: config.triggerToPaywalls["checkout"], presentationContext: presentPaywallContext())
        drainMainActor()
        XCTAssertEqual(mockDelegate.receivedEvents.filter { $0 is UserAllocatedEvent }.count, 1)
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

    @MainActor
    func testRegularModalResolvesLatestConfigAfterEntitlementCheck() throws {
        try assertModalResolvesLatestConfigAfterEntitlementCheck(hasNoPaywallArm: false)
    }

    @MainActor
    func testResetDuringEntitlementWaitCannotEnrollOrRenderDismissedRequest() throws {
        for loading in [false, true] {
            for shouldShow in [false, true] {
                try assertAssignmentDuringEntitlementWait(loading: loading, committed: false, replacementShouldShow: shouldShow, entitled: true, resetDuringWait: true)
            }
        }
    }

    @MainActor
    func testNoPaywallRefreshChecksResolvedProductsWhenOnlyAIsOwned() throws {
        for loading in [false, true] {
            try assertAssignmentDuringEntitlementWait(loading: loading, committed: false, replacementShouldShow: true, entitled: true, distinctProducts: true)
        }
    }

    @MainActor
    func testNoPaywallRefreshChecksResolvedProductsWhenOnlyBIsOwned() throws {
        for loading in [false, true] {
            try assertAssignmentDuringEntitlementWait(loading: loading, committed: false, replacementShouldShow: true, entitled: false, distinctProducts: true)
        }
    }

    @MainActor
    func testRegularRefreshKeepsEntitlementOrderingWithDistinctProducts() throws {
        for loading in [false, true] {
            for entitled in [false, true] {
                try assertAssignmentDuringEntitlementWait(loading: loading, committed: false, replacementShouldShow: true, replacementHasNoPaywallArm: false, entitled: entitled, distinctProducts: true)
            }
        }
    }

    @MainActor
    func testEntitledRegularDecisionEnrollsNoPaywallAssignmentAfterRefresh() throws {
        for loading in [false, true] {
            for shouldShow in [false, true] {
                try assertAssignmentDuringEntitlementWait(loading: loading, committed: false, replacementShouldShow: shouldShow, entitled: true)
            }
        }
    }

    @MainActor
    func testCommittedNoPaywallDecisionKeepsArmDuringEntitlementRefresh() throws {
        for loading in [false, true] {
            for shouldShow in [false, true] {
                try assertAssignmentDuringEntitlementWait(loading: loading, committed: true, replacementShouldShow: shouldShow, entitled: true)
            }
            try assertAssignmentDuringEntitlementWait(loading: loading, committed: true, replacementShouldShow: true, replacementHasNoPaywallArm: false, entitled: true)
        }
    }

    @MainActor
    func testRegularLoadingResolvesNoPaywallShowAfterEntitlementWait() throws {
        try assertAssignmentDuringEntitlementWait(loading: true, committed: false, replacementShouldShow: true, entitled: false)
    }

    @MainActor
    func testRegularLoadingResolvesRegularAssignmentAfterEntitlementWait() throws {
        try assertAssignmentDuringEntitlementWait(loading: true, committed: false, replacementShouldShow: true, replacementHasNoPaywallArm: false, entitled: false)
    }

    @MainActor
    private func assertAssignmentDuringEntitlementWait(loading: Bool, committed: Bool, replacementShouldShow: Bool, replacementHasNoPaywallArm: Bool = true, entitled: Bool, resetDuringWait: Bool = false, distinctProducts: Bool = false) throws {
        HeliumFetchedConfigManager.reset()
        ExperimentAllocationTracker.shared.reset()
        try configureFallbackView()
        var initial = try experimentConfig(shouldShow: true, hasNoPaywallArm: committed)
        initial.triggerToPaywalls["checkout"]?.productsOfferedIOS = ["owned.product"]
        initial.triggerToPaywalls["checkout"]?.resolvedConfig = AnyCodable([
            "baseStack": ["componentProps": ["bundleURL": "https://example.com/bundle_entitlement_A.html"]]
        ] as [String: Any])
        var replacement = try experimentConfig(shouldShow: replacementShouldShow, hasNoPaywallArm: replacementHasNoPaywallArm)
        replacement.triggerToPaywalls["checkout"]?.experimentID = "experiment-B"
        replacement.triggerToPaywalls["checkout"]?.experimentInfo?["experimentId"] = JSON("experiment-B")
        replacement.triggerToPaywalls["checkout"]?.paywallUUID = "paywall-B"
        replacement.triggerToPaywalls["checkout"]?.productsOfferedIOS = distinctProducts ? ["other.product"] : ["owned.product"]
        replacement.triggerToPaywalls["checkout"]?.resolvedConfig = AnyCodable([
            "baseStack": ["componentProps": ["bundleURL": "https://example.com/bundle_entitlement_B.html"]]
        ] as [String: Any])
        HeliumAssetManager.shared.writeBundles(bundles: ["entitlement_A": "<html>A</html>", "entitlement_B": "<html>B</html>"])
        let started = expectation(description: "Entitlement check suspended")
        let source = SuspendedPaywallEntitlementsSource(started: started, products: entitled ? ["owned.product"] : distinctProducts ? ["other.product"] : [])
        Helium.config.thirdPartyEntitlementsSource = source
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            Helium.config.thirdPartyEntitlementsSource = nil
            Task { await source.release() }
            waitForEventDispatch { root.presentedViewController?.isBeingPresented != true }
            _ = HeliumPaywallPresenter.shared.hideUpsell(animated: false)
            drainMainActor()
            waitForEventDispatch { root.presentedViewController == nil }
            window.isHidden = true
            window.rootViewController = nil
        }
        if !loading { injectConfig(initial) }
        let eventStart = mockDelegate.receivedEvents.count
        var notShown: PaywallNotShownReason?
        Helium.shared.presentPaywall(
            trigger: "checkout",
            config: PaywallPresentationConfig(presentFromViewController: root, dontShowIfAlreadyEntitled: true, loadingBudget: 10),
            onPaywallNotShown: { notShown = $0 }
        )
        if loading {
            waitForEventDispatch { (root.presentedViewController as? HeliumViewController)?.isLoading == true }
            injectConfig(initial)
            NotificationCenter.default.post(name: NSNotification.Name("HeliumConfigDownloadComplete"), object: nil)
        }
        wait(for: [started], timeout: 3)
        if resetDuringWait {
            if loading {
                let controller = try XCTUnwrap(root.presentedViewController as? HeliumViewController)
                HeliumPaywallPresenter.shared.cleanUpPaywall(heliumViewController: controller)
                HeliumFetchedConfigManager.reset()
            } else {
                let reset = expectation(description: "Reset invalidated the request")
                Helium.resetHelium(onComplete: { reset.fulfill() })
                wait(for: [reset], timeout: 3)
            }
            Helium.shared.markInitializedForTesting()
        }
        injectConfig(replacement)
        Task { await source.release() }
        if resetDuringWait {
            waitForEventDispatch(timeout: 1) {
                notShown != nil || self.mockDelegate.receivedEvents.dropFirst(eventStart).contains { $0 is UserAllocatedEvent || $0 is PaywallOpenEvent }
            }
            drainMainActor()
            let events = Array(mockDelegate.receivedEvents.dropFirst(eventStart))
            XCTAssertFalse(events.contains { $0 is UserAllocatedEvent })
            XCTAssertFalse(events.contains { $0 is PaywallOpenEvent || $0 is PaywallOpenFailedEvent || $0 is PaywallSkippedEvent })
            if loading {
                XCTAssertTrue((root.presentedViewController as? HeliumViewController)?.isLoading == true)
            } else {
                XCTAssertNil(root.presentedViewController)
            }
            XCTAssertNil(notShown)
            let info = try XCTUnwrap(replacement.extractExperimentInfo(trigger: "checkout"))
            XCTAssertFalse(ExperimentAllocationTracker.shared.getEnrollmentInfo(
                persistentId: HeliumIdentityManager.shared.getHeliumPersistentId(), trigger: "checkout", experimentInfo: info
            ).isEnrolled)
            return
        }
        waitForEventDispatch {
            notShown != nil || self.mockDelegate.receivedEvents.dropFirst(eventStart).contains { $0 is PaywallOpenEvent }
        }
        drainMainActor()
        let events = Array(mockDelegate.receivedEvents.dropFirst(eventStart))
        let allocations = events.compactMap { $0 as? UserAllocatedEvent }
        let expectedConfig = committed ? initial : replacement
        let expectedInfo = try XCTUnwrap(expectedConfig.triggerToPaywalls["checkout"])
        let expectedEntitled = distinctProducts && !committed && replacementHasNoPaywallArm ? !entitled : entitled
        let shouldAllocate = committed || replacementHasNoPaywallArm || !replacementShouldShow || !expectedEntitled
        XCTAssertEqual(allocations.map { $0.experimentInfo.experimentId }, shouldAllocate ? [expectedInfo.experimentID] : [])
        XCTAssertEqual(allocations.first?.decisionConfigId, shouldAllocate ? expectedConfig.fetchedConfigID : nil)
        if shouldAllocate {
            XCTAssertTrue(events.first { $0 is UserAllocatedEvent || $0 is PaywallOpenEvent || $0 is PaywallSkippedEvent } is UserAllocatedEvent)
        }
        if !committed && !replacementShouldShow {
            XCTAssertEqual(notShown, .targetingHoldout)
        } else if expectedEntitled {
            XCTAssertEqual(notShown, .alreadyEntitled)
        } else {
            XCTAssertNil(notShown)
            let controller = root.presentedViewController as? HeliumViewController
            XCTAssertNotNil(controller)
            if let session = controller?.paywallSession {
                XCTAssertEqual(session.paywallInfo?.paywallUUID, expectedInfo.paywallUUID)
                XCTAssertEqual(session.allocationSnapshot?.fetchedConfigId, expectedConfig.fetchedConfigID)
            }
        }
        XCTAssertFalse(events.contains { $0 is PaywallOpenFailedEvent })
    }

    @MainActor
    func testPresentPaywallEnrollsFlaggedShowAssignmentResolvedAfterEntitlementCheck() throws {
        try assertModalResolvesLatestConfigAfterEntitlementCheck(hasNoPaywallArm: true)
    }

    @MainActor
    private func assertModalResolvesLatestConfigAfterEntitlementCheck(hasNoPaywallArm: Bool) throws {
        Helium.shared.markInitializedForTesting()
        var config = try experimentConfig(shouldShow: true)
        config.triggerToPaywalls["checkout"]?.modelID = "model-A"
        config.triggerToPaywalls["checkout"]?.productsOfferedIOS = ["renderable.product"]
        config.triggerToPaywalls["checkout"]?.resolvedConfig = AnyCodable([
            "baseStack": ["componentProps": ["bundleURL": "https://cdn.example.com/bundles/bundle_regular_modal.html"]]
        ] as [String: Any])
        config.triggerToPaywalls["original_alias"] = config.triggerToPaywalls["checkout"]
        injectConfig(config)
        let started = expectation(description: "Regular modal waiting for entitlement")
        let source = SuspendedPaywallEntitlementsSource(started: started)
        Helium.config.thirdPartyEntitlementsSource = source
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            Helium.config.thirdPartyEntitlementsSource = nil
            Task { await source.release() }
            _ = HeliumPaywallPresenter.shared.hideUpsell(animated: false)
            drainMainActor()
            window.isHidden = true
            window.rootViewController = nil
        }
        Helium.shared.presentPaywall(
            trigger: "checkout",
            config: PaywallPresentationConfig(presentFromViewController: root, dontShowIfAlreadyEntitled: true),
            onPaywallNotShown: { _ in }
        )
        wait(for: [started], timeout: 3)
        drainMainActor()
        XCTAssertFalse(mockDelegate.receivedEvents.contains { $0 is UserAllocatedEvent || $0 is PaywallOpenEvent })
        var replacement = try experimentConfig(shouldShow: true, hasNoPaywallArm: hasNoPaywallArm)
        replacement.triggerToPaywalls["checkout"]?.experimentID = "experiment-B"
        replacement.triggerToPaywalls["checkout"]?.experimentInfo?["experimentId"] = JSON("experiment-B")
        replacement.triggerToPaywalls["checkout"]?.modelID = "model-B"
        replacement.triggerToPaywalls["checkout"]?.productsOfferedIOS = ["renderable.product"]
        replacement.triggerToPaywalls["checkout"]?.resolvedConfig = config.triggerToPaywalls["checkout"]?.resolvedConfig ?? AnyCodable([:])
        injectConfig(replacement)
        Task { await source.release() }
        waitForEventDispatch { self.mockDelegate.receivedEvents.contains { $0 is PaywallOpenEvent } }
        XCTAssertFalse(try XCTUnwrap(root.presentedViewController as? HeliumViewController).isFallback)
        XCTAssertEqual(mockDelegate.receivedEvents.filter { $0 is PaywallOpenEvent }.count, 1)
        XCTAssertEqual(mockDelegate.receivedEvents.filter { $0 is UserAllocatedEvent }.count, 1)
        let allocation = try XCTUnwrap(mockDelegate.receivedEvents.compactMap { $0 as? UserAllocatedEvent }.first)
        XCTAssertEqual(allocation.experimentInfo.experimentId, "experiment-B")
        XCTAssertEqual(allocation.decisionConfigId, replacement.fetchedConfigID)
        XCTAssertEqual(allocation.experimentInfo.allTriggers, ["checkout"])

        let session = try XCTUnwrap(root.presentedViewController as? HeliumViewController).paywallSession
        let open = try XCTUnwrap(mockDelegate.receivedEvents.compactMap { $0 as? PaywallOpenEvent }.first)
        let enrollmentAndOpen = mockDelegate.receivedEvents.filter { $0 is UserAllocatedEvent || $0 is PaywallOpenEvent }
        XCTAssertTrue(enrollmentAndOpen.first is UserAllocatedEvent)
        ExperimentAllocationTracker.shared.recordOpen(paywallSession: session, isFallback: false)
        drainMainActor()
        XCTAssertEqual(mockDelegate.receivedEvents.filter { $0 is UserAllocatedEvent }.count, 1)
        let loggedAllocation = HeliumAnalyticsManager.shared.buildLoggedEvent(for: allocation, paywallSession: session)
        let loggedOpen = HeliumAnalyticsManager.shared.buildLoggedEvent(for: open, paywallSession: session)
        XCTAssertEqual(loggedAllocation.heliumPaywallSessionId, session.sessionId)
        XCTAssertEqual(loggedOpen.heliumPaywallSessionId, session.sessionId)
        XCTAssertEqual(loggedAllocation.experimentID, "experiment-B")
        XCTAssertEqual(loggedOpen.experimentID, loggedAllocation.experimentID)
        XCTAssertEqual(loggedOpen.experimentInfo?.experimentId, "experiment-B")
        XCTAssertEqual(loggedOpen.experimentInfo?.allTriggers, ["checkout"])
        XCTAssertEqual(loggedOpen.experimentInfo?.isEnrolled, true)
        XCTAssertEqual(loggedOpen.experimentInfo?.enrolledAt, allocation.experimentInfo.enrolledAt)
        XCTAssertEqual(loggedOpen.experimentInfo?.enrolledTrigger, "checkout")
        XCTAssertEqual(loggedAllocation.fetchedConfigId, replacement.fetchedConfigID)
        XCTAssertEqual(loggedOpen.fetchedConfigId, loggedAllocation.fetchedConfigId)
        XCTAssertEqual(loggedAllocation.modelID, "model-B")
        XCTAssertEqual(loggedOpen.modelID, loggedAllocation.modelID)
    }

    func testFirstOpenSessionEventsUseCurrentEnrollmentForSnapshotExperiment() throws {
        let config = try experimentConfig(shouldShow: true)
        injectConfig(config)
        let info = try XCTUnwrap(config.triggerToPaywalls["checkout"])
        let session = makeTestSession(trigger: "checkout", paywallInfo: info)
        XCTAssertEqual(session.allocationSnapshot?.experimentInfo.isEnrolled, false)
        let actions = HeliumActionsDelegate(paywallInfo: info, paywallSession: session, trigger: "checkout")
        actions.logImpression(viewType: .embedded, fallbackReason: nil)
        waitForEventDispatch { self.mockDelegate.receivedEvents.contains { $0 is PaywallOpenEvent } }
        let allocation = try XCTUnwrap(mockDelegate.receivedEvents.compactMap { $0 as? UserAllocatedEvent }.first)
        let open = try XCTUnwrap(mockDelegate.receivedEvents.compactMap { $0 as? PaywallOpenEvent }.first)
        let close = PaywallCloseEvent(triggerName: "checkout", paywallName: info.paywallTemplateName, secondTry: false)
        let enrolledSession = makeTestSession(trigger: "checkout", paywallInfo: info)
        XCTAssertEqual(enrolledSession.allocationSnapshot?.experimentInfo.isEnrolled, true)
        var replacement = try experimentConfig(shouldShow: true)
        replacement.triggerToPaywalls["checkout"]?.experimentID = "experiment-B"
        replacement.triggerToPaywalls["checkout"]?.experimentInfo?["experimentId"] = JSON("experiment-B")
        injectConfig(replacement)

        for event: HeliumEvent in [open, close] {
            let logged = HeliumAnalyticsManager.shared.buildLoggedEvent(for: event, paywallSession: session)
            XCTAssertEqual(logged.experimentID, "exp-flow")
            XCTAssertEqual(logged.experimentInfo?.isEnrolled, true)
            XCTAssertNotNil(logged.experimentInfo?.enrolledAt)
            XCTAssertEqual(logged.experimentInfo?.enrolledAt, allocation.experimentInfo.enrolledAt)
            XCTAssertEqual(logged.experimentInfo?.enrolledTrigger, "checkout")
        }

        ExperimentAllocationTracker.shared.reset()
        for retainedSession in [session, enrolledSession] {
            let logged = HeliumAnalyticsManager.shared.buildLoggedEvent(for: close, paywallSession: retainedSession)
            XCTAssertEqual(logged.experimentID, "exp-flow")
            XCTAssertEqual(logged.experimentInfo?.isEnrolled, false)
            XCTAssertNil(logged.experimentInfo?.enrolledAt)
            XCTAssertNil(logged.experimentInfo?.enrolledTrigger)
        }
    }

    func testSessionEventExperimentSnapshotSurvivesRefreshAndRemoval() throws {
        var config = try experimentConfig(shouldShow: true)
        config.triggerToPaywalls["original_alias"] = config.triggerToPaywalls["checkout"]
        injectConfig(config)
        let info = try XCTUnwrap(config.triggerToPaywalls["checkout"])
        let session = makeTestSession(trigger: "checkout", paywallInfo: info)
        let sessionWithoutSnapshot = makeTestSession(trigger: "checkout", paywallInfo: nil)
        XCTAssertNotNil(session.allocationSnapshot)
        XCTAssertNil(sessionWithoutSnapshot.allocationSnapshot)
        let events: [HeliumEvent] = [
            PaywallOpenEvent(triggerName: "checkout", paywallName: info.paywallTemplateName, viewType: .embedded, secondTry: false),
            PaywallCloseEvent(triggerName: "checkout", paywallName: info.paywallTemplateName, secondTry: false)
        ]
        var replacement = try experimentConfig(shouldShow: true)
        replacement.triggerToPaywalls["checkout"]?.experimentID = "experiment-B"
        replacement.triggerToPaywalls["checkout"]?.experimentInfo?["experimentId"] = JSON("experiment-B")
        replacement.triggerToPaywalls["checkout"]?.modelID = "model-B"

        for liveConfig in [config, replacement, nil] {
            if let liveConfig {
                injectConfig(liveConfig)
            } else {
                HeliumFetchedConfigManager.reset()
            }
            for event in events {
                let logged = HeliumAnalyticsManager.shared.buildLoggedEvent(for: event, paywallSession: session)
                XCTAssertEqual(logged.heliumPaywallSessionId, session.sessionId)
                XCTAssertEqual(logged.experimentID, "exp-flow")
                XCTAssertEqual(logged.experimentInfo?.experimentId, "exp-flow")
                XCTAssertEqual(Set(logged.experimentInfo?.allTriggers ?? []), Set(["checkout", "original_alias"]))
                XCTAssertEqual(logged.fetchedConfigId, config.fetchedConfigID)
                XCTAssertNil(logged.modelID)
                for unassignedSession in [sessionWithoutSnapshot, nil] {
                    let unassigned = HeliumAnalyticsManager.shared.buildLoggedEvent(for: event, paywallSession: unassignedSession)
                    let expectedID = liveConfig?.triggerToPaywalls["checkout"]?.experimentID
                    XCTAssertEqual(unassigned.experimentID, expectedID)
                    XCTAssertEqual(unassigned.experimentInfo?.experimentId, expectedID)
                    XCTAssertEqual(unassigned.modelID, liveConfig?.triggerToPaywalls["checkout"]?.modelID)
                    if let liveConfig {
                        XCTAssertEqual(unassigned.fetchedConfigId, liveConfig.fetchedConfigID)
                    }
                }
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

    @MainActor
    func testRegularEmbeddedOpenKeepsResolvedConfigAcrossRefresh() throws {
        Helium.shared.markInitializedForTesting()
        for viewType in [PaywallOpenViewType.embedded, .triggered] {
            ExperimentAllocationTracker.shared.reset()
            var original = try experimentConfig(shouldShow: true)
            original.triggerToPaywalls["checkout"]?.modelID = "model-A"
            original.triggerToPaywalls["checkout"]?.productsOfferedIOS = ["com.test.product"]
            original.triggerToPaywalls["checkout"]?.resolvedConfig = AnyCodable([
                "baseStack": ["componentProps": ["bundleURL": "https://example.com/bundle_embedded_snapshot.html"]]
            ] as [String: Any])
            HeliumAssetManager.shared.writeBundles(bundles: ["embedded_snapshot": "<html><body>Paywall</body></html>"])
            injectConfig(original)
            let start = mockDelegate.receivedEvents.count
            let view = HeliumPaywall(trigger: "checkout") { _ in
                Color.clear.onAppear { XCTFail("Expected configured paywall") }
            }.environment(\.paywallPresentationState, HeliumPaywallPresentationState(viewType: viewType))
            var replacement = try experimentConfig(shouldShow: true)
            replacement.triggerToPaywalls["checkout"]?.experimentID = "experiment-B"
            replacement.triggerToPaywalls["checkout"]?.experimentInfo?["experimentId"] = JSON("experiment-B")
            replacement.triggerToPaywalls["checkout"]?.modelID = "model-B"
            injectConfig(replacement)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
            window.rootViewController = UIHostingController(rootView: view)
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            waitForEventDispatch { self.mockDelegate.receivedEvents.dropFirst(start).contains { $0 is PaywallOpenEvent } }
            let events = Array(mockDelegate.receivedEvents.dropFirst(start))
            XCTAssertEqual(events.filter { $0 is UserAllocatedEvent }.count, 1)
            let allocation = try XCTUnwrap(events.compactMap { $0 as? UserAllocatedEvent }.first)
            let open = try XCTUnwrap(events.compactMap { $0 as? PaywallOpenEvent }.first)
            let logged = HeliumAnalyticsManager.shared.buildLoggedEvent(for: allocation, paywallSession: nil)
            XCTAssertEqual(logged.experimentID, "exp-flow")
            XCTAssertEqual(logged.fetchedConfigId, original.fetchedConfigID)
            XCTAssertEqual(logged.modelID, "model-A")
            XCTAssertEqual(open.paywallName, original.triggerToPaywalls["checkout"]?.paywallTemplateName)
            XCTAssertEqual(open.viewType, viewType)
            XCTAssertLessThan(try XCTUnwrap(events.firstIndex { $0 is UserAllocatedEvent }), try XCTUnwrap(events.firstIndex { $0 is PaywallOpenEvent }))
        }
    }

    func testExplicitAllocationResetRejectsPendingRegularOpen() throws {
        let config = try experimentConfig(shouldShow: true)
        injectConfig(config)
        let info = try XCTUnwrap(config.triggerToPaywalls["checkout"])
        let session = makeTestSession(trigger: "checkout", paywallInfo: info)
        ExperimentAllocationTracker.shared.reset()
        ExperimentAllocationTracker.shared.recordOpen(paywallSession: session, isFallback: false)
        drainMainActor()
        XCTAssertFalse(mockDelegate.receivedEvents.contains { $0 is UserAllocatedEvent })
        ExperimentAllocationTracker.shared.recordOpen(paywallSession: makeTestSession(trigger: "checkout", paywallInfo: info), isFallback: false)
        waitForEventDispatch { self.mockDelegate.receivedEvents.contains { $0 is UserAllocatedEvent } }
        XCTAssertEqual(mockDelegate.receivedEvents.filter { $0 is UserAllocatedEvent }.count, 1)
    }

    func testRegularOpenAllocatesOnceFromOpenedSessionSnapshot() throws {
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
        XCTAssertEqual(allocation.experimentInfo.experimentId, "exp-flow")
        XCTAssertEqual(allocation.decisionConfigId, config.fetchedConfigID)
        XCTAssertEqual(allocation.decisionPaywallInfo?.paywallUUID, info.paywallUUID)
        let logged = HeliumAnalyticsManager.shared.buildLoggedEvent(for: allocation, paywallSession: nil)
        XCTAssertEqual(logged.fetchedConfigId, config.fetchedConfigID)
        XCTAssertEqual(logged.experimentID, "exp-flow")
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
