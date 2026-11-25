import XCTest
@testable import Helium

/// Records which purchase overload was invoked and with what arguments.
private final class RecordingPurchaseDelegate: HeliumPaywallDelegate {
    enum Call {
        case plain(productId: String)
        case promo(productId: String, promoOfferId: String)
    }

    var calls: [Call] = []

    func makePurchase(productId: String) async -> HeliumPaywallTransactionStatus {
        calls.append(.plain(productId: productId))
        return .purchased
    }

    func makePurchase(productId: String, promoOfferId: String) async -> HeliumPaywallTransactionStatus {
        calls.append(.promo(productId: productId, promoOfferId: promoOfferId))
        return .purchased
    }
}

final class PromoPurchaseRoutingTests: HeliumTestCase {

    private var recordingDelegate: RecordingPurchaseDelegate!

    override func setUp() {
        super.setUp()
        recordingDelegate = RecordingPurchaseDelegate()
        Helium.config.purchaseDelegate = recordingDelegate
    }

    private func makeSession() -> PaywallSession {
        makeTestSession(trigger: "test_trigger")
    }

    @MainActor
    func testPurchaseWithoutAnInjectedSnapshotDoesNotFreezeTraits() async throws {
        let session = makeSession()
        let info = try XCTUnwrap(session.paywallInfoWithBackups)
        let actions = HeliumActionsDelegate(paywallInfo: info, paywallSession: session, trigger: session.trigger)

        let status = await actions.makePurchase()

        guard case .purchased = status else { return XCTFail("Expected the purchase to complete without injected traits") }
        XCTAssertNil(ActivePaywallSessions.traits(sessionId: session.sessionId))
    }

    @MainActor
    func testClosingOrFailingToRenderClearsTheActiveStateWithoutPaddleProducts() async {
        for renderFailed in [false, true] {
            let session = makeSession()
            defer { ActivePaywallSessions.remove(sessionId: session.sessionId) }
            let opened = expectation(description: "Paywall open delivered")
            let ended = expectation(description: "Terminal paywall event delivered")
            let context = makeTestContext(eventHandlers: PaywallEventHandlers()
                .onOpen { _ in opened.fulfill() }
                .onClose { _ in ended.fulfill() }
                .onOpenFailed { _ in ended.fulfill() })
            HeliumPaywallDelegateWrapper.shared.fireEvent(
                PaywallOpenEvent(triggerName: session.trigger, paywallName: "test_paywall", viewType: .presented, secondTry: false),
                paywallSession: session,
                overridePresentationContext: context,
                sendToAnalytics: false
            )
            await fulfillment(of: [opened], timeout: 1)
            XCTAssertTrue(ActivePaywallSessions.isOpen(sessionId: session.sessionId))
            ActivePaywallSessions.publishTraits(HeliumUserTraits(["cohort": "first"]), sessionId: session.sessionId)

            let terminalEvent: HeliumEvent
            if renderFailed {
                terminalEvent = PaywallOpenFailedEvent(
                    triggerName: session.trigger,
                    paywallName: "test_paywall",
                    error: "WebView failed to load",
                    paywallUnavailableReason: .webviewRenderFail,
                    secondTry: false
                )
            } else {
                terminalEvent = PaywallCloseEvent(triggerName: session.trigger, paywallName: "test_paywall", secondTry: false)
            }
            HeliumPaywallDelegateWrapper.shared.fireEvent(
                terminalEvent,
                paywallSession: session,
                overridePresentationContext: context,
                sendToAnalytics: false
            )
            await fulfillment(of: [ended], timeout: 1)
            XCTAssertFalse(ActivePaywallSessions.isOpen(sessionId: session.sessionId))
            XCTAssertNil(ActivePaywallSessions.traits(sessionId: session.sessionId))
        }
    }

    func testCompositeKeyRoutesToPromoOverload() async {
        _ = await HeliumPaywallDelegateWrapper.shared.handlePurchase(
            productKey: "test_yearly:test_yearly_offer_identifier",
            triggerName: "test_trigger",
            paywallTemplateName: "test_paywall",
            paywallSession: makeSession()
        )

        guard case .promo(let productId, let promoOfferId) = recordingDelegate.calls.first else {
            return XCTFail("expected promo purchase call, got \(String(describing: recordingDelegate.calls.first))")
        }
        XCTAssertEqual(productId, "test_yearly")
        XCTAssertEqual(promoOfferId, "test_yearly_offer_identifier")

        waitForEventDispatch { self.listener.eventsOfType(PurchaseSucceededEvent.self).count == 1 }
        let event = listener.eventsOfType(PurchaseSucceededEvent.self).first
        XCTAssertEqual(event?.productId, "test_yearly")
        XCTAssertEqual(event?.offerIdentifier, "test_yearly_offer_identifier")
    }

    func testBareKeyRoutesToSingleArgPurchase() async {
        _ = await HeliumPaywallDelegateWrapper.shared.handlePurchase(
            productKey: "test_yearly",
            triggerName: "test_trigger",
            paywallTemplateName: "test_paywall",
            paywallSession: makeSession()
        )

        guard case .plain(let productId) = recordingDelegate.calls.first else {
            return XCTFail("expected plain purchase call, got \(String(describing: recordingDelegate.calls.first))")
        }
        XCTAssertEqual(productId, "test_yearly")

        waitForEventDispatch { self.listener.eventsOfType(PurchaseSucceededEvent.self).count == 1 }
        let event = listener.eventsOfType(PurchaseSucceededEvent.self).first
        XCTAssertEqual(event?.productId, "test_yearly")
        XCTAssertNil(event?.offerIdentifier)
    }

    func testStripeCompositeKeyKeepsWebRouting() async {
        // Stripe/Paddle composites must never reach the StoreKit delegate path.
        _ = await HeliumPaywallDelegateWrapper.shared.handlePurchase(
            productKey: "prod_ABC123:price_XYZ789",
            triggerName: "test_trigger",
            paywallTemplateName: "test_paywall",
            paywallSession: makeSession()
        )
        XCTAssertTrue(recordingDelegate.calls.isEmpty)
    }
}
