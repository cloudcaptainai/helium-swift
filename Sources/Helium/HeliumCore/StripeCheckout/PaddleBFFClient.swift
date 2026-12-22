import Foundation

public enum PaddleBFFError: LocalizedError {
    case requestFailed(statusCode: Int, rawBody: String)

    public var errorDescription: String? {
        switch self {
        case .requestFailed(let statusCode, let rawBody):
            return "Paddle BFF request failed (\(statusCode)): \(rawBody)"
        }
    }
}

public struct PaddleTransactionCheckoutResult {
    public let rawBody: Data
    public let checkoutId: String
    public let transactionId: String
    public let sandbox: Bool

    init(rawBody: Data, checkoutId: String, transactionId: String, sandbox: Bool = false) {
        self.rawBody = rawBody
        self.checkoutId = checkoutId
        self.transactionId = transactionId
        self.sandbox = sandbox
    }
}

final class PaddleBFFClient {

    static let prodSourcePageOrigin = "https://bundles.clickthrough.to"
    private static let sandboxSourcePageOrigin = "https://bundles-staging.clickthrough.to"

    private static let prodCheckoutBaseURL = "https://checkout-service.paddle.com"
    private static let sandboxCheckoutBaseURL = "https://sandbox-checkout-service.paddle.com"

    private let urlSession: URLSession

    init(urlSession: URLSession = .shared) {
        self.urlSession = urlSession
    }

    func createTransactionCheckout(
        transactionId: String,
        paddleClientToken: String,
        iosBundleId: String?,
        locale: String? = nil
    ) async throws -> PaddleTransactionCheckoutResult {
        let baseURL = paddleCheckoutBaseURL(for: paddleClientToken)
        let sourcePage = paddleSourcePage(for: paddleClientToken, iosBundleId: iosBundleId)
        let resolvedLocale: String
        if let locale {
            resolvedLocale = Self.normalizedPaddleLocale(from: [locale])
        } else {
            resolvedLocale = Self.normalizedPaddleLocale()
        }

        guard let url = URL(string: baseURL + "/transaction-checkout") else {
            throw PaddleBFFError.requestFailed(statusCode: 0, rawBody: "Failed to construct URL from \(baseURL)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(paddleClientToken, forHTTPHeaderField: "Paddle-Clienttoken")

        let body: [String: Any] = [
            "data": [
                "settings": [
                    "theme": "light",
                    "locale": resolvedLocale,
                    "display_mode": "inline",
                    "variant": "express",
                    "source_page": sourcePage,
                    "referrer": sourcePage,
                ],
                "transaction_id": transactionId,
            ],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await urlSession.data(for: request)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0

        guard 200..<300 ~= statusCode else {
            let raw = String(data: data, encoding: .utf8) ?? ""
            throw PaddleBFFError.requestFailed(statusCode: statusCode, rawBody: raw)
        }

        let envelope = try JSONDecoder().decode(BFFResponseEnvelope.self, from: data)
        return PaddleTransactionCheckoutResult(
            rawBody: data,
            checkoutId: envelope.data.id,
            transactionId: envelope.data.transactionId,
            sandbox: Self.isSandboxClientToken(paddleClientToken)
        )
    }

    // MARK: - Locale normalization

    private static let supportedSimpleLocales: Set<String> = [
        "ar", "da", "nl", "en", "fr", "de", "it", "ja", "ko",
        "pl", "ru", "es", "sv", "tr",
    ]

    /// Maps an ordered list of BCP-47 language tags to Paddle Checkout's
    /// documented `locale` enum, defaulting to `"en"` when none match.
    static func normalizedPaddleLocale(
        from preferredLanguages: [String] = Locale.preferredLanguages
    ) -> String {
        for language in preferredLanguages {
            if let mapped = normalizedPaddleLocale(for: language) {
                return mapped
            }
        }
        return "en"
    }

    static func normalizedPaddleLocale(for identifier: String) -> String? {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let subtags = trimmed
            .replacingOccurrences(of: "_", with: "-")
            .split(separator: "-")
            .map { $0.lowercased() }
        guard let lang = subtags.first, !lang.isEmpty else { return nil }

        switch lang {
        case "zh":
            let remainder = subtags.dropFirst()
            if remainder.contains("hans") { return "zh-Hans" }
            if remainder.contains("hant") { return "zh-TW" }
            let traditionalRegions: Set<String> = ["tw", "hk", "mo"]
            return remainder.contains(where: { traditionalRegions.contains($0) })
                ? "zh-TW"
                : "zh-Hans"
        case "pt":
            return subtags.dropFirst().contains("br") ? "pt-BR" : "pt"
        case "nb", "nn", "no":
            return "no"
        default:
            return supportedSimpleLocales.contains(lang) ? lang : nil
        }
    }

    // MARK: - URL/source-page helpers

    static func isSandboxClientToken(_ clientToken: String) -> Bool {
        return clientToken.hasPrefix("test_")
    }

    private func paddleCheckoutBaseURL(for clientToken: String) -> String {
        return Self.isSandboxClientToken(clientToken)
            ? Self.sandboxCheckoutBaseURL
            : Self.prodCheckoutBaseURL
    }

    private func paddleSourcePage(for clientToken: String, iosBundleId: String?) -> String {
        let origin = Self.isSandboxClientToken(clientToken)
            ? Self.sandboxSourcePageOrigin
            : Self.prodSourcePageOrigin
        guard let trimmed = iosBundleId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return origin
        }
        guard var components = URLComponents(string: origin) else {
            return origin
        }
        // URLQueryItem (not addingPercentEncoding(.urlQueryAllowed)) —
        // the "allowed" set leaves ?&=+ unescaped, which would break
        // Paddle's source_page allow-list validation for odd bundle ids.
        components.queryItems = [
            URLQueryItem(name: "helium_ios_bundle_id", value: trimmed)
        ]
        return components.string ?? origin
    }

    // MARK: - Internal decode envelope

    private struct BFFResponseEnvelope: Decodable {
        let data: PaddleData

        struct PaddleData: Decodable {
            let id: String
            let transactionId: String

            enum CodingKeys: String, CodingKey {
                case id
                case transactionId = "transaction_id"
            }
        }
    }
}
