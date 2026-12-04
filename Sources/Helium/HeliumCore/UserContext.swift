//
//  UserContext.swift
//  Helium
//
//  Created by Anish Doshi on 8/1/24.
//

import Foundation
import UIKit

struct CodableLocale: Codable {
    var currentCountry: String?
    var currentCurrency: String?
    var currentCurrencySymbol: String?
    var currentLanguage: String?
    var preferredLanguages: [String]?
    var currentTimeZone: TimeZone?
    var currentTimeZoneName: String?
    var decimalSeparator: String?
    var usesMetricSystem: Bool
    var storeCountryCode: String?  // 2-letter alpha-2 code
    var storefrontId: String?
    var storefrontCurrency: String?
}

struct CodableScreenInfo: Codable {
    var brightness: Float
    var nativeBoundsWidth: Int
    var nativeBoundsHeight: Int
    var nativeScale: Float
    var boundsWidth: Int
    var boundsHeight: Int
    var scale: Int
    var isDarkModeEnabled: Bool

    static let unavailable = CodableScreenInfo(
        brightness: -1,
        nativeBoundsWidth: -1,
        nativeBoundsHeight: -1,
        nativeScale: -1,
        boundsWidth: -1,
        boundsHeight: -1,
        scale: -1,
        isDarkModeEnabled: false
    )
}

class ScreenInfoHelper {
    static let shared = ScreenInfoHelper()

    @HeliumAtomic private var cached: CodableScreenInfo?

    private init() {}

    func warmUp() {
        if Thread.isMainThread {
            cached = Self.readFromMainThread()
        } else {
            DispatchQueue.main.async { self.cached = Self.readFromMainThread() }
        }
    }

    func refreshOnMain() async {
        await MainActor.run { cached = Self.readFromMainThread() }
    }

    func resetForTesting() {
        cached = nil
    }

