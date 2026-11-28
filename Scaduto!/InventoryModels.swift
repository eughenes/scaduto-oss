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

enum ProductCategory: String, CaseIterable, Codable, Identifiable {
    case food = "Alimenti"
    case medicine = "Farmaci"
    case sensor = "Sensori"
    case subscription = "Abbonamenti"
    case other = "Altro"
    // Keep the stored identifiers unchanged so existing products still decode.
    var id: String { rawValue }
    var localizationKey: String {
        switch self {
        case .food: "Food"
        case .medicine: "Medicine"
        case .sensor: "Sensors"
        case .subscription: "Subscriptions"
        case .other: "Other"
        }
    }
    var title: String { L10n.text(localizationKey) }
    var symbol: String {
        switch self {
        case .food: return "carrot.fill"
        case .medicine: return "pills.fill"
        case .sensor: return "sensor.fill"
        case .subscription: return "arrow.triangle.2.circlepath"
        case .other: return "shippingbox.fill"
        }
    }
}

enum ExpiryWindow: String, CaseIterable, Identifiable {
    case sevenDays, fourteenDays, oneMonth, threeMonths, sixMonths
    var id: String { rawValue }
    var title: String {
        switch self {
        case .sevenDays: return L10n.text("Within 7 days")
        case .fourteenDays: return L10n.text("Within 14 days")
        case .oneMonth: return L10n.text("Within 1 month")
        case .threeMonths: return L10n.text("Within 3 months")
        case .sixMonths: return L10n.text("Within 6 months")
        }
    }
    var optionTitle: String {
        switch self {
        case .sevenDays: return L10n.text("7 days")
        case .fourteenDays: return L10n.text("14 days")
        case .oneMonth: return L10n.text("1 month")
        case .threeMonths: return L10n.text("3 months")
        case .sixMonths: return L10n.text("6 months")
        }
    }
    func contains(_ expiry: Date, from now: Date = Date(), calendar: Calendar = .current) -> Bool {
        let start = calendar.startOfDay(for: now)
        let end: Date?
        switch self {
        case .sevenDays: end = calendar.date(byAdding: .day, value: 7, to: start)
        case .fourteenDays: end = calendar.date(byAdding: .day, value: 14, to: start)
        case .oneMonth: end = calendar.date(byAdding: .month, value: 1, to: start)
        case .threeMonths: end = calendar.date(byAdding: .month, value: 3, to: start)
        case .sixMonths: end = calendar.date(byAdding: .month, value: 6, to: start)
        }
        guard let end else { return false }
        let day = calendar.startOfDay(for: expiry)
        return day >= start && day <= end
    }
}

/// Calendar days keep 09:00 local across daylight-saving changes.
enum ReminderPolicy {
    static func notificationDate(
        expiry: Date, daysBefore: Int, now: Date = Date(), calendar: Calendar = .current, hour: Int = 9, minute: Int = 0
    ) -> Date? {
        guard (0...23).contains(hour), (0...59).contains(minute), (0...30).contains(daysBefore),
            let day = calendar.date(byAdding: .day, value: -daysBefore, to: calendar.startOfDay(for: expiry)),
            let scheduled = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day), scheduled > now
        else { return nil }
        return scheduled
    }
    static func defaultDays(
        expiry: Date, now: Date = Date(), calendar: Calendar = .current, preferredDays: Int = 7, hour: Int = 9, minute: Int = 0
    ) -> Int {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: expiry)).day ?? 0
        if (1...30).contains(preferredDays), days >= preferredDays,
            notificationDate(expiry: expiry, daysBefore: preferredDays, now: now, calendar: calendar, hour: hour, minute: minute) != nil
        {
            return preferredDays
        }
        return days >= 2 ? 1 : 0
    }
}

enum SubscriptionUnit: String, CaseIterable, Codable, Identifiable {
    case day, week, month, year
    var id: String { rawValue }
    var title: String {
        switch self {
        case .day: L10n.text("Days")
        case .week: L10n.text("Weeks")
        case .month: L10n.text("Months")
        case .year: L10n.text("Years")
        }
    }
    var component: Calendar.Component {
        switch self {
        case .day: .day
        case .week: .weekOfYear
        case .month: .month
        case .year: .year
        }
    }
}

struct SubscriptionPeriod: Codable, Equatable {
    var count = 1
    var unit = SubscriptionUnit.month
    var isValid: Bool { (1...1000).contains(count) }
    func boundary(from anchor: Date, cycle: Int = 1, calendar: Calendar = .current) -> Date? {
        guard isValid, (1...10_000_000).contains(cycle) else { return nil }
        return calendar.date(byAdding: unit.component, value: count * cycle, to: anchor)
    }
    func boundary(onOrAfter now: Date, anchor: Date, calendar: Calendar) -> Date? {
        guard isValid else { return nil }
        let today = calendar.startOfDay(for: now)
        let difference = calendar.dateComponents([unit.component], from: anchor, to: today).value(for: unit.component) ?? 0
        var cycle = max(1, difference / count)
        // Always add from the original anchor: Jan 31 -> Feb 28 -> Mar 31.
        for _ in 0..<4 {
            guard let date = boundary(from: anchor, cycle: cycle, calendar: calendar) else { return nil }
            if calendar.startOfDay(for: date) >= today { return date }
            cycle += 1
        }
        return nil
    }
}

