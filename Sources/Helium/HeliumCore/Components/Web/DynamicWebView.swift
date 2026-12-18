import SwiftUI
import WebKit

enum FileLoadAttempt {
    case initialLoad
    case secondLoad
    case backupLoad
}

extension Notification.Name {
    static let heliumEmbeddedPaywallRenderFail = Notification.Name("heliumEmbeddedPaywallRenderFail")
    static let heliumWebCheckoutProcessingChanged = Notification.Name("heliumWebCheckoutProcessingChanged")
}

struct DynamicWebView: View {
    let bundleId: String?
    let filePath: String
    let backupBundleId: String?
    let backupFilePath: String?
    let backupPaywallName: String?
    @State private var fileLoadAttempt: FileLoadAttempt = .initialLoad
    
    let triggerName: String?
    let actionConfig: JSON
    let templateConfig: JSON
    var actionsDelegate: ActionsDelegateWrapper
    let backgroundConfig: BackgroundConfig?
    let postLoadBackgroundConfig: BackgroundConfig?
    let darkModeBackgroundConfig: BackgroundConfig?
    let darkModePostLoadBackgroundConfig: BackgroundConfig?
    let showShimmer: Bool
    let shimmerConfig: JSON
    let showProgressView: Bool
    let shouldEnableScroll: Bool
    
