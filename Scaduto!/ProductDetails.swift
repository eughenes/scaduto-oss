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
import SwiftUI

enum Nutrient: String, CaseIterable, Identifiable {
    case energyKcal = "energy-kcal"
    case energyKJ = "energy-kj"
    case fat
    case saturatedFat = "saturated-fat"
    case carbohydrates, sugars, fiber, proteins, salt, sodium
    var id: String { rawValue }
    var title: String {
        switch self {
        case .energyKcal, .energyKJ: return L10n.text("Energy")
        case .fat: return L10n.text("Fat")
        case .saturatedFat: return L10n.text("of which saturates")
        case .carbohydrates: return L10n.text("Carbohydrates")
        case .sugars: return L10n.text("of which sugars")
        case .fiber: return L10n.text("Fibre")
        case .proteins: return L10n.text("Protein")
        case .salt: return L10n.text("Salt")
        case .sodium: return L10n.text("Sodium")
        }
    }
    var unit: String {
        switch self {
        case .energyKcal: return "kcal"
        case .energyKJ: return "kJ"
        default: return "g"
        }
    }
}

struct NutritionFacts: Codable, Equatable {
    var per100: [String: Double] = [:]
    var perServing: [String: Double] = [:]
    var servingSize: String?
    var includesLabelValues: Bool?
    var isEmpty: Bool { per100.isEmpty && perServing.isEmpty }

    // Keep declared values intact; derive only for display, so a later declared salt value wins.
    static func saltEquivalent(in values: [String: Double]) -> Double? {
        if let salt = values["salt"], salt.isFinite, salt >= 0 { return salt }
        guard let sodium = values["sodium"], sodium.isFinite, sodium >= 0 else { return nil }
        let salt = sodium * 2.5
        return salt.isFinite ? salt : nil
    }

    func addingLabelValues(_ values: [String: Double], basis: NutritionBasis, servingSize incomingSize: String?) -> NutritionFacts? {
        var updated = self
        if basis == .serving {
            guard let size = incomingSize?.trimmingCharacters(in: .whitespacesAndNewlines), !size.isEmpty else { return nil }
            func normalizedSize(_ value: String?) -> String? {
                value?.lowercased().filter { !$0.isWhitespace }
            }
            // A different/unknown serving must never be merged with an existing serving.
            if !perServing.isEmpty && normalizedSize(servingSize) != normalizedSize(size) { return nil }
            updated.servingSize = String(size.prefix(100))
        }
        var added = false
        for (key, value) in values {
            guard let nutrient = Nutrient(rawValue: key), value.isFinite, value >= 0,
                !(basis == .per100 && nutrient.unit == "g" && value > 100)
            else { continue }
            if basis == .per100 && updated.per100[key] == nil {
                updated.per100[key] = value
                added = true
            }
            if basis == .serving && updated.perServing[key] == nil {
                updated.perServing[key] = value
                added = true
            }
        }
        if added { updated.includesLabelValues = true }
        return updated
    }
}

struct ProductDetails: Codable, Equatable {
    var brand: String?
    // A brand/brand owner is not necessarily the manufacturer.
    var manufacturer: String?
    var brandOwner: String?
    var quantity: String?
    var ingredients: String?
    var allergens: String?
    var manufacturingPlaces: String?
    var nutrition: NutritionFacts?

    var excludingFoodInformation: ProductDetails {
        var copy = self
        copy.ingredients = nil
        copy.allergens = nil
        copy.nutrition = nil
        return copy
    }
}

/// Only normalized as-sold values are consumed; prepared/raw-entry values are not mixed in.
struct APINutriments: Decodable {
    let facts: NutritionFacts
    private struct Key: CodingKey {
        let stringValue: String
        init(_ value: String) { stringValue = value }
        init?(stringValue: String) { self.stringValue = stringValue }
        var intValue: Int? { nil }
        init?(intValue: Int) { return nil }
    }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        func number(_ key: String) -> Double? {
            let value: Double?
            if let n = try? container.decode(Double.self, forKey: Key(key)) {
                value = n
            } else if let text = try? container.decode(String.self, forKey: Key(key)) {
                value = Double(text)
            } else {
                return nil
            }
            guard let value, value.isFinite, value >= 0 else { return nil }
            return value
        }
        var facts = NutritionFacts()
        for nutrient in Nutrient.allCases {
            for suffix in ["100g", "serving"] {
                var value = number("\(nutrient.rawValue)_\(suffix)")
                if value == nil && nutrient == .energyKJ { value = number("energy_\(suffix)") }
                guard let value else { continue }
                // More than 100 g of a macronutrient per 100 g/ml is invalid source data.
                if suffix == "100g" && nutrient.unit == "g" && value > 100 { continue }
                if suffix == "100g" { facts.per100[nutrient.rawValue] = value } else { facts.perServing[nutrient.rawValue] = value }
            }
        }
        self.facts = facts
    }
}

