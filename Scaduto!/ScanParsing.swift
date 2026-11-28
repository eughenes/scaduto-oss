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

struct ScannedBarcode {
    let gtin: String
    let expiry: Date?
}

enum BarcodeParser {
    static func isValidGTIN(_ code: String) -> Bool {
        guard [8, 12, 13, 14].contains(code.count), code.utf8.allSatisfy({ (48...57).contains($0) }),
            Set(code) != ["0"]
        else { return false }
        let digits = code.utf8.map { Int($0 - 48) }
        let sum = digits.dropLast().reversed().enumerated().reduce(0) { $0 + $1.element * ($1.offset.isMultiple(of: 2) ? 3 : 1) }
        return (10 - sum % 10) % 10 == digits.last!
    }

    static func parse(_ payload: String) -> ScannedBarcode? {
        guard payload.count <= 2048 else { return nil }
        if isValidGTIN(payload) { return ScannedBarcode(gtin: payload, expiry: nil) }
        // Only extract data from Digital Link URIs. Never open or fetch the scanned URL.
        if let url = URLComponents(string: payload), url.scheme == "https", url.host != nil,
            url.user == nil, url.password == nil
        {
            let parts = url.path.split(separator: "/").map(String.init)
            guard parts.count >= 2, parts[0] == "01", parts[1].count == 14, isValidGTIN(parts[1]) else { return nil }
            let dates = (url.queryItems ?? []).filter { $0.name == "17" }.compactMap(\.value)
            guard dates.count <= 1 else { return nil }
            return ScannedBarcode(gtin: parts[1], expiry: dates.first.flatMap(gs1Date))
        }
        // A bounded subset of GS1 element strings: GTIN, expiry, best-before, lot, serial.
        var rest = payload.hasPrefix("]d2") ? String(payload.dropFirst(3)) : payload
        var gtin: String?
        var expiry: Date?
        var bestBefore: Date?
        var seen = Set<String>()
        while !rest.isEmpty {
            if rest.first == "\u{1D}" {
                rest.removeFirst()
                continue
            }
            guard rest.count >= 2 else { return nil }
            let ai = String(rest.prefix(2))
            rest.removeFirst(2)
            guard seen.insert(ai).inserted else { return nil }
            switch ai {
            case "01", "17", "15":
                let length = ai == "01" ? 14 : 6
                guard rest.count >= length else { return nil }
                let value = String(rest.prefix(length))
                rest.removeFirst(length)
                if ai == "01" {
                    guard isValidGTIN(value) else { return nil }
                    gtin = value
                } else if ai == "17" {
                    expiry = gs1Date(value)
                } else {
                    bestBefore = gs1Date(value)
                }
            case "10", "21":
                let value = rest.prefix { $0 != "\u{1D}" }
                guard (1...20).contains(value.count) else { return nil }
                rest.removeFirst(value.count)
            default: return nil
            }
        }
        guard let gtin else { return nil }
        return ScannedBarcode(gtin: gtin, expiry: expiry ?? bestBefore)
    }

    private static func gs1Date(_ value: String) -> Date? {
        guard value.count == 6, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        let year = 2000 + (Int(value.prefix(2)) ?? -2000)
        let month = Int(value.dropFirst(2).prefix(2)) ?? 0
        let day = Int(value.suffix(2)) ?? 0
        // Do not guess dates with a missing day or an ambiguous century.
        guard day > 0 else { return nil }
        return ExpiryParser.date(year: year, month: month, day: day)
    }
}