    @State private var isContentLoaded = false
    @State private var hasLoadedContent = false
    @State private var contentLoadedAt: Date? = nil
    @State private var jsCrashProbeActive = false
    @State private var terminationReloadCount = 0
    @State private var terminationReloadStartedAt: Date? = nil
    @State private var pendingTerminationRecovery: ProcessTerminationRecovery? = nil
    @State private var loadToken = UUID().uuidString
    @State private var webView: WKWebView? = nil
    @State private var injectedTraits: HeliumUserTraits?
    @State private var showControlPanel = false
    @State private var viewLoadStartTime: Date?
    @State private var processingVisible = false
    @Environment(\.paywallPresentationState) var presentationState: HeliumPaywallPresentationState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.heliumDynamicPaywallTraits) private var dynamicPaywallTraits: HeliumUserTraits?
    
    private var effectiveColorScheme: ColorScheme {
        switch Helium.config.lightDarkModeOverride {
        case .light: return .light
        case .dark: return .dark
        case .system: return colorScheme // fall back to environment
        }
    }
    
    private var paywallSession: PaywallSession? {
        return actionsDelegate.delegate.paywallSession
    }
    
    private var currentPaywallSummary: DiagnosticPaywallSummary? {
        paywallSession.map { session in
            DiagnosticPaywallSummary(
                session: session,
                overridePaywallName: fileLoadAttempt == .backupLoad ? backupPaywallName : nil
            )
        }
    }

    init(filePath: String, backupFilePath: String?, backupPaywallName: String? = nil, json: JSON, actionsDelegate: ActionsDelegateWrapper, triggerName: String?) {
        self.filePath = filePath
        self.backupFilePath = backupFilePath
        self.backupPaywallName = backupPaywallName
        
        bundleId = HeliumAssetManager.shared.getBundleIdFromURL(filePath)
        if let backupFilePath {
            backupBundleId = HeliumAssetManager.shared.getBundleIdFromURL(backupFilePath)
        } else {
            backupBundleId = nil
        }
        
        self.actionsDelegate = actionsDelegate;
        
        self.triggerName = triggerName;
        self.actionConfig = json["actionConfig"].type == .null ? JSON([:]) : json["actionConfig"];
        self.templateConfig = json["templateConfig"].type == .null ? JSON([:]) : json["templateConfig"];
        self.backgroundConfig = json["backgroundConfig"].type == .null ? nil : BackgroundConfig(json: json["backgroundConfig"]);
        self.postLoadBackgroundConfig = json["postLoadBackgroundConfig"].type == .null ? nil : BackgroundConfig(json: json["postLoadBackgroundConfig"]);

        self.darkModeBackgroundConfig = json["darkModeBackgroundConfig"].type == .null ? nil : BackgroundConfig(json: json["darkModeBackgroundConfig"]);
        self.darkModePostLoadBackgroundConfig = json["darkModePostLoadBackgroundConfig"].type == .null ? nil : BackgroundConfig(json: json["darkModePostLoadBackgroundConfig"]);
        self.showShimmer = json["showShimmer"].bool ?? false;
        self.shimmerConfig = json["shimmerConfig"].type == .null ? JSON([:]) : json["shimmerConfig"];
        self.showProgressView = json["showProgress"].bool ?? false;
        
        shouldEnableScroll = json["shouldEnableScroll"].bool ?? true
    }

    private var revealWebContentWhenLoaded: Bool {
        presentationState.heliumViewController?.customWindow != nil
    }

    private var isStagingWebContent: Bool {
        revealWebContentWhenLoaded && !hasLoadedContent
    }

    var body: some View {
       ZStack {
           if revealWebContentWhenLoaded && hasLoadedContent && !isContentLoaded {
               Color(uiColor: .systemBackground)
                   .ignoresSafeArea()
           }

           // Background view - shows either initial background or post-load background when content is loaded
           if isContentLoaded {
               if let postLoadBg = effectiveColorScheme == .dark && darkModePostLoadBackgroundConfig != nil ?
                   darkModePostLoadBackgroundConfig : postLoadBackgroundConfig {
                   // Show post-load background if content is loaded and postLoadBackgroundConfig exists
                   postLoadBg.makeBackgroundView()
                       .ignoresSafeArea()
                       .transition(.opacity)
               }
           } else if (!isStagingWebContent || showShimmer || showProgressView),
                     let bg = effectiveColorScheme == .dark && darkModeBackgroundConfig != nil ?
               darkModeBackgroundConfig : backgroundConfig {
               // Show initial background
               bg.makeBackgroundView()
                   .ignoresSafeArea()
           }
           
           if let webView {
               WebViewRepresentable(
                trigger: triggerName,
                webView: webView,
                showControlPanel: $showControlPanel
               )
               .padding(.horizontal, -1)
               .ignoresSafeArea()
               .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
               .opacity(isStagingWebContent ? 0 : 1)
               .accessibilityHidden(isStagingWebContent)
           }

           if !isContentLoaded && (webView == nil || revealWebContentWhenLoaded) && showShimmer {
               VStack {}
                   .padding()
                   .padding(.top, UIScreen.main.bounds.height * 0.2)
                   .frame(maxWidth: .infinity, maxHeight: .infinity)
                   .shimmer(config: shimmerConfig)
           } else if !isContentLoaded && (webView == nil || revealWebContentWhenLoaded) && showProgressView {
               ProgressView()
                   .ignoresSafeArea()
                   .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
           }

           if processingVisible {
               ZStack {
                   Color.clear
                       .contentShape(Rectangle())
                       .ignoresSafeArea()
                   ProgressView()
                       .progressViewStyle(.circular)
                       .controlSize(.large)
                       .tint(.white)
                       .padding(16)
                       .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 16))
               }
               .transition(.opacity)
               .allowsHitTesting(true)
           }
       }
       .edgesIgnoringSafeArea(.all)
       .sheet(isPresented: $showControlPanel) {
           if #available(iOS 16.0, *) {
               HeliumControlPanelView(
                   hostPresentationContext: paywallSession?.presentationContext,
                   currentPaywall: currentPaywallSummary
               )
                   .presentationDetents([.large])
                   .presentationDragIndicator(.visible)
           } else {
               HeliumControlPanelView(
                   hostPresentationContext: paywallSession?.presentationContext,
                   currentPaywall: currentPaywallSummary
               )
           }
       }
       .onAppear {
           viewLoadStartTime = Date()
           loadWebView()
       }
       .onDisappear {
           webView?.stopLoading()
      }
      .onReceive(NotificationCenter.default.publisher(for: .webViewContentLoaded)) { res in
          if !isContentLoaded && res.object as? WKNavigationDelegate === webView?.navigationDelegate {
              isContentLoaded = true
              hasLoadedContent = true
              contentLoadedAt = Date()
              // The bundle defines heliumUpdateSafeAreaInsets while loading, so earlier pushes from
              // view updates may have been dropped.
              if let webView {
                  PaywallSafeAreaInsets.push(to: webView)
              }
              if let reloadStartedAt = terminationReloadStartedAt {
                  terminationReloadStartedAt = nil
                  HeliumObservabilityManager.shared.track(
                      PaywallWebProcessRecovered(
                          reloadCount: terminationReloadCount,
                          msSinceReloadStart: msSince(reloadStartedAt)
                      ),
                      scope: actionsDelegate.observabilityScope
                  )
              } else if let startTime = viewLoadStartTime {
                  let timeInterval = Date().timeIntervalSince(startTime)
                  let milliseconds = UInt64(timeInterval * 1000)
                  let isFallback = fileLoadAttempt == .backupLoad
                  Task {
                      self.actionsDelegate.logRenderTime(
                        timeTakenMS: milliseconds,
                        isFallback: isFallback
                      )
                  }
              }
              lowPowerModeAutoPlayVideoWorkaround()
          }
      }
      .onReceive(NotificationCenter.default.publisher(for: .webViewContentLoadFail)) { res in
          if !isContentLoaded && res.object as? WKNavigationDelegate === webView?.navigationDelegate {
              webViewLoadFail(reason: "Failed to render paywall.")
          }
      }
      .onReceive(NotificationCenter.default.publisher(for: .webViewJSErrorDetected)) { res in
          guard res.object as? WKNavigationDelegate === webView?.navigationDelegate,
                let info = res.userInfo as? [String: Any],
                info["loadToken"] as? String == loadToken
          else { return }
          handlePaywallJSError(info)
      }
      .onReceive(NotificationCenter.default.publisher(for: .webViewProcessTerminated)) { res in
          guard res.object as? WKWebView === webView else { return }
          terminationReloadCount = WebViewRenderGuard.reloadsToCount(
              reloadsSoFar: terminationReloadCount,
              contentLoadedAt: contentLoadedAt
          )
          let recovery = WebViewRenderGuard.processTerminationRecovery(
              wasContentLoaded: isContentLoaded,
              reloadsSoFar: terminationReloadCount,
              isAppActive: UIApplication.shared.applicationState == .active
          )
          HeliumObservabilityManager.shared.track(
              PaywallWebProcessTerminated(
                  loadAttempt: String(describing: fileLoadAttempt),
                  wasContentLoaded: isContentLoaded,
                  recovery: recovery,
                  reloadCount: terminationReloadCount
              ),
              scope: actionsDelegate.observabilityScope
          )
          if recovery.waitsForActiveApp {
              loadToken = UUID().uuidString
              pendingTerminationRecovery = recovery
          } else {
              performTerminationRecovery(recovery)
          }
      }
      .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
          guard let recovery = pendingTerminationRecovery else { return }
          pendingTerminationRecovery = nil
          performTerminationRecovery(recovery)
      }
      .onReceive(NotificationCenter.default.publisher(for: .heliumWebCheckoutProcessingChanged)) { notification in
          guard let visible = notification.userInfo?["visible"] as? Bool else { return }
          withAnimation(.easeInOut(duration: 0.15)) { processingVisible = visible }
      }
    }

    @MainActor
    private func loadWebView(useBackup: Bool = false) {
        let session = actionsDelegate.delegate.paywallSession
        if webView != nil {
            if let injectedTraits, ActivePaywallSessions.traits(sessionId: session.sessionId) == nil {
                ActivePaywallSessions.publishTraits(injectedTraits, sessionId: session.sessionId)
                PaddleCheckoutPrefetchCoordinator.shared.startPrefetchIfReady(paywallSession: session)
            }
            return
        }
        loadToken = UUID().uuidString
        HeliumLogger.log(.trace, category: .ui, "WebView loading html - \(fileLoadAttempt)")
        
        guard let filePathToLoad = useBackup ? backupFilePath : filePath else {
            webViewLoadFail(reason: "NoBackupFilePath")
            return
        }
        
        // Initialization timing
        _ = Date()
        
        // Context and script injection timing
        do {
            let contextJSON = createHeliumContext(triggerName: triggerName)
            
            _ = Date()
            var mergedContext = contextJSON
            // Reload attempts reuse the first published traits snapshot.
            let traits = ActivePaywallSessions.traits(sessionId: session.sessionId) ?? HeliumUserTraits.forPaywall(
                triggerName: session.trigger,
                presentationTraits: dynamicPaywallTraits ?? session.presentationContext.customPaywallTraits
            )
            mergedContext["customPaywallTraits"] = JSON(try traits.jsonObject())
            mergedContext["screenInfo"]["safeAreaInsets"] = JSON(
                PaywallSafeAreaInsets.jsonObject(PaywallSafeAreaInsets.current(for: webView))
            )
            
            // Get localized prices from HeliumFetchedConfigManager
            // Only fetch prices for products associated with this trigger
            let localizedPrices = HeliumFetchedConfigManager.shared.getLocalizedPriceMapForTrigger(triggerName)
            
            _ = Date()
            let stringSource = """
            (function() {
                // Create properties on window object directly
                Object.defineProperty(window, 'heliumContext', {
                    value: \(mergedContext.rawString() ?? "{}"),
                    writable: false,
                    enumerable: true,
                    configurable: false
                });
                
                Object.defineProperty(window, 'heliumLocalizedPrices', {
                    value: \(JSON(localizedPrices.mapValues { $0.json }).rawString() ?? "{}"),
                    writable: false,
                    enumerable: true,
                    configurable: false
                });
                
                 Object.defineProperty(window, 'heliumReady', {
                    value: true,
                    writable: false,
                    enumerable: true,
                    configurable: false
                });
            })();
            """
            
            let combinedScript = WKUserScript(
                source: stringSource,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )

            let errorHookScript: WKUserScript?
            if HeliumFetchedConfigManager.shared.isFeatureEnabled(.jsCrashFallback) {
                errorHookScript = WKUserScript(
                    source: WebViewRenderGuard.errorHookScriptSource(loadToken: loadToken),
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: true
                )
            } else {
                errorHookScript = nil
            }

            let preparingToken = loadToken
            Task { @MainActor in
                // WebView creation timing
                _ = Date()
                let preparedWebView = await WebViewManager.shared.prepareForShowing(
                    filePath: filePathToLoad,
                    shouldEnableScroll: shouldEnableScroll,
                    delegateWrapper: actionsDelegate,
                    heliumViewController: presentationState.heliumViewController
                )
                // A newer load attempt superseded this one during preparation. Release this
                // task's holder unless the newer attempt received the same pooled instance.
                guard preparingToken == loadToken else {
                    if let preparedWebView, preparedWebView !== webView {
                        WebViewManager.shared.releaseHolderIfUnused(for: preparedWebView)
                    }
                    return
                }
                guard let preparedWebView else {
                    HeliumLogger.log(.error, category: .ui, "Failed to retrieve preparedWebView!")
                    webViewLoadFail(reason: "NoPreparedWebView") // logically this should never be possible
                    return
                }
                
                _ = Date()
                preparedWebView.configuration.userContentController.removeAllUserScripts()
                preparedWebView.configuration.userContentController.addUserScript(combinedScript)
                injectedTraits = traits
                ActivePaywallSessions.publishTraits(traits, sessionId: session.sessionId)
                PaddleCheckoutPrefetchCoordinator.shared.startPrefetchIfReady(paywallSession: session)
                if let errorHookScript {
                    preparedWebView.configuration.userContentController.addUserScript(errorHookScript)
                }
                
                // File loading timing
                _ = Date()
                
                do {
                    var htmlStringIfNeeded: String? = nil
                    if !useBackup, let bundleId {
                        htmlStringIfNeeded = HeliumFetchedConfigManager.shared.fetchedConfig?.bundles?[bundleId]
                        if htmlStringIfNeeded == nil && backupFilePath == nil {
                            // This can happen if bundleId is actually for a fallback bundle
                            htmlStringIfNeeded = HeliumFallbackViewManager.shared.getConfig()?.bundles?[bundleId]
                        }
                    } else if useBackup, let backupBundleId {
                        htmlStringIfNeeded = HeliumFallbackViewManager.shared.getConfig()?.bundles?[backupBundleId]
                    }
                    
                    try WebViewManager.shared.loadFilePath(
                        filePathToLoad,
                        toWebView: preparedWebView,
                        htmlStringIfNeeded: htmlStringIfNeeded
                    )
                    webView = preparedWebView
                } catch {
                    webViewLoadFail(reason: "WebViewLoadFail")
                }
            }
            Task {
                try? await Task.sleep(nanoseconds: 100_000_000) // 0.1 seconds
                // try here to try and make autoplay more smooth
                lowPowerModeAutoPlayVideoWorkaround(multipleAttempts: false)
            }
        } catch {
            webViewLoadFail(reason: "WebViewContextError")
        }
    }
    
    private func handlePaywallJSError(_ info: [String: Any]) {
        // Captured now so a late outcome (an abandoned probe) still describes the
        // attempt the error was reported against, not whatever the ladder advanced to.
        let reportedAttempt = fileLoadAttempt
        let trackOutcome = { (outcome: PaywallJSErrorOutcome) in
            HeliumObservabilityManager.shared.track(
                PaywallJSErrorDetected(
                    source: info["source"] as? String ?? "unknown",
                    errorMessage: info["message"] as? String,
                    errorStack: info["stack"] as? String,
                    loadAttempt: String(describing: reportedAttempt),
                    outcome: outcome,
                    msSinceLoadStart: viewLoadStartTime.map { msSince($0) }
                ),
                scope: actionsDelegate.observabilityScope
            )
        }

        guard !jsCrashProbeActive,
              WebViewRenderGuard.isWithinFatalWindow(
                  isContentLoaded: isContentLoaded,
                  contentLoadedAt: contentLoadedAt
              )
        else {
            trackOutcome(.benign)
            return
        }

        jsCrashProbeActive = true
        let probedToken = loadToken
        Task { @MainActor in
            // Give a partially-broken page time to paint before judging it blank.
            // A nil probe means the load attempt changed underneath us: the flag now
            // belongs to the newer attempt (which resets it), so leave it alone.
            guard let first = await probeResult(afterSeconds: 0.3, token: probedToken) else {
                trackOutcome(.abandoned)
                return
            }
            guard first == "blank" else {
                trackOutcome(first == "content" ? .benign : .probeInconclusive)
                jsCrashProbeActive = false
                return
            }
            guard let second = await probeResult(
                afterSeconds: WebViewRenderGuard.blankConfirmationDelay,
                token: probedToken
            ) else {
                trackOutcome(.abandoned)
                return
            }
            guard second == "blank" else {
                trackOutcome(second == "content" ? .benign : .probeInconclusive)
                jsCrashProbeActive = false
                return
            }
            // The fatal window gates entry only. Rechecking it here would strand a
            // confirmed-blank screen — there is no visible paywall left to protect.
            trackOutcome(.fatalBlankScreen)
            webViewLoadFail(reason: "JsRuntimeError", kind: .jsCrash)
        }
    }

    /// nil means the load attempt changed while waiting — the result is meaningless.
    @MainActor
    private func probeResult(afterSeconds delay: TimeInterval, token: String) async -> String? {
        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        guard token == loadToken, let webView else { return nil }
        let result = try? await webView.evaluateJavaScript(WebViewRenderGuard.blankScreenProbeSource)
        guard token == loadToken else { return nil }
        return result as? String ?? "probe-failed"
    }

    private func webViewLoadFail(reason: String, kind: WebViewFailKind = .navigation) {
        HeliumLogger.log(.debug, category: .ui, "WebView failed to load - \(reason)")
        // A failed termination reload must not mark the ladder's next load as a recovery.
        // Only a failure clears it: the reload itself also starts a new load attempt.
        terminationReloadStartedAt = nil
        if let next = WebViewRenderGuard.nextLoadAttempt(
            after: fileLoadAttempt,
            kind: kind,
            hasBackup: backupFilePath != nil
        ) {
            advanceFileLoadAttempt(to: next, useBackup: next == .backupLoad)
            return
        }
        let trigger = triggerName ?? ""
        let paywallName = HeliumFetchedConfigManager.shared.getPaywallInfoForTrigger(trigger)?.paywallTemplateName ?? HeliumFallbackViewManager.shared.getFallbackInfo(trigger: trigger)?.paywallTemplateName ?? "unknown"
        let openFailEvent = PaywallOpenFailedEvent(
            triggerName: trigger,
            paywallName: paywallName,
            error: "WebView failed to load - \(reason)",
            paywallUnavailableReason: .webviewRenderFail,
            secondTry: paywallSession?.isSecondTry ?? false
        )
        if presentationState.viewType == .presented {
            let didHide = HeliumPaywallPresenter.shared.hideUpsell {
                HeliumPaywallDelegateWrapper.shared.fireEvent(openFailEvent, paywallSession: paywallSession)
            }
            if !didHide {
                HeliumPaywallDelegateWrapper.shared.fireEvent(openFailEvent, paywallSession: paywallSession)
            }
        } else {
            HeliumPaywallDelegateWrapper.shared.fireEvent(openFailEvent, paywallSession: paywallSession)
            // Notify embedded SwiftUI views so they can update their state
            if let sessionId = paywallSession?.sessionId {
                NotificationCenter.default.post(
                    name: .heliumEmbeddedPaywallRenderFail,
                    object: nil,
                    userInfo: ["sessionId": sessionId]
                )
            }
        }
    }
    
    private func performTerminationRecovery(_ recovery: ProcessTerminationRecovery) {
        switch recovery {
        case .reload, .reloadWhenActive:
            reloadAfterProcessTermination()
        case .advanceLadder, .advanceLadderWhenActive:
            webViewLoadFail(reason: "WebContentProcessTerminated", kind: .processTerminated)
        }
    }

    private func reloadAfterProcessTermination() {
        terminationReloadCount += 1
        terminationReloadStartedAt = Date()
        advanceFileLoadAttempt(to: fileLoadAttempt, useBackup: fileLoadAttempt == .backupLoad)
    }

    private func advanceFileLoadAttempt(to attempt: FileLoadAttempt, useBackup: Bool) {
        Task { @MainActor in
            pendingTerminationRecovery = nil
            fileLoadAttempt = attempt
            webView = nil
            jsCrashProbeActive = false
            isContentLoaded = false
            contentLoadedAt = nil
            // give time for SwiftUI to update otherwise any existing webview display might remain
            await Task.yield()
            loadWebView(useBackup: useBackup)
        }
    }
    
    private func lowPowerModeAutoPlayVideoWorkaround(multipleAttempts: Bool = true) {
        // Video autoplayback is disabled if in Low Power Mode. This is a workaroudn to
        // force explicit auto-play. Note that using img element instead of video in the
        // html also seems to work in limited testing but feels hacky.
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            Task {
//                // Can extra delay here if needed but in testing doesn't seem needed
//                try? await Task.sleep(nanoseconds: 300_000_000) // 0.3 seconds
                
                // First attempt to play the video
                let firstAttemptResult = await forceVideoPlay()
                
                if !multipleAttempts {
                    return
                }
                
                // If first attempt failed or couldn't find video, try one more time
                if !firstAttemptResult {
                    try? await Task.sleep(nanoseconds: 500_000_000) // 0.5 seconds
                    
                    // Second attempt
                    let _ = await forceVideoPlay()
                }
            }
        }
    }
    private func forceVideoPlay() async -> Bool {
        guard let webView else {
            return false
        }
        let result = try? await webView.evaluateJavaScript("""
            (function() {
                const video = document.querySelector('video');
                if (video) {
                    video.play().catch(e => console.log('First play attempt failed:', e));
                    return true;
                }
                return false;
            })();
        """) as? Bool
        return result == true
    }
    
}

