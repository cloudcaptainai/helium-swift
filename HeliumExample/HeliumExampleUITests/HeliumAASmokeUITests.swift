import XCTest

/// P0 A/A smoke cases for No paywall experiments (plan cases 1-8; case 20 is the analytics
/// reconciliation run by `scripts/device-aa-smoke.sh` after these tests).
///
/// Arms are never forced: each case records the arm it was given and asserts behaviour that matches
/// that arm. The runner passes configuration through `TEST_RUNNER_`-prefixed environment variables;
/// `AA_LANE` labels the evidence (`live` or `fixture`) and every attachment carries it.
final class HeliumAASmokeUITests: XCTestCase {

    private struct Triggers {
        let npControl = HeliumAASmokeUITests.env("AA_TRIGGER_NP_CONTROL", "aa_np_control")
        let npTreatment = HeliumAASmokeUITests.env("AA_TRIGGER_NP_TREATMENT", "aa_np_treatment")
        let showOnly = HeliumAASmokeUITests.env("AA_TRIGGER_SHOW_ONLY", "aa_show_only")
        let flagOff = HeliumAASmokeUITests.env("AA_TRIGGER_FLAG_OFF", "aa_flag_off_trigger")
        let legacyHoldout = HeliumAASmokeUITests.env("AA_TRIGGER_LEGACY_HOLDOUT", "aa_legacy_holdout")
        let secondTry = HeliumAASmokeUITests.env("AA_TRIGGER_SECOND_TRY", "aa_second_try")
    }

    private enum Outcome: Equatable {
        case shown
        case skipped
        case notShown(String)
        case openFailed(String)
    }

    private struct AALog {
        let raw: String
        let events: [[String: Any]]
        let probe: [String: [String: Any]]
        let configLoaded: Bool

        func events(_ name: String, trigger: String? = nil) -> [[String: Any]] {
            events.filter { $0["e"] as? String == name && (trigger == nil || $0["t"] as? String == trigger) }
        }

        func allocations(trigger: String? = nil) -> [[String: Any]] {
            events("userAllocated", trigger: trigger)
        }

        func firstOpens(trigger: String) -> [[String: Any]] {
            events("paywallOpen", trigger: trigger).filter { $0["s"] as? Bool != true }
        }

        func outcome(trigger: String) -> Outcome? {
            if !firstOpens(trigger: trigger).isEmpty { return .shown }
            if !events("paywallSkipped", trigger: trigger).isEmpty { return .skipped }
            if let notShown = events("onPaywallNotShown", trigger: trigger).first {
                return .notShown(notShown["r"] as? String ?? "")
            }
            if let failed = events("paywallOpenFailed", trigger: trigger).first(where: { $0["s"] as? Bool != true }) {
                return .openFailed(failed["err"] as? String ?? "")
            }
            return nil
        }
    }

    private static func env(_ key: String, _ defaultValue: String) -> String {
        let value = ProcessInfo.processInfo.environment[key] ?? ""
        return value.isEmpty ? defaultValue : value
    }

    private let triggers = Triggers()
    private let lane = HeliumAASmokeUITests.env("AA_LANE", "unset")
    private let runId = HeliumAASmokeUITests.env("AA_RUN_ID", "local")
    private let iterations = max(1, Int(HeliumAASmokeUITests.env("AA_ITERATIONS", "1")) ?? 1)
    private let secondTryButton = HeliumAASmokeUITests.env("AA_SECOND_TRY_BUTTON", "Second try")
    private let configTimeout: TimeInterval = 45

    override func setUpWithError() throws {
        continueAfterFailure = false
        guard !(ProcessInfo.processInfo.environment["AA_LANE"] ?? "").isEmpty else {
            throw XCTSkip("A/A smoke cases run through scripts/device-aa-smoke.sh, which sets AA_LANE")
        }
    }