struct SubscriptionTerms: Codable, Equatable {
    var startDate = Date()
    var billingPeriod = SubscriptionPeriod()
    var autoRenew = false
    var trialPeriod: SubscriptionPeriod?
    var finalDueDate: Date?

    func settingAutoRenew(_ enabled: Bool, now: Date = Date(), calendar: Calendar = .current) -> Self {
        guard enabled != autoRenew else { return self }
        var copy = self
        if enabled {
            copy.finalDueDate = nil
        } else if let current = dueDate(asOf: now, calendar: calendar),
            let firstPaid = billingPeriod.boundary(from: trialEnd(calendar: calendar) ?? startDate, calendar: calendar)
        {
            copy.finalDueDate = max(current, firstPaid)
        }
        copy.autoRenew = enabled
        return copy
    }

    var isValid: Bool {
        let range = -62_135_596_800.0...253_402_300_799.0
        guard range.contains(startDate.timeIntervalSince1970), billingPeriod.isValid,
            trialPeriod?.isValid ?? true
        else { return false }
        if let trialPeriod, trialPeriod.boundary(from: startDate).map({ range.contains($0.timeIntervalSince1970) }) != true { return false }
        if let finalDueDate,
            !range.contains(finalDueDate.timeIntervalSince1970) || finalDueDate < Calendar.current.startOfDay(for: startDate)
        {
            return false
        }
        return billingPeriod.boundary(from: trialEnd() ?? startDate).map { range.contains($0.timeIntervalSince1970) } == true
    }
    func trialEnd(calendar: Calendar = .current) -> Date? { trialPeriod?.boundary(from: startDate, calendar: calendar) }
    func dueDate(asOf now: Date = Date(), calendar: Calendar = .current) -> Date? {
        guard isValid else { return nil }
        let today = calendar.startOfDay(for: now)
        if let trial = trialEnd(calendar: calendar), calendar.startOfDay(for: trial) >= today {
            return !autoRenew ? min(finalDueDate ?? trial, trial) : trial
        }
        let paidAnchor = trialEnd(calendar: calendar) ?? startDate
        if !autoRenew { return finalDueDate ?? billingPeriod.boundary(from: paidAnchor, calendar: calendar) }
        return billingPeriod.boundary(onOrAfter: now, anchor: paidAnchor, calendar: calendar)
    }
    func dueDates(asOf now: Date, limit: Int = 8, calendar: Calendar = .current) -> [Date] {
        var cursor = now
        var dates: [Date] = []
        for _ in 0..<min(max(limit, 0), 64) {
            guard let due = dueDate(asOf: cursor, calendar: calendar), !dates.contains(due) else { break }
            dates.append(due)
            guard let nextDay = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: due)) else { break }
            cursor = nextDay
        }
        return dates
    }
}

struct Product: Identifiable, Codable {
    var id = UUID()
    var catalogID: UUID?
    var photoID: String?
    var photoFromOpenFoodFacts: Bool?
    var name = ""
    var details: ProductDetails?
    var purchasePrice: Double?
    var priceCurrency: String?
    var manufacturer: String?
    var barcode: String?
    var dataSourceName: String?
    var openFoodFactsAttribution: Bool?
    var category = ProductCategory.food
    var location = ""
    var expiry = Date()
    var openedOn: Date? = nil
    var useWithinDays = 7
    var notes = ""
    var snoozedUntil: Date?
    var reminderDays = 1
    var reminderEnabled = false
    var subscription: SubscriptionTerms?

    static func newEntry(category: ProductCategory = .food, location: String = "", now: Date = Date()) -> Product {
        var product = Product()
        product.category = category
        product.location = location
        product.expiry = now
        if category == .subscription { product.subscription = SubscriptionTerms(startDate: now) }
        product.reminderEnabled = true
        product.reminderDays = ReminderPolicy.defaultDays(expiry: product.effectiveExpiry, now: now)
        return product
    }

    /// A second package reuses catalogue/photo references but starts unopened.
    func duplicated() -> Product {
        var copy = self
        copy.id = UUID()
        copy.openedOn = nil
        copy.snoozedUntil = nil
        return copy
    }

    var enforcingCategory: Product {
        var copy = self
        if category != .food { copy.details = details?.excludingFoodInformation }
        if category == .subscription {
            copy.openedOn = nil
            copy.barcode = nil
        } else {
            copy.subscription = nil
        }
        return copy
    }

    var effectiveExpiry: Date { effectiveExpiry(asOf: Date()) }

    func effectiveExpiry(asOf now: Date, calendar: Calendar = .current) -> Date {
        if category == .subscription, let due = subscription?.dueDate(asOf: now, calendar: calendar) { return due }
        guard let openedOn,
            let afterOpening = calendar.date(byAdding: .day, value: useWithinDays, to: openedOn)
        else { return expiry }
        return min(expiry, afterOpening)
    }

