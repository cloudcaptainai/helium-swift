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

    func testReplacingInFlightCheckoutKeepsSpinnerUntilNewPageLoads() async throws {
        let requests = expectation(description: "Both checkout pages are requested")
        requests.expectedFulfillmentCount = 2
        let server = try StalledConfigServer { requests.fulfill() }
        try await server.start()
        defer { server.stop() }

        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/initial"))
        let controller = WebCheckoutWebViewController(url: url, paywallSessionId: "session") { _ in }
        controller.loadViewIfNeeded()

        let webView = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? WKWebView }.first)
        let spinner = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UIActivityIndicatorView }.first)
        for _ in 0..<100 {
            if spinner.isAnimating && server.requestCount == 1 { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(spinner.isAnimating)
        XCTAssertEqual(server.requestCount, 1)

        let destination = url.deletingLastPathComponent().appendingPathComponent("replacement")
        webView.load(URLRequest(url: destination))
        await fulfillment(of: [requests], timeout: 5)
        XCTAssertTrue(spinner.isAnimating, "The interrupted load must not stop the new page's spinner")
        XCTAssertEqual(webView.alpha, 0)
        server.respondToAll(with: Data("{}".utf8))

        for _ in 0..<100 {
            if webView.alpha == 1 { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(webView.url, destination)
        XCTAssertEqual(webView.alpha, 1)
        XCTAssertFalse(spinner.isAnimating)
    }
}
