import Network
import UIKit
import WebKit
import XCTest
@testable import Helium

final class WebApplePayProbeTests: XCTestCase {

    private let prodOrigin = "https://bundles.clickthrough.to"

    override func setUp() {
        super.setUp()
        HeliumAnalyticsManager.shared.disableAnalyticsForTesting()
        Helium.resetHelium()
        Helium.config.enableWebApplePayReadiness = true
        ApplePayHelper.shared.setCanMakePaymentsForTesting(true)
        WebApplePayAvailability.shared.setReadinessForTesting(.unknown(.notMeasured), probed: false)
        WebApplePayAvailability.shared.setInBackgroundForTesting(false)
    }

    override func tearDown() {
        WebApplePayAvailability.shared.setReadinessForTesting(.unknown(.notMeasured), probed: false)
        WebApplePayAvailability.shared.setInBackgroundForTesting(nil)
        ApplePayHelper.shared.setCanMakePaymentsForTesting(nil)
        ApplePayHelper.shared.loadOverrideForTesting = nil
        Helium.config.disableExternalWebCheckout()
        Helium.config.allowWebCheckoutWithoutUserId = false
        Helium.config.enableWebApplePayReadiness = true
        Helium.resetHelium()
        super.tearDown()
    }

    @MainActor
    func testDeviceAvailabilityReadsDoNotWaitForWarmUpAndLaunchPayloadUsesLoadedValues() async {
        Helium.config.enableExternalWebCheckout(
            redirectURL: "myapp://checkout/return",
            paymentProcessors: .all
        )
        let started = expectation(description: "Device availability load started")
        let release = DispatchSemaphore(value: 0)
        let loadCount = HeliumAtomic(wrappedValue: 0)
        ApplePayHelper.shared.setCanMakePaymentsForTesting(nil)
        ApplePayHelper.shared.loadOverrideForTesting = {
            loadCount.withValue { $0 += 1 }
            started.fulfill()
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            return (true, false, true)
        }
        defer { release.signal() }

        let warmUp = Task {
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<12 {
                    group.addTask { await ApplePayHelper.shared.warmUp() }
                }
            }
        }
        await fulfillment(of: [started], timeout: 1)

        let shouldProbe = WebApplePayAvailability.shared.shouldProbe()
        let readiness = WebApplePayAvailability.shared.readiness()
        XCTAssertFalse(shouldProbe)
        XCTAssertEqual(readiness, .unknown(.deviceAvailabilityNotLoaded))
        XCTAssertNil(ApplePayHelper.shared.canMakePaymentsIfLoaded())
        XCTAssertFalse(ApplePayHelper.shared.canMakePayments())
        XCTAssertFalse(ApplePayHelper.shared.hasApplePayCreditCard())
        XCTAssertFalse(ApplePayHelper.shared.hasApplePayDebitCard())

