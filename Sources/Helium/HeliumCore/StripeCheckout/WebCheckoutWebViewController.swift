import UIKit
import WebKit

/// Hosts the checkout URL in a `WKWebView` the app owns.
///
/// Unlike the Safari styles, the redirect never leaves the app: a custom scheme cannot load
/// here, so it is caught during navigation and handed to `Helium.handleURL` — the same entry
/// point the host app forwards to — keeping every browser style on one completion path.
@MainActor
final class WebCheckoutWebViewController: WebCheckoutBrowserViewController, WKNavigationDelegate, WKUIDelegate {

    private let url: URL
    private let webView = WKWebView(frame: .zero)
    private let activityIndicator = UIActivityIndicatorView(style: .medium)
    private var hasRenderedSomething = false

    /// A load that beats this shows no spinner at all, rather than one that appears and
    /// vanishes too fast to mean anything.
    private static let spinnerDelay: TimeInterval = 0.25

    init(url: URL, paywallSessionId: String, onDismiss: @escaping @MainActor (WebCheckoutBrowserDismissal) -> Void) {
        self.url = url
        super.init(paywallSessionId: paywallSessionId, onDismiss: onDismiss)
        // Unlike `.fullScreen`, leaves the paywall in the window, so a `HeliumPaywall` under
        // checkout does not read as closed.
        modalPresentationStyle = .overFullScreen
        modalPresentationCapturesStatusBarAppearance = true
    }

    /// No chrome of our own: the page fills the screen exactly as the paywall beneath it
    /// does, and owns its own way out — closing is a cancel redirect like any other.
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.alpha = 0
        webView.accessibilityElementsHidden = true
        if let background = loadingCover.backgroundColor {
            webView.isOpaque = false
            webView.backgroundColor = background
            webView.scrollView.backgroundColor = background
        }
        // Edge to edge, as the paywall renders: the page handles its own safe areas.
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.contentInset = .zero

        activityIndicator.hidesWhenStopped = true
        if let spinnerColor = loadingCover.spinnerColor {
            activityIndicator.color = spinnerColor
        }

        for subview in [webView, activityIndicator] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }

        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            activityIndicator.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            activityIndicator.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])

        webView.load(URLRequest(url: url))
        showSpinnerIfStillLoading()
    }

    private func showSpinnerIfStillLoading() {
        if case .disabled = loadingCover { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.spinnerDelay * 1_000_000_000))
            guard let self, !hasRenderedSomething else { return }
            if case .color(let color) = loadingCover {
                view.backgroundColor = color
            }
            activityIndicator.startAnimating()
        }
    }

    // MARK: - WKNavigationDelegate

    /// Only Helium's own redirect is intercepted. Anything else a checkout navigates to is
    /// its own business, and blocking it would strand the purchase.
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        guard let requested = navigationAction.request.url,
              WebCheckoutRedirect.classify(requested) != nil else {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        Helium.shared.routeCheckoutReturnURL(requested)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !hasRenderedSomething else { return }
        hasRenderedSomething = true
        activityIndicator.stopAnimating()
        webView.accessibilityElementsHidden = false
        webView.alpha = 1
        view.backgroundColor = .clear
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleNavigationFailure(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleNavigationFailure(error)
    }

    private func handleNavigationFailure(_ error: Error) {
        let error = error as NSError
        guard error.domain != NSURLErrorDomain || error.code != NSURLErrorCancelled else { return }
        activityIndicator.stopAnimating()
        closeIfNothingEverRendered()
    }

    /// Without chrome the page is the only way out, so a first load that never renders would
    /// leave the user stuck behind a blank screen with nothing to tap. Closing returns them
    /// to the paywall, where they would have been had checkout never opened.
    ///
    /// Only the first load counts: a later navigation failing is the checkout's own problem
    /// to show, and tearing the whole flow down mid-purchase would be worse.
    private func closeIfNothingEverRendered() {
        guard !hasRenderedSomething else { return }
        HeliumLogger.log(.debug, category: .entitlements, "In-app web view checkout failed to load — closing")
        dismissAfterFailingToLoad()
    }

    // MARK: - WKUIDelegate

    /// Checkout is Apple Pay only and opens no popups, so nothing reaches this today. It
    /// exists because a `WKWebView` drops `target="_blank"` and `window.open` when it is
    /// absent, with no error of any kind — the tap simply does nothing, which is close to
    /// undiagnosable if the page ever gains a payment method that needs one.
    ///
    /// The original request is loaded rather than one rebuilt from its URL, which would
    /// lose the method and body a form post carries.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
        }
        return nil
    }
}
