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

import SwiftUI
import UniformTypeIdentifiers

private struct BackupSelection {
    let entry: SavedBackup
    let restore: Bool
}

struct BackupManagementView: View {
    var onImportCompleted: () -> Void = {}
    @EnvironmentObject private var store: ProductStore
    @Environment(\.dismiss) private var dismiss
    @AppStorage("dashboard.expiryWindow") private var windowRaw = ExpiryWindow.sevenDays.rawValue
    @State private var protectNewBackups = false
    @State private var backupPassword = ""
    @State private var backupPasswordAgain = ""
    @State private var askingPassword = false
    @State private var importSecret = ""
    @State private var importSecretError: String?
    @State private var pendingImportURL: URL?
    @State private var decryptedPlan: BackupImportPlan?
    @State private var unlocking = false
    private var passwordValid: Bool {
        !protectNewBackups || ((12...256).contains(backupPassword.count) && backupPassword == backupPasswordAgain)
    }
    private var chosenPassword: String? { protectNewBackups ? backupPassword : nil }
    @State private var message: String?
    @State private var showingImporter = false
    @State private var showingExporter = false
    @State private var showingBackups = false
    @State private var exportDocument: BackupDocument?
    @State private var importPlan: BackupImportPlan?
    @State private var selection: BackupSelection?
    @State private var importSucceeded = false

    var body: some View {
        NavigationStack {
            Form { controls }
                .navigationTitle(L10n.text("Backup, import and export"))
                #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L10n.text("Done")) { dismiss() } } }
        }
        #if os(macOS)
            .formStyle(.grouped)
            .frame(minWidth: 560, idealWidth: 680, minHeight: 480, idealHeight: 640)
        #endif
        .fileExporter(
            isPresented: $showingExporter, document: exportDocument, contentType: exportDocument?.contentType ?? .json,
            defaultFilename: BackupFiles.fileName()
        ) { result in
            switch result {
            case .success: message = L10n.text("Export completed.")
            case .failure(let error): if !cancelled(error) { message = error.localizedDescription }
            }
            exportDocument = nil
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.json, .scadutoBackup], allowsMultipleSelection: false) {
            result in
            switch result {
            case .success(let urls): if let url = urls.first { prepareImport(url) }
            case .failure(let error): if !cancelled(error) { message = error.localizedDescription }
            }
        }
        .sheet(
            isPresented: $showingBackups,
            onDismiss: {
                guard let selected = selection else { return }
                selection = nil
                if selected.restore { prepareImport(selected.entry.url) } else { exportSaved(selected.entry) }
            }
        ) {
            SavedBackupsView { entry, restore in
                selection = BackupSelection(entry: entry, restore: restore)
                showingBackups = false
            }.environmentObject(store)
        }
        .onDisappear {
            backupPassword = ""
            backupPasswordAgain = ""
            importSecret = ""
        }
        .sheet(
            isPresented: $askingPassword,
            onDismiss: {
                importSecret = ""
                importSecretError = nil
                pendingImportURL = nil
                if let plan = decryptedPlan {
                    decryptedPlan = nil
                    importPlan = plan
                }
            }
        ) {
            NavigationStack {
                Form {
                    Text(L10n.text("This backup is protected. Enter the password used to create it."))
                    SecureField(L10n.text("Backup password"), text: $importSecret)
                        .accessibilityIdentifier("backup.importPassword")
                    if let importSecretError {
                        Text(importSecretError).foregroundStyle(Color("ErrorText")).accessibilityIdentifier("backup.passwordError")
                    }
                    if unlocking { ProgressView() }
                    Button(L10n.text("Unlock backup")) {
                        guard let url = pendingImportURL else { return }
                        unlocking = true
                        Task {
                            defer { unlocking = false }
                            do {
                                decryptedPlan = try await store.prepareBackupImport(url, password: importSecret)
                                askingPassword = false
                            } catch { importSecretError = error.localizedDescription }
                        }
                    }.disabled(importSecret.isEmpty || unlocking).accessibilityIdentifier("backup.unlock")
                }
                .navigationTitle(L10n.text("Protected backup"))
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(L10n.text("Cancel")) { askingPassword = false }.disabled(unlocking)
                    }
                }
                .interactiveDismissDisabled(unlocking)
            }
        }
        .sheet(item: $importPlan, onDismiss: {
            // Unwind each sheet after its child has finished dismissing.
            guard importSucceeded else { return }
            importSucceeded = false
            onImportCompleted()
        }) { plan in
            BackupImportReview(plan: plan) { importSucceeded = true }
                .environmentObject(store)
        }
    }

    private var controls: some View {
        Section {
            Toggle(L10n.text("Password-protect manual backups and exports"), isOn: $protectNewBackups)
                .accessibilityIdentifier("backup.protection")
            if protectNewBackups {
                SecureField(L10n.text("New backup password"), text: $backupPassword)
                    .accessibilityIdentifier("backup.password")
                SecureField(L10n.text("Repeat password"), text: $backupPasswordAgain)
                    .accessibilityIdentifier("backup.passwordAgain")
                Text(L10n.text("Use 12 to 256 characters. The password is not stored and cannot be recovered."))
                    .font(.footnote).foregroundStyle(Color("SecondaryText"))
            }
            if store.archiveReadBlocked {
                Text(StorageFailure.unreadableLocalArchive.localizedDescription).font(.subheadline)
                Button(L10n.text("Export the original file for recovery")) {
                    Task {
                        do {
                            exportDocument = BackupDocument(data: try await store.exportUnreadableArchive(password: chosenPassword))
                            showingExporter = true
                        } catch { message = error.localizedDescription }
                    }
                }.disabled(!passwordValid).accessibilityIdentifier("backup.exportOriginal")
            }
            Button {
                createBackup()
            } label: {
                Label(L10n.text("Create backup"), systemImage: "externaldrive.badge.plus")
            }
            .accessibilityIdentifier("backup.create")
            .disabled(store.archiveReadBlocked || !passwordValid)
            Button {
                exportCurrent()
            } label: {
                Label(L10n.text("Export complete archive"), systemImage: "square.and.arrow.up")
            }
            .accessibilityIdentifier("backup.export")
            .disabled(store.archiveReadBlocked || !passwordValid)
            Button {
                showingImporter = true
            } label: {
                Label(L10n.text("Import archive"), systemImage: "square.and.arrow.down")
            }
            .accessibilityIdentifier("backup.import")
            .disabled(store.isInventoryReadOnly)
            Button {
                showingBackups = true
            } label: {
                Label(L10n.text("Saved backups"), systemImage: "clock.arrow.circlepath")
            }
            .accessibilityIdentifier("backup.browse")
            if let message { Text(message).font(.footnote).accessibilityIdentifier("backup.message") }
        } header: {
            Text(L10n.text("Backup, import and export"))
        } footer: {
            Text(
                L10n.text(
                    "The file includes products, notes and photos. In-app backups are deleted when you uninstall: export them to keep them elsewhere. Without password protection, anyone receiving the file can read it. Cloud credentials are not included."
                ))
        }
        .disabled(store.isStorageBusy)
    }

    private func cancelled(_ error: Error) -> Bool {
        (error as NSError).domain == NSCocoaErrorDomain && (error as NSError).code == NSUserCancelledError
    }

    private func createBackup() {
        Task {
            message = nil
            do {
                _ = try await store.createBackup(window: ExpiryWindow(rawValue: windowRaw), password: chosenPassword)
                message = L10n.text("Backup created with products and photos.")
            } catch { message = error.localizedDescription }
        }
    }
    private func exportCurrent() {
        Task {
            message = nil
            do {
                exportDocument = BackupDocument(
                    data: try await store.exportArchive(window: ExpiryWindow(rawValue: windowRaw), password: chosenPassword))
                showingExporter = true
            } catch { message = error.localizedDescription }
        }
    }
    private func exportSaved(_ entry: SavedBackup) {
        Task {
            message = nil
            do {
                exportDocument = BackupDocument(data: try await store.exportSavedBackup(entry))
                showingExporter = true
            } catch { message = error.localizedDescription }
        }
    }
    private func prepareImport(_ url: URL) {
        Task {
            message = nil
            do { importPlan = try await store.prepareBackupImport(url) } catch ProtectedBackupFailure.passwordRequired {
                pendingImportURL = url
                importSecret = ""
                importSecretError = nil
                askingPassword = true
            } catch { message = error.localizedDescription }
        }
    }
}

