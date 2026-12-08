import XCTest
@testable import Helium

final class InitializationIdentifyTests: XCTestCase {
    @MainActor
    func testColdInitializeIdentifyUsesUnavailableScreenInfoWhileMainThreadIsBusy() async throws {
        let analytics = Analytics(configuration: SegmentConfiguration(writeKey: UUID().uuidString)
            .trackApplicationLifecycleEvents(false)
            .autoAddSegmentDestination(false)
            .storageMode(.memory(10)))
        let manager = HeliumAnalyticsManager(makeInitializationAnalytics: { _ in analytics })
        let identified = DispatchSemaphore(value: 0)
        let subscription = analytics.store.subscribe(
            analytics,
            queue: DispatchQueue(label: "com.helium.tests.initializationIdentify")
        ) { (state: UserInfo) in
            if state.traits != nil { identified.signal() }
        }
        defer { analytics.store.unsubscribe(identifier: subscription) }

        ApplePayHelper.shared.setCanMakePaymentsForTesting(false)
        defer { ApplePayHelper.shared.setCanMakePaymentsForTesting(nil) }
        ScreenInfoHelper.shared.resetForTesting()
        defer { ScreenInfoHelper.shared.warmUp() }

        manager.logInitializeEvent()
        let result = identified.wait(timeout: .now() + 5)
        await manager.drainInitializationQueueForTesting()
        guard result == .success else {
            XCTFail("Initialization identify did not complete while the main thread was busy")
            return
        }

        let traits: CodableUserContext = try XCTUnwrap(analytics.traits())
        XCTAssertEqual(traits.screenInfo.scale, CodableScreenInfo.unavailable.scale)
        XCTAssertEqual(traits.screenInfo.boundsWidth, CodableScreenInfo.unavailable.boundsWidth)
        XCTAssertEqual(traits.screenInfo.isDarkModeEnabled, CodableScreenInfo.unavailable.isDarkModeEnabled)
    }
}
