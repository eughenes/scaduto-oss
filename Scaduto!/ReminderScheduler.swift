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

import Combine
import Foundation
import UserNotifications
import CloudKit

#if os(iOS)
    import UIKit
#endif

struct ReminderSettings: Codable, Equatable, Sendable {
    var leadDays = 7
    var hour = 9
    var minute = 0
    var showSensitiveNames = false
    var isValid: Bool { (1...30).contains(leadDays) && (0...23).contains(hour) && (0...59).contains(minute) }
    func formattedTime(locale: Locale = .current) -> String {
        // Format a wall-clock setting, not a date affected by today's DST transition.
        let date = Date(timeIntervalSince1970: Double(hour * 3600 + minute * 60))
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        var value = Self()
        if defaults.object(forKey: "reminders.leadDays") != nil { value.leadDays = defaults.integer(forKey: "reminders.leadDays") }
        if defaults.object(forKey: "reminders.hour") != nil { value.hour = defaults.integer(forKey: "reminders.hour") }
        if defaults.object(forKey: "reminders.minute") != nil { value.minute = defaults.integer(forKey: "reminders.minute") }
        value.showSensitiveNames = defaults.bool(forKey: "reminders.showSensitiveNames")
        return value.isValid ? value : Self()
    }
    func store(in defaults: UserDefaults = .standard) {
        guard isValid else { return }
        defaults.set(leadDays, forKey: "reminders.leadDays")
        defaults.set(hour, forKey: "reminders.hour")
        defaults.set(minute, forKey: "reminders.minute")
        defaults.set(showSensitiveNames, forKey: "reminders.showSensitiveNames")
    }
}

@MainActor
enum ReminderScheduler {
    static func content(for product: Product, expiry: Date, settings: ReminderSettings) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = L10n.text("An expiry date is approaching")
        let sensitive = product.category == .medicine || product.category == .sensor
        content.body =
            sensitive && !settings.showSensitiveNames
            ? L10n.text("A product has an expiry to check. Open Scaduto! for details.")
            : L10n.format("%1$@: expires %2$@.", product.name, expiry.formatted(date: .abbreviated, time: .omitted))
        content.sound = .default
        content.categoryIdentifier = "expiry"
        content.userInfo = ["productID": product.id.uuidString]
        return content
    }

    static func refresh(_ products: [Product], force: Bool = false) {
        let calendar = Calendar.current
        let now = Date()
        let settings = ReminderSettings.load()
        let reminders = products.filter(\.reminderEnabled).flatMap { product -> [(Product, Date, Date)] in
            let expiries =
                product.category == .subscription
                ? product.subscription?.dueDates(asOf: now, calendar: calendar) ?? [product.expiry]
                : [product.effectiveExpiry]
            if let snoozed = product.snoozedUntil, snoozed > now {
                return [(product, snoozed, expiries.first ?? product.expiry)]
            }
            return expiries.compactMap { expiry in
                guard
                    let date = ReminderPolicy.notificationDate(
                        expiry: expiry, daysBefore: product.reminderDays, now: now,
                        calendar: calendar, hour: settings.hour, minute: settings.minute)
                else { return nil }
                return (product, date, expiry)
            }
        }.sorted { $0.1 < $1.1 }.prefix(64)
        var requests: [UNNotificationRequest] = []
        var signature: [String] = []
        for (product, date, expiry) in reminders {
            let trigger = UNCalendarNotificationTrigger(
                dateMatching: calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date), repeats: false)
            let value = content(for: product, expiry: expiry, settings: settings)
            let identifier = product.id.uuidString + ":" + String(expiry.timeIntervalSince1970)
            requests.append(UNNotificationRequest(identifier: identifier, content: value, trigger: trigger))
            signature.append([identifier, String(date.timeIntervalSince1970), value.title, value.body].joined(separator: "|"))
        }
        enqueue(requests, signature: signature, force: force)
    }

    private static var appliedSignature: [String]?
    private static var queuedSignature: [String]?
    private static var queuedRequests: [UNNotificationRequest]?
    private static var schedulingTask: Task<Void, Never>?
    private static var generation = 0

    private static func enqueue(_ requests: [UNNotificationRequest], signature: [String], force: Bool) {
        guard force || signature != (queuedSignature ?? appliedSignature) else { return }
        generation += 1
        queuedSignature = signature
        queuedRequests = requests
        guard schedulingTask == nil else { return }
        schedulingTask = Task {
            let center = UNUserNotificationCenter.current()
            while let next = queuedRequests, let signature = queuedSignature {
                let version = generation
                queuedRequests = nil
                let authorization = await center.notificationSettings().authorizationStatus
                if version != generation { continue }
                center.removeAllPendingNotificationRequests()
                guard NotificationAccess.allowsScheduling(authorization) else {
                    appliedSignature = nil
                    queuedSignature = nil
                    continue
                }
                var succeeded = true
                for request in next {
                    if version != generation {
                        succeeded = false
                        break
                    }
                    do { try await center.add(request) } catch { succeeded = false }
                }
                if version == generation {
                    appliedSignature = succeeded ? signature : nil
                    queuedSignature = nil
                }
            }
            schedulingTask = nil
        }
    }
}