fileprivate struct WebViewRepresentable: UIViewRepresentable {
    let trigger: String?
    let webView: WKWebView
    @Binding var showControlPanel: Bool
    
    func makeCoordinator() -> Coordinator {
        Coordinator(trigger: trigger, showControlPanel: $showControlPanel)
    }
    
    func makeUIView(context: Context) -> WKWebView {
        webView.translatesAutoresizingMaskIntoConstraints = false

        // Remove stale recognizer from a previous presentation (webviews are pooled)
        if let old = context.coordinator.tripleTapRecognizer {
            webView.removeGestureRecognizer(old)
            context.coordinator.tripleTapRecognizer = nil
        }

        if HeliumControlPanelService.shared.allowPaywallControlPanel {
            let tripleTap = FastTripleTapGestureRecognizer(
                target: context.coordinator,
                action: #selector(Coordinator.handleTripleTap)
            )
            tripleTap.delegate = context.coordinator
            webView.addGestureRecognizer(tripleTap)
            context.coordinator.tripleTapRecognizer = tripleTap
        }

        return webView
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        if let recognizer = coordinator.tripleTapRecognizer {
            webView.removeGestureRecognizer(recognizer)
            coordinator.tripleTapRecognizer = nil
        }
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        // Ensure constraints are set properly
        if let superview = webView.superview {
            NSLayoutConstraint.activate([
                webView.leadingAnchor.constraint(equalTo: superview.leadingAnchor, constant: -1),
                webView.trailingAnchor.constraint(equalTo: superview.trailingAnchor, constant: 1),
                webView.topAnchor.constraint(equalTo: superview.topAnchor),
                webView.bottomAnchor.constraint(equalTo: superview.bottomAnchor)
            ])
        }
        
        PaywallSafeAreaInsets.push(to: webView)
    }

    class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let trigger: String?
        @Binding var showControlPanel: Bool
        var tripleTapRecognizer: UIGestureRecognizer?

        init(trigger: String?, showControlPanel: Binding<Bool>) {
            self.trigger = trigger
            _showControlPanel = showControlPanel
        }

        @objc func handleTripleTap() {
            guard HeliumControlPanelService.shared.allowPaywallControlPanel else { return }
            if HeliumFetchedConfigManager.isPreviewTrigger(trigger) {
                // Step back one layer instead of stacking another panel: the main preview returns
                // to the control panel, a second try preview returns to the main preview.
                HeliumPaywallPresenter.shared.hideUpsell()
                return
            }
            showControlPanel = true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            return true
        }
    }
}

