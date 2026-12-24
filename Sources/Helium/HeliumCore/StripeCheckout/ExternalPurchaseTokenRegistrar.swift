import Foundation
import CryptoKit
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

@MainActor
final class ExternalPurchaseTokenRegistrar {
    static let shared = ExternalPurchaseTokenRegistrar()

    private struct Registration: Codable {
        let scope: String
        let externalPurchaseId: String
        let token: String
        let tokenType: ExternalPurchaseTokenType
        let tokenCreationDate: Int64?
        let bundleId: String
        let environment: String
        let userId: String
        let persistentId: String
        let paywallSessionId: String?
        let paddleTransactionIds: [String]?

        var key: String { scope + ":" + externalPurchaseId.lowercased() }

        func requestBody(apiKey: String, registrationToken: String?) -> [String: Any] {
            var body: [String: Any] = [
                "apiKey": apiKey,
                "externalPurchaseId": externalPurchaseId,
                "token": token,
                "tokenType": tokenType.rawValue,
                "bundleId": bundleId,
                "environment": environment,
                "userId": userId,
                "persistentId": persistentId
            ]
            body["tokenCreationDate"] = tokenCreationDate
            body["paywallSessionId"] = paywallSessionId
            if let paddleTransactionIds, !paddleTransactionIds.isEmpty {
                body["paddleTransactionIds"] = paddleTransactionIds
            }
            if let registrationToken, !registrationToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                body["registrationToken"] = registrationToken
            }
            return body
        }
    }

    private static let storageKey = "heliumPendingExternalPurchaseRegistrations"
    private static let maximumPendingCount = 50
    private let storage: HeliumStorage
    private let client: HeliumPaymentAPIClient
    private var pending: [Registration]
    private var inFlight: Set<String> = []
    private var retryRequested: Set<String> = []
    private var retryPassRequested = false
    private var retryTask: Task<Void, Never>?
    private var foregroundObserver: NSObjectProtocol?

    init(storage: HeliumStorage = .shared, client: HeliumPaymentAPIClient = .shared) {
        self.storage = storage
        self.client = client
        let registrations: [Registration] = storage.codable(forKey: Self.storageKey) ?? []
        pending = Array(registrations.suffix(Self.maximumPendingCount))
    }

    func start() {
#if canImport(UIKit) && !os(watchOS)
        if foregroundObserver == nil {
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil
            ) { [weak self] _ in
                Task { @MainActor in self?.retryPendingRegistrations() }
            }
        }