    override func tearDownWithError() throws {
        if let run = testRun, run.failureCount > 0 {
            let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            screenshot.name = "[\(lane)] failure screenshot"
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
    }

    // MARK: - P0 cases

    /// Case 1: trigger immediately on a cold launch, before config arrives.
    @MainActor
    func testCase01ColdLaunchImmediateTrigger() throws {
        for iteration in 1...iterations {
            let label = "case01-i\(iteration)"
            let app = launch(label, trigger: triggers.npControl, presentOnLaunch: true, clearCachedPaywalls: true)
            let log = waitForOutcome(app, trigger: triggers.npControl, label: label)
            assertExperimentArmBehaviour(app, log: log, trigger: triggers.npControl, label: label)
        }
    }

    /// Case 2: trigger after config has been downloaded.
    @MainActor
    func testCase02WarmTrigger() throws {
        for iteration in 1...iterations {
            let label = "case02-i\(iteration)"
            let app = launchWarm(label, trigger: triggers.npControl)
            app.buttons["aaPresentPrimary"].tap()
            let log = waitForOutcome(app, trigger: triggers.npControl, label: label)
            assertExperimentArmBehaviour(app, log: log, trigger: triggers.npControl, label: label)
        }
    }

    /// Case 3: No paywall as the control arm and as the treatment arm.
    @MainActor
    func testCase03BothExperimentRoles() throws {
        let roles = [(triggers.npControl, "control"), (triggers.npTreatment, "treatment")]
        for (trigger, noPaywallRole) in roles {
            for iteration in 1...iterations {
                let label = "case03-\(noPaywallRole)-i\(iteration)"
                let app = launchWarm(label, trigger: trigger)
                app.buttons["aaPresentPrimary"].tap()
                let log = waitForOutcome(app, trigger: trigger, label: label)
                let arm = assertExperimentArmBehaviour(app, log: log, trigger: trigger, label: label)
                let variantType = log.allocations(trigger: trigger).first?["v"] as? String
                let expectedRole = arm == "noPaywall" ? noPaywallRole : (noPaywallRole == "control" ? "treatment" : "control")
                XCTAssertEqual(variantType, expectedRole, "[\(label)] \(arm ?? "nil") arm has variant_type \(variantType ?? "nil")")
            }
        }
    }

    /// Case 4: the experiment's flag is off, so the next rule is shown without experiment info.
    @MainActor
    func testCase04FlagOff() throws {
        let label = "case04"
        let apiKey = ProcessInfo.processInfo.environment["AA_FLAG_OFF_API_KEY"].flatMap { $0.isEmpty ? nil : $0 }
        let app = launchWarm(label, trigger: triggers.flagOff, apiKey: apiKey)
        app.buttons["aaPresentPrimary"].tap()
        let log = waitForOutcome(app, trigger: triggers.flagOff, label: label)
        XCTAssertEqual(log.outcome(trigger: triggers.flagOff), .shown, "[\(label)] next rule paywall should show")
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 20), "[\(label)] paywall webview did not render")
        let open = log.firstOpens(trigger: triggers.flagOff).first
        XCTAssertNil(open?["x"], "[\(label)] open event should have no experiment")
        XCTAssertNil(log.probe[triggers.flagOff]?["x"], "[\(label)] infoForTrigger should be nil")
        XCTAssertEqual(log.allocations().count, 0, "[\(label)] no allocation expected")
        hidePaywalls(app, label: label)
    }

    /// Case 5: an ordinary targeting holdout is unchanged.
    @MainActor
    func testCase05OrdinaryHoldout() throws {
        let label = "case05"
        let trigger = triggers.legacyHoldout
        let app = launchWarm(label, trigger: trigger)
        app.buttons["aaPresentPrimary"].tap()
        let log = waitForLog(app, label: label, description: "skip and onPaywallNotShown for \(trigger)") {
            !$0.events("paywallSkipped", trigger: trigger).isEmpty && !$0.events("onPaywallNotShown", trigger: trigger).isEmpty
        }
        XCTAssertEqual(log.events("paywallSkipped", trigger: trigger).map { $0["r"] as? String }, ["targetingHoldout"])
        XCTAssertEqual(log.events("onPaywallNotShown", trigger: trigger).map { $0["r"] as? String }, ["targetingHoldout"])
        let skip = log.events("paywallSkipped", trigger: trigger).first
        XCTAssertNotNil(skip?["x"], "[\(label)] skip should carry the assigned arm's experiment info")
        XCTAssertEqual(log.probe[trigger]?["shouldShow"] as? Bool, false)
        let allocations = log.allocations(trigger: trigger)
        XCTAssertLessThanOrEqual(allocations.count, 1, "[\(label)] at most one allocation")
        if let allocation = allocations.first {
            XCTAssertEqual(allocation["x"] as? String, skip?["x"] as? String)
        }
        assertNoWebView(app, label: label)
    }

    /// Case 6: embedded and `.heliumPaywall` modifier presentations never allocate a No paywall experiment.
    @MainActor
    func testCase06EmbeddedAndModifierDoNotAllocate() throws {
        let trigger = triggers.npControl
        for (button, label) in [("showPaywallEmbedded", "case06-embedded"), ("showPaywallViaModifier", "case06-modifier")] {
            let app = launchWarm(label, trigger: trigger)
            app.buttons[button].tap()
            let webView = app.webViews.firstMatch
            let log = waitForLog(app, label: label, description: "\(button) resolved") { log in
                webView.exists
                    || app.staticTexts["embeddedNotShown"].exists
                    || !log.events("paywallSkipped", trigger: trigger).isEmpty
                    || !log.events("onPaywallNotShown", trigger: trigger).isEmpty
                    || !log.events("paywallOpen", trigger: trigger).isEmpty
            }
            sleep(2)
            let settled = readLog(app) ?? log
            let arm = settled.probe[trigger]?["a"] as? String
            attach(settled, name: "\(label) arm=\(arm ?? "nil")")
            XCTAssertEqual(settled.allocations().count, 0, "[\(label)] \(arm ?? "nil") arm allocated: \(settled.allocations())")
            if arm == "noPaywall" {
                XCTAssertFalse(webView.exists, "[\(label)] No paywall arm rendered a webview")
            }
        }
    }

    /// Case 7: a second try paywall opens with `isSecondTry` and does not allocate again.
    @MainActor
    func testCase07SecondTry() throws {
        let label = "case07"
        let trigger = triggers.secondTry
        let app = launchWarm(label, trigger: trigger)
        app.buttons["aaPresentPrimary"].tap()
        let log = waitForOutcome(app, trigger: trigger, label: label)
        let arm = assertExperimentArmBehaviour(app, log: log, trigger: trigger, label: label, hideAfter: false)
        if arm == "noPaywall" {
            throw XCTSkip("[\(label)] install landed in the No paywall arm; second try needs the showing arm")
        }
        let button = app.webViews.firstMatch.buttons[secondTryButton].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 15), "[\(label)] '\(secondTryButton)' button not found in paywall")
        button.tap()
        let afterSecondTry = waitForLog(app, label: label, description: "second try paywallOpen") {
            $0.events("paywallOpen").contains { $0["s"] as? Bool == true }
        }
        let secondOpen = afterSecondTry.events("paywallOpen").first { $0["s"] as? Bool == true }
        XCTAssertEqual(secondOpen?["s"] as? Bool, true)
        sleep(2)
        let settled = readLog(app) ?? afterSecondTry
        attach(settled, name: "\(label) after second try")
        let experimentId = settled.allocations(trigger: trigger).first?["x"] as? String
        XCTAssertEqual(settled.allocations().filter { $0["x"] as? String == experimentId }.count, 1, "[\(label)] still exactly one allocation")
        hidePaywalls(app, label: label)
    }

    /// Case 8: a showing trigger opens right after a No paywall skip, with no stuck presentation state.
    @MainActor
    func testCase08ShowAfterNoPaywallSkip() throws {
        var skippedApp: XCUIApplication?
        var label = "case08"
        search: for attempt in 1...4 {
            for trigger in [triggers.npControl, triggers.npTreatment] {
                label = "case08-a\(attempt)-\(trigger)"
                let app = launchWarm(label, trigger: trigger, secondary: triggers.showOnly)
                app.buttons["aaPresentPrimary"].tap()
                let log = waitForOutcome(app, trigger: trigger, label: label)
                if log.outcome(trigger: trigger) == .skipped {
                    skippedApp = app
                    break search
                }
                hidePaywalls(app, label: label)
            }
        }
        guard let app = skippedApp else {
            throw XCTSkip("[case08] no No paywall arm reached for this install in 8 launches")
        }
        assertNoWebView(app, label: label)
        for round in 1...2 {
            app.buttons["aaPresentSecondary"].tap()
            let log = waitForLog(app, label: label, description: "\(triggers.showOnly) open #\(round)") {
                $0.firstOpens(trigger: self.triggers.showOnly).count >= round
            }
            XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 20), "[\(label)] show paywall did not render (round \(round))")
            attach(log, name: "\(label) show round \(round)")
            hidePaywalls(app, label: label)
        }
    }

    // MARK: - Arm assertions

    /// Asserts the behaviour expected for whichever arm this install was given and returns that arm.
    @discardableResult
    private func assertExperimentArmBehaviour(
        _ app: XCUIApplication,
        log initial: AALog,
        trigger: String,
        label: String,
        hideAfter: Bool = true
    ) -> String? {
        let outcome = initial.outcome(trigger: trigger)
        if outcome == .skipped {
            _ = waitForLog(app, label: label, description: "onPaywallNotShown after skip") {
                !$0.events("onPaywallNotShown", trigger: trigger).isEmpty
            }
        }
        sleep(2)
        let log = readLog(app) ?? initial
        let allocations = log.allocations(trigger: trigger)
        let arm = (allocations.first?["a"] ?? log.probe[trigger]?["a"]) as? String
        attach(log, name: "\(label) arm=\(arm ?? "nil")")

        XCTAssertEqual(allocations.count, 1, "[\(label)] expected exactly one allocation, got \(allocations)")
        switch outcome {
        case .skipped:
            XCTAssertEqual(arm, "noPaywall", "[\(label)] skipped but arm is \(arm ?? "nil")")
            XCTAssertEqual(log.events("paywallSkipped", trigger: trigger).map { $0["r"] as? String }, ["targetingHoldout"])
            XCTAssertEqual(log.events("onPaywallNotShown", trigger: trigger).map { $0["r"] as? String }, ["targetingHoldout"])
            XCTAssertTrue(log.firstOpens(trigger: trigger).isEmpty, "[\(label)] No paywall arm opened a paywall")
            XCTAssertEqual(log.probe[trigger]?["shouldShow"] as? Bool, false, "[\(label)] getPaywallInfo.shouldShow")
            assertNoWebView(app, label: label)
        case .shown:
            XCTAssertEqual(arm, "show", "[\(label)] paywall shown but arm is \(arm ?? "nil")")
            let open = log.firstOpens(trigger: trigger).first
            XCTAssertNotNil(open?["x"], "[\(label)] open event has no experiment")
            XCTAssertEqual(open?["x"] as? String, allocations.first?["x"] as? String, "[\(label)] open and allocation experiments differ")
            XCTAssertEqual(open?["a"] as? String, "show", "[\(label)] open event arm")
            XCTAssertFalse((open?["p"] as? String ?? "").hasPrefix("fallback_"), "[\(label)] fallback paywall opened instead of the arm's paywall")
            XCTAssertTrue(log.events("paywallSkipped", trigger: trigger).isEmpty, "[\(label)] showing arm also skipped")
            XCTAssertEqual(log.probe[trigger]?["shouldShow"] as? Bool, true, "[\(label)] getPaywallInfo.shouldShow")
            XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 20), "[\(label)] paywall webview did not render")
            if hideAfter {
                hidePaywalls(app, label: label)
            }
        case .notShown(let reason):
            XCTFail("[\(label)] onPaywallNotShown(\(reason)) without a skip event")
        case .openFailed(let error):
            XCTFail("[\(label)] paywall failed to open: \(error)")
        case nil:
            XCTFail("[\(label)] no outcome for \(trigger)")
        }
        return arm
    }

    private func assertNoWebView(_ app: XCUIApplication, label: String) {
        sleep(1)
        XCTAssertEqual(app.webViews.count, 0, "[\(label)] a webview is on screen")
    }

    private func hidePaywalls(_ app: XCUIApplication, label: String) {
        let webView = app.webViews.firstMatch
        guard webView.exists else { return }
        app.buttons["aaHidePaywalls"].tap()
        XCTAssertTrue(webView.waitForNonExistence(timeout: 10), "[\(label)] paywall did not hide")
    }

    // MARK: - Launch and log

    private func launch(
        _ label: String,
        trigger: String,
        secondary: String? = nil,
        presentOnLaunch: Bool = false,
        clearCachedPaywalls: Bool = false,
        apiKey: String? = nil
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["UI_TESTING_PURCHASE"]
        let environment = ProcessInfo.processInfo.environment
        var launchEnvironment: [String: String] = [
            "AA_SMOKE": "1",
            "AA_RUN_ID": runId,
            "AA_CASE": label,
            "AA_USER_ID": "aa-\(runId)-\(label)",
            "AA_TRIGGER": trigger,
            "HELIUM_TRIGGER_KEY": trigger,
            "AA_RESET": "1",
            "AA_CLEAR_CACHED_PAYWALLS": clearCachedPaywalls ? "1" : "0",
            "AA_PRESENT_ON_LAUNCH": presentOnLaunch ? "1" : "0",
        ]
        launchEnvironment["AA_SECONDARY_TRIGGER"] = secondary
        launchEnvironment["HELIUM_API_KEY"] = apiKey ?? environment["HELIUM_API_KEY"]
        launchEnvironment["AA_API_ENDPOINT"] = environment["AA_API_ENDPOINT"]
        app.launchEnvironment = launchEnvironment.filter { !$0.value.isEmpty }
        app.launch()
        return app
    }

    private func launchWarm(_ label: String, trigger: String, secondary: String? = nil, apiKey: String? = nil) -> XCUIApplication {
        let app = launch(label, trigger: trigger, secondary: secondary, apiKey: apiKey)
        _ = waitForLog(app, label: label, description: "config download", timeout: configTimeout) {
            $0.configLoaded && $0.probe[trigger]?["shouldShow"] != nil
        }
        XCTAssertTrue(app.buttons["aaPresentPrimary"].waitForExistence(timeout: 5))
        return app
    }

    private func waitForOutcome(_ app: XCUIApplication, trigger: String, label: String) -> AALog {
        let log = waitForLog(app, label: label, description: "outcome for \(trigger)", timeout: configTimeout) {
            $0.outcome(trigger: trigger) != nil
        }
        guard case .notShown = log.outcome(trigger: trigger) else { return log }
        // The skip event reaches the listener asynchronously and can land after onPaywallNotShown.
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let latest = readLog(app), latest.outcome(trigger: trigger) == .skipped { return latest }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return readLog(app) ?? log
    }

    private func readLog(_ app: XCUIApplication) -> AALog? {
        let element = app.staticTexts["aaSmokeLog"]
        guard element.exists else { return nil }
        let raw = element.label
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return AALog(
            raw: raw,
            events: object["events"] as? [[String: Any]] ?? [],
            probe: object["probe"] as? [String: [String: Any]] ?? [:],
            configLoaded: object["configLoaded"] as? Bool ?? false
        )
    }

    private func waitForLog(
        _ app: XCUIApplication,
        label: String,
        description: String,
        timeout: TimeInterval = 30,
        until condition: (AALog) -> Bool
    ) -> AALog {
        let deadline = Date().addingTimeInterval(timeout)
        var last: AALog?
        while Date() < deadline {
            if let log = readLog(app) {
                last = log
                if condition(log) { return log }
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        let empty = AALog(raw: "{}", events: [], probe: [:], configLoaded: false)
        attach(last ?? empty, name: "\(label) timeout waiting for \(description)")
        XCTFail("[\(label)] timed out after \(Int(timeout))s waiting for \(description)")
        return last ?? empty
    }

    private func attach(_ log: AALog, name: String) {
        let attachment = XCTAttachment(string: log.raw)
        attachment.name = "[\(lane)] \(name).json"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
