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

struct SharedStorageChoice: Codable, Identifiable, Equatable {
    enum Mode: String, Codable { case local, folder }
    var version = 1
    var id = UUID()
    var mode: Mode
    var archiveID: UUID?
    var folderName: String?
    var family: Bool?
    var defaultICloud: Bool?
    var cloudRelativePath: [String]?

    init(connection: StorageConnection?) {
        mode = connection == nil ? .local : .folder
        archiveID = connection?.archiveID
        folderName = connection?.folderName
        family = connection?.family
        defaultICloud = connection?.defaultICloud
        cloudRelativePath = connection?.cloudRelativePath
    }
    func validate() throws {
        guard version == 1, StorageFolderIO.validCloudPath(cloudRelativePath), (folderName?.count ?? 0) <= 300,
            mode == .local ? archiveID == nil : archiveID != nil
        else { throw StorageFailure.invalidArchive }
    }
    func matches(_ connection: StorageConnection?) -> Bool {
        mode == .local ? connection == nil : connection?.archiveID == archiveID
    }
}

enum CloudPreferenceChange { case external, account, quota }

@MainActor
protocol CloudPreferenceTransport: AnyObject {
    var accountID: String? { get }
    func data(forKey key: String) -> Data?
    func string(forKey key: String) -> String?
    func set(_ value: Data, forKey key: String)
    func set(_ value: String, forKey key: String)
    func synchronize()
    func observe(_ action: @escaping @MainActor @Sendable (CloudPreferenceChange) -> Void)
}

// NotificationCenter is thread-safe. The lock owns the non-Sendable observer tokens.
private final class NotificationObservationBag: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [NSObjectProtocol] = []
    func insert(_ token: NSObjectProtocol) { lock.withLock { tokens.append(token) } }
    deinit { for token in tokens { NotificationCenter.default.removeObserver(token) } }
}

@MainActor
final class ICloudPreferenceTransport: CloudPreferenceTransport {
    private let observers = NotificationObservationBag()
    private let store = NSUbiquitousKeyValueStore.default
    private var previousToken: (any NSCoding & NSCopying & NSObjectProtocol)?
    private var previousAccountID: String?
    var accountID: String? {
        guard let token = FileManager.default.ubiquityIdentityToken else {
            previousToken = nil
            previousAccountID = nil
            return nil
        }
        if let previousToken, previousToken.isEqual(token), let previousAccountID { return previousAccountID }
        guard let data = try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: false) else { return nil }
        let fingerprint = StoragePaths.hash(data)
        previousToken = token
        previousAccountID = fingerprint
        return fingerprint
    }
    func data(forKey key: String) -> Data? { store.data(forKey: key) }
    func string(forKey key: String) -> String? { store.string(forKey: key) }
    func set(_ value: Data, forKey key: String) { store.set(value, forKey: key) }
    func set(_ value: String, forKey key: String) { store.set(value, forKey: key) }
    func synchronize() { _ = store.synchronize() }
    func observe(_ action: @escaping @MainActor @Sendable (CloudPreferenceChange) -> Void) {
        observers.insert(
            NotificationCenter.default.addObserver(
                forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: store, queue: .main
            ) { note in
                let reason = note.userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int
                let change: CloudPreferenceChange =
                    reason == NSUbiquitousKeyValueStoreAccountChange
                    ? .account : reason == NSUbiquitousKeyValueStoreQuotaViolationChange ? .quota : .external
                Task { @MainActor in action(change) }
            })
        observers.insert(
            NotificationCenter.default.addObserver(forName: NSNotification.Name.NSUbiquityIdentityDidChange, object: nil, queue: .main) {
                _ in
                Task { @MainActor in action(.account) }
            })
    }
}

