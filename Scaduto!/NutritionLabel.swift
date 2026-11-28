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

struct NutritionTextLine: Sendable {
    let text: String
    let bounds: CGRect
}

enum NutritionBasis: String, CaseIterable, Identifiable {
    case per100, serving
    var id: String { rawValue }
    var title: String { L10n.text(self == .per100 ? "Per 100 g / 100 ml" : "Per serving") }
}

/// Reads label/value segments independently of printed line breaks and UI language.
/// Units, column counts, qualifiers and conflicting duplicates remain conservative.
enum NutritionLabelParser {
    static let labelLanguageCodes = ["it", "en", "fr", "de", "es", "pt", "nl"]

    static func recognitionLanguages(supported: [String], preferred: [String] = Locale.preferredLanguages) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for requested in preferred + labelLanguageCodes {
            let language =
                requested.replacingOccurrences(of: "_", with: "-").lowercased().split(separator: "-").first.map(String.init) ?? requested
            guard seen.insert(language).inserted else { continue }
            if let match = supported.first(where: { $0.caseInsensitiveCompare(requested) == .orderedSame })
                ?? supported.first(where: { $0.lowercased().split(separator: "-").first.map(String.init) == language })
            {
                result.append(match)
            }
        }
        return result
    }

    static func readingOrderText(_ lines: [NutritionTextLine]) -> String {
        let sorted = lines.prefix(200).sorted { $0.bounds.midY > $1.bounds.midY }
        var rows: [[NutritionTextLine]] = []
        for line in sorted {
            if let index = rows.firstIndex(where: { row in
                guard let anchor = row.first else { return false }
                return abs(anchor.bounds.midY - line.bounds.midY) < min(anchor.bounds.height, line.bounds.height) * 0.5
            }) {
                rows[index].append(line)
            } else {
                rows.append([line])
            }
        }
        return String(
            rows.map { $0.sorted { $0.bounds.minX < $1.bounds.minX }.map(\.text).joined(separator: "\t") }
                .joined(separator: "\n").prefix(16000))
    }

    static func suggestedBasis(in text: String) -> NutritionBasis { detectedBasis(in: text) ?? .serving }
    static func detectedBasis(in text: String) -> NutritionBasis? { bases(in: nutritionText(text)).first }

    /// A regional proposal requested by the user, not a claim about labelling law.
    static func proposedBasis(in text: String, locale: Locale = .current) -> NutritionBasis? {
        if let explicit = detectedBasis(in: text) { return explicit }
        let europeanRegions: Set<String> = [
            "AL", "AD", "AT", "BY", "BE", "BA", "BG", "HR", "CY", "CZ", "DK", "EE", "FI", "FR", "DE", "GR", "HU", "IS", "IE", "IT",
            "XK", "LV", "LI", "LT", "LU", "MT", "MD", "MC", "ME", "NL", "MK", "NO", "PL", "PT", "RO", "SM", "RS", "SK", "SI", "ES",
            "SE", "CH", "UA", "GB", "VA", "AX", "FO", "GI", "GG", "IM", "JE",
        ]
        return europeanRegions.contains(locale.region?.identifier ?? "") ? .per100 : nil
    }

    private static func bases(in text: String) -> [NutritionBasis] {
        let patterns: [(NutritionBasis, String)] = [
            (.per100, #"\b(?:(?:per|pour|par|pro|por|voor|je)\s*)?100\s*(?:g|gr|gramm[ei]?|grams?|grammes?|ml)\b"#),
            (
                .serving,
                #"\b(?:per\s+porzione|per\s+serving|serving(?:\s+size)?|porzion[ei]|portions?|porcion(?:es)?|porcao|porcoes|dosis|dose|portie)\b"#
            ),
        ]
        return patterns.compactMap { basis, pattern -> (NutritionBasis, Int)? in
            let explicitServing = #"\b(?:per|pour|par|pro|por|voor)\s+(?:serving|porzione|portion|porcion|porcao|portie)\b"#
            let range =
                basis == .serving
                ? (text.range(of: explicitServing, options: .regularExpression) ?? text.range(of: pattern, options: .regularExpression))
                : text.range(of: pattern, options: .regularExpression)
            guard let range else { return nil }
            if basis == .per100, text[range.lowerBound].isNumber {
                let before = String(text[..<range.lowerBound].suffix(60))
                if before.range(
                    of: #"\b(?:serving(?:\s+size)?|porzion[ei]|portion|porcion|porcao|portie)\s*[:(]?\s*$"#, options: .regularExpression)
                    != nil
                {
                    return nil
                }
            }
            return (basis, text.distance(from: text.startIndex, to: range.lowerBound))
        }.sorted { $0.1 < $1.1 }.map(\.0)
    }

    static func values(in text: String, basis: NutritionBasis, allowUnspecifiedBasis: Bool = false) -> [String: Double] {
        guard text.count <= 16000 else { return [:] }
        let source = nutritionText(text)
        let detected = bases(in: source)
        let columns = detected.isEmpty && allowUnspecifiedBasis ? [basis] : detected
        guard let column = columns.firstIndex(of: basis), (1...2).contains(columns.count) else { return [:] }
        let tokens = labels(in: source)
        let ns = source as NSString
        var values: [String: Double] = [:]
        var conflicts = Set<String>()
        for (index, token) in tokens.enumerated() {
            guard let nutrients = token.nutrients else { continue }
            let start = NSMaxRange(token.range)
            let end = index + 1 < tokens.count ? tokens[index + 1].range.location : ns.length
            let segment = ns.substring(with: NSRange(location: start, length: end - start))
            for nutrient in nutrients {
                guard let regex = valueExpressions[nutrient] else { continue }
                let part = segment as NSString
                var matches = regex.matches(in: segment, range: NSRange(location: 0, length: part.length))
                // On a Calories row the label itself supplies the energy unit.
                if matches.isEmpty && token.calories && nutrient == .energyKcal,
                    let bare = bareCaloriesExpression
                {
                    matches = bare.matches(in: segment, range: NSRange(location: 0, length: part.length))
                }
                guard matches.count == columns.count else { continue }
                let match = matches[column]
                guard part.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    let raw = Double(part.substring(with: match.range(at: 2)).replacingOccurrences(of: ",", with: ".")), raw.isFinite,
                    raw >= 0
                else { continue }
                let rawText = part.substring(with: match.range(at: 2))
                if rawText.range(of: #"^[1-9]\d*[.,]\d{3}$"#, options: .regularExpression) != nil { continue }
                // Do not read the tail of a space-grouped number as a smaller value.
                let prefix = part.substring(to: match.range.location).trimmingCharacters(in: .whitespacesAndNewlines)
                if prefix.last?.isNumber == true { continue }
                let remainder = prefix.replacingOccurrences(
                    of: #"(?<![a-z])(?:mg|milligrams?|g|gr|grams?|grammi|grammes?|k\s*cal|k\s*j|total[ei]?)\b"#, with: "",
                    options: .regularExpression)
                if remainder.rangeOfCharacter(from: .letters) != nil { continue }
                let unit = part.substring(with: match.range(at: 3))
                let value = unit == "mg" || unit.hasPrefix("milligram") ? raw / 1000 : raw
                guard !(basis == .per100 && nutrient.unit == "g" && value > 100) else { continue }
                if let old = values[nutrient.rawValue], old != value {
                    conflicts.insert(nutrient.rawValue)
                } else {
                    values[nutrient.rawValue] = value
                }
            }
        }
        for key in conflicts { values.removeValue(forKey: key) }
        return values
    }

    private struct LabelToken {
        let range: NSRange
        let nutrients: [Nutrient]?
        var calories = false
    }
    private static let labelDefinitions: [([Nutrient]?, String)] = [
        (
            nil,
            #"\b(?:added\s+sugars?|calories\s+from\s+fat|zuccheri\s+aggiunti|sucres\s+ajoutes|azucares\s+anadidos|acucares\s+adicionados|zugesetzter\s+zucker|toegevoegde\s+suikers)\b"#
        ),
        ([.energyKcal, .energyKJ], #"\b(?:energia|energy|energie|energetic[oa]|brennwert|energiewaarde)\b"#),
        ([.energyKcal], #"\bcalories\b"#),
        (
            [.saturatedFat],
            #"\b(?:grassi\s+saturi|saturi|saturates|saturated(?:\s+fats?)?|acides\s+gras\s+satures|satures|gesattigte(?:\s+fettsauren)?|(?:grasas?|gorduras?)\s+saturadas?|saturadas?|verzadigde?(?:\s+vetzuren|\s+vet)?)\b"#
        ),
        ([.sugars], #"\b(?:zuccheri|sugars?|sucres|zucker|azucares|acucares|suikers)\b"#),
        (
            [.fat],
            #"\b(?:grassi|fats?|matieres\s+grasses|lipides|graisses|fett|grasas?(?:\s+totales)?|gorduras?(?:\s+totais)?|vetten|vet)\b"#
        ),
        (
            [.carbohydrates],
            #"\b(?:carboidrati|carbohydrates?|carbs|glucides|kohlenhydrate|hidratos\s+de\s+carbono|carbohidratos|carboidratos|koolhydraten)\b"#
        ),
        ([.fiber], #"\b(?:fibr[ae]s?(?:\s+alimentair[es]+)?|fibers?|ballaststoffe|vezels)\b"#),
        ([.proteins], #"\b(?:proteine[ns]?|proteins?|eiweiss|eiweisse|proteinas|eiwitten)\b"#),
        ([.salt], #"\b(?:sale|salt|sel|salz|sal|zout)\b"#),
        ([.sodium], #"\b(?:sodio|sodium|natrium)\b"#),
    ]
    private static let unsupportedPattern =
        #"\b(?:cholesterol|cholesterin|colesterolo|colesterol|trans\s+fats?|monounsaturated(?:\s+fats?)?|polyunsaturated(?:\s+fats?)?|grassi\s+(?:monoinsaturi|polinsaturi|trans)|vitamin[ae]?\s*[a-z](?:[0-9]{1,2})?|calcium|calcio|kalzium|iron|ferro|hierro|fer|potassium|potassio|potasio|kalium|zinc|zinco)\b"#
    private static let labelExpressions: [([Nutrient]?, NSRegularExpression)] = labelDefinitions.compactMap { nutrients, pattern in
        let bounded = pattern.hasSuffix(#"\b"#) ? String(pattern.dropLast(2)) + #"(?=$|[^\p{L}])"# : pattern
        guard let regex = try? NSRegularExpression(pattern: bounded) else { return nil }
        return (nutrients, regex)
    }
    private static let unsupportedExpression = try? NSRegularExpression(pattern: unsupportedPattern)
    private static let bareCaloriesExpression = try? NSRegularExpression(
        pattern: #"^\s*[:=]?\s*([<>≤≥~≈]?\s*)([-+]?\d+(?:[.,]\d+)?)\s*()(?=$|[,;\n])"#)
    private static let valueExpressions: [Nutrient: NSRegularExpression] = Dictionary(
        uniqueKeysWithValues: Nutrient.allCases.compactMap { nutrient in
            let unitPattern =
                nutrient == .energyKcal
                ? #"k\s*cal"# : nutrient == .energyKJ ? #"k\s*j"# : #"mg|milligrams?|g|gr|grams?|grammi|grammes?"#
            let pattern = #"(?<![\d.,+\-])([<>≤≥~≈]?\s*)([-+]?\d+(?:[.,]\d+)?)\s*("# + unitPattern + #")\b"#
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (nutrient, regex)
        })

    /// Regression diagnostic: a malformed built-in pattern must never silently
    /// reduce the parser's supported nutrient or label set.
    static var compiledPatternsAreComplete: Bool {
        labelExpressions.count == labelDefinitions.count
            && Set(valueExpressions.keys) == Set(Nutrient.allCases)
            && unsupportedExpression != nil && bareCaloriesExpression != nil
    }

    private static func labels(in text: String) -> [LabelToken] {
        let full = NSRange(location: 0, length: (text as NSString).length)
        var candidates: [LabelToken] = []
        for (nutrients, regex) in labelExpressions {
            candidates += regex.matches(in: text, range: full).map {
                LabelToken(range: $0.range, nutrients: nutrients, calories: (text as NSString).substring(with: $0.range) == "calories")
            }
        }
        if let regex = unsupportedExpression {
            candidates += regex.matches(in: text, range: full).map { LabelToken(range: $0.range, nutrients: nil) }
        }
        let excluded = candidates.filter { $0.nutrients == nil }.map(\.range)
        candidates.removeAll { token in token.nutrients != nil && excluded.contains { NSIntersectionRange($0, token.range).length > 0 } }
        candidates.sort {
            $0.range.location == $1.range.location ? $0.range.length > $1.range.length : $0.range.location < $1.range.location
        }
        var result: [LabelToken] = []
        for token in candidates where token.range.location >= (result.last.map({ NSMaxRange($0.range) }) ?? 0) { result.append(token) }
        return result
    }

    private static func normalized(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: "\u{00a0}", with: " ").replacingOccurrences(of: "ß", with: "ss").replacingOccurrences(
                of: "ı", with: "i"
            ).replacingOccurrences(of: "_", with: " ")
    }
    private static var headingPattern: String {
        #"\b(?:valori\s+(?:nutrizionali|medi)|dichiarazione\s+nutrizionale|nutrition(?:al)?\s+(?:facts|information|values|declaration)|valeurs?\s+(?:nutritionnelles?|moyennes)|nahrwert(?:angaben|e)?|(?:informacion|valores)\s+nutricional(?:es)?|informacao\s+nutricional|voedingswaarde[n]?)\b"#
    }

    static func focusRegion(in lines: [NutritionTextLine]) -> CGRect? {
        let valid = lines.filter {
            $0.bounds.minX.isFinite && $0.bounds.minY.isFinite && $0.bounds.width.isFinite && $0.bounds.height.isFinite
                && $0.bounds.width > 0 && $0.bounds.height > 0
        }
        guard
            let heading = valid.sorted(by: { $0.bounds.midY > $1.bounds.midY }).first(where: {
                normalized($0.text).range(of: headingPattern, options: .regularExpression) != nil
            })
        else { return nil }
        let nutrientLines = valid.filter {
            $0.bounds.midY <= heading.bounds.maxY
                && labels(in: normalized($0.text)).contains { $0.nutrients != nil }
        }
        guard let lastNutrientY = nutrientLines.map(\.bounds.minY).min() else { return nil }
        var region = heading.bounds
        // Include the complete band: names and values may be separate observations.
        // Stop at the last nutrient rather than including weight, barcode and ingredients below it.
        for line in valid where line.bounds.midY <= heading.bounds.maxY && line.bounds.maxY >= lastNutrientY {
            region = region.union(line.bounds)
        }
        let left = max(0, region.minX - 0.025)
        let bottom = max(0, region.minY - 0.025)
        let right = min(1, region.maxX + 0.025)
        let top = min(1, region.maxY + max(heading.bounds.height * 3, 0.025))
        guard right - left >= 0.1, top - bottom >= 0.04, (right - left) * (top - bottom) < 0.9 else { return nil }
        return CGRect(x: left, y: bottom, width: right - left, height: top - bottom)
    }

    /// Select the tapped nutrition block, retaining separate value columns and neighboring table rows.
    /// Live Text already supplies these transcripts; no still-photo capture is required.
    static func selectedText(in lines: [NutritionTextLine], around anchor: NutritionTextLine) -> String {
        let valid = lines.prefix(200).filter {
            $0.bounds.width > 0 && $0.bounds.height > 0 && $0.bounds.minX.isFinite && $0.bounds.minY.isFinite
                && $0.bounds.maxX.isFinite && $0.bounds.maxY.isFinite
        }
        guard !anchor.text.isEmpty, anchor.text.count <= 16000 else { return "" }
        // A paragraph is a single recognized item. Avoid adding ingredients or instructions alongside it.
        if labels(in: normalized(anchor.text)).filter({ $0.nutrients != nil }).count >= 2 {
            let basis = detectedBasis(in: anchor.text) ?? .serving
            let fields = values(in: anchor.text, basis: basis, allowUnspecifiedBasis: true)
            if fields.keys.filter({ !$0.hasPrefix("energy-") }).count >= 2 { return anchor.text }
        }
        if let region = focusRegion(in: valid), region.contains(CGPoint(x: anchor.bounds.midX, y: anchor.bounds.midY)) {
            return readingOrderText(valid.filter { region.contains(CGPoint(x: $0.bounds.midX, y: $0.bounds.midY)) })
        }
        // Missing/cropped heading: grow a connected band of nutrient rows around the tap.
        let nutrientRows = valid.filter {
            $0.text.count < 180 && labels(in: normalized($0.text)).contains { $0.nutrients != nil }
        }
        guard
            let nearest = nutrientRows.min(by: {
                abs($0.bounds.midY - anchor.bounds.midY) < abs($1.bounds.midY - anchor.bounds.midY)
            }), abs(nearest.bounds.midY - anchor.bounds.midY) <= max(0.035, anchor.bounds.height)
        else { return "" }
        var band = nearest.bounds.union(anchor.bounds)
        for _ in 0..<min(nutrientRows.count, 30) {
            let old = band
            for row in nutrientRows where row.bounds.maxY >= band.minY - 0.045 && row.bounds.minY <= band.maxY + 0.045 {
                band = band.union(row.bounds)
            }
            if old == band { break }
        }
        let selected = valid.filter {
            let withinRows = $0.bounds.midY >= band.minY - 0.01 && $0.bounds.midY <= band.maxY + 0.01
            let headerAbove =
                $0.bounds.minY >= band.maxY && $0.bounds.minY <= band.maxY + 0.08
                && detectedBasis(in: $0.text) != nil
            return withinRows || headerAbove
        }
        return readingOrderText(selected)
    }

    private static func nutritionText(_ input: String) -> String {
        guard input.count <= 16000 else { return "" }
        let text = normalized(input)
        let heading = headingPattern
        let ingredients =
            #"\b(?:ingredient[is]?|ingredienti|ingredientes|zutaten|ingredienten|allergen[is]?|allergeni|allergenes|tracce|traces|spuren)\s*:"#
        if let headingRange = text.range(of: heading, options: .regularExpression) {
            var block = String(text[headingRange.lowerBound...])
            // Preserve a column header immediately above a nutrition heading.
            let preceding = String(text[..<headingRange.lowerBound]).components(separatedBy: .newlines).suffix(2).joined(separator: "\n")
            if !bases(in: preceding).isEmpty && preceding.range(of: ingredients, options: .regularExpression) == nil {
                block = preceding + "\n" + block
            }
            if let nextSection = block.range(of: ingredients, options: .regularExpression) {
                block = String(block[..<nextSection.lowerBound])
            }
            return block
        }
        if text.range(of: ingredients, options: .regularExpression) != nil { return "" }
        return text
    }
}

/// Normalized, top-left photo coordinates; shared by touch and accessibility adjustments.
enum NutritionCropGeometry {
    static func adjusted(_ rect: CGRect, dx: CGFloat, dy: CGFloat, corner: Int?) -> CGRect {
        guard dx.isFinite, dy.isFinite else { return rect }
        guard let corner else {
            return CGRect(
                x: min(max(0, rect.minX + dx), 1 - rect.width),
                y: min(max(0, rect.minY + dy), 1 - rect.height), width: rect.width, height: rect.height)
        }
        let left = corner % 2 == 0 ? min(max(0, rect.minX + dx), rect.maxX - 0.08) : rect.minX
        let right = corner % 2 == 1 ? max(min(1, rect.maxX + dx), rect.minX + 0.08) : rect.maxX
        let top = corner < 2 ? min(max(0, rect.minY + dy), rect.maxY - 0.08) : rect.minY
        let bottom = corner >= 2 ? max(min(1, rect.maxY + dy), rect.minY + 0.08) : rect.maxY
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }
}

struct NutritionLabelDraft: Identifiable {
    let id = UUID()
    var text: String
}

enum NutritionEntry {
    /// Preserve the complete editable value without adding ambiguous grouping separators.
    static func formatted(_ value: Double, locale: Locale = .current) -> String {
        var text = String(value)
        if text.hasSuffix(".0") { text.removeLast(2) }
        return text.replacingOccurrences(of: ".", with: locale.decimalSeparator ?? ".")
    }

    static func replacing(in existing: NutritionFacts, per100: [String: String], perServing: [String: String], servingSize: String)
        -> NutritionFacts?
    {
        func parsed(_ inputs: [String: String], basis: NutritionBasis) -> [String: Double]? {
            var result: [String: Double] = [:]
            for (key, text) in inputs {
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                guard let nutrient = Nutrient(rawValue: key), let value = number(text),
                    !(basis == .per100 && nutrient.unit == "g" && value > 100)
                else { return nil }
                result[key] = value
            }
            return result
        }
        guard let hundred = parsed(per100, basis: .per100), let serving = parsed(perServing, basis: .serving),
            !hundred.isEmpty || !serving.isEmpty || !existing.isEmpty
        else { return nil }
        let size = servingSize.trimmingCharacters(in: .whitespacesAndNewlines)
        // Preserve legacy serving values without a declared size when editing only the other basis.
        guard
            serving.isEmpty || !size.isEmpty
                || (serving == existing.perServing
                    && (existing.servingSize?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true))
        else { return nil }
        var updated = existing
        updated.per100 = hundred
        updated.perServing = serving
        updated.servingSize = size.isEmpty ? nil : String(size.prefix(100))
        if !updated.isEmpty { updated.includesLabelValues = true }
        return updated
    }

    static func number(_ text: String) -> Double? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: Locale.current.decimalSeparator ?? ".", with: ".")
        guard text.count <= 30,
            text.range(of: "^[0-9]+(?:[.,][0-9]+)?(?:[eE][+-]?[0-9]{1,3})?$", options: .regularExpression) != nil,
            let value = Double(text.replacingOccurrences(of: ",", with: ".")), value.isFinite, value >= 0
        else { return nil }
        return value
    }
}

struct NutritionLabelReview: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var basis: NutritionBasis
    @State private var inputs: [String: String]
    @State private var showingConfirmation = false
    @State private var basisChosen: Bool
    private let proposedFromRegion: Bool
    private let isManual: Bool
    @State private var manualInputs: [NutritionBasis: [String: String]]
    @State private var servingSize = ""
    let existing: NutritionFacts
    let onApply: (NutritionFacts) -> Void

    init(text: String, existing: NutritionFacts?, onApply: @escaping (NutritionFacts) -> Void) {
        let saved = existing ?? NutritionFacts()
        self.existing = saved
        isManual = text.isEmpty
        let storedInputs: [NutritionBasis: [String: String]] = [
            .per100: saved.per100.mapValues { NutritionEntry.formatted($0) },
            .serving: saved.perServing.mapValues { NutritionEntry.formatted($0) },
        ]
        _manualInputs = State(initialValue: storedInputs)
        _servingSize = State(initialValue: text.isEmpty ? saved.servingSize ?? "" : "")
        let proposal =
            text.isEmpty
            ? (saved.per100.isEmpty && !saved.perServing.isEmpty ? NutritionBasis.serving : .per100)
            : NutritionLabelParser.proposedBasis(in: text)
        let basis = proposal ?? .serving
        _basisChosen = State(initialValue: proposal != nil)
        proposedFromRegion = !text.isEmpty && NutritionLabelParser.detectedBasis(in: text) == nil && proposal != nil
        _text = State(initialValue: text)
        _basis = State(initialValue: basis)
        _inputs = State(
            initialValue: text.isEmpty
                ? storedInputs[basis] ?? [:]
                : NutritionLabelParser.values(in: text, basis: basis, allowUnspecifiedBasis: true).mapValues {
                    NutritionEntry.formatted($0)
                })
        self.onApply = onApply
    }

    private var values: [String: Double] { inputs.compactMapValues(NutritionEntry.number) }

    private var result: NutritionFacts? {
        guard basisChosen else { return nil }
        if isManual {
            var drafts = manualInputs
            drafts[basis] = inputs
            return NutritionEntry.replacing(
                in: existing, per100: drafts[.per100] ?? [:],
                perServing: drafts[.serving] ?? [:], servingSize: servingSize)
        }
        guard inputs.values.allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || NutritionEntry.number($0) != nil }),
            !values.isEmpty,
            values.allSatisfy({ key, value in
                value.isFinite && value >= 0 && !(basis == .per100 && Nutrient(rawValue: key)?.unit == "g" && value > 100)
            })
        else { return nil }
        return existing.addingLabelValues(values, basis: basis, servingSize: servingSize)
    }

    private var valid: Bool { result != nil }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(
                        L10n.text(
                            isManual
                                ? "Edit the saved values and check the basis on the label. Leave a field blank to remove it."
                                : "Check every value and the basis against the packaging. Ambiguous fields stay empty and can be completed manually."
                        ))
                    Picker(
                        L10n.text("Nutrition basis"),
                        selection: Binding<NutritionBasis?>(
                            get: { basisChosen ? basis : nil },
                            set: {
                                if let value = $0 {
                                    if isManual {
                                        manualInputs[basis] = inputs
                                        inputs = manualInputs[value] ?? [:]
                                    }
                                    basis = value
                                    basisChosen = true
                                }
                            }
                        )
                    ) {
                        Text(L10n.text("Choose a basis")).tag(nil as NutritionBasis?)
                        ForEach(NutritionBasis.allCases) { Text($0.title).tag(Optional($0)) }
                    }.accessibilityIdentifier("nutrition.basis")
                    if proposedFromRegion && basis == .per100 {
                        Text(
                            L10n.text(
                                "The text does not specify a basis: per 100 g / 100 ml is suggested from your regional settings. Check the package."
                            )
                        )
                        .font(.footnote).foregroundStyle(Color("SecondaryText"))
                    } else if !basisChosen {
                        Text(
                            L10n.text(
                                "The text does not specify a basis. Choose per 100 g / 100 ml or per serving before applying the values.")
                        )
                        .font(.footnote).foregroundStyle(Color("SecondaryText"))
                    }
                }
                if basisChosen && basis == .serving {
                    Section {
                        EditableTextField(L10n.text("Serving quantity (e.g. 30 g)"), text: $servingSize).accessibilityIdentifier(
                            "nutrition.servingSize")
                        Text(
                            L10n.text(
                                isManual
                                    ? "Enter the quantity to which the per-serving values refer."
                                    : "Enter the exact serving. To merge with existing values, it must match the saved serving.")
                        )
                        .font(.footnote).foregroundStyle(Color("SecondaryText"))
                    }
                }
                Section(basisChosen ? basis.title : L10n.text("Recognized values")) {
                    ForEach(Nutrient.allCases) { nutrient in
                        HStack {
                            Text(nutrient.title + " (" + nutrient.unit + ")")
                            EditableTextField(
                                "—",
                                text: Binding(
                                    get: { inputs[nutrient.rawValue] ?? "" },
                                    set: {
                                        inputs[nutrient.rawValue] = $0
                                    })
                            )
                            .multilineTextAlignment(.trailing)
                            .accessibilityLabel(nutrient.title + " " + nutrient.unit)
                        }
                    }
                }
                if values["salt"] == nil, let salt = NutritionFacts.saltEquivalent(in: values) {
                    Section {
                        LabeledContent(
                            L10n.text("Salt equivalent (calculated)"),
                            value: salt.formatted(.number.precision(.fractionLength(0...6))) + " g")
                        Text(L10n.text("Salt equivalent = sodium × 2.5, using the same unit and basis."))
                            .font(.footnote).foregroundStyle(Color("SecondaryText"))
                    }
                }
                if !isManual {
                    Section(L10n.text("Recognized text")) {
                        TextEditor(text: $text).frame(minHeight: 120).accessibilityIdentifier("nutrition.text")
                        Button(L10n.text("Read text again")) { readText() }
                    }
                }
                Section {
                    Text(
                        L10n.text(
                            isManual
                                ? "Changes update the saved values. The two bases remain separate: per 100 g / 100 ml and per serving."
                                : "Only the selected basis is applied, filling missing values. Existing values are kept. Photos and text are neither uploaded nor saved."
                        ))
                }
            }
            .accessibilityIdentifier("nutrition.form")
            .navigationTitle(L10n.text("Review nutrients"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("Cancel")) { dismiss() }.accessibilityIdentifier("nutrition.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("Apply")) {
                        showingConfirmation = true
                    }
                    .disabled(!valid).accessibilityIdentifier("nutrition.apply")
                }
            }
            .onChange(of: basis) { _, _ in
                if !isManual { readText() }
            }
            .alert(L10n.text("Have you checked the values and basis on the label?"), isPresented: $showingConfirmation) {
                Button(L10n.text("Confirm and apply")) {
                    guard let result else { return }
                    onApply(result)
                    dismiss()
                }.accessibilityIdentifier("nutrition.confirmApply")
                Button(L10n.text("Go back and check"), role: .cancel) {}
                    .accessibilityIdentifier("nutrition.reviewAgain")
            } message: {
                Text(L10n.text("Confirm that you have checked the numbers, units and basis (100 g or serving) before applying the values."))
            }
        }
    }

    private func readText() {
        inputs = NutritionLabelParser.values(in: text, basis: basis, allowUnspecifiedBasis: true).mapValues { NutritionEntry.formatted($0) }
    }
}
