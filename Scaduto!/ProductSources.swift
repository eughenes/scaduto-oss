// Copyright 2026 Eugenio Vacca
// SPDX-License-Identifier: Apache-2.0
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//
// Developed with assistance from OpenAI Codex.

import Foundation

struct ProductSourceConfiguration: Decodable {
    enum Kind: String, Decodable { case openFoodFacts, proxy }
    let id: String
    let name: String
    let kind: Kind
    let enabled: Bool
    let endpoint: URL
    let userAgent: String
    let timeout: Double
    let minimumInterval: Double

    static func load(bundle: Bundle = .main) throws -> [Self] {
        guard let values = bundle.object(forInfoDictionaryKey: "ProductSources") as? [[String: Any]] else {
            throw SourceError.configuration
        }
        // No arbitrary headers, passwords, query credentials or API keys in the app bundle.
        let allowed: Set<String> = ["id", "name", "kind", "enabled", "endpoint", "userAgent", "timeout", "minimumInterval"]
        guard values.allSatisfy({ Set($0.keys).isSubset(of: allowed) }) else { throw SourceError.configuration }
        let sources: [Self]
        do {
            // URL's JSON representation is a string, matching editable plist URL values.
            sources = try JSONDecoder().decode([Self].self, from: JSONSerialization.data(withJSONObject: values))
        } catch { throw SourceError.configuration }
        guard Set(sources.map(\.id)).count == sources.count else { throw SourceError.configuration }
        for source in sources { try source.validate() }
        return sources.filter(\.enabled)
    }

    func validate() throws {
        guard endpoint.scheme == "https", let host = endpoint.host, !host.isEmpty,
            endpoint.user == nil, endpoint.password == nil, endpoint.query == nil,
            endpoint.fragment == nil, endpoint.port == nil || endpoint.port == 443,
            !id.isEmpty, !name.isEmpty, !userAgent.isEmpty, userAgent.count <= 256,
            !userAgent.contains("\r"), !userAgent.contains("\n"),
            (1...30).contains(timeout), (4...300).contains(minimumInterval)
        else { throw SourceError.configuration }
        if kind == .openFoodFacts, host != "world.openfoodfacts.org" { throw SourceError.configuration }
    }
}

enum SourceError: Error, LocalizedError, Equatable {
    case configuration, invalidCode, network, rateLimit, invalidResponse, noSources, onlineAccessDisabled
    var errorDescription: String? {
        switch self {
        case .configuration: return L10n.text("Invalid source configuration.")
        case .invalidCode: return L10n.text("Unsupported code. Scan a valid EAN, UPC or GS1 code.")
        case .network: return L10n.text("Lookup failed. Check your connection or try again later.")
        case .rateLimit: return L10n.text("Too many requests. Wait a few seconds before trying again.")
        case .invalidResponse: return L10n.text("The source returned an invalid response.")
        case .noSources: return L10n.text("No sources are enabled.")
        case .onlineAccessDisabled:
            return L10n.text("Online search is off. Enable it in Settings → Privacy or enter the details manually.")
        }
    }
}

struct ProductLookupResult {
    let name: String
    let details: ProductDetails?
    let sourceName: String
    let attributionURL: URL?
    var imageURL: URL? = nil
}

protocol ProductSource {
    var configuration: ProductSourceConfiguration { get }
    func request(barcode: String) throws -> URLRequest
    func decode(_ data: Data, language: String) throws -> ProductLookupResult?
}

