import SwiftUI
import UIKit
import XCTest
@testable import Helium

final class EventSystemTests: HeliumTestCase {

    @MainActor
    func testOverlappingEmbeddedPaywallsOpenAndCloseIndependently() throws {
        let firstTrigger = "embedded_first"
        let secondTrigger = "embedded_second"
        let config = makeTestConfig(triggers: [
            firstTrigger: makeTestPaywallInfo(trigger: firstTrigger),
            secondTrigger: makeTestPaywallInfo(trigger: secondTrigger),
        ], bundles: [
            firstTrigger: "<html><body>First paywall</body></html>",
            secondTrigger: "<html><body>Second paywall</body></html>",
        ])
        injectConfig(config)

        func makeView(trigger: String) throws -> DynamicBaseTemplateView {
            try DynamicBaseTemplateView(
                paywallSession: makeTestSession(trigger: trigger, paywallInfo: config.triggerToPaywalls[trigger]),
                fallbackReason: nil,
                filePath: HeliumAssetManager.bundleDir.appendingPathComponent("\(trigger).html").path,
                backupFilePath: nil,
                resolvedConfig: JSON(["baseStack": ["componentProps": ["showProgress": true]]])
            )
        }

        let visibility = EmbeddedPaywallVisibility()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        window.rootViewController = UIHostingController(rootView: EmbeddedPaywallPair(
            visibility: visibility,
            first: try makeView(trigger: firstTrigger),
            second: try makeView(trigger: secondTrigger)
        ))
        defer { window.isHidden = true }
        window.makeKeyAndVisible()

        waitForEventDispatch { self.listener.eventsOfType(PaywallOpenEvent.self).count >= 2 }
        let opens = listener.eventsOfType(PaywallOpenEvent.self)
        XCTAssertEqual(opens.map(\.triggerName).sorted(), [firstTrigger, secondTrigger])
        XCTAssertTrue(opens.allSatisfy { $0.viewType == .embedded })
        XCTAssertTrue(listener.eventsOfType(PaywallCloseEvent.self).isEmpty)

        visibility.showFirst = false
        waitForEventDispatch { !self.listener.eventsOfType(PaywallCloseEvent.self).isEmpty }
        XCTAssertEqual(listener.eventsOfType(PaywallCloseEvent.self).map(\.triggerName), [firstTrigger])

        visibility.showSecond = false
        waitForEventDispatch { self.listener.eventsOfType(PaywallCloseEvent.self).count >= 2 }
        XCTAssertEqual(listener.eventsOfType(PaywallCloseEvent.self).map(\.triggerName), [firstTrigger, secondTrigger])
        XCTAssertEqual(listener.eventsOfType(PaywallOpenEvent.self).count, 2)
    }

    func testFireEventReachesAllThreeTargets() {
        let captor = PaywallEventHandlersCaptor()
        let session = makeTestSession(trigger: "test_trigger", eventHandlers: captor.handlers)
        let event = PaywallDismissedEvent(triggerName: "test_trigger", paywallName: "test_paywall", secondTry: false)

        HeliumPaywallDelegateWrapper.shared.fireEvent(event, paywallSession: session)
        waitForEventDispatch { self.listener.eventsOfType(PaywallDismissedEvent.self).count == 1 }

        // 1. Session event handlers (captor)
        XCTAssertEqual(captor.dismissedEvents.count, 1)
        XCTAssertEqual(captor.anyEvents.count, 1)

        // 2. Delegate
        let delegateEvents = mockDelegate.receivedEvents.compactMap { $0 as? PaywallDismissedEvent }
        XCTAssertEqual(delegateEvents.count, 1)

        // 3. Global listener
        let listenerEvents = listener.eventsOfType(PaywallDismissedEvent.self)
        XCTAssertEqual(listenerEvents.count, 1)
    }

    func testMultipleListenersReceiveEvents() {
        let listener2 = CapturingEventListener()
        let listener3 = CapturingEventListener()
        Helium.shared.addHeliumEventListener(listener2)
        Helium.shared.addHeliumEventListener(listener3)
        waitForListenerRegistration(of: listener3, registered: true)

        let event = PaywallOpenEvent(triggerName: "t", paywallName: "p", viewType: .presented, secondTry: false)
        HeliumPaywallDelegateWrapper.shared.fireEvent(event, paywallSession: nil)
        waitForEventDispatch { listener3.eventsOfType(PaywallOpenEvent.self).count == 1 }

        // All 3 listeners (self.listener + listener2 + listener3) should receive
        XCTAssertEqual(listener.eventsOfType(PaywallOpenEvent.self).count, 1)
        XCTAssertEqual(listener2.eventsOfType(PaywallOpenEvent.self).count, 1)
        XCTAssertEqual(listener3.eventsOfType(PaywallOpenEvent.self).count, 1)
    }

    func testWeakListenerDeallocatesAndStopsReceivingEvents() {
        var strongRef: CapturingEventListener? = CapturingEventListener()
        weak var weakRef = strongRef
        Helium.shared.addHeliumEventListener(strongRef!)
        waitForListenerRegistration(of: strongRef!, registered: true)

        // Drop the only strong reference — weak storage in HeliumEventListeners should let it deallocate
        strongRef = nil
        XCTAssertNil(weakRef, "Listener should be deallocated after dropping the strong reference")

        // Fire event — deallocated listener should not receive it and should not crash
        let event = PaywallOpenEvent(triggerName: "t", paywallName: "p", viewType: .presented, secondTry: false)
        HeliumPaywallDelegateWrapper.shared.fireEvent(event, paywallSession: nil)
        waitForEventDispatch { self.listener.eventsOfType(PaywallOpenEvent.self).count == 1 }

        // Original listener (self.listener) should still work
        XCTAssertEqual(listener.eventsOfType(PaywallOpenEvent.self).count, 1)
    }

    func testEventNameMatchesExpected() {
        let events: [(HeliumEvent, String)] = [
            (PaywallOpenEvent(triggerName: "t", paywallName: "p", viewType: .presented, secondTry: false), "paywallOpen"),
            (PaywallCloseEvent(triggerName: "t", paywallName: "p", secondTry: false), "paywallClose"),
            (PaywallDismissedEvent(triggerName: "t", paywallName: "p", secondTry: false), "paywallDismissed"),
            (PaywallSkippedEvent(triggerName: "t"), "paywallSkipped"),
            (PurchaseSucceededEvent(productId: "p", triggerName: "t", paywallName: "w", storeKitTransactionId: nil, storeKitOriginalTransactionId: nil, secondTry: false), "purchaseSucceeded"),
            (InitializeCalledEvent(), "initializeCalled"),
        ]

        for (event, expectedName) in events {
            XCTAssertEqual(event.eventName, expectedName, "Event \(type(of: event)) has wrong eventName")
        }
    }
}

private final class EmbeddedPaywallVisibility: ObservableObject {
    @Published var showFirst = true
    @Published var showSecond = true
}

private struct EmbeddedPaywallPair: View {
    @ObservedObject var visibility: EmbeddedPaywallVisibility
    let first: DynamicBaseTemplateView
    let second: DynamicBaseTemplateView

    var body: some View {
        VStack {
            if visibility.showFirst { first }
            if visibility.showSecond { second }
        }
    }
}