#endif
        retryPendingRegistrations()
    }

    @discardableResult
    func register(
        _ tokens: [DecodedExternalPurchaseToken],
        bundleId: String,
        environment: String,
        userId: String,
        persistentId: String,
        paywallSessionId: String?,
        paddleTransactionIds: [String]? = nil,
        apiKey: String
    ) -> [Task<Void, Never>] {
        let baseURL = client.heliumBaseURL
        let scope = Self.scope(apiKey: apiKey, baseURL: baseURL)
        var registrations: [Registration] = []
        for token in tokens {
            let registration = Registration(
                scope: scope,
                externalPurchaseId: token.claims.externalPurchaseId,
                token: token.token,
                tokenType: token.type,
                tokenCreationDate: token.claims.tokenCreationDate,
                bundleId: bundleId,
                environment: environment,
                userId: userId,
                persistentId: persistentId,
                paywallSessionId: paywallSessionId,
                paddleTransactionIds: paddleTransactionIds
            )
            guard !pending.contains(where: { $0.key == registration.key }) else { continue }
            pending.append(registration)
            registrations.append(registration)
        }
        guard !registrations.isEmpty else { return [] }
        if pending.count > Self.maximumPendingCount {
            pending.removeFirst(pending.count - Self.maximumPendingCount)
        }
        persistPending()
        return registrations.compactMap { registration in
            send(registration, apiKey: apiKey, baseURL: baseURL)
        }
    }

    @discardableResult
    func retryPendingRegistrations() -> Task<Void, Never>? {
        retryPendingRegistrations(recordInFlight: true)
    }

    @discardableResult
    private func retryPendingRegistrations(recordInFlight: Bool) -> Task<Void, Never>? {
        guard let apiKey = Helium.lastApiKeyUsed else { return nil }
        let baseURL = client.heliumBaseURL
        let scope = Self.scope(apiKey: apiKey, baseURL: baseURL)
        let scopedRegistrations = pending.filter { $0.scope == scope }
        if recordInFlight {
            for registration in scopedRegistrations where inFlight.contains(registration.key) {
                retryRequested.insert(registration.key)
            }
        }
        if let retryTask {
            if !recordInFlight { retryPassRequested = true }
            return retryTask
        }
        let registrations = scopedRegistrations.filter { !inFlight.contains($0.key) }
        guard !registrations.isEmpty else { return nil }
        retryTask = Task {
            defer {
                retryTask = nil
                if retryPassRequested {
                    retryPassRequested = false
                    retryPendingRegistrations(recordInFlight: false)
                }
            }
            for registration in registrations {
                guard canRetry(apiKey: apiKey, baseURL: baseURL) else { break }
                await send(registration, apiKey: apiKey, baseURL: baseURL)?.value
            }
        }
        return retryTask
    }

    @discardableResult
    private func send(_ registration: Registration, apiKey: String, baseURL: String) -> Task<Void, Never>? {
        guard pending.contains(where: { $0.key == registration.key }), inFlight.insert(registration.key).inserted else {
            return nil
        }
        return ExternalPurchaseRegistrationBackgroundTask().run {
            defer {
                self.inFlight.remove(registration.key)
                if self.retryRequested.remove(registration.key) != nil,
                   self.pending.contains(where: { $0.key == registration.key }),
                   self.canRetry(apiKey: apiKey, baseURL: baseURL) {
                    self.retryPendingRegistrations(recordInFlight: false)
                }
            }
            guard !Task.isCancelled else { return }
            do {
                let registrationToken = self.registrationToken(apiKey: apiKey, baseURL: baseURL)
                let body = registration.requestBody(apiKey: apiKey, registrationToken: registrationToken)
                try await self.client.post("apple/external-purchase-tokens", body: body, baseURL: baseURL)
            } catch HeliumPaymentAPIError.serverError(let statusCode, _)
                where (400..<500).contains(statusCode) && statusCode != 408 && statusCode != 429 {
                // A retry cannot fix a rejected registration.
            } catch {
                return
            }
            self.pending.removeAll { $0.key == registration.key }
            self.persistPending()
        }
    }

    private func persistPending() {
        if pending.isEmpty {
            storage.remove(forKey: Self.storageKey)
        } else {
            storage.setCodable(pending, forKey: Self.storageKey)
        }
    }

    private func canRetry(apiKey: String, baseURL: String) -> Bool {
#if canImport(UIKit) && !os(watchOS)
        guard UIApplication.shared.applicationState != .background else { return false }
#endif
        return isCurrentScope(apiKey: apiKey, baseURL: baseURL)
    }

    private func registrationToken(apiKey: String, baseURL: String) -> String? {
        guard isCurrentScope(apiKey: apiKey, baseURL: baseURL) else { return nil }
        return HeliumFetchedConfigManager.shared.fetchedConfig?.externalPurchaseRegistrationToken
    }

    private func isCurrentScope(apiKey: String, baseURL: String) -> Bool {
        Helium.lastApiKeyUsed == apiKey && client.heliumBaseURL == baseURL
    }

    private static func scope(apiKey: String, baseURL: String) -> String {
        // Don't persist credentials or replay registrations to another endpoint or tenant.
        SHA256.hash(data: Data((baseURL + "\n" + apiKey).utf8))
            .map { String(format: "%02x", Int($0)) }
            .joined()
    }
}

@MainActor
private final class ExternalPurchaseRegistrationBackgroundTask {
#if canImport(UIKit) && !os(watchOS)
    private var identifier: UIBackgroundTaskIdentifier = .invalid
#endif
    private var task: Task<Void, Never>?

    func run(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
#if canImport(UIKit) && !os(watchOS)
        identifier = UIApplication.shared.beginBackgroundTask(withName: "Helium external purchase registration") { [weak self] in
            self?.task?.cancel()
            self?.end()
        }
#endif
        let task = Task {
            defer { end() }
            await operation()
        }
        self.task = task
        return task
    }

    private func end() {
#if canImport(UIKit) && !os(watchOS)
        if identifier != .invalid {
            let taskIdentifier = identifier
            identifier = .invalid
            UIApplication.shared.endBackgroundTask(taskIdentifier)
        }
#endif
        task = nil
    }
}
