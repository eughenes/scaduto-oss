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

import SharedWithYou
import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
    import UIKit
#else
    import AppKit
#endif

private struct SharedFolderItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct StorageSettings: View {
    var onImportCompleted: () -> Void = {}
    @EnvironmentObject private var store: ProductStore
    @EnvironmentObject private var preferences: CloudPreferences
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @AppStorage("reminders.leadDays") private var reminderLead = 7
    @AppStorage("reminders.hour") private var reminderHour = 9
    @AppStorage("reminders.minute") private var reminderMinute = 0
    @AppStorage("reminders.showSensitiveNames") private var showSensitiveNames = false
    @AppStorage("privacy.externalLookupAllowed") private var externalLookupAllowed = false
    @AppStorage("privacy.externalLookupDecided") private var externalLookupDecided = false
    @State private var showingInformation = false
    @State private var choosingFolder = false
    @State private var selectedFolder: URL?
    @State private var joiningFamily = false
    @State private var migration: StorageMigrationPlan?
    @State private var message: String?
    @State private var confirmLocal = false
    @State private var confirmReadOnlyRecovery = false
    @State private var confirmFamily = false
    @State private var showingStopSharing = false
    @State private var showingBackupTools = false
    @State private var importSucceeded = false
    @State private var sharing: SharedFolderItem?
    @State private var collaborationURL: URL?