@MainActor
final class NotificationAccess: ObservableObject {
    static let shared = NotificationAccess()
    @Published private(set) var authorization: UNAuthorizationStatus?
    private let readAuthorization: @MainActor () async -> UNAuthorizationStatus

    init(
        readAuthorization: @escaping @MainActor () async -> UNAuthorizationStatus = {
            await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        }
    ) {
        self.readAuthorization = readAuthorization
    }
    var noticeTitleKey: String { authorization == .notDetermined ? "Enable reminders" : "Notifications disabled" }
    var noticeMessageKey: String {
        authorization == .notDetermined
            ? "Allow notifications to receive alerts for your saved reminders."
            : "Your reminders stay saved, but cannot alert you until notifications are enabled."
    }
    var needsAttention: Bool { authorization == .denied || authorization == .notDetermined }

    static func allowsScheduling(_ status: UNAuthorizationStatus) -> Bool {
        switch status {
        case .authorized, .provisional: return true
        #if os(iOS)
            case .ephemeral: return true
        #endif
        default: return false
        }
    }

    static func requestPermission() async throws -> Bool {
        return try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
    }

    func refresh(products: [Product]) async {
        let current: UNAuthorizationStatus
            current = await readAuthorization()
        guard !Task.isCancelled else { return }
        let changed = authorization != current
        authorization = current
        ReminderScheduler.refresh(products, force: changed)
    }
}

@MainActor
final class InventoryNotificationHandler: NSObject, UNUserNotificationCenterDelegate {
    static let shared = InventoryNotificationHandler()
    private weak var store: ProductStore?
    private var pending: [(String, String?)] = []
    init(store: ProductStore? = nil) { self.store = store }
    func bind(to store: ProductStore) {
        self.store = store
        let actions = pending
        pending.removeAll()
        Task { for (action, id) in actions { await handle(action: action, productID: id) } }
    }
    func configure(allowsInventoryChanges: Bool = true) {
        let used = UNNotificationAction(identifier: "used", title: L10n.text("Delete (used)"), options: [.foreground, .destructive])
        let snooze = UNNotificationAction(identifier: "snooze", title: L10n.text("Remind me tomorrow"), options: [.foreground])
        let category = UNNotificationCategory(
            identifier: "expiry", actions: allowsInventoryChanges ? [used, snooze] : [], intentIdentifiers: [],
            hiddenPreviewsBodyPlaceholder: L10n.text("An expiry to check"), options: [])
        UNUserNotificationCenter.current().setNotificationCategories([category])
        UNUserNotificationCenter.current().delegate = self
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions
    {
        [.banner, .sound]
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let raw = response.notification.request.content.userInfo["productID"] as? String
        await handle(action: response.actionIdentifier, productID: raw)
    }
    func handle(action: String, productID: String?, now: Date = Date()) async {
        guard let id = productID.flatMap(UUID.init(uuidString:)) else { return }
        guard let store else {
            if pending.count < 20 { pending.append((action, productID)) }
            return
        }
        guard var product = store.products.first(where: { $0.id == id }) else { return }
        if store.isInventoryReadOnly && (action == "used" || action == "snooze") {
            store.errorMessage = FamilyFailure.readOnly.localizedDescription
            return
        }
        if action == "used" {
            if let deletion = await store.deleteWithUndoAsync(product, undoManager: store.deletionUndo.manager) {
                store.deletionUndo.show(deletion)
            }
        } else if action == "snooze" {
            let calendar = Calendar.current
            let settings = ReminderSettings.load()
            guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
                let date = calendar.date(bySettingHour: settings.hour, minute: settings.minute, second: 0, of: tomorrow)
            else { return }
            product.snoozedUntil = date
            _ = await store.saveAsync(product)
        }
    }
}

#if os(iOS)
    @MainActor
    final class ScadutoAppDelegate: NSObject, UIApplicationDelegate {
        func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                         options: UIScene.ConnectionOptions) -> UISceneConfiguration {
            if let metadata = options.cloudKitShareMetadata { FamilyInvitationCenter.shared.receive(metadata) }
            let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
            configuration.delegateClass = FamilySceneDelegate.self
            return configuration
        }
        func application(_ application: UIApplication, userDidAcceptCloudKitShareWith metadata: CKShare.Metadata) {
            FamilyInvitationCenter.shared.receive(metadata)
        }

        func application(
            _ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
        ) -> Bool {
            InventoryNotificationHandler.shared.configure()
            return true
        }
    }
#endif