private struct SavedBackupsView: View {
    let select: (SavedBackup, Bool) -> Void
    @EnvironmentObject private var store: ProductStore
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [SavedBackup] = []
    @State private var deleting: SavedBackup?
    @State private var deletingBackup = false
    @State private var loading = true
    @State private var error: String?
    var body: some View {
        NavigationStack {
            List {
                if loading {
                    ProgressView()
                } else if let error {
                    Text(error).foregroundStyle(Color("WarningText"))
                } else if entries.isEmpty {
                    Text(L10n.text("No saved backups."))
                }
                ForEach(entries) { entry in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(entry.date.formatted(date: .abbreviated, time: .standard)).font(.headline)
                        Text(ByteCountFormatter.string(fromByteCount: entry.bytes, countStyle: .file)).font(.caption).foregroundStyle(Color("SecondaryText"))
                        if entry.url.pathExtension == "scadutobackup" {
                            Label(L10n.text("Protected backup"), systemImage: "lock.fill").font(.caption)
                        }
                        HStack {
                            Button {
                                select(entry, true)
                            } label: {
                                Label(L10n.text("Restore"), systemImage: "arrow.counterclockwise")
                            }
                            .accessibilityIdentifier("backup.restore")
                            .disabled(store.isInventoryReadOnly)
                            Spacer()
                            Button {
                                select(entry, false)
                            } label: {
                                Label(L10n.text("Export"), systemImage: "square.and.arrow.up")
                            }
                        }.buttonStyle(.borderless)
                    }.padding(.vertical, 6)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("backup.entry." + entry.url.lastPathComponent)
                        .swipeActions(allowsFullSwipe: false) {
                            // A destructive swipe role optimistically removes the row
                            // before confirmation. Only the alert performs deletion.
                            Button {
                                deleting = entry
                            } label: {
                                Label(L10n.text("Delete"), systemImage: "trash")
                            }
                            .tint(.red).accessibilityIdentifier("backup.requestDelete")
                        }
                }
            }
            .accessibilityIdentifier("backup.list")
            .disabled(deletingBackup)
            .alert(
                L10n.text("Delete this backup?"),
                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                presenting: deleting
            ) { entry in
                Button(L10n.text("Delete"), role: .destructive) {
                    Task {
                        deletingBackup = true
                        defer { deletingBackup = false }
                        do {
                            try await store.deleteSavedBackup(entry)
                            entries.removeAll { $0.id == entry.id }
                            deleting = nil
                        } catch { self.error = error.localizedDescription }
                    }
                }.accessibilityIdentifier("backup.confirmDelete")
                Button(L10n.text("Cancel"), role: .cancel) { deleting = nil }
            }
            .navigationTitle(L10n.text("Saved backups"))
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L10n.text("Done")) { dismiss() } } }
            .task {
                do { entries = try await store.savedBackups() } catch { self.error = error.localizedDescription }
                loading = false
            }
        }
    }
}