        release.signal()
        await warmUp.value
        await ApplePayHelper.shared.warmUp()
        XCTAssertEqual(loadCount.wrappedValue, 1)
        WebApplePayAvailability.shared.setReadinessForTesting(.ready)
        let payload = CodableUserContext.create(userTraits: nil).buildRequestPayload()
        XCTAssertEqual(payload["isApplePayAvailable"] as? Bool, true)
        XCTAssertEqual(payload["hasApplePayCreditCard"] as? Bool, false)
        XCTAssertEqual(payload["hasApplePayDebitCard"] as? Bool, true)
        XCTAssertEqual(payload["webApplePayReadiness"] as? String, "ready")
    }

    func testAnalyticsEventContextWaitsForDeviceAvailabilityWithoutIdentifyOnlyTraits() async {
        let originalUserId = Helium.identify.userId
        let originalAnalyticsId = Helium.identify.thirdPartyAnalyticsAnonymousId
        Helium.identify.userId = "test_analytics_user"
        Helium.identify.thirdPartyAnalyticsAnonymousId = "test_analytics_id"
        defer {
            Helium.identify.userId = originalUserId
            Helium.identify.thirdPartyAnalyticsAnonymousId = originalAnalyticsId
        }
        Helium.config.enableExternalWebCheckout(
            redirectURL: "myapp://checkout/return",
            paymentProcessors: .all
        )
        WebApplePayAvailability.shared.setReadinessForTesting(.ready)
        let started = expectation(description: "Device availability load started")
        let release = DispatchSemaphore(value: 0)
        ApplePayHelper.shared.setCanMakePaymentsForTesting(nil)
        ApplePayHelper.shared.loadOverrideForTesting = {
            started.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            return (true, false, true)
        }
        let built = expectation(description: "Analytics traits built")
        let analyticsQueue = DispatchQueue(label: "com.helium.tests.analytics")
        analyticsQueue.async {
            let manager = HeliumAnalyticsManager.shared
            ApplePayHelper.shared.waitForWarmUp()
            let event = manager.buildLoggedEvent(
                for: InitializeCalledEvent(),
                paywallSession: nil
            )
            XCTAssertEqual(event.contextTraits?.isApplePayAvailable, true)
            do {
                let traits = try XCTUnwrap(event.contextTraits)
                let encoded = try JSONEncoder().encode(traits)
                let wireTraits = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
                XCTAssertNil(wireTraits["hasCustomUserId"])
                XCTAssertNil(wireTraits["thirdPartyAnalyticsAnonymousId"])
            } catch {
                XCTFail("Could not encode event context: \(error)")
            }
            let payload = event.contextTraits?.buildRequestPayload()
            XCTAssertEqual(payload?["hasApplePayCreditCard"] as? Bool, false)
            XCTAssertEqual(payload?["hasApplePayDebitCard"] as? Bool, true)
            XCTAssertEqual(payload?["webApplePayReadiness"] as? String, "ready")
            built.fulfill()
        }
        await fulfillment(of: [started], timeout: 1)
        release.signal()
        await fulfillment(of: [built], timeout: 5)
        await ApplePayHelper.shared.warmUp()
    }

    func testLaunchAndBackgroundWaitsTimeOutWithoutStoppingTheLoadAndMainDoesNotWait() async throws {
        await AppStoreCountryHelper.shared.fetchStoreCountryCode()
        Helium.config.enableExternalWebCheckout(
            redirectURL: "myapp://checkout/return",
            paymentProcessors: .all
        )
        let started = expectation(description: "Device availability load started")
        let release = DispatchSemaphore(value: 0)
        ApplePayHelper.shared.setCanMakePaymentsForTesting(nil)
        ApplePayHelper.shared.loadOverrideForTesting = {
            started.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 15), .success)
            return (true, false, true)
        }
        let probeReturned = expectation(description: "Readiness preparation returned")
        let prepare = Task {
            await WebApplePayAvailability.shared.prepareForRequest()
            XCTAssertEqual(WebApplePayAvailability.shared.readiness(), .unknown(.deviceAvailabilityNotLoaded))
            probeReturned.fulfill()
        }
        await fulfillment(of: [started], timeout: 1)
        let backgroundReturned = expectation(description: "Background wait returned")
        DispatchQueue(label: "com.helium.tests.backgroundWait").async {
            ApplePayHelper.shared.waitForWarmUp()
            XCTAssertNil(ApplePayHelper.shared.canMakePaymentsIfLoaded())
            backgroundReturned.fulfill()
        }
        await MainActor.run {
            ApplePayHelper.shared.waitForWarmUp(timeout: 30)
            XCTAssertNil(ApplePayHelper.shared.canMakePaymentsIfLoaded())
        }
        await fulfillment(of: [probeReturned, backgroundReturned], timeout: 6)

        Helium.config.enableWebApplePayReadiness = false
        let configRequested = expectation(description: "Config request sent while device availability is still loading")
        let serverReady = expectation(description: "Config server listening")
        let serverQueue = DispatchQueue(label: "com.helium.tests.configServer")
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        defer {
            HeliumFetchedConfigManager.reset()
            listener.cancel()
            release.signal()
        }
        listener.stateUpdateHandler = { state in
            if case .ready = state { serverReady.fulfill() }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: serverQueue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, error in
                XCTAssertNil(error)
                XCTAssertFalse(data?.isEmpty ?? true)
                XCTAssertNil(ApplePayHelper.shared.canMakePaymentsIfLoaded())
                HeliumFetchedConfigManager.reset()
                configRequested.fulfill()
                connection.cancel()
            }
        }
        listener.start(queue: serverQueue)
        await fulfillment(of: [serverReady], timeout: 5)
        let port = try XCTUnwrap(listener.port).rawValue
        HeliumFetchedConfigManager.shared.fetchConfig(
            endpoint: "http://127.0.0.1:\(port)/config",
            apiKey: "test_api_key"
        ) { _ in }
        await fulfillment(of: [configRequested], timeout: 6)
        release.signal()
        await prepare.value
        await ApplePayHelper.shared.warmUp()
        XCTAssertTrue(ApplePayHelper.shared.canMakePayments())
    }

    func testTimedOutDeviceWarmUpStartsTheBrowserProbeOnceLoaded() async {
        Helium.config.enableExternalWebCheckout(
            redirectURL: "myapp://checkout/return",
            paymentProcessors: .all
        )
        let availability = makeAvailability()
        availability.setInBackgroundForTesting(false)
        let release = DispatchSemaphore(value: 0)
        ApplePayHelper.shared.setCanMakePaymentsForTesting(nil)
        ApplePayHelper.shared.loadOverrideForTesting = {
            XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            return (true, true, true)
        }

        await availability.prepareForRequest()

        XCTAssertNil(ApplePayHelper.shared.canMakePaymentsIfLoaded())
        XCTAssertEqual(availability.readiness(), .unknown(.deviceAvailabilityNotLoaded))
        XCTAssertNil(availability.launchWaitMsForTesting())
        release.signal()
        await ApplePayHelper.shared.warmUp()
        XCTAssertTrue(ApplePayHelper.shared.canMakePayments())
        let probeStarted = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in !availability.shouldProbe() },
            object: nil
        )
        await fulfillment(of: [probeStarted], timeout: 5)
        XCTAssertFalse(availability.shouldProbe())
    }

    func testTestAvailabilityIsLoadedWithoutStartingDeviceChecks() async {
        ApplePayHelper.shared.loadOverrideForTesting = {
            XCTFail("Loaded availability must not start device checks")
            return (true, true, true)
        }
        ApplePayHelper.shared.setCanMakePaymentsForTesting(false)

        await ApplePayHelper.shared.warmUp()

        XCTAssertEqual(ApplePayHelper.shared.canMakePaymentsIfLoaded(), false)
        XCTAssertFalse(ApplePayHelper.shared.hasApplePayCreditCard())
        XCTAssertFalse(ApplePayHelper.shared.hasApplePayDebitCard())
        ApplePayHelper.shared.setCanMakePaymentsForTesting(nil)
        XCTAssertNil(ApplePayHelper.shared.canMakePaymentsIfLoaded())
    }

    func testInFlightLoadDoesNotOverwriteTestAvailability() async {
        let started = expectation(description: "Device availability load started")
        let release = DispatchSemaphore(value: 0)
        ApplePayHelper.shared.setCanMakePaymentsForTesting(nil)
        ApplePayHelper.shared.loadOverrideForTesting = {
            started.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            return (true, true, true)
        }

        let oldLoad = Task { await ApplePayHelper.shared.warmUp() }
        await fulfillment(of: [started], timeout: 5)
        ApplePayHelper.shared.setCanMakePaymentsForTesting(false)
        release.signal()
        await oldLoad.value

        XCTAssertEqual(ApplePayHelper.shared.canMakePaymentsIfLoaded(), false)
        XCTAssertFalse(ApplePayHelper.shared.hasApplePayCreditCard())
        XCTAssertFalse(ApplePayHelper.shared.hasApplePayDebitCard())
    }

    // MARK: - Probe origin

    func testProbeMeasuresTheOriginCheckoutIsServedFrom() {
        XCTAssertEqual(WebApplePayAvailability.probeOrigin?.absoluteString, prodOrigin)
    }

    // MARK: - Probe

    @MainActor
    func testProbeAlwaysResolvesExactlyOnceWithinItsTimeout() async throws {
        let outcome = await makeProbe(timeout: 1).run()

        // The readiness depends on the Wallet of whatever runs this, so only the
        // contract is asserted: a probe answers, and it answers in bounded time.
        XCTAssertLessThan(outcome.durationMs, 5_000)
        if outcome.timedOut {
            XCTAssertEqual(outcome.readiness, .unknown(.timedOut))
        }
    }

    @MainActor
    func testProbeReportsUnknownWhenItRunsOutOfTime() async throws {
        let outcome = await makeProbe(timeout: 0).run()

        XCTAssertEqual(outcome.readiness, .unknown(.timedOut))
        XCTAssertTrue(outcome.timedOut)
        XCTAssertEqual(outcome.failureReason, "timeout")
    }

    @MainActor
    func testProbeReportsUnknownWhenThePageFailsToLoad() async throws {
        let probe = makeProbe()

        probe.webView(WKWebView(), didFailProvisionalNavigation: nil, withError: URLError(.notConnectedToInternet))
        let result = await probe.run()

        XCTAssertEqual(result.readiness, .unknown(.probeFailed))
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(result.failureReason?.hasPrefix("didFailProvisional: "), true)
    }

    @MainActor
    func testProbeReportsUnknownWhenTheWebContentProcessDies() async throws {
        let probe = makeProbe()

        probe.webViewWebContentProcessDidTerminate(WKWebView())
        let result = await probe.run()

        XCTAssertEqual(result.readiness, .unknown(.probeFailed))
        XCTAssertEqual(result.failureReason, "webContentProcessTerminated")
    }

    @MainActor
    func testOnlyTheFirstOfTheRacingOutcomesIsReported() async throws {
        let probe = makeProbe()
        let webView = WKWebView()

        probe.webView(webView, didFail: nil, withError: URLError(.timedOut))
        probe.webViewWebContentProcessDidTerminate(webView)
        probe.webView(webView, didFailProvisionalNavigation: nil, withError: URLError(.notConnectedToInternet))
        let result = await probe.run()

        XCTAssertEqual(result.failureReason?.hasPrefix("didFail: "), true)
    }

    // MARK: - Probe result interpretation

    func testAnActiveCardMeansTheBrowserCanPay() {
        XCTAssertEqual(WebApplePayProbe.result(for: ["activeCard": true]).readiness, .ready)
        XCTAssertNil(WebApplePayProbe.result(for: ["activeCard": true]).failureReason)
    }

    func testNoActiveCardMeansTheBrowserCannotPay() {
        XCTAssertEqual(WebApplePayProbe.result(for: ["activeCard": false]).readiness, .notReady)
    }

    func testAPageThatCannotAnswerIsUnknownRatherThanNotReady() {
        let reported = WebApplePayProbe.result(for: ["error": "noApplePaySession"])
        XCTAssertEqual(reported.readiness, .unknown(.noApplePayAPI))
        XCTAssertEqual(reported.failureReason, "noApplePaySession")

        let rejected = WebApplePayProbe.result(for: ["error": "activeCardRejected: boom"])
        XCTAssertEqual(rejected.readiness, .unknown(.apiError))

        let unreadable = WebApplePayProbe.result(for: ["activeCard": "yes"])
        XCTAssertEqual(unreadable.readiness, .unknown(.apiError))
        XCTAssertEqual(unreadable.failureReason, "malformedResult")

        XCTAssertEqual(WebApplePayProbe.result(for: [:]).readiness, .unknown(.apiError))
    }

    func testAnUnknownReadinessNamesWhyItIsUnknown() {
        XCTAssertEqual(WebApplePayReadiness.unknown(.timedOut).rawValue, "unknown:timedOut")
        XCTAssertEqual(WebApplePayReadiness.ready.rawValue, "ready")
        XCTAssertNotEqual(WebApplePayReadiness.unknown(.timedOut), .unknown(.probeFailed))
    }

    // MARK: - Availability cache

    func testReadinessIsOnByDefault() {
        XCTAssertTrue(HeliumConfig().enableWebApplePayReadiness)
    }

    func testReadinessIsUnknownUntilAProbeAnswers() {
        XCTAssertTrue(WebApplePayAvailability.shared.readiness().isUnknown)
    }

    func testNoProbeRunsForAnAppThatDoesNotUseWebCheckout() {
        Helium.config.disableExternalWebCheckout()

        XCTAssertFalse(WebApplePayAvailability.shared.shouldProbe())
    }

    func testAMeasuredAnswerIsRememberedAndAnUnknownOneIsNot() throws {
        configureWebCheckout(processor: .paddle)
        let availability = makeAvailability()

        availability.apply(makeOutcome(readiness: .notReady))
        XCTAssertEqual(availability.readiness(), .notReady)
        XCTAssertEqual(availability.persistedReadinessForTesting(), .notReady)

        availability.apply(makeOutcome(readiness: .unknown(.timedOut), timedOut: true))
        XCTAssertEqual(availability.readiness(), .unknown(.timedOut))
        XCTAssertEqual(availability.persistedReadinessForTesting(), .notReady)
    }

    func testAMeasuredAnswerIsServedImmediatelyOnTheNextLaunch() throws {
        configureWebCheckout(processor: .paddle)
        let defaults = try makeIsolatedDefaults()
        makeAvailability(defaults: defaults).apply(makeOutcome(readiness: .notReady))

        let nextLaunch = makeAvailability(defaults: defaults)

        XCTAssertEqual(nextLaunch.readiness(), .notReady)
        XCTAssertEqual(nextLaunch.persistedReadinessForTesting(), .notReady)
    }

    func testADeviceThatCannotPayOutranksAMeasuredAnswer() throws {
        configureWebCheckout(processor: .paddle)
        let availability = makeAvailability()
        availability.apply(makeOutcome(readiness: .ready))
        XCTAssertEqual(availability.readiness(), .ready)

        ApplePayHelper.shared.setCanMakePaymentsForTesting(false)

        XCTAssertEqual(availability.readiness(), .unknown(.deviceCannotPay))
    }

    // MARK: - Automatic measurement

    func testAnAppWithWebCheckoutIsProbedByDefault() throws {
        configureWebCheckout(processor: .paddle)
        let availability = makeAvailability()

        XCTAssertTrue(availability.shouldProbe())
        XCTAssertTrue(availability.needsMeasurementBeforeLaunch())
    }

    func testAnAppWithoutWebCheckoutReportsUnmeasuredRatherThanReady() {
        let availability = WebApplePayAvailability.shared

        XCTAssertFalse(availability.shouldProbe())
        XCTAssertEqual(availability.readiness(), .unknown(.notMeasured))

        let payload = CodableUserContext.create(userTraits: nil).buildRequestPayload()

        XCTAssertEqual(payload["webApplePayReadiness"] as? String, "unknown:notMeasured")
    }

    func testTurningReadinessOffStopsTheProbeAndReportsNotMeasured() {
        configureWebCheckout(processor: .paddle)
        Helium.config.enableWebApplePayReadiness = false
        WebApplePayAvailability.shared.setReadinessForTesting(.ready, probed: false)
        let availability = WebApplePayAvailability.shared

        XCTAssertFalse(availability.shouldProbe())
        XCTAssertFalse(availability.startProbe())
        XCTAssertEqual(availability.readiness(), .unknown(.notMeasured))

        let payload = CodableUserContext.create(userTraits: nil).buildRequestPayload()

        XCTAssertEqual(payload["webApplePayReadiness"] as? String, "unknown:notMeasured")
    }

    func testAStoredMeasurementIsNotReportedOnceWebCheckoutIsDisabled() {
        configureWebCheckout(processor: .paddle)
        WebApplePayAvailability.shared.setReadinessForTesting(.ready)
        Helium.config.disableExternalWebCheckout()

        XCTAssertEqual(WebApplePayAvailability.shared.readiness(), .unknown(.notMeasured))

        let payload = CodableUserContext.create(userTraits: nil).buildRequestPayload()

        XCTAssertEqual(payload["webApplePayReadiness"] as? String, "unknown:notMeasured")
    }

    // MARK: - Measuring before the launch request

    func testAFirstLaunchWithNothingStoredWaitsForAMeasurement() throws {
        configureWebCheckout(processor: .paddle)
        let availability = makeAvailability()

        XCTAssertTrue(availability.needsMeasurementBeforeLaunch())
    }

    func testALaunchWithAStoredMeasurementDoesNotWait() throws {
        configureWebCheckout(processor: .paddle)
        let defaults = try makeIsolatedDefaults()
        makeAvailability(defaults: defaults).apply(makeOutcome(readiness: .notReady))

        let nextLaunch = makeAvailability(defaults: defaults)

        XCTAssertFalse(nextLaunch.needsMeasurementBeforeLaunch())
        XCTAssertEqual(nextLaunch.readiness(), .notReady)
    }

    func testALaunchAfterAFailedProbeDoesNotWaitAgain() throws {
        configureWebCheckout(processor: .paddle)
        let defaults = try makeIsolatedDefaults()
        makeAvailability(defaults: defaults).apply(makeOutcome(readiness: .unknown(.timedOut), timedOut: true))

        let nextLaunch = makeAvailability(defaults: defaults)

        XCTAssertFalse(nextLaunch.needsMeasurementBeforeLaunch())
        XCTAssertNil(nextLaunch.persistedReadinessForTesting())
    }

    func testALaunchThatWouldNotProbeAtAllDoesNotWait() throws {
        configureWebCheckout(processor: .paddle)
        ApplePayHelper.shared.setCanMakePaymentsForTesting(false)

        XCTAssertFalse(makeAvailability().needsMeasurementBeforeLaunch())
    }

    func testABackgroundLaunchNeitherProbesNorWaits() async throws {
        configureWebCheckout(processor: .paddle)
        let availability = makeAvailability()
        availability.setInBackgroundForTesting(true)

        let startedAt = Date()
        await availability.prepareForRequest()

        XCTAssertLessThan(Date().timeIntervalSince(startedAt), WebApplePayAvailability.launchWaitBudget / 2)
        XCTAssertTrue(availability.shouldProbe())
    }

    func testABackgroundLaunchProbesOnceTheAppBecomesActive() async throws {
        configureWebCheckout(processor: .paddle)
        let availability = makeAvailability()
        availability.setInBackgroundForTesting(true)

        await availability.prepareForRequest()

        availability.setInBackgroundForTesting(false)
        await MainActor.run {
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        }

        let probeStarted = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in !availability.shouldProbe() },
            object: nil
        )
        await fulfillment(of: [probeStarted], timeout: 15)
        XCTAssertFalse(availability.shouldProbe())
    }

    func testTurningReadinessOffSkipsTheDeferredProbeOnActivation() async throws {
        configureWebCheckout(processor: .paddle)
        let availability = makeAvailability()
        availability.setInBackgroundForTesting(true)
        Helium.config.enableWebApplePayReadiness = false

        await availability.prepareForRequest()
        XCTAssertFalse(availability.shouldProbe())

        Helium.config.enableWebApplePayReadiness = true
        await MainActor.run {
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        }

        XCTAssertTrue(availability.shouldProbe())
    }

    func testALaunchGivesUpOnAProbeSlowerThanItsBudget() async throws {
        let availability = makeAvailability()

        let startedAt = Date()
        await availability.awaitMeasurement(upTo: 0.1)

        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 2)
        XCTAssertEqual(availability.readiness(), .unknown(.notMeasured))
    }

    func testAMeasurementThatLandsAfterTheBudgetIsStillStored() async throws {
        configureWebCheckout(processor: .paddle)
        let defaults = try makeIsolatedDefaults()
        let availability = makeAvailability(defaults: defaults)

        await availability.awaitMeasurement(upTo: 0.1)
        availability.apply(makeOutcome(readiness: .notReady))

        XCTAssertEqual(availability.persistedReadinessForTesting(), .notReady)
        XCTAssertFalse(makeAvailability(defaults: defaults).needsMeasurementBeforeLaunch())
    }

    func testAWaitingLaunchResumesAsSoonAsTheMeasurementLands() async throws {
        configureWebCheckout(processor: .paddle)
        let availability = makeAvailability()

        let startedAt = Date()
        async let waited: Void = availability.awaitMeasurement(upTo: 30)
        try await Task.sleep(nanoseconds: 50_000_000)
        availability.apply(makeOutcome(readiness: .ready))
        await waited

        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 5)
        XCTAssertEqual(availability.readiness(), .ready)
    }

    func testOnlyOneRefreshRunsPerLaunch() {
        configureWebCheckout(processor: .paddle)
        WebApplePayAvailability.shared.setReadinessForTesting(.ready, probed: true)

        XCTAssertFalse(WebApplePayAvailability.shared.shouldProbe())
    }

    // MARK: - Routing

    func testReadinessDoesNotDecideWhichPaywallIsShown() {
        for processor in [WebProductProcessor.paddle, .stripe] {
            for readiness in [WebApplePayReadiness.notReady, .unknown(.timedOut), .unknown(.noApplePayAPI)] {
                XCTAssertEqual(
                    webTriggerResult(processor: processor, readiness: readiness).fallbackReason,
                    webTriggerResult(processor: processor, readiness: .ready).fallbackReason,
                    "processor: \(processor), readiness: \(readiness)"
                )
            }
        }
    }

    // MARK: - Readiness reported to the server

    func testOnLaunchCarriesTheTriStateReadinessRatherThanABoolean() {
        configureWebCheckout(processor: .paddle)
        for readiness in [WebApplePayReadiness.ready, .notReady, .unknown(.probeFailed)] {
            WebApplePayAvailability.shared.setReadinessForTesting(readiness)

            let payload = CodableUserContext.create(userTraits: nil).buildRequestPayload()

            XCTAssertEqual(payload["webApplePayReadiness"] as? String, readiness.rawValue)
        }
    }

    // MARK: - Telemetry

    func testProbeEventCarriesReadinessLatencyAndNativeState() throws {
        let event = WebApplePayProbeCompleted(
            readiness: .notReady,
            durationMs: 480,
            timedOut: false,
            failureReason: nil,
            deviceCanMakePayments: true,
            launchWaitMs: nil,
            servedFromCache: nil,
            cacheWasCorrect: nil
        )

        XCTAssertEqual(event.name, "web_apple_pay_probe_completed")
        XCTAssertEqual(NSDictionary(dictionary: event.properties), NSDictionary(dictionary: [
            "readiness": "notReady",
            "durationMs": 480,
            "timedOut": false,
            "deviceCanMakePayments": true,
            "cacheHit": false,
        ]))
    }

    func testProbeEventSaysWhetherTheCachedAnswerWasStillCorrect() throws {
        let event = WebApplePayProbeCompleted(
            readiness: .notReady,
            durationMs: 480,
            timedOut: false,
            failureReason: nil,
            deviceCanMakePayments: true,
            launchWaitMs: nil,
            servedFromCache: "ready",
            cacheWasCorrect: false
        )

        XCTAssertEqual(NSDictionary(dictionary: event.properties), NSDictionary(dictionary: [
            "readiness": "notReady",
            "durationMs": 480,
            "timedOut": false,
            "deviceCanMakePayments": true,
            "cacheHit": true,
            "servedFromCache": "ready",
            "cacheWasCorrect": false,
        ]))
    }

    func testCacheCorrectnessIsUnverifiedWhenTheProbeMeasuredNothing() throws {
        XCTAssertNil(WebApplePayAvailability.cacheCorrectness(of: .ready, against: .unknown(.timedOut)))
        XCTAssertNil(WebApplePayAvailability.cacheCorrectness(of: nil, against: .ready))
        XCTAssertEqual(WebApplePayAvailability.cacheCorrectness(of: .ready, against: .ready), true)
        XCTAssertEqual(WebApplePayAvailability.cacheCorrectness(of: .ready, against: .notReady), false)
    }

    func testProbeEventCarriesTheFailureReasonWhenItHasOne() throws {
        let event = WebApplePayProbeCompleted(
            readiness: .unknown(.timedOut),
            durationMs: 2_000,
            timedOut: true,
            failureReason: "timeout",
            deviceCanMakePayments: true,
            launchWaitMs: nil,
            servedFromCache: nil,
            cacheWasCorrect: nil
        )

        XCTAssertEqual(NSDictionary(dictionary: event.properties), NSDictionary(dictionary: [
            "readiness": "unknown:timedOut",
            "durationMs": 2_000,
            "timedOut": true,
            "deviceCanMakePayments": true,
            "cacheHit": false,
            "failureReason": "timeout",
        ]))
    }

    func testProbeEventCarriesHowLongTheLaunchWasHeld() throws {
        let event = WebApplePayProbeCompleted(
            readiness: .ready,
            durationMs: 3_400,
            timedOut: false,
            failureReason: nil,
            deviceCanMakePayments: true,
            launchWaitMs: 2_003,
            servedFromCache: nil,
            cacheWasCorrect: nil
        )

        XCTAssertEqual(NSDictionary(dictionary: event.properties), NSDictionary(dictionary: [
            "readiness": "ready",
            "durationMs": 3_400,
            "timedOut": false,
            "deviceCanMakePayments": true,
            "cacheHit": false,
            "launchWaitMs": 2_003,
        ]))
    }

    func testALaunchThatWaitsRecordsHowLongItWasHeld() async throws {
        let availability = makeAvailability()

        await availability.awaitMeasurement(upTo: 0.1)

        let heldMs = try XCTUnwrap(availability.launchWaitMsForTesting())
        XCTAssertGreaterThanOrEqual(heldMs, 90)
        XCTAssertLessThan(heldMs, 2_000)
    }

    func testALaunchThatDoesNotWaitRecordsNoHeldTime() throws {
        let availability = makeAvailability()

        availability.apply(makeOutcome(readiness: .ready))

        XCTAssertNil(availability.launchWaitMsForTesting())
    }

    // MARK: - Helpers

    private enum WebProductProcessor {
        case paddle
        case stripe
    }

    @MainActor
    private func makeProbe(timeout: TimeInterval = 30) -> WebApplePayProbe {
        return WebApplePayProbe(origin: URL(string: prodOrigin)!, timeout: timeout)
    }

    private func configureWebCheckout(processor: WebProductProcessor?) {
        Helium.shared.markInitializedForTesting()
        Helium.config.enableExternalWebCheckout(
            redirectURL: "myapp://checkout/return",
            paymentProcessors: .all
        )
        Helium.config.allowWebCheckoutWithoutUserId = true
        injectConfig(makeWebCheckoutConfig(processor: processor))
    }

    private func webTriggerResult(
        processor: WebProductProcessor?,
        readiness: WebApplePayReadiness
    ) -> PaywallViewResult {
        configureWebCheckout(processor: processor)
        WebApplePayAvailability.shared.setReadinessForTesting(readiness)

        return HeliumPaywallPresenter.shared.upsellViewResultFor(
            trigger: "web_trigger",
            presentationContext: PaywallPresentationContext.empty
        )
    }

    private func makeAvailability(defaults: UserDefaults? = nil) -> WebApplePayAvailability {
        let defaults = defaults ?? (try? makeIsolatedDefaults())
        guard let defaults else { return WebApplePayAvailability() }
        return WebApplePayAvailability(storage: HeliumStorage(defaults: defaults))
    }

    private func makeIsolatedDefaults() throws -> UserDefaults {
        let suite = "com.tryhelium.tests.\(name).\(UUID().uuidString)"
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private func makeOutcome(
        readiness: WebApplePayReadiness,
        timedOut: Bool = false
    ) -> WebApplePayProbe.Outcome {
        WebApplePayProbe.Outcome(
            readiness: readiness,
            durationMs: 120,
            timedOut: timedOut,
            failureReason: timedOut ? "timeout" : nil
        )
    }

    private func makeWebCheckoutConfig(processor: WebProductProcessor?) -> HeliumFetchedConfig {
        var paywallInfo = makeTestPaywallInfo(trigger: "web_trigger")
        switch processor {
        case .paddle:
            paywallInfo.productsOfferedPaddle = ["paddle_product:pri_1"]
        case .stripe:
            paywallInfo.productsOfferedStripe = ["stripe_product:price_1"]
        case nil:
            break
        }
        return makeTestConfig(triggers: ["web_trigger": paywallInfo])
    }
}