/**
 Preload as much as possible for smoother rendering/display. Note that simply creating any WKWebView creates notable initialization performance improvements for future WKWebViews, but doing more here including setting up WKWebViewConfiguration, basic scripts, etc.
 */
@MainActor
class WebViewManager {
    
    static let shared: WebViewManager = WebViewManager()
    
    private var preloadWebViewHolder: PaywallWebViewHolder? = nil
    private(set) var preparedWebViewHolders: [PaywallWebViewHolder] = []
    
    func preCreateFirstWebView() async {
        // Just use this one for preloading purposes
        preloadWebViewHolder = await createWebViewHolder(filePath: nil)
        // Speed things up slightly by having first one ready for use
        let initialWebViewHolder = await createWebViewHolder(filePath: nil)
        preparedWebViewHolders.append(initialWebViewHolder)
    }
    
    fileprivate func createWebViewHolder(filePath: String? = nil) async -> PaywallWebViewHolder {
        let messageHandler = WebViewMessageHandler()
        
        let config = WKWebViewConfiguration()
        // allow video autoplay
        config.allowsInlineMediaPlayback = true
        // for all media types (regardless of whether video has audio)
        config.mediaTypesRequiringUserActionForPlayback = []
        let contentController = WKUserContentController()
        
        // Message handler setup timing
        _ = Date()
        contentController.addScriptMessageHandler(
            messageHandler,
            contentWorld: .page,
            name: "paywallHandler"
        )
        contentController.addScriptMessageHandler(
            messageHandler,
            contentWorld: .page,
            name: "logging"
        )
        
        config.userContentController = contentController
        config.websiteDataStore = WKWebsiteDataStore.default()
        
        let webView = PaywallWebView(frame: .zero, configuration: config)
        
        return PaywallWebViewHolder(
            filePath: filePath, webView: webView, msgHandler: messageHandler
        )
    }
    