    private var reminderSettings: ReminderSettings {
        ReminderSettings(leadDays: reminderLead, hour: reminderHour, minute: reminderMinute, showSensitiveNames: showSensitiveNames)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(
                        L10n.text("Where to store products"),
                        selection: Binding(get: { store.hasCloudArchive ? "cloud" : "local" }, set: selectStorage)
                    ) {
                        Text(L10n.text("Cloud")).tag("cloud")
                        Text(L10n.text("Local only")).tag("local")
                    }.pickerStyle(.segmented).accessibilityIdentifier("storage.mode")
                        .disabled(store.familyBlocksLocalStorage)
                    if store.familyBlocksLocalStorage {
                        Text(L10n.text(store.familyLocalStorageExplanationKey))
                            .font(.footnote).foregroundStyle(Color("SecondaryText"))
                            .accessibilityIdentifier("storage.familyLocalRestriction")
                    }
                    LabeledContent(
                        L10n.text("Current archive"),
                        value: store.storageConnection.map {
                            if $0.familyAccessEnded == true { return L10n.text("Family sharing ended") }
                            if $0.familyCloud != nil { return L10n.text("iCloud family archive") }
                            return $0.isDefaultICloud ? "iCloud Drive · " + store.storageConfiguration.cloudDocumentsFolder : $0.folderName
                        } ?? L10n.text("Only on this device"))
                    if store.isInventoryReadOnly && store.storageConnection?.familyAccessEnded != true {
                        Label(L10n.text("Read only"), systemImage: "pencil.slash")
                            .accessibilityIdentifier("storage.readOnly")
                    }
                    Label(
                        L10n.text(store.storageStatusKey),
                        systemImage: store.connectivity == .offline ? "wifi.slash" : "arrow.triangle.2.circlepath"
                    )
                    .font(.footnote).foregroundStyle(store.connectivity == .offline ? Color("WarningText") : Color("SecondaryText"))
                    .accessibilityIdentifier("storage.status")
                    if store.pendingStorageChanges > 0 && store.hasCloudArchive {
                        Text(
                            L10n.text(
                                "Changes stay on this device until they can be transferred. Sync resumes automatically while the app is active or when it reopens."
                            )
                        )
                        .font(.footnote).foregroundStyle(Color("SecondaryText"))
                    }
                    if store.storageConnection != nil {
                        DisclosureGroup(L10n.text("Sync details")) {
                            Text(
                                L10n.text(
                                    store.storageConnection?.familyCloud != nil
                                        ? "CloudKit confirms this device’s changes. Other participants receive them when their devices synchronize."
                                        : "Exchanging changes with the folder does not confirm server upload: iCloud or the provider completes the transfer."
                                )
                            )
                            .font(.footnote).foregroundStyle(Color("SecondaryText"))
                        }
                    }
                    if store.isStorageBusy {
                        ProgressView(L10n.text("Updating archive…"))
                    } else if let date = store.lastStorageSync {
                        LabeledContent {
                            Text(date, style: .time)
                        } label: {
                            Text(L10n.text("Last update"))
                        }
                    }
                    if store.storageConnection == nil && store.storageStartChoice == .automatic {
                        Button(L10n.text("Keep local only")) { confirmLocal = true }.disabled(store.familyBlocksLocalStorage)
                    }
                    if store.storageConnection != nil {
                        Button(L10n.text("Update now")) {
                            Task {
                                await store.syncStorage()
                                await reloadCollaboration()
                            }
                        }.accessibilityIdentifier("storage.sync")
                    }
                    if store.canRecoverReadOnlyFamily {
                        Button(L10n.text("Back up and sync Family")) { confirmReadOnlyRecovery = true }
                            .disabled(store.isStorageBusy || store.connectivity != .available)
                            .accessibilityIdentifier("storage.recoverReadOnlyFamily")
                    }
                    if store.storageConnection?.familyCloud == nil && store.cloudFolderStatus.isICloud && (!store.usesManagedStorageOnly || store.cloudFolderStatus.shared) {
                        if store.storageConnection?.isFamily == true || store.cloudFolderStatus.shared {
                            LabeledContent(
                                L10n.text("Family"),
                                value: L10n.text(store.cloudFolderStatus.shared ? "Sharing active" : "Invitation not completed"))
                            if let url = collaborationURL {
                                HStack {
                                    Text(L10n.text("Invitations and participants"))
                                    Spacer()
                                    FamilyParticipantsView(url: url, changed: { Task { await reloadCollaboration() } }).frame(
                                        width: 60, height: 44)
                                }
                                #if os(iOS)
                                    Button(L10n.text("Invite or manage sharing")) { sharing = SharedFolderItem(url: url) }
                                        .accessibilityIdentifier("family.invite")
                                #else
                                    FamilyMacInvite(url: url).frame(height: 32)
                                #endif
                            }
                            Button(L10n.text("Turn off family sharing"), role: .destructive) { disableFamily() }
                                .accessibilityIdentifier("family.disable")
                            Text(
                                L10n.text(
                                    "Open Participants to view invitations and acceptances, change permissions or stop sharing. Removing access does not erase copies already downloaded."
                                )
                            )
                            .font(.footnote).foregroundStyle(Color("SecondaryText"))
                        } else {
                            Toggle(L10n.text("Family"), isOn: Binding(get: { false }, set: { if $0 { confirmFamily = true } }))
                                .accessibilityIdentifier("family.enable")
                        }
                    }
                    if let notice = preferences.message { Text(notice).font(.footnote).foregroundStyle(Color("WarningText")) }
                    if let error = store.storageMessage { Text(error).font(.footnote).foregroundStyle(Color("WarningText")) }
                    if store.preparingLocalCopy {
                        ProgressView(L10n.text("Synchronizing before switching to local storage…"))
                            .accessibilityIdentifier("storage.preparingLocalCopy")
                    }
                    if let message { Text(message).font(.footnote).foregroundStyle(Color("WarningText")).accessibilityIdentifier("storage.switchError") }
                } header: {
                    Text(L10n.text("Storage"))
                } footer: {
                    Text(
                        L10n.text(
                            store.storageConnection?.familyCloud != nil
                                ? "Family archives use iCloud invitations and keep a local offline copy. Local only detaches this device without removing other participants."
                                : "iCloud connects the archive automatically and keeps a local copy for offline use. If iCloud Drive is unavailable, products stay on this device."
                        ))
                }
                .disabled(store.isStorageBusy || store.preparingLocalCopy)

                Section(L10n.text("Family")) { FamilyCloudSettings().environmentObject(store) }