/// Preferences carry no grants, absolute paths, credentials or products. A validated
/// path relative to the entitled app container can locate an archive without a grant.
@MainActor
final class CloudPreferences: ObservableObject {
    static let remindersKey = "preferences.reminders.v1"
    private static let reminderOutbox = "preferences.reminders.outbox"
    static let windowKey = "preferences.expiryWindow.v1"
    static let storageKey = "preferences.archiveChoice.v1"
    static let enabledKey = "preferences.iCloud.enabled"
    private static let initialChoiceKey = "preferences.archive.initialChoice"
    private static let baselineKey = "preferences.archive.baselineEstablished"
    private static let handledKey = "preferences.archive.handled"
    private static let windowOutbox = "preferences.window.outbox"
    private static let storageOutbox = "preferences.archive.outbox"
    private static let accountKey = "preferences.accountFingerprint"

    @Published private(set) var syncEnabled: Bool
    @Published private(set) var cloudAvailable = false
    @Published private(set) var pendingStorageChoice: SharedStorageChoice?
    @Published private(set) var initialNeedsDataDecision = false
    @Published private(set) var initialSetupChoice: SharedStorageChoice?
    @Published private(set) var sharedStorageChoice: SharedStorageChoice?
    @Published private(set) var message: String?
    private let defaults: UserDefaults
    private let transport: CloudPreferenceTransport
    private weak var store: ProductStore?
    private var lastCloudWindow: String?
    private var lastCloudReminders: Data?
    private var deferredChoice: UUID?
    private var waitingForFreshAccount = false
    private var connectionObserver: AnyCancellable?
    private var busyObserver: AnyCancellable?
    private var connectivityObserver: AnyCancellable?
    private var initialAdoption: Task<Void, Never>?
    private var initialChoiceID: UUID?
    private var adoptionGeneration = UUID()
    private var initialWaitingForBusy = false

    init(defaults: UserDefaults = .standard, transport: CloudPreferenceTransport? = nil) {
        self.defaults = defaults
        self.transport = transport ?? ICloudPreferenceTransport()
        defaults.register(defaults: [Self.enabledKey: true])
        syncEnabled = defaults.bool(forKey: Self.enabledKey)
        initialChoiceID = defaults.string(forKey: Self.initialChoiceKey).flatMap(UUID.init(uuidString:))
        self.transport.observe { [weak self] change in self?.receive(change) }
    }

    func bind(to store: ProductStore) {
        if self.store !== store {
            self.store = store
            connectionObserver = store.$storageConnection.sink { [weak self] connection in
                guard let self, let choice = self.sharedStorageChoice, choice.matches(connection) else { return }
                self.refreshPublishedLocator(choice, connection: connection)
                self.acknowledge(choice)
            }
            connectivityObserver = store.$connectivity.sink { [weak self] state in
                if state == .available { Task { @MainActor [weak self] in self?.retryInitialArchiveIfNeeded() } }
            }
            busyObserver = store.$isStorageBusy.sink { [weak self] busy in
                guard let self, !busy, self.initialWaitingForBusy else { return }
                self.initialWaitingForBusy = false
                Task { @MainActor [weak self] in self?.retryInitialArchiveIfNeeded() }
            }
            store.onStorageSelectionChanged = { [weak self] connection in self?.publishStorageChoice(connection) }
        }
        refresh()
    }

    func setEnabled(_ enabled: Bool) {
        syncEnabled = enabled
        defaults.set(enabled, forKey: Self.enabledKey)
        if !enabled {
            initialAdoption?.cancel()
            initialAdoption = nil
            initialChoiceID = nil
            defaults.removeObject(forKey: Self.initialChoiceKey)
            store?.awaitingSharedArchive = false
            initialSetupChoice = nil
            pendingStorageChoice = nil
            defaults.removeObject(forKey: Self.windowOutbox)
            defaults.removeObject(forKey: Self.storageOutbox)
            defaults.removeObject(forKey: Self.reminderOutbox)
        } else {
            refresh()
        }
    }

    func refresh() {
        let currentAccount = transport.accountID
        cloudAvailable = currentAccount != nil
        guard syncEnabled, let account = currentAccount else { return }
        if let old = defaults.string(forKey: Self.accountKey), old != account { resetForAccountChange() }
        defaults.set(account, forKey: Self.accountKey)
        transport.synchronize()
        guard !waitingForFreshAccount else { return }
        flushOutbox()
        applyRemotePreferences()
    }

