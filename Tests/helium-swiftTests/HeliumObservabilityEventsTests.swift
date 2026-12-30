import XCTest
@testable import Helium

/// Locks down the observability wire format for per-event payloads, before the
/// manager attaches identity, scope, and platform enrichment.
///
/// These names and keys must stay aligned with the Android SDK so both platforms
/// land in the same dashboards. Do not change the expectations without also
/// changing Android.
final class HeliumObservabilityEventsTests: XCTestCase {

    override func setUp() {
        super.setUp()
        HeliumObservabilityManager.shared.unitTestTrackObserver = nil
    }

    override func tearDown() {
        HeliumObservabilityManager.shared.unitTestTrackObserver = nil
        super.tearDown()
    }

    // MARK: - Helpers

    /// Payload round-tripped through SegmentJSON + JSONEncoder, i.e. exactly what
    /// goes on the wire.
    private func wireProperties(for event: any HeliumObservabilityEvent) throws -> NSDictionary {
        let json = try SegmentJSON(event.properties)
        let data = try JSONEncoder().encode(json)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary)
    }

    // MARK: - Tags

    func testEveryEventFamilyDeclaresItsTags() {
        let expectations: [(any HeliumObservabilityEvent, [String])] = [
            (PaddlePrefetchStarted(priceIds: []), ["paddle_prefetch", "web_checkout"]),
            (WebCheckoutFlowStarted(provider: "paddle", productKey: "p"), ["web_checkout"]),
            (PaywallLinkOpenAttempted(source: .anchor, openedInApp: false, success: false, scheme: nil, url: nil), ["paywall_runtime"]),
            (WebApplePayProbeCompleted(readiness: .ready, durationMs: 1, timedOut: false, failureReason: nil, deviceCanMakePayments: true, launchWaitMs: nil, servedFromCache: nil, cacheWasCorrect: nil), ["web_checkout"]),
            (PaywallWebProcessTerminated(loadAttempt: "first", wasContentLoaded: false, recovery: .reload, reloadCount: 0), ["anomaly", "paywall_runtime"]),
            (PaywallWebProcessRecovered(reloadCount: 1, msSinceReloadStart: 1), ["paywall_runtime"]),
            (EmbeddedPaywallManualDismissalEnabled(), ["config", "presentation"]),
            (FallbackPaywallsConfigured(generatedAt: nil, organizationID: nil, triggerToPaywallUUID: [:]), ["config", "fallback", "lifecycle"]),
        ]

        for (event, tags) in expectations {
            XCTAssertEqual(event.tags.map(\.rawValue).sorted(), tags, event.name)
        }
    }

    // MARK: - SdkApiCalled

    /// Wire names and tags for every public API event. Shared verbatim with the
    /// Android SDK; a change here needs the same change there.
    func testSdkApiMethodsMatchTheSharedCatalog() {
        let catalog = SdkApiMethod.allCases.map {
            "\($0.wireName) \($0.tags.map(\.rawValue).sorted().joined(separator: ","))"
        }

        XCTAssertEqual(catalog, [
            "sdk_api_initialize_called lifecycle,sdk_api",
            "sdk_api_present_paywall_called presentation,sdk_api",
            "sdk_api_hide_paywall_called presentation,sdk_api",
            "sdk_api_hide_all_paywalls_called presentation,sdk_api",
            "sdk_api_can_show_paywall_for_called presentation,sdk_api",
            "sdk_api_get_paywall_info_called presentation,sdk_api",
            "sdk_api_get_diagnostic_info_called config,identity,sdk_api",
            "sdk_api_copy_diagnostic_prompt_called config,identity,sdk_api",
            "sdk_api_upsell_view_for_trigger_called deprecated_api,presentation,sdk_api",
            "sdk_api_reset_helium_called lifecycle,sdk_api",
            "sdk_api_add_helium_event_listener_called lifecycle,sdk_api",
            "sdk_api_remove_helium_event_listener_called lifecycle,sdk_api",
            "sdk_api_remove_all_helium_event_listeners_called lifecycle,sdk_api",
            "sdk_api_handle_deep_link_called deprecated_api,presentation,sdk_api",
            "sdk_api_handle_url_called sdk_api,web_checkout",
            "sdk_api_create_stripe_portal_session_called deprecated_api,sdk_api,web_checkout",
            "sdk_api_create_paddle_portal_session_called deprecated_api,sdk_api,web_checkout",
            "sdk_api_get_stripe_customer_id_called sdk_api,web_checkout",
            "sdk_api_get_paddle_customer_id_called sdk_api,web_checkout",
            "sdk_api_reset_stripe_entitlements_called sdk_api,web_checkout",
            "sdk_api_reset_paddle_entitlements_called sdk_api,web_checkout",
            "sdk_api_enable_external_web_checkout_called config,sdk_api,web_checkout",
            "sdk_api_set_custom_restore_failed_strings_called config,sdk_api",
            "sdk_api_disable_restore_failed_dialog_called config,sdk_api",
            "sdk_api_identity_set_user_id_called identity,sdk_api",
            "sdk_api_identity_set_revenue_cat_app_user_id_called identity,sdk_api",
            "sdk_api_identity_set_third_party_analytics_anonymous_id_called identity,sdk_api",
            "sdk_api_identity_set_app_account_token_called identity,sdk_api",
            "sdk_api_identity_set_user_traits_called identity,sdk_api",
            "sdk_api_identity_add_user_traits_called identity,sdk_api",
            "sdk_api_set_wrapper_sdk_info_called config,sdk_api",
        ])
    }

    func testSdkApiCalledCarriesCallContextAlongsideMethodProperties() throws {
        let event = SdkApiCalled(
            method: .hidePaywall,
            apiCallIndex: 7,
            callCountForMethod: 2,
            calledBeforeInitialize: false,
            methodProperties: ["result": true]
        )

        XCTAssertEqual(event.name, "sdk_api_hide_paywall_called")
        XCTAssertEqual(try wireProperties(for: event), NSDictionary(dictionary: [
            "result": true,
            "apiCallIndex": 7,
            "callCountForMethod": 2,
            "calledBeforeInitialize": false,
        ]))
    }

    func testPresentPaywallPropertiesNeverCarryTraitValues() throws {
        let config = PaywallPresentationConfig(customPaywallTraits: HeliumUserTraits(["email": "SENTINEL_VALUE"]))
        let props = presentPaywallObservabilityProperties(
            trigger: "onboarding",
            config: config,
            entryPoint: .presentPaywall,
            deprecatedOverload: false,
            hasEventHandlers: false,
            hasOnEntitled: false,
            hasOnPaywallNotShown: true
        )

        let wire = try XCTUnwrap(String(data: try JSONEncoder().encode(try SegmentJSON(props)), encoding: .utf8))
        XCTAssertFalse(wire.contains("SENTINEL_VALUE"))
        XCTAssertEqual(props["hasCustomPaywallTraits"] as? Bool, true)
        XCTAssertEqual(props["customPaywallTraitCount"] as? Int, 1)
        XCTAssertEqual(props["customPaywallTraitKeys"] as? String, "email")
        XCTAssertEqual(props["entryPoint"] as? String, "present_paywall")
        XCTAssertEqual(props["trigger"] as? String, "onboarding")
    }

    func testUserTraitsPropertiesCarrySortedKeysButNoValues() {
        let props = userTraitsObservabilityProperties(HeliumUserTraits(["plan": "pro", "age": 41]), viaMap: true)

        XCTAssertEqual(props["traitCount"] as? Int, 2)
        XCTAssertEqual(props["traitKeys"] as? String, "age,plan")
        XCTAssertEqual(props["viaMap"] as? Bool, true)
    }

    func testRestoreFailedStringsPropertiesCarryPresenceFlagsOnly() {
        let props = restoreFailedStringsObservabilityProperties(customTitle: "SENTINEL_TITLE", customMessage: nil, customCloseButtonText: "OK")

        XCTAssertFalse(String(describing: props).contains("SENTINEL_TITLE"))
        XCTAssertEqual(props["hasCustomTitle"] as? Bool, true)
        XCTAssertEqual(props["hasCustomMessage"] as? Bool, false)
        XCTAssertEqual(props["hasCustomCloseButtonText"] as? Bool, true)
    }

    func testKeysForObservabilityCapsKeyCountAndKeyLength() {
        let keys = (0..<60).map { String(repeating: "k", count: 70) + "\($0)" }

        let parts = keysForObservability(keys).split(separator: ",")

        XCTAssertEqual(parts.count, 50)
        XCTAssertTrue(parts.allSatisfy { $0.count == 64 })
    }

    // MARK: - PaywallLinkOpenAttempted

    func testPaywallLinkOpenCarriesSourceDestinationSuccessSchemeAndUrl() throws {
        let event = PaywallLinkOpenAttempted(
            source: .navigate,
            openedInApp: true,
            success: true,
            scheme: "https",
            url: "https://tryhelium.com/pricing"
        )

        XCTAssertEqual(event.name, "paywall_link_open_attempted")
        XCTAssertEqual(try wireProperties(for: event), NSDictionary(dictionary: [
            "source": "navigate",
            "openedInApp": true,
            "success": true,
            "scheme": "https",
            "url": "https://tryhelium.com/pricing",
        ]))
    }

    func testPaywallLinkOpenWithoutASchemeOmitsTheOptionalKeys() throws {
        let event = PaywallLinkOpenAttempted(source: .anchor, openedInApp: false, success: false, scheme: nil, url: nil)

        XCTAssertEqual(try wireProperties(for: event), NSDictionary(dictionary: [
            "source": "anchor",
            "openedInApp": false,
            "success": false,
        ]))
    }

    func testUrlForObservabilityCutsQueryAndFragment() throws {
        let url = try XCTUnwrap(URL(string: "https://tryhelium.com/pricing?token=abc123#section"))

        XCTAssertEqual(urlForObservability(url), "https://tryhelium.com/pricing")
    }

    func testUrlForObservabilityDropsCredentials() throws {
        let url = try XCTUnwrap(URL(string: "https://user:secret@tryhelium.com/pricing?token=abc123"))

        XCTAssertEqual(urlForObservability(url), "https://tryhelium.com/pricing")
    }

    // MARK: - enableExternalWebCheckout

    func testWebCheckoutPropertiesCarryRedirectUrlWithoutQueryOrFragment() {
        let props = webCheckoutObservabilityProperties(
            processors: .all,
            redirectURL: "myapp://checkout/return?userId=SENTINEL#frag",
            accepted: true,
            deprecatedOverload: false
        )

        XCTAssertEqual(NSDictionary(dictionary: props), NSDictionary(dictionary: [
            "processors": "paddle,stripe",
            "redirectUrl": "myapp://checkout/return",
            "accepted": true,
            "deprecatedOverload": false,
        ]))
    }

    func testWebCheckoutPropertiesCarryAMalformedRedirectUrl() {
        let props = webCheckoutObservabilityProperties(
            processors: .paddle,
            redirectURL: "myapp/checkout?token=SENTINEL",
            accepted: false,
            deprecatedOverload: true
        )

        XCTAssertEqual(props["redirectUrl"] as? String, "myapp/checkout")
        XCTAssertEqual(props["processors"] as? String, "paddle")
    }

    func testRedirectUrlForObservabilityKeepsSchemeHostAndPathOfAWellFormedUrl() {
        XCTAssertEqual(
            redirectURLForObservability("https://user:secret@example.com/checkout/return?token=SENTINEL#frag"),
            "https://example.com/checkout/return"
        )
    }

    func testRedirectUrlForObservabilityCutsQueryFragmentAndCredentialsFromMalformedInput() {
        XCTAssertEqual(redirectURLForObservability("myapp/checkout?token=SENTINEL"), "myapp/checkout")
        XCTAssertEqual(redirectURLForObservability("not a url#SENTINEL"), "not a url")
        XCTAssertEqual(redirectURLForObservability("://user:SENTINEL@host/path"), "://host/path")
        XCTAssertEqual(redirectURLForObservability(":://@@?#"), ":://")
    }

    func testRedirectUrlForObservabilityKeepsEmptyInputEmptyAndCapsLength() {
        XCTAssertEqual(redirectURLForObservability(""), "")
        XCTAssertEqual(redirectURLForObservability(String(repeating: "a", count: 500)).count, 200)
    }

    func testRedirectUrlForObservabilityHandlesEdgeInputs() {
        XCTAssertEqual(redirectURLForObservability("????"), "")
        XCTAssertEqual(redirectURLForObservability("#"), "")
        XCTAssertEqual(redirectURLForObservability("@"), "")
        XCTAssertEqual(redirectURLForObservability("://"), "://")
        XCTAssertEqual(redirectURLForObservability("🙂🙂?token=SENTINEL"), "🙂🙂")
        XCTAssertEqual(redirectURLForObservability("🙂@🙂/🙂"), "🙂/🙂")
        let combining = String(repeating: "e\u{301}", count: 300)
        XCTAssertEqual(redirectURLForObservability(combining), String(repeating: "e\u{301}", count: 200))
        XCTAssertEqual(redirectURLForObservability(String(repeating: "/", count: 500)).count, 200)
    }

    // MARK: - FallbackPaywallsConfigured

    func testFullyPopulatedBundleCarriesGeneratedAtOrgDefaultUUIDCountAndMap() throws {
        let event = FallbackPaywallsConfigured(
            generatedAt: "2025-10-01T12:00:00Z",
            organizationID: "org-1",
            triggerToPaywallUUID: [
                HeliumFallbackViewManager.defaultFallbackTrigger: "default-uuid",
                "onboarding": "onboarding-uuid",
            ]
        )

        XCTAssertEqual(event.name, "fallback_paywalls_configured")
        XCTAssertEqual(try wireProperties(for: event), NSDictionary(dictionary: [
            "generatedAt": "2025-10-01T12:00:00Z",
            "organizationId": "org-1",
            "defaultPaywallUUID": "default-uuid",
            "triggerCount": 2,
            "triggerPaywallUUIDs": [
                HeliumFallbackViewManager.defaultFallbackTrigger: "default-uuid",
                "onboarding": "onboarding-uuid",
            ],
        ]))
    }

    func testBundleWithoutGeneratedAtOmitsTheKey() throws {
        let event = FallbackPaywallsConfigured(
            generatedAt: nil,
            organizationID: "org-1",
            triggerToPaywallUUID: ["onboarding": "onboarding-uuid"]
        )

        XCTAssertNil(try wireProperties(for: event)["generatedAt"])
    }

    func testBundleWithoutAnOrganizationOmitsTheKey() throws {
        let event = FallbackPaywallsConfigured(
            generatedAt: nil,
            organizationID: nil,
            triggerToPaywallUUID: ["onboarding": "onboarding-uuid"]
        )

        XCTAssertNil(try wireProperties(for: event)["organizationId"])
    }

    func testBundleWithNoDefaultTriggerOmitsTheDefaultPaywallUUID() throws {
        let event = FallbackPaywallsConfigured(
            generatedAt: nil,
            organizationID: nil,
            triggerToPaywallUUID: ["onboarding": "onboarding-uuid"]
        )

        XCTAssertNil(try wireProperties(for: event)["defaultPaywallUUID"])
    }

    func testDefaultTriggerWithoutAPaywallOmitsTheDefaultPaywallUUID() throws {
        let event = FallbackPaywallsConfigured(
            generatedAt: nil,
            organizationID: nil,
            triggerToPaywallUUID: [HeliumFallbackViewManager.defaultFallbackTrigger: nil]
        )

        XCTAssertNil(try wireProperties(for: event)["defaultPaywallUUID"])
    }

    func testTriggerWithNoResolvedPaywallCountsButIsAbsentFromTheMap() throws {
        let event = FallbackPaywallsConfigured(
            generatedAt: nil,
            organizationID: nil,
            triggerToPaywallUUID: ["configured": "configured-uuid", "unconfigured": nil]
        )

        XCTAssertEqual(try wireProperties(for: event), NSDictionary(dictionary: [
            "triggerCount": 2,
            "triggerPaywallUUIDs": ["configured": "configured-uuid"],
        ]))
    }

    func testEmptyBundleReportsZeroTriggersAndAnEmptyMap() throws {
        let event = FallbackPaywallsConfigured(
            generatedAt: nil,
            organizationID: nil,
            triggerToPaywallUUID: [:]
        )

        XCTAssertEqual(try wireProperties(for: event), NSDictionary(dictionary: [
            "triggerCount": 0,
            "triggerPaywallUUIDs": [String: String](),
        ]))
    }

    // MARK: - PaddlePrefetchOutcomeFinalized (CA ramp observability)

    func testOutcomeFinalizedCarriesCaRampFieldsWhenFlagOnAndCaliforniaFlows() throws {
        let event = PaddlePrefetchOutcomeFinalized(
            priceId: "pri_x",
            outcome: .ready,
            errorClass: nil,
            totalDurationMs: 42,
            ipGeoCountry: "US",
            ipGeoRegion: "CA",
            ipGeoPostal: "90210",
            californiaDetected: true,
            caConsentModalEnabled: true,
            consentRequired: "true"
        )

        XCTAssertEqual(event.name, "paddle_prefetch_outcome_finalized")
        XCTAssertEqual(try wireProperties(for: event), NSDictionary(dictionary: [
            "priceId": "pri_x",
            "outcome": "ready",
            "totalDurationMs": 42,
            "ipGeoCountry": "US",
            "ipGeoRegion": "CA",
            "ipGeoPostal": "90210",
            "californiaDetected": true,
            "caConsentModalEnabled": true,
            "consentRequired": "true",
        ]))
    }

    func testOutcomeFinalizedOmitsCaRampFieldsWhenAbsent() throws {
        // No rawBody (bandit-step / failed): the ramp keys drop rather than
        // emitting misleading false/absent values.
        let event = PaddlePrefetchOutcomeFinalized(
            priceId: "pri_x",
            outcome: .failed,
            errorClass: "SomeError",
            totalDurationMs: 7,
            ipGeoCountry: nil,
            ipGeoRegion: nil,
            ipGeoPostal: nil,
            californiaDetected: nil,
            caConsentModalEnabled: nil,
            consentRequired: nil
        )

        XCTAssertEqual(try wireProperties(for: event), NSDictionary(dictionary: [
            "priceId": "pri_x",
            "outcome": "failed",
            "totalDurationMs": 7,
            "errorClass": "SomeError",
        ]))
    }

    func testOutcomeFinalizedRecordsNonUSBlockAndPaddleCountry() throws {
        let event = PaddlePrefetchOutcomeFinalized(
            priceId: "pri_x",
            outcome: .nonUSBlocked,
            errorClass: "PaddleNonUSBuyerBlocked",
            totalDurationMs: 42,
            ipGeoCountry: "MX",
            ipGeoRegion: nil,
            ipGeoPostal: nil,
            californiaDetected: false,
            caConsentModalEnabled: false,
            consentRequired: nil
        )

        XCTAssertEqual(try wireProperties(for: event), NSDictionary(dictionary: [
            "priceId": "pri_x",
            "outcome": "nonUSBlocked",
            "errorClass": "PaddleNonUSBuyerBlocked",
            "totalDurationMs": 42,
            "ipGeoCountry": "MX",
            "californiaDetected": false,
            "caConsentModalEnabled": false,
        ]))
    }

    func testBffCompletedRecordsNonUSBlockedOutcome() throws {
        let event = PaddlePrefetchBffCompleted(
            priceId: "pri_x",
            transactionId: "txn_x",
            endpointCall: EndpointCallTelemetry(durationMs: 12, success: true),
            outcome: .nonUSBlocked
        )

        XCTAssertEqual(try wireProperties(for: event), NSDictionary(dictionary: [
            "durationMs": 12,
            "success": true,
            "priceId": "pri_x",
            "transactionId": "txn_x",
            "outcome": "nonUSBlocked",
        ]))
    }

    func testTrackBffCompletionEmitsNonUSBlockedEventsSynchronously() throws {
        var capturedEvents: [any HeliumObservabilityEvent] = []
        HeliumObservabilityManager.shared.unitTestTrackObserver = { capturedEvents.append($0) }

        let rawBody = try JSONSerialization.data(withJSONObject: [
            "data": ["ip_geo_country_code": " mx "],
        ])
        let startedAt = Date()
        let priceId = "pri_nonus_obs_test"

        PaddleCheckoutPrefetchCoordinator.trackBffCompletion(
            priceId: priceId,
            transactionId: "txn_nonus_obs_test",
            scope: makeTestSession().observabilityScope,
            startedAt: startedAt,
            chainStartedAt: startedAt,
            result: .nonUSBlocked(rawBody: rawBody),
            caConsentModalEnabled: false
        )

        let bffCompletedEvents = capturedEvents
            .compactMap { $0 as? PaddlePrefetchBffCompleted }
            .filter { $0.priceId == priceId }
        let outcomeFinalizedEvents = capturedEvents
            .compactMap { $0 as? PaddlePrefetchOutcomeFinalized }
            .filter { $0.priceId == priceId }

        XCTAssertEqual(bffCompletedEvents.count, 1)
        XCTAssertEqual(outcomeFinalizedEvents.count, 1)
        guard let bffCompleted = bffCompletedEvents.first else {
            XCTFail("Expected one PaddlePrefetchBffCompleted event for the test price")
            return
        }
        guard let outcomeFinalized = outcomeFinalizedEvents.first else {
            XCTFail("Expected one PaddlePrefetchOutcomeFinalized event for the test price")
            return
        }

        XCTAssertEqual(bffCompleted.outcome, .nonUSBlocked)
        XCTAssertEqual(outcomeFinalized.outcome, .nonUSBlocked)
        XCTAssertEqual(outcomeFinalized.errorClass, "PaddleNonUSBuyerBlocked")
        XCTAssertEqual(outcomeFinalized.ipGeoCountry, "MX")
        XCTAssertEqual(outcomeFinalized.californiaDetected, false)
    }

    func testSecondTryPrefetchEventsAreTagged() {
        var events: [any HeliumObservabilityEvent] = []
        HeliumObservabilityManager.shared.unitTestTrackObserver = { events.append($0) }
        let scope = makeTestSession().observabilityScope
        let started = Date()
        PaddleCheckoutPrefetchCoordinator.trackBanditCompletion(
            priceId: "pri_b", discountId: nil, scope: scope, startedAt: started, chainStartedAt: started,
            result: .alreadyEntitled(code: "already_entitled", message: "Already entitled"), isSecondTry: true
        )
        PaddleCheckoutPrefetchCoordinator.trackBffCompletion(
            priceId: "pri_b", transactionId: "txn_b", scope: scope, startedAt: started, chainStartedAt: started,
            result: .success(rawBody: Data()), caConsentModalEnabled: false, isSecondTry: true
        )
        let initial = PaddlePrefetchStarted(priceIds: ["pri_b"], isSecondTry: true)
        XCTAssertEqual(initial.properties["isSecondTry"] as? Bool, true)
        XCTAssertNil(PaddlePrefetchStarted(priceIds: ["pri_a"]).properties["isSecondTry"])
        XCTAssertEqual(events.count, 4)
        for event in events {
            XCTAssertEqual(event.properties["isSecondTry"] as? Bool, true)
            XCTAssertNil(event.properties["surface"])
        }
    }

    // MARK: - Cancellation filtering

    func testIsCancellationErrorMatchesCancellationTypesOnly() {
        XCTAssertTrue(isCancellationError(CancellationError()))
        XCTAssertTrue(isCancellationError(URLError(.cancelled)))
        XCTAssertTrue(isCancellationError(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)))

        XCTAssertFalse(isCancellationError(URLError(.timedOut)))
        XCTAssertFalse(isCancellationError(URLError(.notConnectedToInternet)))
        XCTAssertFalse(isCancellationError(NSError(domain: "com.example.other", code: NSURLErrorCancelled)))
    }

    func testTrackBanditAndBffCompletionSuppressCancellationErrorsButEmitRealNetworkErrors() {
        let lock = NSLock()
        var capturedEvents: [any HeliumObservabilityEvent] = []
        HeliumObservabilityManager.shared.unitTestTrackObserver = { event in
            lock.withLock { capturedEvents.append(event) }
        }

        let scope = makeTestSession().observabilityScope
        let startedAt = Date()

        PaddleCheckoutPrefetchCoordinator.trackBanditCompletion(
            priceId: "pri_cancel_bandit", discountId: nil, scope: scope,
            startedAt: startedAt, chainStartedAt: startedAt,
            result: .failed(URLError(.cancelled))
        )
        PaddleCheckoutPrefetchCoordinator.trackBanditCompletion(
            priceId: "pri_cancel_bandit_task", discountId: nil, scope: scope,
            startedAt: startedAt, chainStartedAt: startedAt,
            result: .failed(CancellationError())
        )
        PaddleCheckoutPrefetchCoordinator.trackBffCompletion(
            priceId: "pri_cancel_bff", transactionId: "txn_cancel", scope: scope,
            startedAt: startedAt, chainStartedAt: startedAt,
            result: .failed(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)),
            caConsentModalEnabled: false
        )
        PaddleCheckoutPrefetchCoordinator.trackBffCompletion(
            priceId: "pri_cancel_bff_task", transactionId: "txn_cancel_task", scope: scope,
            startedAt: startedAt, chainStartedAt: startedAt,
            result: .failed(CancellationError()),
            caConsentModalEnabled: false
        )

        let afterCancelEvents = lock.withLock { capturedEvents }
        XCTAssertTrue(afterCancelEvents.compactMap { $0 as? PaddlePrefetchBanditCompleted }.isEmpty)
        XCTAssertTrue(afterCancelEvents.compactMap { $0 as? PaddlePrefetchBffCompleted }.isEmpty)
        let cancelledFinalized = afterCancelEvents.compactMap { $0 as? PaddlePrefetchOutcomeFinalized }
        XCTAssertEqual(cancelledFinalized.count, 4)
        XCTAssertTrue(cancelledFinalized.allSatisfy { $0.outcome == .cancelled && $0.errorClass == nil })

        PaddleCheckoutPrefetchCoordinator.trackBanditCompletion(
            priceId: "pri_timeout_bandit", discountId: nil, scope: scope,
            startedAt: startedAt, chainStartedAt: startedAt,
            result: .failed(URLError(.timedOut))
        )
        PaddleCheckoutPrefetchCoordinator.trackBffCompletion(
            priceId: "pri_offline_bff", transactionId: "txn_offline", scope: scope,
            startedAt: startedAt, chainStartedAt: startedAt,
            result: .failed(URLError(.notConnectedToInternet)),
            caConsentModalEnabled: false
        )

        let events = lock.withLock { capturedEvents }
        let banditEvents = events.compactMap { $0 as? PaddlePrefetchBanditCompleted }
        let bffEvents = events.compactMap { $0 as? PaddlePrefetchBffCompleted }
        let failedFinalized = events
            .compactMap { $0 as? PaddlePrefetchOutcomeFinalized }
            .filter { $0.outcome == .failed }

        XCTAssertEqual(banditEvents.count, 1)
        XCTAssertEqual(banditEvents.first?.priceId, "pri_timeout_bandit")
        XCTAssertEqual(banditEvents.first?.endpointCall.success, false)

        XCTAssertEqual(bffEvents.count, 1)
        XCTAssertEqual(bffEvents.first?.priceId, "pri_offline_bff")
        XCTAssertEqual(bffEvents.first?.outcome, .failed)

        XCTAssertEqual(failedFinalized.count, 2)
        XCTAssertEqual(Set(failedFinalized.map(\.priceId)), ["pri_timeout_bandit", "pri_offline_bff"])
    }

    @MainActor
    func testWithFlowTelemetryRecordsCancelledOutcomeForCancellationErrors() async {
        let lock = NSLock()
        var capturedEvents: [any HeliumObservabilityEvent] = []
        HeliumObservabilityManager.shared.unitTestTrackObserver = { event in
            lock.withLock { capturedEvents.append(event) }
        }

        let session = makeTestSession()

        do {
            _ = try await PaddleCheckoutManager.shared.withFlowTelemetry(
                productKey: "pro_a:pri_cancel",
                paywallSession: session
            ) {
                throw CancellationError()
            }
            XCTFail("Expected CancellationError to be rethrown")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await PaddleCheckoutManager.shared.withFlowTelemetry(
                productKey: "pro_a:pri_timeout",
                paywallSession: session
            ) {
                throw URLError(.timedOut)
            }
            XCTFail("Expected URLError to be rethrown")
        } catch let err as URLError where err.code == .timedOut {
            // Expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let resolved = lock.withLock { capturedEvents }.compactMap { $0 as? WebCheckoutFlowResolved }
        XCTAssertEqual(resolved.count, 2)

        let cancelledEvent = resolved.first { $0.productKey == "pro_a:pri_cancel" }
        XCTAssertEqual(cancelledEvent?.outcome, .cancelled)
        XCTAssertNil(cancelledEvent?.errorClass)
        XCTAssertNil(cancelledEvent?.errorMessage)

        let errorEvent = resolved.first { $0.productKey == "pro_a:pri_timeout" }
        XCTAssertEqual(errorEvent?.outcome, .error)
        XCTAssertNotNil(errorEvent?.errorClass)
    }
}