struct ProductDetailsSections: View {
    let details: ProductDetails
    var isFood = true
    var showSourceNotice = true
    var onScanNutrition: (() -> Void)?
    var onEnterNutrition: (() -> Void)?
    var ingredientsText: Binding<String>? = nil
    var allergensText: Binding<String>? = nil
    var body: some View {
        if [details.brand, details.manufacturer, details.brandOwner, details.quantity, details.manufacturingPlaces].contains(where: {
            $0 != nil
        }) {
            Section(L10n.text("Product information")) {
                detail("Brand", details.brand)
                detail("Manufacturer", details.manufacturer)
                detail("Brand owner", details.brandOwner)
                detail("Pack size", details.quantity)
                detail("Manufacturing locations", details.manufacturingPlaces)
            }
        }
        if isFood {
            if let ingredientsText {
                Section(L10n.text("Ingredients")) {
                    EditableTextField(L10n.text("Ingredients"), text: ingredientsText, axis: .vertical)
                        .accessibilityLabel(L10n.text("Ingredients"))
                        .accessibilityIdentifier("product.ingredients")
                }
            } else if let ingredients = details.ingredients {
                Section(L10n.text("Ingredients")) { Text(ingredients).textSelection(.enabled) }
            }
            if let allergensText {
                Section(L10n.text("Declared allergens")) {
                    EditableTextField(L10n.text("Declared allergens"), text: allergensText, axis: .vertical)
                        .accessibilityLabel(L10n.text("Declared allergens"))
                        .accessibilityIdentifier("product.allergens")
                }
            } else if let allergens = details.allergens {
                Section(L10n.text("Declared allergens")) { Text(allergens).textSelection(.enabled) }
            }
            if let nutrition = details.nutrition, !nutrition.isEmpty {
                if !nutrition.per100.isEmpty {
                    nutritionSection("Nutrition per 100 g / 100 ml", values: nutrition.per100)
                }
                if !nutrition.perServing.isEmpty {
                    nutritionSection("Nutrition per serving", values: nutrition.perServing)
                }
                if let serving = nutrition.servingSize {
                    Section { LabeledContent(L10n.text("Declared serving"), value: serving) }
                } else if !nutrition.perServing.isEmpty {
                    Section { Text(L10n.text("The source does not specify the serving quantity.")).foregroundStyle(Color("SecondaryText")) }
                }
            } else {
                Section {
                    Text(
                        L10n.text(
                            onEnterNutrition != nil
                                ? "Scan the label or enter the values." : "Nutrition facts are unavailable from this source.")
                    ).foregroundStyle(Color("SecondaryText"))
                } header: {
                    nutritionHeader("Nutrition facts")
                }
            }
            if details.nutrition?.includesLabelValues == true {
                Section {
                    Text(L10n.text("Includes values transcribed from the label and confirmed by you.")).font(.footnote).foregroundStyle(Color("SecondaryText"))
                }
            }
            if showSourceNotice {
                Section {
                    Text(
                        L10n.text(
                            "Source data: always check the packaging. Missing data does not mean zero or absence of allergens."
                        )
                    )
                    .font(.footnote).foregroundStyle(Color("SecondaryText"))
                }
            }
        }
    }

    @ViewBuilder private func detail(_ key: String, _ value: String?) -> some View {
        if let value { LabeledContent(L10n.text(key), value: value) }
    }

    private func nutritionSection(_ title: String, values: [String: Double]) -> some View {
        Section {
            ForEach(Nutrient.allCases) { nutrient in
                HStack {
                    Text(
                        nutrient == .salt && values["salt"] == nil && values["sodium"] != nil
                            ? L10n.text("Salt equivalent (calculated)")
                            : nutrient.title + (nutrient == .energyKJ ? " (kJ)" : ""))
                    Spacer()
                    if let value = nutrient == .salt ? NutritionFacts.saltEquivalent(in: values) : values[nutrient.rawValue] {
                        Text(value.formatted(.number.precision(.fractionLength(0...3))) + " " + nutrient.unit)
                            .monospacedDigit()
                    } else {
                        Text("—").foregroundStyle(Color("SecondaryText"))
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if values["salt"] == nil && values["sodium"] != nil {
                Text(L10n.text("Salt equivalent = sodium × 2.5, using the same unit and basis."))
                    .font(.footnote).foregroundStyle(Color("SecondaryText"))
            }
        } header: {
            nutritionHeader(title)
        }
    }

    private func nutritionHeader(_ title: String) -> some View {
        HStack {
            Text(L10n.text(title))
            Spacer(minLength: 4)
            if let onScanNutrition {
                Button(action: onScanNutrition) {
                    Label(L10n.text("Scan nutrition facts"), systemImage: "text.viewfinder")
                        .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                }.buttonStyle(.borderless).help(L10n.text("Scan nutrition facts"))
            }
            if let onEnterNutrition {
                Button(action: onEnterNutrition) {
                    Label(L10n.text("Enter nutrition facts"), systemImage: "square.and.pencil")
                        .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                }.buttonStyle(.borderless).help(L10n.text("Enter nutrition facts"))
            }
        }
    }
}

/// Group every three digits, including four-digit prices in locales whose
/// automatic grouping normally starts at five digits. Parsing stays localized.
struct PriceFormatStyle: ParseableFormatStyle {
    var locale: Locale = .current

    var parseStrategy: FloatingPointParseStrategy<FloatingPointFormatStyle<Double>> {
        FloatingPointFormatStyle<Double>.number.locale(locale).parseStrategy
    }

    func format(_ value: Double) -> String {
        let plain = value.formatted(.number.grouping(.never).precision(.fractionLength(2)).locale(locale))
        return grouped(plain)
    }

    func currency(_ value: Double, code: String) -> String {
        grouped(value.formatted(.currency(code: code).grouping(.never).locale(locale)))
    }

    private func grouped(_ plain: String) -> String {
        let decimal = locale.decimalSeparator ?? "."
        let separator = locale.groupingSeparator ?? ","
        let boundary = plain.range(of: decimal)?.lowerBound ?? plain.endIndex
        let integer = plain[..<boundary]
        var grouped = ""
        var digits = 0
        for character in integer.reversed() {
            if character.isNumber {
                if digits > 0 && digits.isMultiple(of: 3) { grouped = separator + grouped }
                digits += 1
            }
            grouped = String(character) + grouped
        }
        return grouped + plain[boundary...]
    }
}