    func recordWindow(_ window: ExpiryWindow) {
        defaults.set(window.rawValue, forKey: "dashboard.expiryWindow")
        guard syncEnabled, window.rawValue != lastCloudWindow else { return }
        defaults.set(window.rawValue, forKey: Self.windowOutbox)
        if transport.accountID != nil { flushOutbox() }
    }

    func recordReminders(_ settings: ReminderSettings) {
        guard settings.isValid else { return }
        settings.store(in: defaults)
        store?.refreshReminders()
        guard syncEnabled, let data = try? StorageState.encode(settings), data != lastCloudReminders else { return }
        defaults.set(data, forKey: Self.reminderOutbox)
        if transport.accountID != nil { flushOutbox() }
    }

    func shareCurrentStorage() { publishStorageChoice(store?.storageConnection) }

    private func publishStorageChoice(_ connection: StorageConnection?) {
        guard syncEnabled else { return }
        guard store?.usesManagedStorageOnly != true else { return }
        let choice = SharedStorageChoice(connection: connection)
        initialAdoption?.cancel()
        initialAdoption = nil
        adoptionGeneration = UUID()
        initialChoiceID = nil
        initialSetupChoice = nil
        defaults.removeObject(forKey: Self.initialChoiceKey)
        defaults.set(true, forKey: Self.baselineKey)
        store?.awaitingSharedArchive = false
        guard let data = try? StorageState.encode(choice) else { return }
        defaults.set(choice.id.uuidString, forKey: Self.handledKey)
        defaults.set(data, forKey: Self.storageOutbox)
        sharedStorageChoice = choice
        pendingStorageChoice = nil
        if transport.accountID != nil { flushOutbox() }
        recordConnectionDiagnostic("selection-published", choice: choice)
    }

    private func flushOutbox() {
        guard syncEnabled, transport.accountID != nil else { return }
        if let data = defaults.data(forKey: Self.reminderOutbox),
            let value = try? JSONDecoder().decode(ReminderSettings.self, from: data), value.isValid
        {
            lastCloudReminders = data
            transport.set(data, forKey: Self.remindersKey)
            defaults.removeObject(forKey: Self.reminderOutbox)
        }
        if let window = defaults.string(forKey: Self.windowOutbox), ExpiryWindow(rawValue: window) != nil {
            lastCloudWindow = window
            transport.set(window, forKey: Self.windowKey)
            defaults.removeObject(forKey: Self.windowOutbox)
        }
        if store?.usesManagedStorageOnly == true { defaults.removeObject(forKey: Self.storageOutbox) }
        if let data = defaults.data(forKey: Self.storageOutbox) {
            transport.set(data, forKey: Self.storageKey)
            defaults.removeObject(forKey: Self.storageOutbox)
        }
        transport.synchronize()
    }

    private func receive(_ change: CloudPreferenceChange) {
        guard syncEnabled else { return }
        switch change {
        case .quota:
            message = L10n.text("iCloud could not sync settings. Local preferences remain available.")
        case .account:
            resetForAccountChange()
            cloudAvailable = transport.accountID != nil
            if let account = transport.accountID { defaults.set(account, forKey: Self.accountKey) }
            transport.synchronize()
        case .external:
            waitingForFreshAccount = false
            cloudAvailable = transport.accountID != nil
            if cloudAvailable { applyRemotePreferences() }
        }
    }

    private func resetForAccountChange() {
        waitingForFreshAccount = true
        initialAdoption?.cancel()
        initialAdoption = nil
        initialChoiceID = nil
        store?.awaitingSharedArchive = false
        initialSetupChoice = nil
        defaults.removeObject(forKey: Self.initialChoiceKey)
        defaults.removeObject(forKey: Self.baselineKey)
        sharedStorageChoice = nil
        pendingStorageChoice = nil
        lastCloudWindow = nil
        lastCloudReminders = nil
        defaults.removeObject(forKey: Self.reminderOutbox)
        defaults.removeObject(forKey: Self.windowOutbox)
        defaults.removeObject(forKey: Self.storageOutbox)
    }

