import XCTest
@testable import Helium

final class ScreenInfoHelperTests: XCTestCase {

    func testMainThreadReadMatchesUIScreen() {
        let info = ScreenInfoHelper.shared.current()

        XCTAssertEqual(info.isDarkModeEnabled, UIScreen.main.traitCollection.userInterfaceStyle == .dark)
        XCTAssertEqual(info.scale, Int(UIScreen.main.scale))
        XCTAssertEqual(info.nativeScale, Float(UIScreen.main.nativeScale))
        XCTAssertEqual(info.boundsWidth, Int(min(UIScreen.main.bounds.width, UIScreen.main.bounds.height)))
        XCTAssertEqual(info.boundsHeight, Int(max(UIScreen.main.bounds.width, UIScreen.main.bounds.height)))
        XCTAssertTrue((0...1).contains(info.brightness))
    }

    func testOffMainReadReturnsMainThreadSnapshot() {
        let expected = ScreenInfoHelper.shared.current()
        let done = expectation(description: "off-main read")
        var offMain: CodableScreenInfo?

        DispatchQueue.global(qos: .userInitiated).async {
            XCTAssertFalse(Thread.isMainThread)
            offMain = ScreenInfoHelper.shared.current()
            done.fulfill()
        }
        wait(for: [done], timeout: 5)

        XCTAssertEqual(offMain?.scale, expected.scale)
        XCTAssertEqual(offMain?.nativeScale, expected.nativeScale)
        XCTAssertEqual(offMain?.nativeBoundsWidth, expected.nativeBoundsWidth)
        XCTAssertEqual(offMain?.nativeBoundsHeight, expected.nativeBoundsHeight)
        XCTAssertEqual(offMain?.boundsWidth, expected.boundsWidth)
        XCTAssertEqual(offMain?.boundsHeight, expected.boundsHeight)
        XCTAssertTrue((0...1).contains(offMain?.brightness ?? -1))
    }

    func testOffMainReadBeforeAnyMainReadWaitsForFirstSnapshot() {
        ScreenInfoHelper.shared.resetForTesting()
        let done = expectation(description: "off-main read before warm-up")
        var offMain: CodableScreenInfo?

        DispatchQueue.global(qos: .userInitiated).async {
            offMain = ScreenInfoHelper.shared.current()
            done.fulfill()
        }
        wait(for: [done], timeout: 5)

        XCTAssertEqual(offMain?.scale, Int(UIScreen.main.scale))
        XCTAssertNotEqual(offMain?.boundsWidth, CodableScreenInfo.unavailable.boundsWidth)
    }

    func testOffMainReadWithMainBlockedReturnsUnavailable() {
        ScreenInfoHelper.shared.resetForTesting()
        let done = DispatchSemaphore(value: 0)
        var offMain: CodableScreenInfo?
        let start = Date()

        DispatchQueue.global(qos: .userInitiated).async {
            offMain = ScreenInfoHelper.shared.current()
            done.signal()
        }
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)

        XCTAssertEqual(offMain?.scale, CodableScreenInfo.unavailable.scale)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), ScreenInfoHelper.firstReadWaitBudget)
        XCTAssertLessThan(Date().timeIntervalSince(start), 4)
    }

    func testWarmUpIfNeededFromBackgroundTaskPopulatesCache() async {
        ScreenInfoHelper.shared.resetForTesting()

        let info = await Task.detached(priority: .utility) {
            await ScreenInfoHelper.shared.warmUpIfNeeded()
            XCTAssertFalse(Thread.isMainThread)
            return ScreenInfoHelper.shared.current()
        }.value

        XCTAssertNotEqual(info.scale, CodableScreenInfo.unavailable.scale)
        XCTAssertNotEqual(info.boundsWidth, CodableScreenInfo.unavailable.boundsWidth)
    }

    func testUserContextCreateOffMainUsesCachedScreenInfo() {
        _ = ScreenInfoHelper.shared.current()
        let done = expectation(description: "off-main create")
        var context: CodableUserContext?

        DispatchQueue.global(qos: .utility).async {
            context = CodableUserContext.create(userTraits: nil)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)

        XCTAssertNotEqual(context?.screenInfo.boundsWidth, CodableScreenInfo.unavailable.boundsWidth)
        XCTAssertNotEqual(context?.screenInfo.scale, CodableScreenInfo.unavailable.scale)
    }

    func testSegmentStaticContextOffMainUsesCachedScreenInfo() {
        let expected = ScreenInfoHelper.shared.current()
        let done = expectation(description: "off-main Segment context")
        var screen: [String: Any]?

        DispatchQueue.global(qos: .utility).async {
            XCTAssertFalse(Thread.isMainThread)
            screen = SegmentContext.staticContextData()["screen"] as? [String: Any]
            done.fulfill()
        }
        wait(for: [done], timeout: 5)

        XCTAssertEqual(screen?["width"] as? Double, Double(expected.boundsWidth))
        XCTAssertEqual(screen?["height"] as? Double, Double(expected.boundsHeight))
        XCTAssertNotEqual(screen?["width"] as? Double, Double(CodableScreenInfo.unavailable.boundsWidth))
    }
}
