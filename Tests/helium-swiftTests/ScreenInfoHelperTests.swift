import XCTest
@testable import Helium

final class ScreenInfoHelperTests: XCTestCase {

    func testMainThreadReadMatchesUIScreen() {
        let info = ScreenInfoHelper.shared.current()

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
}
