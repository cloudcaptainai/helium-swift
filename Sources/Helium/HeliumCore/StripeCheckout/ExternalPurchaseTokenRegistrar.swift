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

        var key: String { scope + ":" + externalPurchaseId.lowercased() }

        func requestBody(apiKey: String) -> [String: Any] {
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
            return body
        }
    }

    private static let storageKey = "heliumPendingExternalPurchaseRegistrations"
    private static let maximumPendingCount = 50
    private let defaults: UserDefaults
    private let client: HeliumPaymentAPIClient
    private var pending: [Registration]
    private var inFlight: Set<String> = []
    private var retryTask: Task<Void, Never>?
    private var foregroundObserver: NSObjectProtocol?

    init(defaults: UserDefaults = .standard, client: HeliumPaymentAPIClient = .shared) {
        self.defaults = defaults
        self.client = client
        if let data = defaults.data(forKey: Self.storageKey),
           let registrations = try? JSONDecoder().decode([Registration].self, from: data) {
            pending = Array(registrations.suffix(Self.maximumPendingCount))
        } else {
            pending = []
        }
    }

    func start() {
#if canImport(UIKit) && !os(watchOS)
        if foregroundObserver == nil {
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil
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
                paywallSessionId: paywallSessionId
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
        if let retryTask { return retryTask }
        guard let apiKey = Helium.lastApiKeyUsed else { return nil }
        let baseURL = client.heliumBaseURL
        let scope = Self.scope(apiKey: apiKey, baseURL: baseURL)
        let registrations = pending.filter { $0.scope == scope && !inFlight.contains($0.key) }
        guard !registrations.isEmpty else { return nil }
        retryTask = Task {
            defer { retryTask = nil }
            for registration in registrations {
                guard Helium.lastApiKeyUsed == apiKey, client.heliumBaseURL == baseURL else { break }
#if canImport(UIKit) && !os(watchOS)
                guard UIApplication.shared.applicationState != .background else { break }
#endif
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
            defer { self.inFlight.remove(registration.key) }
            guard !Task.isCancelled else { return }
            do {
                try await self.client.post("apple/external-purchase-tokens", body: registration.requestBody(apiKey: apiKey), baseURL: baseURL)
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
            defaults.removeObject(forKey: Self.storageKey)
        } else if let data = try? JSONEncoder().encode(pending) {
            defaults.set(data, forKey: Self.storageKey)
        }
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
