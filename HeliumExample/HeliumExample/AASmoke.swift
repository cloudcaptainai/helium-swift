import Foundation
import Helium
import UIKit

/// Example-only harness for the A/A smoke suite (`HeliumAASmokeUITests`). Everything here is
/// driven by launch environment and stays inactive unless `AA_SMOKE=1`.
nonisolated enum AASmoke {
    private static let env = ProcessInfo.processInfo.environment

    static let isEnabled = env["AA_SMOKE"] == "1"
    static let runId = env["AA_RUN_ID"].nonEmpty ?? "local"
    static let caseLabel = env["AA_CASE"].nonEmpty ?? "adhoc"
    static let userId = env["AA_USER_ID"].nonEmpty
    static let primaryTrigger = env["AA_TRIGGER"].nonEmpty
    static let secondaryTrigger = env["AA_SECONDARY_TRIGGER"].nonEmpty
    static let apiEndpoint = env["AA_API_ENDPOINT"].nonEmpty
    static let presentOnLaunch = env["AA_PRESENT_ON_LAUNCH"] == "1"
    static let resetAllocations = env["AA_RESET"] == "1"
    static let clearCachedPaywalls = env["AA_CLEAR_CACHED_PAYWALLS"] == "1"

    static var probedTriggers: [String] {
        [primaryTrigger, secondaryTrigger].compactMap { $0 }
    }

    /// Configures and initializes Helium for a smoke run. Resetting first matters because allocation
    /// dedupe is persisted per install, and each iteration must be able to allocate again.
    @MainActor
    static func start(apiKey: String) {
        Helium.config.paywallNotShownDiagnosticDisplayEnabled = false
        if let apiEndpoint {
            Helium.config.customAPIEndpoint = apiEndpoint
        }
        Helium.config.purchaseDelegate = MockPaywallDelegate()

        let finish = {
            Helium.shared.addHeliumEventListener(AASmokeRecorder.shared)
            if let userId {
                Helium.identify.userId = userId
            }
            Helium.identify.setUserTraits([
                "aa_run_id": runId,
                "aa_case": caseLabel,
            ])
            AASmokeRecorder.shared.note("initialize")
            Helium.shared.initialize(apiKey: apiKey)
            if presentOnLaunch, let primaryTrigger {
                present(trigger: primaryTrigger)
            }
        }

        if resetAllocations {
            Helium.resetHelium(
                clearUserTraits: true,
                clearExperimentAllocations: true,
                clearCachedPaywalls: clearCachedPaywalls,
                onComplete: { DispatchQueue.main.async(execute: finish) }
            )
        } else {
            finish()
        }
    }

    @MainActor
    static func present(trigger: String) {
        AASmokeRecorder.shared.note("presentPaywall", trigger: trigger)
        Helium.shared.presentPaywall(trigger: trigger) { reason in
            AASmokeRecorder.shared.recordNotShown(trigger: trigger, reason: reason, via: "presentPaywall")
        }
    }
}