    // UIScreen is main-thread-only UIKit API, so off-main callers get the last main-thread snapshot rather than a sync hop that could deadlock.
    func current() -> CodableScreenInfo {
        if Thread.isMainThread {
            let info = Self.readFromMainThread()
            cached = info
            return info
        }
        warmUp()
        return cached ?? .unavailable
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

struct CodableApplicationInfo: Codable {
    var version: String?
    var build: String?
    var completeAppVersion: String?
    var appDisplayName: String?
    var platform: String
    var heliumSdk: String
    var heliumSdkVersion: String
    var heliumWrapperSdkVersion: String
    var purchaseDelegate: String
    var environment: String
    var latestInstallTimestamp: String?
    var firstInstallTimestamp: String?
    var testingPurchaseHandlerSet: Bool
    var testingRestoreHandlerSet: Bool
    var testingIntroOfferEligibilitySet: Bool
    var webCheckoutAccountOverride: String?
}

struct CodableDeviceInfo: Codable {
    var currentDeviceIdentifier: String?
    var orientation: Int
    var systemName: String
    var systemVersion: String
    var deviceModel: String
    var userInterfaceIdiom: String
}

func createApplicationInfo() -> CodableApplicationInfo {
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    
    let completeAppVersion: String?
    if let version = version, let build = build {
        completeAppVersion = "\(version) (\(build))"
    } else {
        completeAppVersion = nil
    }
    
    let appDisplayName: String?
    if let displayName = Bundle.main.displayName {
        appDisplayName = displayName;
    } else {
        appDisplayName = nil;
    }
    
    var latestInstallTime: String? = nil
    if let latestInstallDate = AppReceiptsHelper.shared.getDocumentsDirectoryCreationDate() {
        latestInstallTime = formatAsTimestamp(date: latestInstallDate)
    }
    
    var firstInstallTime: String? = nil
    if let installDate = AppReceiptsHelper.shared.getFirstInstallTime() {
        firstInstallTime = formatAsTimestamp(date: installDate)
    }
    
    return CodableApplicationInfo(
        version: version,
        build: build,
        completeAppVersion: completeAppVersion,
        appDisplayName: appDisplayName,
        platform: HeliumSdkConfig.shared.heliumPlatform,
        heliumSdk: HeliumSdkConfig.shared.heliumSdk,
        heliumSdkVersion: HeliumSdkConfig.shared.heliumSdkVersion,
        heliumWrapperSdkVersion: HeliumSdkConfig.shared.heliumWrapperSdkVersion,
        purchaseDelegate: HeliumSdkConfig.shared.purchaseDelegate,
        environment: AppReceiptsHelper.shared.getEnvironment(),
        latestInstallTimestamp: latestInstallTime,
        firstInstallTimestamp: firstInstallTime,
        testingPurchaseHandlerSet: Helium.testing.purchaseHandler != nil,
        testingRestoreHandlerSet: Helium.testing.restoreHandler != nil,
        testingIntroOfferEligibilitySet: Helium.testing.introOfferEligibility != nil,
        webCheckoutAccountOverride: Helium.testing.webCheckoutAccountOverrideRequestValue
    )
}

public struct CodableUserContext: Codable {
    var locale: CodableLocale
    var screenInfo: CodableScreenInfo
    var deviceInfo: CodableDeviceInfo
    var applicationInfo: CodableApplicationInfo
    var isLowPowerMode: Bool
    var isApplePayAvailable: Bool
    var hasCustomUserId: Bool? = nil
    var thirdPartyAnalyticsAnonymousId: String? = nil
    var heliumFirstSeenDate: String
    var userSeed: Int
    var additionalParams: HeliumUserTraits
    
    public func buildRequestPayload() -> [String: Any] {
        let localeDict: [String: Any] = [
            "currentCountry": self.locale.currentCountry ?? "",
            "currentCurrency": self.locale.currentCurrency ?? "",
            "currentCurrencySymbol": self.locale.currentCurrencySymbol ?? "",
            "preferredLanguages": self.locale.preferredLanguages ?? [],
            "currentLanguage": self.locale.currentLanguage ?? "",
            "currentTimeZone": self.locale.currentTimeZone?.identifier ?? "",
            "currentTimeZoneName": self.locale.currentTimeZoneName ?? "",
            "decimalSeparator": self.locale.decimalSeparator ?? "",
            "usesMetricSystem": self.locale.usesMetricSystem,
            "storeCountryCode": self.locale.storeCountryCode ?? "",
            "iosStoreCountryCode": AppStoreCountryHelper.shared.getStoreCountryCode3() ?? "",
            "storefrontId": locale.storefrontId ?? "",
            "storefrontCurrency": locale.storefrontCurrency ?? ""
        ]
        
        let nativeBoundsDict: [String: Any] = [
            "x": 0,
            "y": 0,
            "width": self.screenInfo.nativeBoundsWidth,
            "height": self.screenInfo.nativeBoundsHeight
        ]
        
        let boundsDict: [String: Any] = [
            "x": 0,
            "y": 0,
            "width": self.screenInfo.boundsWidth,
            "height": self.screenInfo.boundsHeight
        ]
        
        let screenInfoDict: [String: Any] = [
            "brightness": self.screenInfo.brightness,
            "nativeBounds": nativeBoundsDict,
            "nativeBoundsWidth": self.screenInfo.nativeBoundsWidth,
            "nativeBoundsHeight": self.screenInfo.nativeBoundsHeight,
            "nativeScale": self.screenInfo.nativeScale,
            "bounds": boundsDict,
            "boundsWidth": self.screenInfo.boundsWidth,
            "boundsHeight": self.screenInfo.boundsHeight,
            "scale": self.screenInfo.scale,
            "isDarkModeEnabled": self.screenInfo.isDarkModeEnabled
        ]
        
        let deviceInfoDict: [String: Any] = [
            "currentDeviceIdentifier": self.deviceInfo.currentDeviceIdentifier ?? "",
            "orientation": self.deviceInfo.orientation,
            "systemName": self.deviceInfo.systemName,
            "systemVersion": self.deviceInfo.systemVersion,
            "deviceModel": self.deviceInfo.deviceModel,
            "userInterfaceIdiom": self.deviceInfo.userInterfaceIdiom
        ]
        
        var applicationInfoDict: [String: Any] = [
            "version": self.applicationInfo.version ?? "",
            "build": self.applicationInfo.build ?? "",
            "completeAppVersion": self.applicationInfo.completeAppVersion ?? "",
            "appDisplayName": self.applicationInfo.appDisplayName ?? "",
            "platform": self.applicationInfo.platform,
            "heliumSdk": self.applicationInfo.heliumSdk,
            "heliumSdkVersion": self.applicationInfo.heliumSdkVersion,
            "heliumWrapperSdkVersion": self.applicationInfo.heliumWrapperSdkVersion,
            "purchaseDelegate": self.applicationInfo.purchaseDelegate,
            "environment": self.applicationInfo.environment,
            "latestInstallTimestamp": self.applicationInfo.latestInstallTimestamp ?? "",
            "firstInstallTimestamp": self.applicationInfo.firstInstallTimestamp ?? "",
            "testingPurchaseHandlerSet": self.applicationInfo.testingPurchaseHandlerSet,
            "testingRestoreHandlerSet": self.applicationInfo.testingRestoreHandlerSet,
            "testingIntroOfferEligibilitySet": self.applicationInfo.testingIntroOfferEligibilitySet
        ]
        if let webCheckoutAccountOverride = self.applicationInfo.webCheckoutAccountOverride {
            applicationInfoDict["webCheckoutAccountOverride"] = webCheckoutAccountOverride
        }
        
        return [
            "heliumSessionId": HeliumIdentityManager.shared.getHeliumSessionId(),
            "heliumInitializeId": HeliumIdentityManager.shared.heliumInitializeId,
            "heliumPersistentId": HeliumIdentityManager.shared.getHeliumPersistentId(),
            "userId": HeliumIdentityManager.shared.getResolvedUserId(),
            "hasCustomUserId": HeliumIdentityManager.shared.hasCustomUserId(),
            "thirdPartyAnalyticsAnonymousId": HeliumIdentityManager.shared.getThirdPartyAnalyticsAnonymousId() ?? "",
            "rcUserId": HeliumIdentityManager.shared.revenueCatAppUserId ?? "",
            "stripeCustomerId": HeliumIdentityManager.shared.getStripeCustomerId() ?? "",
            "paddleCustomerId": HeliumIdentityManager.shared.getPaddleCustomerId() ?? "",
            "organizationId": HeliumFetchedConfigManager.shared.getOrganizationID() ?? "unknown",
            "appTransactionId": HeliumIdentityManager.shared.appTransactionID ?? "",
            "locale": localeDict,
            "screenInfo": screenInfoDict,
            "deviceInfo": deviceInfoDict,
            "applicationInfo": applicationInfoDict,
            "experimentAllocationHistory": ExperimentAllocationTracker.shared.buildAllocationHistoryRequestPayload(),
            "isLowPowerMode": isLowPowerMode,
            "isApplePayAvailable": isApplePayAvailable,
            "isStripeApplePayAvailable": ApplePayHelper.shared.getStripeApplePayAvailable(),
            "heliumFirstSeenDate": heliumFirstSeenDate,
            "isFirstHeliumSession": HeliumIdentityManager.shared.isFirstHeliumSession,
            "userSeed": userSeed,
            "additionalParams": self.additionalParams.dictionaryRepresentation,
            "paddleCheckoutEligible": ApplePayHelper.shared.isPaddleCheckoutEligible(),
            "stripeCheckoutEligible": ApplePayHelper.shared.isStripeCheckoutEligible(),
            "hasApplePayCreditCard": ApplePayHelper.shared.hasApplePayCreditCard(),
            "hasApplePayDebitCard": ApplePayHelper.shared.hasApplePayDebitCard(),
            "webApplePayReadiness": WebApplePayAvailability.shared.readiness().rawValue
        ]
    }

    // Derive the language from the user's top preferred language rather than
    // Locale.current, which is constrained to the host app's localizations and
    // can disagree with the language Helium paywalls actually render.
    static func resolveCurrentLanguage() -> String? {
        if let preferred = Locale.preferredLanguages.first,
           let code = Locale(identifier: preferred).languageCode {
            return code
        }
        return Locale.current.languageCode
    }

    static func create(userTraits: HeliumUserTraits?) -> CodableUserContext {

        let locale = CodableLocale(
            currentCountry: Locale.current.regionCode,
            currentCurrency: Locale.current.currencyCode,
            currentCurrencySymbol: Locale.current.currencySymbol,
            currentLanguage: resolveCurrentLanguage(),
            preferredLanguages: Locale.preferredLanguages,
            currentTimeZone: TimeZone.current,
            currentTimeZoneName: TimeZone.current.identifier,
            decimalSeparator: Locale.current.decimalSeparator,
            usesMetricSystem: Locale.current.usesMetricSystem,
            storeCountryCode: AppStoreCountryHelper.shared.getStoreCountryCode(),
            storefrontId: AppStoreCountryHelper.shared.getStorefrontId(),
            storefrontCurrency: AppStoreCountryHelper.shared.getStorefrontCurrency()
        )

        let screenInfo = ScreenInfoHelper.shared.current()
        
        let applicationInfo = createApplicationInfo()

        let deviceInfo = CodableDeviceInfo(
            currentDeviceIdentifier: UIDevice.current.identifierForVendor?.uuidString,
            orientation: UIDevice.current.orientation.rawValue,
            systemName: UIDevice.current.systemName,
            systemVersion: UIDevice.current.systemVersion,
            deviceModel: DeviceHelpers.current.getDeviceModel(),
            userInterfaceIdiom: String(describing: UIDevice.current.userInterfaceIdiom)
        )

        return CodableUserContext(
            locale: locale,
            screenInfo: screenInfo,
            deviceInfo: deviceInfo,
            applicationInfo: applicationInfo,
            isLowPowerMode: LowPowerModeHelper.shared.isLowPowerModeEnabled(),
            isApplePayAvailable: ApplePayHelper.shared.canMakePayments(),
            heliumFirstSeenDate: HeliumIdentityManager.shared.getHeliumFirstSeenDate(),
            userSeed: HeliumIdentityManager.shared.getUserSeed(),
            additionalParams: userTraits ?? HeliumUserTraits([:])
        )
    }
}

extension Bundle {
    var displayName: String? {
        return object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
    }
}

extension CGFloat {
    func toInt() -> Int? {
        if self >= CGFloat(Int.min) && self <= CGFloat(Int.max) {
            return Int(self)
        } else {
            return nil
        }
    }
}