    private func applyRemotePreferences() {
        guard syncEnabled, !waitingForFreshAccount else { return }
        message = nil
        if let data = transport.data(forKey: Self.remindersKey),
            let value = try? JSONDecoder().decode(ReminderSettings.self, from: data), value.isValid
        {
            lastCloudReminders = data
            value.store(in: defaults)
            store?.refreshReminders()
        }
        if let raw = transport.string(forKey: Self.windowKey), let window = ExpiryWindow(rawValue: raw) {
            lastCloudWindow = raw
            defaults.set(window.rawValue, forKey: "dashboard.expiryWindow")
        }
        if store?.usesManagedStorageOnly == true {
            initialAdoption?.cancel()
            initialAdoption = nil
            initialChoiceID = nil
            initialNeedsDataDecision = false
            initialSetupChoice = nil
            pendingStorageChoice = nil
            sharedStorageChoice = nil
            defaults.removeObject(forKey: Self.initialChoiceKey)
            store?.awaitingSharedArchive = false
            return
        }
        guard let data = transport.data(forKey: Self.storageKey) else { return }
        do {
            guard data.count <= 4096 else { throw StorageFailure.invalidArchive }
            let choice = try JSONDecoder().decode(SharedStorageChoice.self, from: data)
            try choice.validate()
            sharedStorageChoice = choice
            guard let store else { return }
            recordConnectionDiagnostic("observed", choice: choice)
            if choice.matches(store.storageConnection) {
                refreshPublishedLocator(choice, connection: store.storageConnection)
                if choice.mode == .local, !defaults.bool(forKey: Self.baselineKey), store.storageStartChoice == .automatic {
                    initialChoiceID = choice.id
                    defaults.set(choice.id.uuidString, forKey: Self.initialChoiceKey)
                    store.awaitingSharedArchive = true
                    retryInitialArchiveIfNeeded()
                } else {
                    acknowledge(choice)
                }
            } else if defaults.string(forKey: Self.handledKey) != choice.id.uuidString && deferredChoice != choice.id {
                if !defaults.bool(forKey: Self.baselineKey), store.errorMessage == nil, store.products.isEmpty,
                    store.storageStartChoice != .local
                {
                    if initialChoiceID != choice.id {
                        initialAdoption?.cancel()
                        initialAdoption = nil
                        adoptionGeneration = UUID()
                    }
                    initialChoiceID = choice.id
                    defaults.set(choice.id.uuidString, forKey: Self.initialChoiceKey)
                    store.awaitingSharedArchive = true
                    retryInitialArchiveIfNeeded()
                } else if initialChoiceID == choice.id {
                    retryInitialArchiveIfNeeded()
                } else {
                    initialAdoption?.cancel()
                    initialChoiceID = nil
                    defaults.removeObject(forKey: Self.initialChoiceKey)
                    store.awaitingSharedArchive = false
                    initialSetupChoice = nil
                    pendingStorageChoice = choice
                }
            }
        } catch {
            message = L10n.text(
                "The archive choice received from iCloud is invalid. This device’s archive has not been changed.")
        }
    }

