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

struct StorageReconciliation: View {
    let choice: SharedStorageChoice
    var initialSetup = false
    @EnvironmentObject private var store: ProductStore
    @EnvironmentObject private var preferences: CloudPreferences
    @Environment(\.dismiss) private var dismiss
    @State private var choosingFolder = false
    @State private var selectedFolder: URL?
    @State private var migration: StorageMigrationPlan?
    @State private var desiredStrategy = StorageMigrationStrategy.merge
    @State private var adopted = false
    @State private var message: String?
    @State private var preparing = false
    @State private var needsAuthorization = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if choice.mode == .folder {
                        Text(
                            L10n.text(
                                initialSetup
                                    ? "We will connect this device to the existing iCloud archive. Existing data will not be changed without confirmation."
                                    : "Another device chose a cloud archive. This device’s archive has not been changed."
                            ))
                        LabeledContent(L10n.text("Shared archive"), value: choice.folderName ?? L10n.text("Cloud folder"))
                    } else {
                        Text(
                            L10n.text(
                                "Another device chose local storage. You can keep the current archive or use a local copy on this device."
                            ))
                    }
                    LabeledContent(L10n.text("Packages on this device"), value: "\(store.products.count)")
                }
                Section(L10n.text("How would you like to proceed?")) {
                    Button(L10n.text("Keep this device’s archive")) {
                        Task {
                            do {
                                if initialSetup && store.storageConnection == nil { try await store.useLocalStorageAsync(announce: false) }
                                preferences.acknowledge(choice)
                                dismiss()
                            } catch { message = error.localizedDescription }
                        }
                    }.accessibilityIdentifier("storage.keepCurrent")
                    if choice.mode == .folder {
                        Button(L10n.text("Merge local data into the cloud archive")) { choose(.merge) }
                            .accessibilityIdentifier("storage.reconcileMerge")
                        Button(L10n.text("Use cloud without adding local data")) { choose(.replaceLocal) }
                            .accessibilityIdentifier("storage.reconcileReplace")
                        Text(
                            L10n.text(
                                "The app’s iCloud folder is located automatically. If there is local data, you will see a review before merging or replacing it."
                            )
                        )
                        .font(.footnote).foregroundStyle(Color("SecondaryText"))
                        if !store.products.isEmpty {
                            Text(
                                L10n.text(
                                    "Merging independently created archives can result in duplicates. Choosing only the cloud will preserve a local backup before switching."
                                )
                            )
                            .font(.footnote).foregroundStyle(Color("SecondaryText"))
                        }
                    } else {
                        Button(L10n.text("Use a local copy on this device")) {
                            Task {
                                do {
                                    guard preferences.isCurrent(choice) else { throw StorageFailure.changed }
                                    try await store.useLocalStorageAsync(announce: false)
                                    preferences.acknowledge(choice)
                                    dismiss()
                                } catch { message = error.localizedDescription }
                            }
                        }
                    }
                    if store.isStorageBusy || preparing { ProgressView(L10n.text("Updating archive…")) }
                }
                .disabled(store.isStorageBusy || preparing)
                if needsAuthorization {
                    Section {
                        if store.storageConnection == nil {
                            Text(
                                L10n.text(
                                    "To recover an archive from an earlier version, authorize the original folder containing ScadutoArchive. The app will verify it is the same archive used before, without creating an empty one."
                                ))
                            LabeledContent(L10n.text("Previous folder"), value: choice.folderName ?? "Scaduto!")
                            #if os(iOS)
                                Button(L10n.text("Authorize the original folder")) { choosingFolder = true }
                                    .accessibilityIdentifier("storage.authorizeOriginal")
                            #endif
                        } else {
                            Text(
                                L10n.text(
                                    "For an external folder from the previous version, open Advanced options on the connected device and choose Use the default iCloud folder. Data will be copied after your confirmation; this device can then connect automatically."
                                ))
                            #if os(iOS)
                                DisclosureGroup(L10n.text("Manual authorization of an external folder")) {
                                    Button(L10n.text("Authorize the existing folder")) { choosingFolder = true }
                                }
                            #endif
                        }
                    }
                }
                if let message { Section { Text(message).foregroundStyle(Color("WarningText")) } }
            }
            .navigationTitle(L10n.text(initialSetup ? "Connecting the iCloud archive" : "Archive changed on another device"))
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("Later")) {
                        preferences.postpone(choice)
                        dismiss()
                    }
                    .disabled(store.isStorageBusy || preparing)
                }
            }
            .interactiveDismissDisabled()
        }
        #if os(iOS)
            .sheet(
                isPresented: $choosingFolder,
                onDismiss: {
                    guard let url = selectedFolder else { return }
                    selectedFolder = nil
                    Task {
                        do {
                            guard preferences.isCurrent(choice) else { throw StorageFailure.changed }
                            var plan = try await store.prepareStorageFolder(url, expectedArchiveID: choice.archiveID, requireExisting: true)
                            plan.reconnectingPreviousArchive = true
                            migration = plan
                        } catch { message = error.localizedDescription }
                    }
                }
            ) { StorageFolderPicker(initialDirectory: store.recoveryFolderHint) { selectedFolder = $0 } }
        #endif
        .task { if initialSetup { choose(.replaceLocal) } }
        .sheet(item: $migration, onDismiss: { if adopted { dismiss() } }) { plan in
            StorageMigrationReview(plan: plan, initialStrategy: desiredStrategy) { strategy in
                do {
                    guard preferences.isCurrent(choice) else { throw StorageFailure.changed }
                    try await store.activateStorageFolder(plan, strategy: strategy, announce: false)
                    preferences.acknowledge(choice)
                    adopted = true
                    return true
                } catch {
                    message = error.localizedDescription
                    return false
                }
            }.environmentObject(store)
        }
    }

    private func choose(_ strategy: StorageMigrationStrategy) {
        desiredStrategy = strategy
        message = nil
        preparing = true
        Task {
            defer { preparing = false }
            do {
                guard preferences.isCurrent(choice) else { throw StorageFailure.changed }
                let plan = try await store.prepareSharedCloudChoice(choice)
                guard preferences.isCurrent(choice) else { throw StorageFailure.changed }
                if store.products.isEmpty {
                    try await store.activateStorageFolder(plan, strategy: .replaceLocal, announce: false)
                    preferences.acknowledge(choice)
                    dismiss()
                } else {
                    migration = plan
                }
            } catch StorageFailure.externalAuthorizationRequired {
                needsAuthorization = true
                message = StorageFailure.externalAuthorizationRequired.localizedDescription
            } catch { message = error.localizedDescription }
        }
    }
}