    /// Returns a `WKWebView` for presentation. WebViews are pooled and reused across presentations,
    /// so any state installed on the webview, its configuration, userContentController, scrollView,
    /// or gesture recognizers persists until explicitly reset. When adding new per-presentation state:
    ///   1. Reset it here (or in `createWebViewHolder` if it's truly one-time setup).
    ///   2. Verify it doesn't accumulate on the reused instance (see `removeAllUserScripts()` in
    ///      `DynamicWebView.loadWebView` for the canonical example).
    fileprivate func prepareForShowing(
        filePath: String,
        shouldEnableScroll: Bool,
        delegateWrapper: ActionsDelegateWrapper,
        heliumViewController: HeliumViewController?
    ) async -> WKWebView? {
        var webViewHolder = preparedWebViewHolders.first { $0.filePath == filePath && !$0.isInUse }
        if webViewHolder == nil {
            webViewHolder = preparedWebViewHolders.first { $0.filePath == nil } // see if there's one available
            if let webViewHolder {
                webViewHolder.filePath = filePath
            } else {
                let newWebViewHolder = await createWebViewHolder(filePath: filePath)
                preparedWebViewHolders.append(newWebViewHolder)
                webViewHolder = newWebViewHolder
            }
        }
        guard let webViewHolder else { return nil }
        webViewHolder.heliumViewController = heliumViewController
        webViewHolder.messageHandler.setActionsDelegate(delegateWrapper: delegateWrapper)
        
        let webView = webViewHolder.preparedWebView
        
        webView.navigationDelegate = webViewHolder.messageHandler
        webView.contentMode = .scaleToFill
        webView.backgroundColor = .clear
        webView.isOpaque = false
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isOpaque = false
        
        webView.overrideUserInterfaceStyle = Helium.config.lightDarkModeOverride.userInterfaceStyle
        
        webView.scrollView.isScrollEnabled = shouldEnableScroll
        webView.scrollView.bounces = shouldEnableScroll
        webView.scrollView.bouncesZoom = false
        webView.scrollView.minimumZoomScale = 1.0
        webView.scrollView.maximumZoomScale = 1.0
        webView.scrollView.isDirectionalLockEnabled = true
        webView.scrollView.scrollsToTop = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.contentInset = .zero
        webView.scrollView.scrollIndicatorInsets = .zero
        webView.scrollView.showsVerticalScrollIndicator = false
        webView.scrollView.showsHorizontalScrollIndicator = false
        
        return webView
    }
    