                if !store.usesManagedStorageOnly {
                    Section {
                        Button {
                            joiningFamily = true
                            choosingFolder = true
                        } label: {
                            Label(L10n.text("Open an invited family archive"), systemImage: "person.2.badge.key")
                        }.accessibilityIdentifier("family.open")
                        Text(
                            L10n.text(
                                "Accept the iCloud invitation, then allow access to the shared folder here. After reviewing, you can use the received data or add your products."
                            )
                        )
                        .font(.footnote).foregroundStyle(Color("SecondaryText"))
                    }
                }
                Section {
                    Button {
                        showingBackupTools = true
                    } label: {
                        Label(L10n.text("Backup, import and export"), systemImage: "externaldrive")
                    }.accessibilityIdentifier("backup.open")
                }
                Section {
                    Toggle(
                        L10n.text("Sync settings with iCloud"),
                        isOn: Binding(get: { preferences.syncEnabled }, set: preferences.setEnabled)
                    )
                    .accessibilityIdentifier("settings.iCloudPreferences")
                    if let choice = preferences.sharedStorageChoice, preferences.syncEnabled, !choice.matches(store.storageConnection) {
                        Button(L10n.text("Review this device’s choice")) {
                            preferences.reviewSharedChoice()
                            dismiss()
                        }
                    }
                }
                Section(L10n.text("Default reminders")) {
                    Stepper(L10n.count("duration_days", reminderLead), value: $reminderLead, in: 1...30)
                        .accessibilityIdentifier("settings.reminderLead")
                    DatePicker(
                        L10n.text("Reminder time"),
                        selection: Binding(
                            get: {
                                Calendar.current.date(bySettingHour: reminderHour, minute: reminderMinute, second: 0, of: Date()) ?? Date()
                            },
                            set: { value in
                                reminderHour = Calendar.current.component(.hour, from: value)
                                reminderMinute = Calendar.current.component(.minute, from: value)
                            }), displayedComponents: .hourAndMinute)
                    Toggle(L10n.text("Show medicine and sensor names in notifications"), isOn: $showSensitiveNames)
                        .accessibilityIdentifier("settings.sensitiveNotifications")
                    Text(
                        L10n.text(
                            "New packages use this advance notice when their expiry allows it. You can change each product’s reminder."
                        )
                    )
                    .font(.footnote).foregroundStyle(Color("SecondaryText"))
                }
                Section(L10n.text("Privacy")) {
                    Toggle(L10n.text("Online food search"), isOn: $externalLookupAllowed)
                        .accessibilityIdentifier("privacy.externalLookup")
                        .onChange(of: externalLookupAllowed) { _, _ in externalLookupDecided = true }
                    Text(
                        L10n.text(
                            "Allows automatic searches and photos from Open Food Facts after checking your local archive. The service receives the barcode, language and IP address; it does not receive your photos, notes or expiry dates. This choice applies only to this device."
                        )
                    )
                    .font(.footnote).foregroundStyle(Color("SecondaryText"))
                    Text(
                        L10n.text(
                            "Text scans are processed on your device. You can export or delete backups in the Backup section; the privacy policy explains how to remove iCloud and exported copies too."
                        )
                    )
                    .font(.footnote).foregroundStyle(Color("SecondaryText"))
                    Button(L10n.text("About, privacy and licences")) { showingInformation = true }
                        .accessibilityIdentifier("settings.information")
                }
                if !store.usesManagedStorageOnly {
                    Section {
                        DisclosureGroup(L10n.text("Advanced options")) {
                            Button {
                                joiningFamily = false
                                choosingFolder = true
                            } label: {
                                Label(L10n.text("Change folder or service"), systemImage: "folder.badge.gearshape")
                            }.accessibilityIdentifier("storage.chooseFolder")
                            Button(L10n.text("Use the default iCloud folder")) {
                                Task {
                                    do { migration = try await store.prepareDefaultCloud() } catch { message = error.localizedDescription }
                                }
                            }.accessibilityIdentifier("storage.useDefaultCloud")
                            Button(L10n.text("Share the current archive choice")) { preferences.shareCurrentStorage() }
                                .disabled(!preferences.syncEnabled || !preferences.cloudAvailable)
                            Text(
                                L10n.text(
                                    "Other providers remain available through Files. Integrated family sharing uses iCloud Drive. Concurrent changes to the same product may overwrite each other and separate entries may create duplicates."
                                )
                            )
                            .font(.footnote).foregroundStyle(Color("SecondaryText"))
                        }
                    }
                }
            }
            .navigationTitle(L10n.text("Settings"))
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L10n.text("Done")) { dismiss() }.disabled(store.isStorageBusy || store.preparingLocalCopy) } }
        }
        #if os(macOS)
            .formStyle(.grouped)
            .frame(minWidth: 560, idealWidth: 680, minHeight: 480, idealHeight: 640)
        #endif
        .tint(Color("AccentColor"))
        .interactiveDismissDisabled(store.isStorageBusy || store.preparingLocalCopy)
        .sheet(isPresented: $showingInformation) { AppInformationView() }
        .onChange(of: reminderSettings) { _, value in preferences.recordReminders(value) }
        .task(id: store.storageConnection?.id) { await reloadCollaboration() }
        .task(id: store.pendingCloudMigration?.id) {
            if let plan = store.pendingCloudMigration {
                migration = plan
                store.pendingCloudMigration = nil
            }
        }
        .task(id: store.receivedFamilyFolder) {
            if let url = store.receivedFamilyFolder {
                store.receivedFamilyFolder = nil
                prepareSelected(url, joining: true)
            }
        }
        .onChange(of: phase) { _, value in if value == .active { Task { await reloadCollaboration() } } }
        .onDisappear { releaseCollaboration() }
        .sheet(
            isPresented: $choosingFolder,
            onDismiss: {
                if let url = selectedFolder {
                    selectedFolder = nil
                    prepareSelected(url, joining: joiningFamily)
                }
            }
        ) { StorageFolderPicker { selectedFolder = $0 } }
        #if os(iOS)
            .sheet(item: $sharing, onDismiss: { Task { await reloadCollaboration() } }) { item in FamilyInviteSheet(url: item.url) }
        #endif
        .sheet(isPresented: $showingStopSharing, onDismiss: { Task { await reloadCollaboration() } }) {
            NavigationStack {
                Form {
                    Text(
                        L10n.text(
                            "To revoke access, open Participants, then Manage and Stop Sharing. If you are a participant, choose to leave the share; you can then keep a copy with Local only."
                        ))
                    if let url = collaborationURL {
                        HStack {
                            Text(L10n.text("Open Participants"))
                            Spacer()
                            FamilyParticipantsView(url: url, changed: { Task { await reloadCollaboration() } }).frame(width: 60, height: 44)
                        }
                    }
                    Text(
                        L10n.text(
                            "Alternatively, in Files touch and hold the Scaduto! folder, open Manage Shared Folder and choose Stop Sharing."
                        ))
                    Button(L10n.text("Check sharing has stopped")) { disableFamily() }
                        .disabled(store.isStorageBusy || store.preparingLocalCopy)
                    if let message { Text(message).foregroundStyle(Color("WarningText")) }
                }
                .navigationTitle(L10n.text("Turn off family sharing"))
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L10n.text("Done")) { showingStopSharing = false } } }
            }
        }
        .sheet(isPresented: $showingBackupTools, onDismiss: {
            guard importSucceeded else { return }
            importSucceeded = false
            onImportCompleted()
        }) {
            BackupManagementView(onImportCompleted: {
                importSucceeded = true
                showingBackupTools = false
            }).environmentObject(store)
        }
        .sheet(item: $migration) { plan in
            StorageMigrationReview(plan: plan, initialStrategy: plan.family && plan.previousCloudConnection == nil ? .replaceLocal : .merge) { strategy in
                do {
                    try await store.activateStorageFolder(plan, strategy: strategy)
                    await reloadCollaboration()
                    return true
                } catch {
                    message = error.localizedDescription
                    return false
                }
            }.environmentObject(store)
        }
        .alert(L10n.text("Back up and sync Family"), isPresented: $confirmReadOnlyRecovery) {
            Button(L10n.text("Cancel"), role: .cancel) {}
            Button(L10n.text("Back up and sync Family")) {
                Task {
                    message = nil
                    do { try await store.recoverReadOnlyFamily() }
                    catch { message = error.localizedDescription }
                }
            }
        } message: {
            Text(L10n.text("A safety backup keeps your unsent changes. This device will then use the latest Family archive."))
        }
        .alert(L10n.text("Switch to local storage?"), isPresented: $confirmLocal) {
            Button(L10n.text("Synchronize and use locally")) { switchToLocal(synchronizeFirst: true) }
                .disabled(store.connectivity != .available || store.storageConnection?.familyAccessEnded == true || store.familyBlocksLocalStorage)
                .accessibilityIdentifier("storage.localWithSync")
            Button(L10n.text("Use the copy already on this device")) { switchToLocal(synchronizeFirst: false) }
                .disabled(store.familyBlocksLocalStorage)
                .accessibilityIdentifier("storage.localCachedCopy")
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: {
            Text(
                L10n.text(
                    "Synchronize first to get the latest cloud data, including photos, before switching. The copy already on this device may be out of date. Both options keep a safety backup and leave the cloud archive intact."
                ))
        }
        .confirmationDialog(
            L10n.text("Share this archive with your family?"), isPresented: $confirmFamily, titleVisibility: .visible
        ) {
            Button(L10n.text("Continue to invitation")) {
                Task {
                    do {
                        try await store.enableCurrentFamily()
                        await reloadCollaboration()
                        if let url = collaborationURL { sharing = SharedFolderItem(url: url) }
                    } catch { message = error.localizedDescription }
                }
            }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: {
            Text(
                L10n.text(
                    "The current folder will be shared without creating another one. All products, medicines, sensors, notes and photos will be accessible to invitees. In the Apple panel, choose specific people and allow changes."
                ))
        }
    }

    private func disableFamily() {
        Task {
            message = nil
            do {
                try await store.disableCurrentFamily()
                showingStopSharing = false
                await reloadCollaboration()
            } catch StorageFailure.stillShared {
                message = L10n.text(
                    "The folder is still shared on iCloud. Stop sharing in the Apple panel before returning to a personal archive."
                )
                showingStopSharing = true
            } catch { message = error.localizedDescription }
        }
    }

    private func switchToLocal(synchronizeFirst: Bool) {
        message = nil
        Task {
            do {
                if synchronizeFirst { try await store.useLatestCloudArchiveLocally() }
                else { try await store.useLocalStorageAsync() }
                releaseCollaboration()
            } catch { message = error.localizedDescription }
        }
    }

    private func selectStorage(_ mode: String) {
        if mode == "local" {
            guard !store.familyBlocksLocalStorage else { message = L10n.text(store.familyLocalStorageExplanationKey); return }
            confirmLocal = true
        } else {
            Task {
                message = nil
                do {
                    if store.usesManagedStorageOnly, let plan = try await store.preparePreviousCloudStorage() {
                        migration = plan
                        return
                    }
                    if !store.usesManagedStorageOnly, let choice = preferences.sharedStorageChoice, choice.mode == .folder,
                        !choice.matches(store.storageConnection)
                    {
                        migration = try await store.prepareSharedCloudChoice(choice)
                    } else {
                        let plan = try await store.prepareDefaultCloud()
                        if store.usesManagedStorageOnly && store.products.isEmpty && !plan.canReplaceCloud {
                            try await store.activateStorageFolder(plan, strategy: .merge)
                        } else {
                            migration = plan
                        }
                    }
                } catch { message = error.localizedDescription }
            }
        }
    }
    private func prepareSelected(_ url: URL, joining: Bool) {
        Task {
            message = nil
            do { migration = try await store.prepareStorageFolder(url, family: joining, requireExisting: joining) } catch {
                message = error.localizedDescription
            }
        }
    }
    private func releaseCollaboration() {
        collaborationURL?.stopAccessingSecurityScopedResource()
        collaborationURL = nil
    }
    private func reloadCollaboration() async {
        await store.refreshCloudFolderStatus()
        if store.storageConnection?.isFamily != true && !store.cloudFolderStatus.shared { showingStopSharing = false }
        releaseCollaboration()
        if store.storageConnection?.familyCloud == nil, store.cloudFolderStatus.isICloud,
            let url = try? await store.familySharingFolder() {
            if Task.isCancelled { url.stopAccessingSecurityScopedResource() } else { collaborationURL = url }
        }
    }
}

