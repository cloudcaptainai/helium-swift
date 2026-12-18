import XCTest
import WebKit
@testable import Helium

@MainActor
final class WebCheckoutWebViewControllerTests: XCTestCase {
    func testPaywallStaysVisibleUntilCheckoutLoads() async throws {
        let url = try XCTUnwrap(URL(string: "data:text/html,%3Cmain%3ECheckout%3C/main%3E"))
        let controller = WebCheckoutWebViewController(url: url, paywallSessionId: "session") { _ in }
        controller.loadViewIfNeeded()

        let webView = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? WKWebView }.first)
        XCTAssertEqual(controller.view.backgroundColor, .clear)
        XCTAssertEqual(webView.alpha, 0)
        XCTAssertTrue(webView.accessibilityElementsHidden)

        for _ in 0..<200 {
            if webView.alpha == 1 && !webView.accessibilityElementsHidden {
                return
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("Checkout did not become visible after loading")
    }
}