    /// Frees a holder claimed by a load attempt that was abandoned before presenting,
    /// so the pooled webview can be handed out again.
    fileprivate func releaseHolderIfUnused(for webView: WKWebView) {
        preparedWebViewHolders.first { $0.preparedWebView === webView }?.heliumViewController = nil
    }

    func preLoad(filePath: String) async {
        let startTime = Date()
        
        preloadFilePath(filePath)
        HeliumLogger.log(.trace, category: .ui, "WebViewManager preload in ms \(Date().timeIntervalSince(startTime) * 1000)")
    }
    
    fileprivate func preloadFilePath(_ filePath: String) {
        guard let webView = preloadWebViewHolder?.preparedWebView else {
            return
        }
        try? loadFilePath(filePath, toWebView: webView)
    }
    
    fileprivate func loadFilePath(_ filePath: String, toWebView: WKWebView, htmlStringIfNeeded: String? = nil) throws {
        let fileURL = URL(fileURLWithPath: filePath)
        let baseDirectory = HeliumAssetManager.bundleDir
        
        if FileManager.default.fileExists(atPath: filePath) {
            toWebView.loadFileURL(fileURL, allowingReadAccessTo: baseDirectory)
        } else if let htmlStringIfNeeded {
            toWebView.loadHTMLString(htmlStringIfNeeded, baseURL: nil)
        } else {
            throw WebViewError.bundleNotFound
        }
    }
    
}

class PaywallWebViewHolder {
    var filePath: String? = nil
    let preparedWebView: WKWebView
    let messageHandler: WebViewMessageHandler
    weak var heliumViewController: HeliumViewController?
    var isInUse: Bool {
        return heliumViewController != nil
    }
    
    init(filePath: String? = nil, webView: WKWebView, msgHandler: WebViewMessageHandler) {
        self.filePath = filePath
        preparedWebView = webView
        messageHandler = msgHandler
    }
}

enum WebViewError: Error {
    case bundleNotFound
}