enum ExpiryParser {
    static func date(year: Int, month: Int, day: Int) -> Date? {
        let calendar = Calendar(identifier: .gregorian)
        guard (2000...2099).contains(year), (1...12).contains(month), (1...31).contains(day),
            let date = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))
        else { return nil }
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return parts.year == year && parts.month == month && parts.day == day ? date : nil
    }

    /// Complete dates only. Ambiguous D/M and M/D interpretations stay explicit
    /// choices for the user; locale only orders the choices, never resolves them.
    static func candidates(in text: String, locale: Locale = .current) -> [Date] {
        guard text.count <= 2048 else { return [] }
        let ns = text as NSString
        var results: [Date] = []
        func append(_ value: Date?) {
            if let value, !results.contains(value) { results.append(value) }
        }
        func matches(_ pattern: String) -> [NSTextCheckingResult] {
            (try? NSRegularExpression(pattern: pattern, options: .caseInsensitive))?.matches(
                in: text, range: NSRange(location: 0, length: ns.length)) ?? []
        }
        func number(_ match: NSTextCheckingResult, _ index: Int) -> Int { Int(ns.substring(with: match.range(at: index))) ?? 0 }
        // ISO years come first and cannot be confused with day/month order.
        for match in matches(#"(?<![\d/])(20\d{2})\s*[-/.]\s*(\d{1,2})\s*[-/.]\s*(\d{1,2})(?![\d/])"#) {
            append(date(year: number(match, 1), month: number(match, 2), day: number(match, 3)))
        }
        let format = DateFormatter.dateFormat(fromTemplate: "dM", options: 0, locale: locale) ?? "d/M"
        let dayFirst = (format.firstIndex(of: "d") ?? format.startIndex) < (format.firstIndex(of: "M") ?? format.endIndex)
        for match in matches(#"(?<![\d/])(\d{1,2})\s*[-/.]\s*(\d{1,2})\s*[-/.]\s*(20\d{2}|\d{2})(?![\d/])"#) {
            let first = number(match, 1)
            let second = number(match, 2)
            let rawYear = number(match, 3)
            let year = rawYear < 100 ? 2000 + rawYear : rawYear
            let dmy = date(year: year, month: second, day: first)
            let mdy = date(year: year, month: first, day: second)
            for value in dayFirst ? [dmy, mdy] : [mdy, dmy] { append(value) }
        }
        let months = [
            "gen": 1, "gennaio": 1, "jan": 1, "january": 1, "feb": 2, "febbraio": 2, "february": 2,
            "mar": 3, "marzo": 3, "march": 3, "apr": 4, "aprile": 4, "april": 4, "mag": 5, "maggio": 5, "may": 5,
            "giu": 6, "giugno": 6, "jun": 6, "june": 6, "lug": 7, "luglio": 7, "jul": 7, "july": 7,
            "ago": 8, "agosto": 8, "aug": 8, "august": 8, "set": 9, "sett": 9, "settembre": 9, "sep": 9, "sept": 9, "september": 9,
            "ott": 10, "ottobre": 10, "oct": 10, "october": 10, "nov": 11, "novembre": 11, "november": 11,
            "dic": 12, "dicembre": 12, "dec": 12, "december": 12,
            // Written months on French, German and Spanish packaging. Retain
            // unaccented spellings commonly produced by OCR alongside originals.
            "janv": 1, "janvier": 1, "januar": 1, "ene": 1, "enero": 1,
            "févr": 2, "fevr": 2, "février": 2, "fevrier": 2, "februar": 2, "febrero": 2,
            "mars": 3, "mär": 3, "mrz": 3, "märz": 3, "marz": 3, "maerz": 3,
            "avr": 4, "avril": 4, "abr": 4, "abril": 4,
            "mai": 5, "mayo": 5,
            "juin": 6, "juni": 6, "junio": 6,
            "juil": 7, "juillet": 7, "juli": 7, "julio": 7,
            "août": 8, "aout": 8,
            "septembre": 9, "septiembre": 9, "setiembre": 9,
            "octobre": 10, "okt": 10, "oktober": 10, "octubre": 10,
            "noviembre": 11,
            "déc": 12, "décembre": 12, "decembre": 12, "dez": 12, "dezember": 12, "diciembre": 12,
        ]
        for (monthFirst, pattern) in [
            (false, #"(?<!\d)(\d{1,2})\.?[\s/-]+(?:de\s+)?([\p{L}]+)\.?[\s,/-]+(?:de\s+)?(20\d{2}|\d{2})(?!\d)"#),
            (true, #"\b([\p{L}]+)\.?[\s/-]+(\d{1,2})[\s,/-]+(20\d{2}|\d{2})(?!\d)"#),
        ] {
            for match in matches(pattern) {
                let name = ns.substring(with: match.range(at: monthFirst ? 1 : 2)).lowercased()
                guard let month = months[name] else { continue }
                let year = number(match, 3)
                append(date(year: year < 100 ? 2000 + year : year, month: month, day: number(match, monthFirst ? 2 : 1)))
            }
        }
        return results
    }
}
