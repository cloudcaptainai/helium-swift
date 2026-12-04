import Foundation
import UIKit

class ScreenInfoHelper {
    static let shared = ScreenInfoHelper()

    @HeliumAtomic private var cached: CodableScreenInfo?
    @HeliumAtomic private var refreshScheduled = false

    private init() {}

    func warmUp() {
        if Thread.isMainThread {
            cached = Self.readFromMainThread()
            return
        }
        let shouldSchedule = _refreshScheduled.withValue { scheduled -> Bool in
            if scheduled { return false }
            scheduled = true
            return true
        }
        guard shouldSchedule else { return }
        DispatchQueue.main.async {
            self.cached = Self.readFromMainThread()
            self.refreshScheduled = false
        }
    }

    func warmUpIfNeeded() async {
        guard cached == nil else { return }
        await MainActor.run { cached = Self.readFromMainThread() }
    }

    func resetForTesting() {
        cached = nil
        refreshScheduled = false
    }

    // UIScreen is main-thread-only UIKit API, so off-main callers get the last main-thread snapshot rather than a sync hop that could deadlock.
    func current() -> CodableScreenInfo {
        if Thread.isMainThread {
            let info = Self.readFromMainThread()
            cached = info
            return info
        }
        let snapshot = cached
        warmUp()
        return snapshot ?? .unavailable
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