struct ArchiveDifferenceRows: View {
    let differences: ArchiveDifferences

    var body: some View {
        if differences.localOnly > 0 {
            LabeledContent(L10n.text("Packages only on this device"), value: differences.localOnly.formatted())
        }
        if differences.modified > 0 {
            LabeledContent(L10n.text("Packages with different details"), value: differences.modified.formatted())
        }
        if differences.destinationOnly > 0 {
            LabeledContent(L10n.text("Packages only at the destination"), value: differences.destinationOnly.formatted())
        }
    }
}

struct StorageMigrationReview: View {
    let plan: StorageMigrationPlan
    let apply: (StorageMigrationStrategy) async -> Bool
    @State private var strategy: StorageMigrationStrategy
    @EnvironmentObject private var store: ProductStore
    @Environment(\.dismiss) private var dismiss
    @State private var failed = false
    @State private var familyConfirmed = false
    @State private var confirmCloudReplacement = false
    private let replacementWarning = "Cloud items missing from this device will be removed from this archive on your other devices too. Backups of both copies are kept before replacement."
    private var resultingCount: Int {
        switch strategy {
        case .merge: plan.mergedCount
        case .replaceLocal: plan.destinationCount
        case .replaceCloud: plan.currentCount
        }
    }
    private var actionKey: String {
        if strategy == .replaceCloud { return "Replace cloud archive" }
        if plan.previousCloudConnection != nil { return "Synchronize and use cloud" }
        return strategy == .merge ? "Merge and use this folder" : "Use cloud without merging local data"
    }
    init(
        plan: StorageMigrationPlan, initialStrategy: StorageMigrationStrategy = .merge,
        apply: @escaping (StorageMigrationStrategy) async -> Bool
    ) {
        self.plan = plan
        self.apply = apply
        _strategy = State(initialValue: initialStrategy)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(L10n.text("Destination")) {
                    if plan.previousCloudConnection?.familyCloud != nil {
                        Text(L10n.text("Family archive"))
                    } else if plan.defaultICloud || plan.previousCloudConnection?.isDefaultICloud == true {
                        Text("iCloud Drive · " + store.storageConfiguration.cloudDocumentsFolder)
                    } else {
                        Text(plan.url.lastPathComponent)
                    }
                    if plan.previousCloudConnection != nil {
                        Text(L10n.text("The same cloud archive will be reconnected. Nothing is uploaded until you confirm."))
                            .font(.footnote)
                    }
                    if store.storageConnection?.isFamily == true && !plan.family {
                        Text(
                            L10n.text(
                                "Copying to the default folder does not transfer invitations from the previous folder. The original archive remains shared until you stop sharing it in the Apple panel."
                            ))
                    }
                    if plan.previousCloudConnection == nil {
                        Text(
                            L10n.text(
                                "To sync multiple devices, choose a cloud folder. A folder in On My iPhone stays local.")
                        )
                        .font(.footnote).foregroundStyle(Color("SecondaryText"))
                        Text(L10n.text("The archive will be written in the ScadutoArchive subfolder."))
                            .font(.footnote).foregroundStyle(Color("SecondaryText"))
                    }
                }
                if plan.family {
                    Section(L10n.text("Family archive")) {
                        Text(
                            L10n.text(
                                "All products, medicines, sensors, notes and photos in the family archive will be accessible to people with folder access. People who can edit can also delete data."
                            ))
                        Text(
                            L10n.text(
                                "You can use one archive at a time. Previous data remains in the old archive and a local backup, available under Backup, import and export."
                            ))
                        Text(
                            L10n.text(
                                "Changes to the same product may overwrite each other. Sync is not immediate; independent entries may create duplicates."
                            ))
                    }
                }
                if plan.canReplaceCloud || (plan.currentCount > 0 && plan.previousCloudConnection == nil) {
                    Section(L10n.text("This device’s data")) {
                        Picker(L10n.text("How to proceed"), selection: $strategy) {
                            Text(L10n.text(plan.previousCloudConnection != nil ? "Synchronize and use cloud" : "Merge into cloud")).tag(StorageMigrationStrategy.merge)
                            if plan.canReplaceCloud {
                                Text(L10n.text("Replace cloud with this device’s copy")).tag(StorageMigrationStrategy.replaceCloud)
                            }
                            if plan.previousCloudConnection == nil {
                                Text(L10n.text("Use only the cloud archive")).tag(StorageMigrationStrategy.replaceLocal)
                            }
                        }.pickerStyle(.inline).accessibilityIdentifier("storage.strategy")
                        if strategy == .replaceCloud {
                            Text(L10n.text(replacementWarning)).foregroundStyle(Color("WarningText"))
                        } else if strategy == .merge {
                            Text(
                                L10n.text(
                                    "Independent entries on different devices can result in duplicates after merging, even with the same name or barcode. They will not be removed automatically."
                                ))
                            if plan.possibleDuplicateCount > 0 {
                                LabeledContent(L10n.text("Possible matches to review"), value: "\(plan.possibleDuplicateCount)")
                            }
                        } else {
                            Text(
                                L10n.text(
                                    "Local data will not be added to the cloud. A local backup will be saved before replacing the active archive."
                                ))
                        }
                    }
                }
                Section(L10n.text("Switch summary")) {
                    LabeledContent(L10n.text("Packages on this device"), value: "\(plan.currentCount)")
                    LabeledContent(L10n.text("Packages at the destination"), value: "\(plan.destinationCount)")
                    ArchiveDifferenceRows(differences: plan.differences)
                    LabeledContent(
                        L10n.text(strategy == .merge ? "Packages after merging" : "Packages after switching"), value: "\(resultingCount)")
                    if strategy == .merge && plan.differences.modified > 0 && plan.previousCloudConnection == nil {
                        Text(
                            L10n.text(
                                "For matching identifiers, this device’s data takes priority. Previous revisions are retained."
                            ))
                    }
                }
                Section {
                    if strategy == .replaceCloud {
                        Text(L10n.text(replacementWarning)).foregroundStyle(Color("WarningText"))
                    } else if plan.previousCloudConnection != nil {
                        Text(L10n.text("Cloud and local changes, including deletions, will be synchronized. A local backup will be saved before reconnecting."))
                    } else {
                        Text(
                            L10n.text(
                                strategy == .merge
                                    ? "Continuing will save product data, notes and photos in the selected folder and its storage service. The previous archive remains intact."
                                    : "Continuing will use the cloud archive on this device. Local data will remain in the backup and will not be uploaded."
                            ))
                    }
                    if plan.family {
                        Toggle(L10n.text("I checked which data will be shared with the family"), isOn: $familyConfirmed)
                            .accessibilityIdentifier("family.confirm")
                    }
                    if store.isStorageBusy { ProgressView(L10n.text("Transferring…")) }
                    if failed {
                        Text(L10n.text("Switching failed. The current archive remains selected. Close and try again."))
                            .foregroundStyle(Color("WarningText"))
                    }
                    Button(L10n.text(actionKey)) {
                        if strategy == .replaceCloud { confirmCloudReplacement = true }
                        else { complete(strategy) }
                    }
                    .disabled(store.isStorageBusy || failed || (plan.family && !familyConfirmed)
                              || (strategy == .replaceCloud && store.connectivity != .available))
                    .accessibilityIdentifier("storage.activate")
                }
            }
            .onChange(of: strategy) { _, _ in familyConfirmed = false }
            .navigationTitle(L10n.text("Review storage switch"))
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L10n.text("Cancel")) { dismiss() }.disabled(store.isStorageBusy || store.preparingLocalCopy) }
            }
            .interactiveDismissDisabled(store.isStorageBusy || store.preparingLocalCopy)
            .alert(L10n.text("Replace the cloud archive?"), isPresented: $confirmCloudReplacement) {
                Button(L10n.text("Cancel"), role: .cancel) {}
                Button(L10n.text("Replace cloud archive"), role: .destructive) { complete(.replaceCloud) }
            } message: { Text(L10n.text(replacementWarning)) }
        }
    }
    private func complete(_ selection: StorageMigrationStrategy) {
        Task { if await apply(selection) { dismiss() } else { failed = true } }
    }
}