private struct BackupImportReview: View {
    let plan: BackupImportPlan
    let completed: () -> Void
    @EnvironmentObject private var store: ProductStore
    @EnvironmentObject private var preferences: CloudPreferences
    @Environment(\.dismiss) private var dismiss
    @State private var strategy = BackupImportStrategy.merge
    @State private var includePreferences = false
    @State private var confirmed = false
    @State private var error: String?
    var body: some View {
        NavigationStack {
            Form {
                Section(L10n.text("Import summary")) {
                    LabeledContent(
                        L10n.text("Current packages"),
                        value: store.archiveReadBlocked ? L10n.text("Unreadable") : "\(plan.currentCount)")
                    LabeledContent(L10n.text("Packages in the file"), value: "\(plan.incomingCount)")
                    LabeledContent(L10n.text("Existing identifiers"), value: "\(plan.matchingIDs)")
                    LabeledContent(
                        L10n.text("Packages after importing"), value: "\(strategy == .merge ? plan.mergedCount : plan.incomingCount)")
                }
                Section(L10n.text("Import options")) {
                    Picker(L10n.text("Mode"), selection: $strategy) {
                        if !store.archiveReadBlocked {
                            Text(L10n.text("Add to archive")).tag(BackupImportStrategy.merge)
                        }
                        Text(L10n.text("Replace archive")).tag(BackupImportStrategy.replace)
                    }.accessibilityIdentifier("backup.strategy")
                    if strategy == .merge {
                        Text(
                            L10n.text(
                                "Existing identifiers keep their current data. Independent entries for the same product stay separate and may appear as duplicates."
                            ))
                        if plan.possibleDuplicates > 0 {
                            LabeledContent(L10n.text("Possible matches to review"), value: "\(plan.possibleDuplicates)")
                        }
                    } else {
                        Text(
                            L10n.text(
                                "The active archive will be replaced with the file contents. Packages missing from the file will be removed from the active archive."
                            ))
                    }
                    Text(
                        L10n.text(
                            "A backup of the current archive is saved before applying data. Photos in the file are included in the import."
                        ))
                    if store.storageConnection != nil {
                        Text(L10n.text("Changes will also sync to the currently connected cloud archive."))
                            .foregroundStyle(Color("WarningText"))
                    }
                }
                if let raw = plan.backup.dashboardWindow, ExpiryWindow(rawValue: raw) != nil {
                    Section {
                        Toggle(L10n.text("Also import the dashboard window"), isOn: $includePreferences)
                        Text(L10n.text("If settings sync is enabled, this preference will be shared through iCloud."))
                            .font(.footnote).foregroundStyle(Color("SecondaryText"))
                    }
                }
                Section {
                    Toggle(L10n.text("I checked the summary and import mode"), isOn: $confirmed)
                        .accessibilityIdentifier("backup.confirm")
                    if store.isStorageBusy { ProgressView() }
                    if let error { Text(error).foregroundStyle(Color("WarningText")) }
                    Button(L10n.text("Apply import")) { apply() }
                        .disabled(!confirmed || store.isStorageBusy || store.isInventoryReadOnly)
                        .accessibilityIdentifier("backup.apply")
                }
            }
            .navigationTitle(L10n.text("Review import"))
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L10n.text("Cancel")) { dismiss() }.disabled(store.isStorageBusy) }
            }
            .interactiveDismissDisabled(store.isStorageBusy)
            .onAppear { if store.archiveReadBlocked { strategy = .replace } }
            .onChange(of: strategy) { _, _ in confirmed = false }
        }
    }
    private func apply() {
        Task {
            error = nil
            do {
                try await store.applyBackupImport(plan, strategy: strategy)
                if includePreferences, let raw = plan.backup.dashboardWindow, let window = ExpiryWindow(rawValue: raw) {
                    preferences.recordWindow(window)
                }
                completed()
                dismiss()
            } catch {
                self.error = error.localizedDescription
                confirmed = false
            }
        }
    }
}
