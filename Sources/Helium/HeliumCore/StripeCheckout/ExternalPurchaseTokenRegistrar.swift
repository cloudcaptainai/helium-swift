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
        var paddleTransactionIds: [String]?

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
        var seen = Set<String>()
        let transactionIds = (paddleTransactionIds ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        var uploads: [(key: String, isRetry: Bool)] = []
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
                paddleTransactionIds: transactionIds.isEmpty ? nil : transactionIds
            )
            if let index = pending.firstIndex(where: { $0.key == registration.key }) {
                let existingIds = pending[index].paddleTransactionIds ?? []
                let existing = Set(existingIds)
                let added = transactionIds.filter { !existing.contains($0) }
                guard !added.isEmpty else { continue }
                pending[index].paddleTransactionIds = existingIds + added
                if inFlight.contains(registration.key) {
                    retryRequested.insert(registration.key)
                }
                uploads.append((registration.key, true))
            } else {
                pending.append(registration)
                uploads.append((registration.key, false))
            }
        }
        guard !uploads.isEmpty else { return [] }
        if pending.count > Self.maximumPendingCount {
            pending.removeFirst(pending.count - Self.maximumPendingCount)
        }
        persistPending()
        return uploads.compactMap { upload in
            send(upload.key, apiKey: apiKey, baseURL: baseURL, isRetry: upload.isRetry)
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
            if !scopedRegistrations.isEmpty { retryPassRequested = true }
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
                await send(registration.key, apiKey: apiKey, baseURL: baseURL, isRetry: true)?.value
            }
        }
        return retryTask
    }

    @discardableResult
    private func send(_ key: String, apiKey: String, baseURL: String, isRetry: Bool) -> Task<Void, Never>? {
        guard let registration = pending.first(where: { $0.key == key }), inFlight.insert(key).inserted else {
            return nil
        }
        return ExternalPurchaseRegistrationBackgroundTask().run {
            defer {
                self.inFlight.remove(key)
                if self.retryRequested.remove(key) != nil,
                   self.pending.contains(where: { $0.key == key }),
                   self.canRetry(apiKey: apiKey, baseURL: baseURL) {
                    self.retryPendingRegistrations(recordInFlight: false)
                }
            }
            guard !Task.isCancelled else { return }
            let outcome: ExternalPurchaseTokenRegistrationOutcomeKind
            let httpStatus: Int?
            do {
                let registrationToken = self.registrationToken(apiKey: apiKey, baseURL: baseURL)
                let body = registration.requestBody(apiKey: apiKey, registrationToken: registrationToken)
                httpStatus = try await self.client.post("apple/external-purchase-tokens", body: body, baseURL: baseURL)
                outcome = .succeeded
            } catch HeliumPaymentAPIError.serverError(let statusCode, _) {
                httpStatus = statusCode > 0 ? statusCode : nil
                outcome = statusCode == 400 || statusCode == 422 ? .dropped : .queuedRetry
            } catch {
                httpStatus = nil
                outcome = .queuedRetry
            }
            if outcome != .queuedRetry {
                self.pending.removeAll { $0.key == key && $0.paddleTransactionIds == registration.paddleTransactionIds }
                self.persistPending()
            }
            HeliumObservabilityManager.shared.track(
                ExternalPurchaseTokenRegistrationCompleted(
                    tokenType: registration.tokenType,
                    outcome: outcome,
                    httpStatus: httpStatus,
                    isRetry: isRetry,
                    transactionIdCount: registration.paddleTransactionIds?.count ?? 0
                ),
                scope: nil
            )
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
