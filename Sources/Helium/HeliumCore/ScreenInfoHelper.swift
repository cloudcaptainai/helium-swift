import Foundation
import UIKit

class ScreenInfoHelper {
    static let shared = ScreenInfoHelper()
    static let firstReadWaitBudget: TimeInterval = 1

    @HeliumAtomic private var cached: CodableScreenInfo?
    @HeliumAtomic private var refreshScheduled = false
    private let firstRead = DispatchGroup()

    private init() {
        firstRead.enter()
    }

    func warmUp() {
        if Thread.isMainThread {
            store(Self.readFromMainThread())
            return
        }
        let shouldSchedule = _refreshScheduled.withValue { scheduled -> Bool in
            if scheduled { return false }
            scheduled = true
            return true
        }
        guard shouldSchedule else { return }
        DispatchQueue.main.async {
            self.store(Self.readFromMainThread())
            self.refreshScheduled = false
        }
    }

    func warmUpIfNeeded() async {
        guard cached == nil else { return }
        await MainActor.run { store(Self.readFromMainThread()) }
    }

    func resetForTesting() {
        _cached.withValue { value in
            if value != nil { firstRead.enter() }
            value = nil
        }
        refreshScheduled = false
    }

    // UIScreen is main-thread-only UIKit API, so off-main callers get the last main-thread snapshot (waiting briefly only for the very first one) rather than a sync hop that could deadlock.
    func current() -> CodableScreenInfo {
        if Thread.isMainThread {
            let info = Self.readFromMainThread()
            store(info)
            return info
        }
        if let snapshot = cached {
            warmUp()
            return snapshot
        }
        warmUp()
        _ = firstRead.wait(timeout: .now() + Self.firstReadWaitBudget)
        return cached ?? .unavailable
    }

    private func store(_ info: CodableScreenInfo) {
        let isFirst = _cached.withValue { value -> Bool in
            let wasEmpty = value == nil
            value = info
            return wasEmpty
        }
        if isFirst { firstRead.leave() }
    }

    private static func readFromMainThread() -> CodableScreenInfo {
        let screen = UIScreen.main
        return CodableScreenInfo(
            brightness: Float(screen.brightness),
            nativeBoundsWidth: screen.nativeBounds.width.toInt() ?? -1,
            nativeBoundsHeight: screen.nativeBounds.height.toInt() ?? -1,
            nativeScale: Float(screen.nativeScale),
            boundsWidth: min(
                screen.bounds.width.toInt() ?? -1,
                screen.bounds.height.toInt() ?? -1,
            ),
            boundsHeight: max(
                screen.bounds.width.toInt() ?? -1,
                screen.bounds.height.toInt() ?? -1,
            ),
            scale: Int(screen.scale),
            isDarkModeEnabled: screen.traitCollection.userInterfaceStyle == .dark
        )
    }
}