#if os(iOS)
    struct StorageFolderPicker: UIViewControllerRepresentable {
        var initialDirectory: URL? = nil
        let selected: (URL) -> Void
        @Environment(\.dismiss) private var dismiss
        func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
        func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
            let controller = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
            controller.allowsMultipleSelection = false
            controller.directoryURL = initialDirectory
            controller.delegate = context.coordinator
            return controller
        }
        func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}
        @MainActor
        final class Coordinator: NSObject, UIDocumentPickerDelegate {
            let parent: StorageFolderPicker
            init(parent: StorageFolderPicker) { self.parent = parent }
            func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
                if let url = urls.first { parent.selected(url) }
                parent.dismiss()
            }
            func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { parent.dismiss() }
        }
    }
#endif

#if os(macOS)
    struct StorageFolderPicker: NSViewRepresentable {
        var initialDirectory: URL? = nil
        let selected: (URL) -> Void
        @Environment(\.dismiss) private var dismiss
        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            DispatchQueue.main.async {
                let panel = NSOpenPanel()
                panel.directoryURL = initialDirectory
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = false
                panel.begin { result in
                    if result == .OK, let url = panel.url { selected(url) }
                    dismiss()
                }
            }
            return view
        }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }
#endif

private func familyItemProvider(_ url: URL) -> NSItemProvider {
    let provider = NSItemProvider()
    provider.registerFileRepresentation(forTypeIdentifier: UTType.folder.identifier, fileOptions: .openInPlace, visibility: .all) {
        completion in
        completion(url, true, nil)
        return nil
    }
    provider.suggestedName = "Scaduto!"
    return provider
}