struct JSONProductSource: ProductSource {
    let configuration: ProductSourceConfiguration
    func request(barcode: String) throws -> URLRequest {
        try configuration.validate()
        guard BarcodeParser.isValidGTIN(barcode) else { throw SourceError.invalidCode }
        let endpoint = configuration.endpoint.appendingPathComponent(barcode)
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        if configuration.kind == .openFoodFacts {
            components.queryItems = [
                URLQueryItem(
                    name: "fields",
                    value:
                        "product_name,product_name_it,product_name_en,product_name_fr,product_name_de,product_name_es,brands,brand_owner,quantity,ingredients_text,ingredients_text_it,ingredients_text_en,ingredients_text_fr,ingredients_text_de,ingredients_text_es,allergens,allergens_tags,manufacturing_places,nutriments,serving_size,image_front_small_url"
                )
            ]
        }
        guard let url = components.url else { throw SourceError.configuration }
        var request = URLRequest(url: url, timeoutInterval: configuration.timeout)
        request.setValue(configuration.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    func decode(_ data: Data, language: String) throws -> ProductLookupResult? {
        struct Envelope: Decodable {
            struct Item: Decodable {
                let product_name: String?
                let product_name_it: String?
                let product_name_en: String?
                let product_name_fr: String?
                let product_name_de: String?
                let product_name_es: String?
                let brands: String?
                let brand_owner: String?
                let quantity: String?
                let ingredients_text: String?
                let ingredients_text_it: String?
                let ingredients_text_en: String?
                let ingredients_text_fr: String?
                let ingredients_text_de: String?
                let ingredients_text_es: String?
                let allergens: String?
                let allergens_tags: [String]?
                let manufacturing_places: String?
                let nutriments: APINutriments?
                let serving_size: String?
                let image_front_small_url: String?
            }
            let product: Item?
        }
        // Proxy adapters use the same deliberately small response schema.
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard let item = envelope.product else { return nil }
        let baseLanguage = Locale(identifier: language).language.languageCode?.identifier ?? "en"
        let localized: String?
        let ingredients: String?
        switch baseLanguage {
        case "it": localized = item.product_name_it; ingredients = item.ingredients_text_it
        case "fr": localized = item.product_name_fr; ingredients = item.ingredients_text_fr
        case "de": localized = item.product_name_de; ingredients = item.ingredients_text_de
        case "es": localized = item.product_name_es; ingredients = item.ingredients_text_es
        default: localized = item.product_name_en; ingredients = item.ingredients_text_en
        }
        guard
            let name = [localized, item.product_name].compactMap({ $0?.trimmingCharacters(in: .whitespacesAndNewlines) }).first(where: {
                !$0.isEmpty
            }), name.count <= 300
        else { return nil }
        func clean(_ text: String?, limit: Int = 2000) -> String? {
            guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return text.count > limit ? String(text.prefix(limit)) + "…" : text
        }
        var nutrition = item.nutriments?.facts
        nutrition?.servingSize = clean(item.serving_size, limit: 100)
        let details = ProductDetails(
            brand: clean(item.brands, limit: 300),
            brandOwner: clean(item.brand_owner, limit: 300),
            quantity: clean(item.quantity, limit: 100),
            ingredients: clean(ingredients) ?? clean(item.ingredients_text),
            allergens: clean(item.allergens) ?? clean(item.allergens_tags?.joined(separator: ", ")),
            manufacturingPlaces: clean(item.manufacturing_places, limit: 300),
            nutrition: nutrition?.isEmpty == false ? nutrition : nil)
        return ProductLookupResult(
            name: name, details: details, sourceName: configuration.name,
            attributionURL: configuration.kind == .openFoodFacts ? URL(string: "https://world.openfoodfacts.org/terms-of-use") : nil,
            imageURL: configuration.kind == .openFoodFacts ? item.image_front_small_url.flatMap(URL.init(string:)) : nil)
    }
}

/// Never follows a scanned URL or an API redirect, nor sends cookies or stored credentials.
final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// One device-only policy shared by every external product request, independently of UI.
@MainActor
enum OnlineProductAccess {
    static func isAllowed(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: "privacy.externalLookupAllowed")
    }
}

@MainActor
final class ProductLookupService {
    static let shared = ProductLookupService()
    private var lastRequest: [String: ContinuousClock.Instant] = [:]
    private var blockedUntil: [String: Date] = [:]
    private let session: URLSession
    private let sources: [ProductSourceConfiguration]?
    private let accessAllowed: @MainActor @Sendable () -> Bool

    init(
        sources: [ProductSourceConfiguration]? = nil, sessionConfiguration: URLSessionConfiguration? = nil,
        accessAllowed: @escaping @MainActor @Sendable () -> Bool = { OnlineProductAccess.isAllowed() }
    ) {
        self.accessAllowed = accessAllowed
        self.sources = sources
        let config = sessionConfiguration ?? URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForResource = 30
        session = URLSession(configuration: config, delegate: RejectRedirects(), delegateQueue: nil)
    }

    func lookup(_ barcode: String) async throws -> ProductLookupResult? {
        guard accessAllowed() else { throw SourceError.onlineAccessDisabled }
        guard BarcodeParser.isValidGTIN(barcode) else { throw SourceError.invalidCode }
        let configs = try sources ?? ProductSourceConfiguration.load()
        guard !configs.isEmpty else { throw SourceError.noSources }
        var lastError: Error?
        for config in configs {
            try Task.checkCancellation()
            if let blocked = blockedUntil[config.id], blocked > Date() {
                lastError = SourceError.rateLimit
                continue
            }
            while let last = lastRequest[config.id], last.duration(to: .now) < .seconds(config.minimumInterval) {
                try await ContinuousClock().sleep(until: last.advanced(by: .seconds(config.minimumInterval)))
                try Task.checkCancellation()
            }
            // Permission may have changed while this request waited in the rate limiter.
            guard accessAllowed() else { throw SourceError.onlineAccessDisabled }
            let source = JSONProductSource(configuration: config)
            let request = try source.request(barcode: barcode)
            lastRequest[config.id] = .now
            do {
                let (bytes, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse else { throw SourceError.invalidResponse }
                if http.statusCode == 404 { continue }
                if http.statusCode == 429 {
                    let seconds = Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 60
                    blockedUntil[config.id] = Date().addingTimeInterval(min(max(seconds, 60), 86400))
                    throw SourceError.rateLimit
                }
                guard http.statusCode == 200,
                    http.mimeType == "application/json", response.expectedContentLength <= 131072
                else { throw SourceError.invalidResponse }
                var data = Data()
                for try await byte in bytes {
                    try Task.checkCancellation()
                    guard data.count < 131072 else { throw SourceError.invalidResponse }
                    data.append(byte)
                }
                let language = Bundle.main.preferredLocalizations.first ?? "en"
                if let result = try source.decode(data, language: language) { return result }
            } catch is CancellationError { throw CancellationError() } catch { lastError = (error as? SourceError) ?? SourceError.network }
        }
        if let lastError { throw lastError }
        return nil
    }
}