/// Retained listener that records every Helium event. The holdout event has no paywall session,
/// so per-presentation handlers alone would miss it.
nonisolated final class AASmokeRecorder: HeliumEventListener, @unchecked Sendable {
    static let shared = AASmokeRecorder()

    private let queue = DispatchQueue(label: "aa-smoke-recorder")
    private var entries: [[String: Any]] = []
    private var probe: [String: Any] = [:]
    private var configLoaded = false
    private let fileURL: URL?

    private init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        let dir = documents?.appendingPathComponent("aa-smoke/\(AASmoke.runId)", isDirectory: true)
        if let dir {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        fileURL = dir?.appendingPathComponent("\(AASmoke.caseLabel).json")
    }

    func onHeliumEvent(event: HeliumEvent) {
        var entry: [String: Any] = ["e": event.eventName, "src": "listener"]
        var trigger: String?
        var experiment: ExperimentInfo?

        switch event {
        case let e as UserAllocatedEvent:
            trigger = e.trigger
            experiment = e.experimentInfo
        case let e as PaywallSkippedEvent:
            trigger = e.triggerName
            entry["r"] = e.skipReason.rawValue
        case let e as PaywallContextEvent:
            trigger = e.triggerName
            entry["p"] = e.paywallName
            entry["s"] = e.isSecondTry
            if let open = e as? PaywallOpenEvent {
                entry["vt"] = open.viewType.rawValue
            }
            if let failed = e as? PaywallOpenFailedEvent {
                entry["err"] = failed.error
                entry["ur"] = failed.paywallUnavailableReason?.rawValue
            }
        default:
            break
        }

        if let trigger {
            entry["t"] = trigger
            if experiment == nil {
                experiment = Helium.experiments.infoForTrigger(trigger)
            }
        }
        if let experiment {
            entry.merge(Self.describe(experiment)) { current, _ in current }
        }
        let loaded = event is PaywallsDownloadSuccessEvent
        append(entry, timestamp: event.timestamp, refreshProbe: trigger != nil || loaded, configLoaded: loaded)
    }

    func recordNotShown(trigger: String, reason: PaywallNotShownReason, via: String) {
        append(["e": "onPaywallNotShown", "t": trigger, "r": reason.description, "src": via], timestamp: Date(), refreshProbe: true)
    }

    func note(_ name: String, trigger: String? = nil) {
        var entry: [String: Any] = ["e": name, "src": "harness"]
        entry["t"] = trigger
        append(entry, timestamp: Date(), refreshProbe: false)
    }

    func refreshProbe() {
        append(nil, timestamp: Date(), refreshProbe: true)
    }

    private func append(_ entry: [String: Any]?, timestamp: Date, refreshProbe: Bool, configLoaded: Bool = false) {
        guard AASmoke.isEnabled else { return }
        let probe = refreshProbe ? Self.makeProbe() : nil
        queue.async {
            if configLoaded {
                self.configLoaded = true
            }
            if var entry {
                entry["n"] = self.entries.count + 1
                entry["ts"] = Self.timestampFormatter.string(from: timestamp)
                self.entries.append(entry)
            }
            if let probe {
                self.probe = probe
            }
            let summary = self.summaryJSON()
            self.writeFile()
            Task { @MainActor in AASmokeOverlay.shared.update(summary) }
        }
    }

    private static func makeProbe() -> [String: Any] {
        var result: [String: Any] = [:]
        for trigger in AASmoke.probedTriggers {
            var item: [String: Any] = [:]
            if let info = Helium.shared.getPaywallInfo(trigger: trigger) {
                item["shouldShow"] = info.shouldShow
                item["paywall"] = info.paywallTemplateName
            }
            if let experiment = Helium.experiments.infoForTrigger(trigger) {
                item.merge(describe(experiment)) { current, _ in current }
            }
            result[trigger] = item
        }
        return result
    }

    /// `a` is the arm as the suite reasons about it: `noPaywall` for a No paywall arm, `show` for any
    /// other arm of an experiment that has one, otherwise the variant's own type.
    private static func describe(_ experiment: ExperimentInfo) -> [String: Any] {
        var result: [String: Any] = [:]
        result["x"] = experiment.experimentId
        let variant = experiment.chosenVariantDetails
        result["ai"] = variant?.allocationIndex
        result["an"] = variant?.allocationName
        result["aid"] = variant?.allocationId
        let metadata = variant?.allocationMetadataDictionary
        let variantType = metadata?["variant_type"] as? String
        result["v"] = variantType
        if let showPaywall = metadata?["show_paywall"] as? Bool {
            result["sp"] = showPaywall
            result["a"] = showPaywall ? "show" : "noPaywall"
        } else if let variantType {
            result["a"] = variantType
        }
        return result
    }

    private func summaryObject() -> [String: Any] {
        [
            "run": AASmoke.runId,
            "case": AASmoke.caseLabel,
            "userId": AASmoke.userId ?? "",
            "configLoaded": configLoaded,
            "events": entries,
            "probe": probe,
        ]
    }

    private func summaryJSON() -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: summaryObject(), options: [.sortedKeys]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func writeFile() {
        guard let fileURL else { return }
        var object = summaryObject()
        object["meta"] = [
            "sdkVersion": BuildConstants.version,
            "systemVersion": UIDevice.current.systemVersion,
            "isSimulator": Self.isSimulator,
            "apiEndpoint": AASmoke.apiEndpoint ?? "default",
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    private static var isSimulator: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
    }

    private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}

/// Windows above the app and any presented paywall: a non-interactive log that UI tests read, and
/// a small button that hides paywalls regardless of the paywall's own design.
@MainActor
final class AASmokeOverlay {
    static let shared = AASmokeOverlay()
    private var logWindow: UIWindow?
    private var controlWindow: UIWindow?
    private let logLabel = UILabel()
    private var pendingText: String?

    func update(_ text: String) {
        pendingText = text
        guard installIfNeeded() else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                if let pending = self?.pendingText { self?.update(pending) }
            }
            return
        }
        logLabel.text = text
        logLabel.accessibilityLabel = text
    }

    private func installIfNeeded() -> Bool {
        if logWindow != nil { return true }
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive })
        else { return false }

        let bounds = scene.screen.bounds
        let log = UIWindow(windowScene: scene)
        log.frame = CGRect(x: 0, y: bounds.height - 70, width: bounds.width - 64, height: 36)
        log.windowLevel = .alert + 2
        log.isUserInteractionEnabled = false
        log.backgroundColor = .clear
        let logRoot = UIViewController()
        logRoot.view.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        logLabel.frame = logRoot.view.bounds.insetBy(dx: 4, dy: 2)
        logLabel.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        logLabel.font = .monospacedSystemFont(ofSize: 6, weight: .regular)
        logLabel.textColor = .green
        logLabel.numberOfLines = 4
        logLabel.lineBreakMode = .byTruncatingHead
        logLabel.accessibilityIdentifier = "aaSmokeLog"
        logRoot.view.addSubview(logLabel)
        log.rootViewController = logRoot
        log.isHidden = false
        logWindow = log

        let control = UIWindow(windowScene: scene)
        control.frame = CGRect(x: bounds.width - 60, y: bounds.height - 74, width: 56, height: 44)
        control.windowLevel = .alert + 2
        control.backgroundColor = .clear
        let controlRoot = UIViewController()
        let hide = UIButton(type: .system, primaryAction: UIAction(title: "AA hide") { _ in
            AASmokeRecorder.shared.note("hideAllPaywalls")
            Helium.shared.hideAllPaywalls()
        })
        hide.titleLabel?.font = .systemFont(ofSize: 11, weight: .semibold)
        hide.backgroundColor = UIColor.systemYellow.withAlphaComponent(0.85)
        hide.layer.cornerRadius = 8
        hide.frame = controlRoot.view.bounds
        hide.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        hide.accessibilityIdentifier = "aaHidePaywalls"
        controlRoot.view.addSubview(hide)
        control.rootViewController = controlRoot
        control.isHidden = false
        controlWindow = control
        return true
    }
}

private extension Optional where Wrapped == String {
    var nonEmpty: String? {
        guard let value = self, !value.isEmpty else { return nil }
        return value
    }
}