    func retryInitialArchiveIfNeeded() {
        guard store?.usesManagedStorageOnly != true else { return }
        guard initialAdoption == nil, let choice = sharedStorageChoice, choice.id == initialChoiceID,
            deferredChoice != choice.id, initialSetupChoice == nil || !initialNeedsDataDecision,
            let store, store.connectivity != .offline
        else { return }
        guard !store.isStorageBusy else {
            initialWaitingForBusy = true
            return
        }
        let generation = UUID()
        adoptionGeneration = generation
        initialAdoption = Task { [weak self, weak store] in
            guard let self, let store else { return }
            defer { if self.adoptionGeneration == generation { self.initialAdoption = nil } }
            do {
                if choice.mode == .local {
                    try await store.useLocalStorageAsync(announce: false)
                } else {
                    self.recordConnectionDiagnostic("attempt", choice: choice)
                    let plan = try await store.prepareSharedCloudChoice(choice)
                    guard !Task.isCancelled, self.isCurrent(choice) else { return }
                    if choice.matches(store.storageConnection) {
                        self.acknowledge(choice)
                        return
                    }
                    guard store.products.isEmpty else {
                        self.initialNeedsDataDecision = true
                        self.initialSetupChoice = choice
                        self.recordConnectionDiagnostic("local-data-review", choice: choice)
                        return
                    }
                    try await store.activateStorageFolder(plan, strategy: .replaceLocal, announce: false)
                }
                guard !Task.isCancelled, self.isCurrent(choice) else { return }
                self.acknowledge(choice)
                self.recordConnectionDiagnostic("connected", choice: choice)
            } catch is CancellationError {} catch {
                guard !Task.isCancelled, self.isCurrent(choice) else { return }
                if choice.matches(store.storageConnection) {
                    self.acknowledge(choice)
                    return
                }
                self.recordConnectionDiagnostic("failed", choice: choice, error: error)
                self.message = error.localizedDescription
                if store.isStorageBusy { self.initialWaitingForBusy = true }
                if (error as? StorageFailure) == .externalAuthorizationRequired {
                    if self.initialSetupChoice == nil { self.initialNeedsDataDecision = false }
                    self.initialSetupChoice = choice
                }
                // Missing metadata, offline and temporary contention retry without a change alert.
            }
        }
    }

    /// Update discovery information without inventing a new storage-selection event.
    private func refreshPublishedLocator(_ choice: SharedStorageChoice, connection: StorageConnection?) {
        guard syncEnabled, transport.accountID != nil, let connection,
            choice.matches(connection), connection.isDefaultICloud,
            choice.defaultICloud != true || choice.cloudRelativePath != connection.cloudRelativePath
        else { return }
        var updated = choice
        updated.defaultICloud = true
        updated.cloudRelativePath = connection.cloudRelativePath
        guard let data = try? StorageState.encode(updated), data.count <= 4096 else { return }
        transport.set(data, forKey: Self.storageKey)
        transport.synchronize()
        sharedStorageChoice = updated
        recordConnectionDiagnostic("locator-updated", choice: updated, currentConnection: connection)
    }

    private func recordConnectionDiagnostic(
        _ stage: String, choice: SharedStorageChoice, error: Error? = nil, currentConnection: StorageConnection? = nil
    ) {
    }

    func isCurrent(_ choice: SharedStorageChoice) -> Bool { sharedStorageChoice?.id == choice.id }
    func acknowledge(_ choice: SharedStorageChoice) {
        guard isCurrent(choice) else { return }
        defaults.set(true, forKey: Self.baselineKey)
        defaults.set(choice.id.uuidString, forKey: Self.handledKey)
        pendingStorageChoice = nil
        initialSetupChoice = nil
        initialNeedsDataDecision = false
        initialChoiceID = nil
        defaults.removeObject(forKey: Self.initialChoiceKey)
        store?.awaitingSharedArchive = false
    }
    func postpone(_ choice: SharedStorageChoice) {
        guard isCurrent(choice) else { return }
        deferredChoice = choice.id
        pendingStorageChoice = nil
        if initialChoiceID == choice.id {
            initialAdoption?.cancel()
            initialSetupChoice = nil
        }
    }
    func reviewSharedChoice() {
        if let choice = sharedStorageChoice {
            deferredChoice = nil
            if initialChoiceID == choice.id {
                initialNeedsDataDecision = true
                initialSetupChoice = choice
            } else {
                pendingStorageChoice = choice
            }
        }
    }
    func becameActive() {
        deferredChoice = nil
        refresh()
        retryInitialArchiveIfNeeded()
    }
}

extension CloudPreferences {
    static func forApplication() -> CloudPreferences {
        return CloudPreferences()
    }
}

