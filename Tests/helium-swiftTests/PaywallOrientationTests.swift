import XCTest
import SwiftUI
import UIKit
@testable import Helium

@MainActor
final class PaywallOrientationTests: XCTestCase {

    private var previousOrientations: UIInterfaceOrientationMask = .portrait

    override func setUp() {
        super.setUp()
        previousOrientations = Helium.config.paywallOrientations
    }

    override func tearDown() {
        Helium.config.paywallOrientations = previousOrientations
        super.tearDown()
    }

    private func makePaywallViewController() -> HeliumViewController {
        let presentationContext = PaywallPresentationContext(
            isPresentPaywall: true,
            config: PaywallPresentationConfig(),
            eventHandlers: nil,
            onEntitled: nil,
            onPaywallNotShown: nil
        )
        let paywallSession = PaywallSession(
            trigger: "orientation_test",
            paywallInfo: nil,
            fallbackType: .notFallback,
            presentationContext: presentationContext
        )
        return HeliumViewController(
            trigger: "orientation_test",
            paywallSession: paywallSession,
            fallbackReason: nil,
            contentView: AnyView(EmptyView()),
            presentationContext: presentationContext
        )
    }

    // MARK: - Setting

    func test_GIVEN_newConfig_THEN_paywallOrientationsIsPortrait() {
        XCTAssertEqual(HeliumConfig().paywallOrientations, .portrait)
    }

    func test_GIVEN_defaultSetting_WHEN_paywallCreated_THEN_requestsPortraitOnly() {
        Helium.config.paywallOrientations = HeliumConfig().paywallOrientations

        XCTAssertEqual(makePaywallViewController().requestedOrientations, .portrait)
    }

    func test_GIVEN_customSetting_WHEN_paywallCreated_THEN_requestsIt() {
        let masks: [UIInterfaceOrientationMask] = [.all, .allButUpsideDown, .landscape, [.portrait, .landscapeRight]]
        for mask in masks {
            Helium.config.paywallOrientations = mask

            XCTAssertEqual(makePaywallViewController().requestedOrientations, mask, "mask rawValue: \(mask.rawValue)")
        }
    }

    /// A paywall already on screen keeps the orientations it was presented with, so changing the
    /// setting never strands it in an orientation it no longer allows.
    func test_GIVEN_paywallCreated_WHEN_settingChanges_THEN_paywallKeepsOriginalOrientations() {
        Helium.config.paywallOrientations = .allButUpsideDown
        let paywall = makePaywallViewController()

        Helium.config.paywallOrientations = .portrait

        XCTAssertEqual(paywall.requestedOrientations, .allButUpsideDown)
        XCTAssertEqual(makePaywallViewController().requestedOrientations, .portrait)
    }

    // MARK: - App's supported orientations

    func test_GIVEN_appSupportsRequestedOrientations_THEN_requestedOrientationsAreUsed() {
        XCTAssertEqual(
            HeliumViewController.supportedOrientations(requested: .portrait, appSupported: .allButUpsideDown),
            .portrait
        )
        XCTAssertEqual(
            HeliumViewController.supportedOrientations(requested: .all, appSupported: .allButUpsideDown),
            .all
        )
        XCTAssertEqual(
            HeliumViewController.supportedOrientations(requested: .landscape, appSupported: [.portrait, .landscapeLeft]),
            .landscape
        )
    }

    /// UIKit terminates the app when a full-screen view controller shares no orientation with it.
    func test_GIVEN_appSupportsNoneOfRequestedOrientations_THEN_appOrientationsAreUsed() {
        XCTAssertEqual(
            HeliumViewController.supportedOrientations(requested: .landscape, appSupported: .portrait),
            .portrait
        )
        XCTAssertEqual(
            HeliumViewController.supportedOrientations(requested: .portrait, appSupported: .landscape),
            .landscape
        )
        XCTAssertEqual(
            HeliumViewController.supportedOrientations(requested: [], appSupported: .allButUpsideDown),
            .allButUpsideDown
        )
    }
}