    func remainingDays(from date: Date = Date()) -> Int {
        Calendar.current.dateComponents(
            [.day], from: Calendar.current.startOfDay(for: date),
            to: Calendar.current.startOfDay(for: effectiveExpiry(asOf: date))
        ).day ?? 0
    }

    var status: String { status(asOf: Date()) }

    func status(asOf date: Date) -> String {
        let days = remainingDays(from: date)
        if days < 0 { return L10n.count("expired_days", -days) }
        if days == 0 { return L10n.text("Expires today") }
        if days == 1 { return L10n.text("Expires tomorrow") }
        return L10n.count("remaining_days", days)
    }
}

enum InventoryOrdering {
    static func sorted(_ products: [Product], asOf now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current)
        -> [Product]
    {
        products.map { product in
            (
                product: product, day: calendar.startOfDay(for: product.effectiveExpiry(asOf: now, calendar: calendar)),
                name: product.name.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }.sorted { lhs, rhs in
            if lhs.day != rhs.day { return lhs.day < rhs.day }
            let order = lhs.name.compare(rhs.name, options: [.caseInsensitive, .diacriticInsensitive, .numeric], locale: locale)
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.product.id.uuidString < rhs.product.id.uuidString
        }.map(\.product)
    }
}

/// Shared catalogue data is stored once; each inventory entry retains its own dates and price.
struct ProductIdentity: Codable, Equatable {
    var id: UUID
    var name: String
    var category: ProductCategory
    var barcode: String?
    var details: ProductDetails?
    var manufacturer: String?
    var dataSourceName: String?
    var openFoodFactsAttribution: Bool?
    var photoID: String?
    var photoFromOpenFoodFacts: Bool?

    init(_ product: Product, id: UUID) {
        self.id = id
        name = product.name
        category = product.category
        barcode = product.barcode
        details = product.details
        manufacturer = product.manufacturer
        dataSourceName = product.dataSourceName
        openFoodFactsAttribution = product.openFoodFactsAttribution
        photoID = product.photoID
        photoFromOpenFoodFacts = product.photoFromOpenFoodFacts
    }
    func applying(to instance: Product) -> Product {
        var copy = instance
        copy.catalogID = id
        copy.name = name
        copy.category = category
        copy.barcode = barcode
        copy.details = details
        copy.manufacturer = manufacturer
        copy.dataSourceName = dataSourceName
        copy.openFoodFactsAttribution = openFoodFactsAttribution
        copy.photoID = photoID
        copy.photoFromOpenFoodFacts = photoFromOpenFoodFacts
        return copy.enforcingCategory
    }
    static func nameKey(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    static func barcodeKey(_ barcode: String?) -> String? {
        guard let barcode, BarcodeParser.isValidGTIN(barcode) else { return nil }
        return String(repeating: "0", count: 14 - barcode.count) + barcode
    }
}

struct ProductArchive: Codable {
    var version = 1
    var catalogue: [ProductIdentity]
    var instances: [Product]
    var syncState: StorageState?
    var storageConnection: StorageConnection?

    var products: [Product] {
        let identities = Dictionary(catalogue.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return instances.map { instance in
            instance.catalogID.flatMap { identities[$0] }?.applying(to: instance) ?? instance.enforcingCategory
        }
    }
    static func make(_ products: [Product]) -> ProductArchive {
        var catalogue: [ProductIdentity] = []
        var instances: [Product] = []
        var byID: [UUID: Int] = [:]
        var byBarcode: [String: [Int]] = [:]
        for original in products {
            let product = original.enforcingCategory
            let matchIndex: Int?
            if let id = product.catalogID {
                matchIndex = byID[id]
            } else if let code = ProductIdentity.barcodeKey(product.barcode) {
                matchIndex = byBarcode[code]?.first { index in
                    let entry = catalogue[index]
                    var incoming = ProductIdentity(product, id: entry.id)
                    incoming.barcode = entry.barcode
                    return incoming == entry
                }
            } else {
                matchIndex = nil
            }
            let id = matchIndex.map { catalogue[$0].id } ?? product.catalogID ?? UUID()
            if matchIndex == nil {
                byID[id] = catalogue.count
                if let code = ProductIdentity.barcodeKey(product.barcode) {
                    byBarcode[code, default: []].append(catalogue.count)
                }
                catalogue.append(ProductIdentity(product, id: id))
            }
            var instance = product
            instance.catalogID = id
            instance.name = ""
            instance.details = nil
            instance.manufacturer = nil
            instance.barcode = nil
            instance.dataSourceName = nil
            instance.openFoodFactsAttribution = nil
            instance.photoID = nil
            instance.photoFromOpenFoodFacts = nil
            instances.append(instance)
        }
        return ProductArchive(catalogue: catalogue, instances: instances)
    }
}

enum InventorySearch {
    static func matches(_ product: Product, query: String) -> Bool {
        query.isEmpty
            || [
                product.name, product.location, product.manufacturer ?? "", product.details?.brand ?? "",
                product.barcode ?? "", product.notes,
            ].contains { $0.localizedCaseInsensitiveContains(query) }
    }
}