#if os(iOS)
    private struct FamilyInviteSheet: UIViewControllerRepresentable {
        let url: URL
        final class Coordinator {
            let url: URL
            let accessed: Bool
            init(_ url: URL) {
                self.url = url
                accessed = url.startAccessingSecurityScopedResource()
            }
            deinit { if accessed { url.stopAccessingSecurityScopedResource() } }
        }
        func makeCoordinator() -> Coordinator { Coordinator(url) }
        func makeUIViewController(context: Context) -> UIActivityViewController {
            let configuration = UIActivityItemsConfiguration(itemProviders: [familyItemProvider(url)])
            configuration.perItemMetadataProvider = { _, key in
                key == .collaborationModeRestrictions
                    ? [UIActivityViewController.CollaborationModeRestriction(disabledMode: .sendCopy)] : nil
            }
            return UIActivityViewController(activityItemsConfiguration: configuration)
        }
        func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
    }
    private struct FamilyParticipantsView: UIViewRepresentable {
        let url: URL
        var changed: () -> Void = {}
        func makeCoordinator() -> Coordinator { Coordinator(changed) }
        @MainActor
        final class Coordinator: NSObject, SWCollaborationViewDelegate, UICloudSharingControllerDelegate {
            let changed: () -> Void
            init(_ changed: @escaping () -> Void) { self.changed = changed }
            nonisolated func collaborationViewDidDismissPopover(_ collaborationView: SWCollaborationView) {
                Task { @MainActor [weak self] in self?.changed() }
            }
            func itemTitle(for csc: UICloudSharingController) -> String? { "Scaduto!" }
            func cloudSharingController(_ csc: UICloudSharingController, failedToSaveShareWithError error: Error) { changed() }
            func cloudSharingControllerDidSaveShare(_ csc: UICloudSharingController) { changed() }
            func cloudSharingControllerDidStopSharing(_ csc: UICloudSharingController) { changed() }
        }
        func makeUIView(context: Context) -> SWCollaborationView {
            let view = SWCollaborationView(itemProvider: familyItemProvider(url))
            view.delegate = context.coordinator
            view.cloudSharingControllerDelegate = context.coordinator
            view.headerTitle = L10n.text("Family")
            view.manageButtonTitle = L10n.text("Manage invitations and access")
            return view
        }
        func updateUIView(_ view: SWCollaborationView, context: Context) {}
    }
#else
    private struct FamilyParticipantsView: NSViewRepresentable {
        let url: URL
        var changed: () -> Void = {}
        func makeCoordinator() -> Coordinator { Coordinator(changed) }
        @MainActor
        final class Coordinator: NSObject, SWCollaborationViewDelegate {
            let changed: () -> Void
            init(_ changed: @escaping () -> Void) { self.changed = changed }
            nonisolated func collaborationViewDidDismissPopover(_ collaborationView: SWCollaborationView) {
                Task { @MainActor [weak self] in self?.changed() }
            }
        }
        func makeNSView(context: Context) -> SWCollaborationView {
            let view = SWCollaborationView(itemProvider: familyItemProvider(url))
            view.delegate = context.coordinator
            return view
        }
        func updateNSView(_ view: SWCollaborationView, context: Context) {}
    }
    private struct FamilyMacInvite: NSViewRepresentable {
        let url: URL
        func makeCoordinator() -> Coordinator { Coordinator(url: url) }
        func makeNSView(context: Context) -> NSButton {
            NSButton(
                title: L10n.text("Invite or manage sharing"), target: context.coordinator, action: #selector(Coordinator.share(_:)))
        }
        func updateNSView(_ button: NSButton, context: Context) {}
        @MainActor
        final class Coordinator: NSObject {
            let url: URL
            init(url: URL) { self.url = url }
            @objc func share(_ sender: NSButton) {
                NSSharingServicePicker(items: [url]).show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            }
        }
    }
#endif
