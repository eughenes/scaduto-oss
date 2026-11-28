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

import CloudKit
import CryptoKit
import SwiftUI

#if os(iOS)
    import UIKit
#else
    import AppKit
#endif

struct FamilyInvitation: Identifiable {
    let id = UUID()
    let metadata: CKShare.Metadata
}

@MainActor
final class FamilyInvitationCenter: ObservableObject {
    static let shared = FamilyInvitationCenter(
        pendingInvitationFile: StorageConfiguration.app.localArchiveURL.deletingLastPathComponent()
            .appendingPathComponent("pending-family-invitation"))
    @Published var invitation: FamilyInvitation?
    @Published var message: String?
    @Published var presentInRoot = false
    private let pendingInvitationFile: URL
    private static let maximumInvitationBytes = 256 * 1024
    private var activeShareID: CKRecord.ID?
    private var acceptedLocations: [CKRecord.ID: FamilyCloudLocation] = [:]
    private var activeLocation: FamilyCloudLocation?

    init(pendingInvitationFile: URL) {
        self.pendingInvitationFile = pendingInvitationFile
        restorePendingInvitation()
    }

    func restorePendingInvitation() {
        guard invitation == nil else { return }
        do {
            let info = try pendingInvitationFile.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true,
                  let size = info.fileSize, size <= Self.maximumInvitationBytes,
                  let metadata = try NSKeyedUnarchiver.unarchivedObject(
                    ofClass: CKShare.Metadata.self, from: Data(contentsOf: pendingInvitationFile)),
                  Self.isSupported(metadata) else {
                removePendingInvitationFile()
                return
            }
            guard !isActiveShare(metadata.share.recordID) else {
                removePendingInvitationFile()
                return
            }
            activeShareID = metadata.share.recordID
            invitation = FamilyInvitation(metadata: metadata)
        } catch {
            // Protected data may be unavailable until the device unlocks.
            // The active scene retries without automatically presenting a sheet.
        }
    }

    private func savePendingInvitation(_ metadata: CKShare.Metadata) throws {
        let data = try NSKeyedArchiver.archivedData(withRootObject: metadata, requiringSecureCoding: true)
        guard data.count <= Self.maximumInvitationBytes else { throw FamilyFailure.invitation }
        try FileManager.default.createDirectory(at: pendingInvitationFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
            try data.write(to: pendingInvitationFile, options: [.atomic, .completeFileProtection])
        #else
            try data.write(to: pendingInvitationFile, options: .atomic)
        #endif
    }

    private func removePendingInvitationFile() {
        try? FileManager.default.removeItem(at: pendingInvitationFile)
    }

    private func clearInvitation() {
        removePendingInvitationFile()
        invitation = nil
        activeShareID = nil
        presentInRoot = false
        message = nil
    }

    private static func isSupported(_ metadata: CKShare.Metadata) -> Bool {
        metadata.containerIdentifier == StorageConfiguration.app.iCloudContainerIdentifier
            && CloudKitFamilyTransport.permitsShare(metadata.share)
    }

    var hasAcceptedInvitation: Bool {
        guard let invitation else { return false }
        return acceptedLocation(for: invitation.metadata.share.recordID) != nil || invitation.metadata.participantStatus == .accepted
    }
    func acceptedLocation(for shareID: CKRecord.ID) -> FamilyCloudLocation? { acceptedLocations[shareID] }
    func markAccepted(shareID: CKRecord.ID, location: FamilyCloudLocation) {
        if acceptedLocations.count >= 8 { acceptedLocations.removeAll() }
        acceptedLocations[shareID] = location
        objectWillChange.send()
    }
    func forgetAccepted(shareID: CKRecord.ID) { acceptedLocations.removeValue(forKey: shareID); objectWillChange.send() }
    func isActiveShare(_ shareID: CKRecord.ID) -> Bool {
        guard let activeLocation else { return false }
        return shareID.recordName == CKRecordNameZoneWideShare && shareID.zoneID.zoneName == activeLocation.zoneName
            && shareID.zoneID.ownerName == activeLocation.ownerName
    }
    func updateActiveArchive(_ connection: StorageConnection?) {
        let previous = activeLocation
        activeLocation = connection?.isFamily == true && connection?.familyAccessEnded != true ? connection?.familyCloud : nil
        if let previous, activeLocation != previous {
            acceptedLocations = acceptedLocations.filter { $0.value != previous }
            if let invitation, invitation.metadata.share.recordID.zoneID.zoneName == previous.zoneName,
                invitation.metadata.share.recordID.zoneID.ownerName == previous.ownerName {
                clearInvitation()
            }
        }
        guard let activeLocation else { return }
        acceptedLocations = acceptedLocations.filter {
            $0.value.archiveID != activeLocation.archiveID || $0.value.accountID != activeLocation.accountID
                || $0.value.ownerName != activeLocation.ownerName || $0.value.zoneName != activeLocation.zoneName
        }
        if let invitation, isActiveShare(invitation.metadata.share.recordID) {
            clearInvitation()
        }
    }

    func receive(_ metadata: CKShare.Metadata) {
        guard CloudKitFamilyTransport.permitsShare(metadata.share) else {
            message = FamilyFailure.publicSharing.localizedDescription
            return
        }
        guard Self.isSupported(metadata) else {
            message = FamilyFailure.invitation.localizedDescription
            return
        }
        guard !isActiveShare(metadata.share.recordID) else { return }
        guard activeShareID != metadata.share.recordID || invitation == nil else { return }
        do { try savePendingInvitation(metadata) }
        catch { removePendingInvitationFile() }
        activeShareID = metadata.share.recordID
        #if os(iOS)
            let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
            presentInRoot = windows.first(where: \.isKeyWindow)?.rootViewController?.presentedViewController == nil
        #else
            presentInRoot = NSApplication.shared.keyWindow?.attachedSheet == nil
        #endif
        invitation = FamilyInvitation(metadata: metadata)
    }
    nonisolated static func isInvitationURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
            host == "icloud.com" || host.hasSuffix(".icloud.com")
        else { return false }
        return url.path.hasPrefix("/share/")
    }
    func receive(_ url: URL) async {
        guard Self.isInvitationURL(url) else { return }
        do {
            let container = CKContainer(identifier: StorageConfiguration.app.iCloudContainerIdentifier)
            receive(try await container.shareMetadata(for: url))
        } catch { message = error.localizedDescription }
    }
}

#if os(iOS)
    @MainActor
    final class FamilySceneDelegate: NSObject, UIWindowSceneDelegate {
        func windowScene(_ windowScene: UIWindowScene, userDidAcceptCloudKitShareWith metadata: CKShare.Metadata) {
            FamilyInvitationCenter.shared.receive(metadata)
        }
        func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
            if let metadata = options.cloudKitShareMetadata { FamilyInvitationCenter.shared.receive(metadata) }
        }
    }
#else
    @MainActor
    final class FamilyMacAppDelegate: NSObject, NSApplicationDelegate {
        func application(_ application: NSApplication, userDidAcceptCloudKitShareWith metadata: CKShare.Metadata) {
            FamilyInvitationCenter.shared.receive(metadata)
        }
    }
#endif

struct FamilyInvitationView: View {
    let invitation: FamilyInvitation
    @EnvironmentObject private var store: ProductStore
    @Environment(\.dismiss) private var dismiss
    @State private var plan: FamilyJoinPlan?
    @State private var busy = false
    @State private var message: String?
    @ObservedObject private var invitations = FamilyInvitationCenter.shared
    private var accepted: Bool {
        invitations.acceptedLocation(for: invitation.metadata.share.recordID) != nil || invitation.metadata.participantStatus == .accepted
    }

    var body: some View {
        Group {
            if let plan {
                FamilyJoinReview(plan: plan)
            } else {
                NavigationStack {
                    Form {
                        Section {
                            if store.mustStopOwnedFamilyBeforeJoining { FamilyOwnerInvitationRequirement() }
                            Text(
                                L10n.text(
                                    accepted
                                        ? "The invitation is accepted. Review the family archive before switching. Your current archive stays selected."
                                        : "You have been invited to a family archive. Accept to review its contents before changing this device’s archive."
                                ))
                            Text(
                                L10n.text(
                                    "The current archive stays selected until you confirm. Accepting an invitation grants access but does not upload your products."
                                ))
                            Button(L10n.text(accepted ? "Review family archive" : "Accept and review invitation")) {
                                reviewInvitation()
                            }.disabled(busy || store.mustStopOwnedFamilyBeforeJoining).accessibilityIdentifier("family.accept")
                            if busy { ProgressView() }
                            if let message {
                                if accepted && !store.mustStopOwnedFamilyBeforeJoining {
                                    Text(L10n.text("The invitation is accepted, but the archive could not be loaded. Check your connection and try reviewing again. Your current archive is unchanged."))
                                        .foregroundStyle(Color("WarningText"))
                                }
                                Text(message).foregroundStyle(Color("WarningText"))
                            }
                        }
                    }
                    .navigationTitle(L10n.text("Family invitation"))
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button(L10n.text("Cancel")) { dismiss() }.disabled(busy) } }
                }
            }
        }
        .interactiveDismissDisabled(busy || store.isStorageBusy)
        .task(id: invitation.id) { if accepted && !store.mustStopOwnedFamilyBeforeJoining { reviewInvitation() } }
    }

    private func reviewInvitation() {
        guard !busy else { return }
        busy = true
        message = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                guard let cloud = store.familyCloud as? CloudKitFamilyTransport else { throw FamilyFailure.unavailable }
                let shareID = invitation.metadata.share.recordID
                let location = try await store.resolveFamilyInvitation {
                    if let remembered = invitations.acceptedLocation(for: shareID) {
                        do { _ = try await cloud.status(location: remembered) }
                        catch FamilyFailure.account { invitations.forgetAccepted(shareID: shareID); throw FamilyFailure.account }
                        return remembered
                    }
                    let location = try await cloud.accept(invitation.metadata)
                    // Retain a completed acceptance even if the later product read fails.
                    invitations.markAccepted(shareID: shareID, location: location)
                    return location
                }
                plan = try await store.prepareFamilyInvitationReview(location)
            } catch { message = error.localizedDescription }
        }
    }
}

struct FamilyJoinReview: View {
    @State private var plan: FamilyJoinPlan
    @EnvironmentObject private var store: ProductStore
    @Environment(\.dismiss) private var dismiss
    @State private var strategy = StorageMigrationStrategy.replaceLocal
    @State private var confirmed = false
    @State private var message: String?
    @State private var failed = false
    @State private var working = false

    init(plan: FamilyJoinPlan) { _plan = State(initialValue: plan) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if store.mustStopOwnedFamilyBeforeJoining { FamilyOwnerInvitationRequirement() }
                    LabeledContent(L10n.text("Packages on this device"), value: "\(plan.currentCount)")
                    LabeledContent(L10n.text("Packages at the destination"), value: "\(plan.destinationCount)")
                    ArchiveDifferenceRows(differences: plan.differences)
                    Picker(L10n.text("How to proceed"), selection: $strategy) {
                        Text(L10n.text("Use the family archive without adding my products")).tag(StorageMigrationStrategy.replaceLocal)
                        if plan.snapshot.status.canWrite {
                            Text(L10n.text("Merge my products into the family archive")).tag(StorageMigrationStrategy.merge)
                        }
                    }.pickerStyle(.inline).accessibilityIdentifier("family.strategy")
                    if !plan.snapshot.status.canWrite {
                        Text(L10n.text("This family archive is read-only. Ask the owner for editing permission."))
                    }
                    Text(
                        L10n.text(
                            "A local backup is saved before switching. Independently created products may appear twice after merging."))
                    if strategy == .merge {
                        LabeledContent(L10n.text("Packages after merging"), value: "\(plan.mergedCount)")
                        if plan.possibleDuplicateCount > 0 {
                            LabeledContent(L10n.text("Possible matches to review"), value: "\(plan.possibleDuplicateCount)")
                        }
                        Text(
                            L10n.text(
                                "All products, including medicines, sensors, notes, photos and any retained catalogue history, will be visible to participants. People with editing access can change or delete shared data."
                            ))
                    }
                    Text(L10n.text("Only one archive is active on this device. The previous personal cloud archive is preserved."))
                    if failed {
                        Button(L10n.text("Review family archive")) { refreshReview() }
                            .accessibilityIdentifier("family.refreshReview")
                            .disabled(store.isStorageBusy || working || store.mustStopOwnedFamilyBeforeJoining)
                    } else {
                        Button(L10n.text("Use family archive")) { confirmed = true }
                            .accessibilityIdentifier("family.activate")
                            .disabled(store.isStorageBusy || working || store.mustStopOwnedFamilyBeforeJoining)
                    }
                    if working || store.isStorageBusy { ProgressView(L10n.text("Updating archive…")) }
                    if let message { Text(message).foregroundStyle(Color("WarningText")) }
                }
            }
            .navigationTitle(L10n.text("Review family archive"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L10n.text("Cancel")) { dismiss() }.disabled(store.isStorageBusy || working) }
            }
            .alert(L10n.text("Confirm family archive"), isPresented: $confirmed) {
                Button(L10n.text("Cancel"), role: .cancel) {}
                Button(L10n.text("Confirm and continue")) {
                    working = true
                    Task {
                        defer { working = false }
                        do {
                            try await store.activateFamily(plan, strategy: strategy)
                            FamilyInvitationCenter.shared.updateActiveArchive(store.storageConnection)
                            dismiss()
                            await store.syncStorage()
                        } catch {
                            failed = true
                            message = error.localizedDescription
                        }
                    }
                }
            } message: {
                Text(
                    L10n.text(
                        strategy == .merge
                            ? "Your products will be added to the shared archive and may create duplicates. Continue?"
                            : "Use the shared archive and keep this device’s previous products in a local backup?"))
            }
        }
        .interactiveDismissDisabled(store.isStorageBusy || working)
    }

    private func refreshReview() {
        working = true
        message = nil
        Task {
            defer { working = false }
            do {
                plan = try await store.prepareFamilyJoin(plan.location)
                if !plan.snapshot.status.canWrite { strategy = .replaceLocal }
                failed = false
            } catch { message = error.localizedDescription }
        }
    }
}

/// Explicitly end ownership before the invitation acceptance/review can proceed.
private struct FamilyOwnerInvitationRequirement: View {
    @EnvironmentObject private var store: ProductStore
    @State private var confirmStop = false
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(FamilyFailure.ownsActiveFamily.localizedDescription)
                .foregroundStyle(Color("WarningText")).accessibilityIdentifier("family.ownerInvitationBlocked")
            if store.storageConnection?.familyCloud?.isOwner == true {
                Button(L10n.text("Stop family sharing"), role: .destructive) { confirmStop = true }
                    .disabled(busy || store.isStorageBusy || store.connectivity != .available)
                    .accessibilityIdentifier("family.stopBeforeAccept")
            }
            if busy { ProgressView() }
            if let message { Text(message).foregroundStyle(Color("WarningText")) }
        }
        .alert(L10n.text("Stop family sharing?"), isPresented: $confirmStop) {
            Button(L10n.text("Cancel"), role: .cancel) {}
            Button(L10n.text("Stop sharing"), role: .destructive) {
                busy = true
                message = nil
                Task { @MainActor in
                    defer { busy = false }
                    do { try await store.stopCloudFamily() }
                    catch { message = error.localizedDescription }
                }
            }
        } message: {
            Text(L10n.text("Participants will lose access. Your archive stays on iCloud as a personal archive; downloaded copies cannot be erased remotely."))
        }
    }
}

private struct FamilySharePresentation: Identifiable {
    let id = UUID()
    let share: CKShare
    let container: CKContainer
    let location: FamilyCloudLocation
}

struct FamilyCloudSettings: View {
    @EnvironmentObject private var store: ProductStore
    @State private var message: String?
    @State private var busy = false
    @State private var confirmStart = false
    @State private var confirmStop = false
    @State private var confirmLeave = false
    @State private var personalAfterExit: StorageMigrationPlan?
    @State private var reviewingOwnerExit: Bool?
    @State private var confirmForget = false
    @State private var presentation: FamilySharePresentation?
    @State private var joining: FamilyJoinPlan?
    @ObservedObject private var invitations = FamilyInvitationCenter.shared
    @State private var reviewInvitation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if store.unavailablePreferredFamily != nil {
                Button(L10n.text("Forget unavailable family archive")) { confirmForget = true }
                    .accessibilityIdentifier("family.forgetUnavailable")
            }
            if invitations.invitation != nil {
                Button(L10n.text(invitations.hasAcceptedInvitation ? "Review family archive" : "Review family invitation")) { reviewInvitation = true }
                    .accessibilityIdentifier("family.reviewInvitation")
            }
            if store.storageConnection?.familyAccessEnded == true {
                FamilyAccessEndedView()
            } else if let location = store.storageConnection?.familyCloud {
                LabeledContent(L10n.text("Your role"), value: L10n.text(location.isOwner ? "Owner" : "Participant"))
                LabeledContent(
                    L10n.text("Sharing"),
                    value: L10n.text(
                        store.familyCloudStatus.map { $0.shared ? "Sharing active" : "Personal iCloud archive" }
                            ?? "Checking sharing status…"))
                if let status = store.familyCloudStatus {
                    Text(L10n.text(status.canWrite ? "Can edit" : "Read only")).font(.footnote)
                    if status.shared && status.members.count <= 1 {
                        Text(L10n.text("No invitations yet. Add participants to share this archive.")).font(.footnote)
                    }
                    ForEach(status.members) { member in
                        FamilyMemberRow(member: member)
                    }
                }
                if location.isOwner {
                    if store.familyCloudStatus?.shared == false {
                        Button(L10n.text("Share current archive with family")) { confirmStart = true }
                            .accessibilityIdentifier("family.enable")
                    } else {
                        Button(L10n.text("Invitations and participants")) { openManager(location) }
                            .accessibilityIdentifier("family.invite")
                        Button(L10n.text("Stop family sharing"), role: .destructive) { confirmStop = true }
                            .accessibilityIdentifier("family.disable")
                    }
                } else {
                    Button(L10n.text("Invitations and participants")) { openManager(location) }
                    Button(L10n.text("Leave family archive"), role: .destructive) { confirmLeave = true }
                        .accessibilityIdentifier("family.leave")
                }
                Text(
                    L10n.text(
                        "Removing access does not erase copies already downloaded. Offline changes sync while the app is active or when it reopens."
                    )
                )
                .font(.footnote).foregroundStyle(Color("SecondaryText"))
            } else if store.canReviewDeferredFamily || store.pendingFamilyJoin != nil {
                Button(L10n.text("Review family archive")) {
                    perform { joining = try await store.prepareDeferredFamilyReview() }
                }
                .disabled(store.pendingFamilyJoin != nil)
                .accessibilityIdentifier("family.reviewDeferred")
            } else if store.storageConnection?.isDefaultICloud == true {
                Button(L10n.text("Share current archive with family")) { confirmStart = true }
                    .accessibilityIdentifier("family.enable")
            } else {
                Text(L10n.text("Choose Cloud storage to create a family archive. You can accept an invitation while using local storage."))
                    .font(.footnote)
            }
            // Discovery controls belong to an active Family session. Personal
            // cloud and local archives retain only explicit incoming invitations.
            if store.hasActiveFamilyArchive {
                ForEach(store.reviewableFamilyArchives) { location in
                    Button {
                        perform { joining = try await store.prepareFamilyJoin(location) }
                    } label: {
                        Label(
                            L10n.text(location.isOwner ? "Review my shared archive" : "Review an accepted family archive"),
                            systemImage: "person.2")
                    }.accessibilityIdentifier("family.reviewAvailable")
                }
                Button(L10n.text("Refresh family invitations")) {
                    perform {
                        await store.discoverFamilyArchives(force: true)
                        await store.refreshCloudFolderStatus()
                    }
                }.accessibilityIdentifier("family.refresh")
            }
            if busy || store.isStorageBusy { ProgressView() }
            if let message { Text(message).foregroundStyle(Color("WarningText")) }
        }
        .buttonStyle(.borderless)
        .accessibilityElement(children: .contain)
        .disabled(busy || store.isStorageBusy || store.connectivity == .offline)
        .task(id: store.storageConnection?.id) {
            await store.refreshCloudFolderStatus()
            if store.hasActiveFamilyArchive { await store.discoverFamilyArchives() }
        }
        .alert(L10n.text("Share the current archive?"), isPresented: $confirmStart) {
            Button(L10n.text("Cancel"), role: .cancel) {}
            Button(L10n.text("Share archive")) {
                perform {
                    try await store.enableCloudFamily()
                    if let location = store.storageConnection?.familyCloud { openManager(location) }
                }
            }
        } message: {
            Text(
                L10n.text(
                    "All products, including medicines, sensors, notes, photos and any retained catalogue history, will be visible to participants. People with editing access can change or delete shared data."
                ))
        }
        .alert(L10n.text("Stop family sharing?"), isPresented: $confirmStop) {
            Button(L10n.text("Cancel"), role: .cancel) {}
            Button(L10n.text("Use only this device"), role: .destructive) {
                perform {
                    try await store.stopCloudFamily()
                    try await store.keepEndedFamilyCopy()
                }
            }
            Button(L10n.text("Stop sharing and review personal iCloud")) {
                reviewPersonalCloudForExit(asOwner: true)
            }.accessibilityIdentifier("family.stopToPersonalCloud")
        } message: {
            Text(
                L10n.text(
                    "Participants will lose access. Your data and unsent changes are kept on this device."
                ))
        }
        .alert(L10n.text("Leave family archive?"), isPresented: $confirmLeave) {
            Button(L10n.text("Cancel"), role: .cancel) {}
            Button(L10n.text("Leave and keep copy"), role: .destructive) { perform { try await store.leaveCloudFamilyKeepingCopy() } }
            Button(L10n.text("Leave and use personal iCloud")) {
                reviewPersonalCloudForExit(asOwner: false)
            }.accessibilityIdentifier("family.leaveToPersonalCloud")
        } message: {
            Text(
                L10n.text(
                    "Choose a local copy or compare it with your personal iCloud archive. Cancelling the comparison keeps Family active. Other participants’ access is unchanged."
                ))
        }
        .alert(L10n.text("Forget the previous family selection?"), isPresented: $confirmForget) {
            Button(L10n.text("Cancel"), role: .cancel) {}
            Button(L10n.text("Forget selection")) { perform { try await store.forgetUnavailableFamilySelection() } }
        } message: {
            Text(
                L10n.text(
                    "This forgets the archive choice for this Apple account’s future installations. Products stay local on this device. Sharing and other participants are not removed; you can choose personal Cloud storage or accept another invitation."
                ))
        }
        .sheet(item: $personalAfterExit, onDismiss: returnToExitChoice) { plan in
            StorageMigrationReview(plan: plan, initialStrategy: .merge) { strategy in
                do {
                    try await store.activateStorageFolder(plan, strategy: strategy)
                    return true
                } catch {
                    message = error.localizedDescription
                    return false
                }
            }.environmentObject(store)
        }
        .sheet(item: $joining) { FamilyJoinReview(plan: $0).environmentObject(store) }
        .sheet(isPresented: $reviewInvitation) {
            if let invitation = invitations.invitation { FamilyInvitationView(invitation: invitation).environmentObject(store) }
        }
        #if os(iOS)
            .sheet(item: $presentation, onDismiss: { Task { await store.refreshCloudFolderStatus() } }) { item in
                FamilySharingManager(item: item) { error in
                    if let error { message = error.localizedDescription }
                    Task { await store.refreshCloudFolderStatus() }
                }.environmentObject(store)
            }
        #else
            .sheet(item: $presentation, onDismiss: { Task { await store.refreshCloudFolderStatus() } }) { item in
                NativeFamilySharing(share: item.share, container: item.container) { error in
                    if let error { message = error.localizedDescription }
                    Task { await store.refreshCloudFolderStatus() }
                }
            }
        #endif
    }

    private func reviewPersonalCloudForExit(asOwner: Bool) {
        perform {
            let plan = try await store.prepareFamilyExitToPersonalCloud()
            reviewingOwnerExit = asOwner
            personalAfterExit = plan
        }
    }

    private func returnToExitChoice() {
        guard let isOwner = reviewingOwnerExit else { return }
        reviewingOwnerExit = nil
        guard store.hasActiveFamilyArchive else { return }
        if isOwner { confirmStop = true } else { confirmLeave = true }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do { try await operation() } catch { message = error.localizedDescription }
        }
    }
    private func openManager(_ location: FamilyCloudLocation) {
        Task {
            do {
                #if DEBUG && os(iOS)
                if ProcessInfo.processInfo.arguments.contains("--ui-test-family-manager") {
                    let zone = CKRecordZone.ID(zoneName: location.zoneName, ownerName: location.ownerName)
                    presentation = FamilySharePresentation(share: CKShare(recordZoneID: zone),
                                                          container: CKContainer(identifier: SystemDefaultCloud.container), location: location)
                    return
                }
                #endif
                guard let cloud = store.familyCloud as? CloudKitFamilyTransport else { throw FamilyFailure.unavailable }
                let share = try await cloud.sharingRecord(location: location)
                presentation = FamilySharePresentation(share: share, container: cloud.container, location: location)
            } catch { message = error.localizedDescription }
        }
    }
}

/// Correlate save/dismiss callbacks without reopening a cancelled, failed or stale session.
struct FamilySharingContinuation {
    private var session: UUID?
    private var saved = false
    private var dismissed = false
    private var blocked = false
    private var consumed = false
    var isActive: Bool { session != nil }
    func isCurrent(_ id: UUID) -> Bool { session == id }

    mutating func begin(_ id: UUID) {
        session = id
        saved = false
        dismissed = false
        blocked = false
        consumed = false
    }
    mutating func didSave(_ id: UUID) -> Bool {
        guard session == id else { return false }
        saved = true
        return takeReopen()
    }
    mutating func didDismiss() -> Bool {
        guard session != nil else { return false }
        dismissed = true
        return takeReopen()
    }
    mutating func block(_ id: UUID) { if session == id { blocked = true } }
    mutating func end() { session = nil }
    private mutating func takeReopen() -> Bool {
        guard saved, dismissed, !blocked, !consumed else { return false }
        consumed = true
        return true
    }
}

#if os(iOS)
    /// Keep the participant list alive when Apple's invitation controller dismisses itself.
    /// Each subsequent presentation fetches the saved share rather than reusing stale participants.
    private struct FamilySharingManager: View {
        let item: FamilySharePresentation
        let changed: (Error?) -> Void
        @EnvironmentObject private var store: ProductStore
        @Environment(\.dismiss) private var dismiss
        @State private var controls: FamilySharePresentation?
        @State private var continuation = FamilySharingContinuation()
        @State private var openedInitially = false
        @State private var busy = false
        @State private var message: String?

        var body: some View {
            NavigationStack {
                Form {
                    Section(L10n.text("Invitations and participants")) {
                        if let status = store.familyCloudStatus {
                            Text(L10n.text(status.shared ? "Sharing active" : "Personal iCloud archive"))
                            ForEach(status.members) { member in
                                FamilyMemberRow(member: member)
                            }
                        }
                        if store.storageConnection?.familyAccessEnded != true && store.familyCloudStatus?.shared != false {
                            Button(L10n.text("Open sharing controls")) { openControls() }
                                .accessibilityIdentifier("family.managerOpen")
                                .disabled(busy || store.isStorageBusy)
                        }
                        if busy { ProgressView() }
                        if let message { Text(message).foregroundStyle(Color("WarningText")) }
                    }
                }
                .navigationTitle(L10n.text("Invitations and participants"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L10n.text("Done")) { dismiss() }
                            .accessibilityIdentifier("family.managerDone").disabled(busy)
                    }
                }
            }
            .onAppear {
                guard !openedInitially else { return }
                openedInitially = true
                continuation.begin(item.id)
                controls = item
            }
            .onDisappear { continuation.end() }
            .sheet(item: $controls, onDismiss: {
                changed(nil)
                if continuation.didDismiss() { openControls() }
            }) { current in
                NativeFamilySharing(share: current.share, container: current.container) { handleChange($0, session: current.id) }
            }
        }

        private func handleChange(_ event: FamilySharingControlEvent, session: UUID) {
            guard continuation.isCurrent(session) else { return }
            switch event {
            case .saved:
                changed(nil)
                if continuation.didSave(session) { openControls() }
            case .stopped:
                continuation.block(session)
                changed(nil)
            case .failed(let error):
                continuation.block(session)
                message = error.localizedDescription
                changed(error)
            }
        }
        private func presentControls(_ next: FamilySharePresentation) {
            continuation.begin(next.id)
            controls = next
        }
        private var canPresentControls: Bool {
            guard continuation.isActive, store.hasActiveFamilyArchive, store.connectivity == .available,
                let location = store.storageConnection?.familyCloud else { return false }
            return location.archiveID == item.location.archiveID && location.zoneName == item.location.zoneName
                && location.ownerName == item.location.ownerName && location.accountID == item.location.accountID
                && location.isOwner == item.location.isOwner
        }
        private func openControls() {
            guard !busy else { return }
            busy = true
            message = nil
            Task { @MainActor in
                defer { busy = false }
                do {
                    guard canPresentControls else { throw FamilyFailure.changed }
                    guard let cloud = store.familyCloud as? CloudKitFamilyTransport else {
                        throw FamilyFailure.changed
                    }
                    let share = try await cloud.sharingRecord(location: item.location)
                    guard canPresentControls else { throw FamilyFailure.changed }
                    presentControls(FamilySharePresentation(share: share, container: cloud.container, location: item.location))
                } catch { message = error.localizedDescription }
            }
        }
    }

    private enum FamilySharingControlEvent {
        case saved, stopped, failed(Error)
    }


    private struct NativeFamilySharing: UIViewControllerRepresentable {
        let share: CKShare
        let container: CKContainer
        let changed: (FamilySharingControlEvent) -> Void
        func makeCoordinator() -> Coordinator { Coordinator(changed) }
        func makeUIViewController(context: Context) -> UICloudSharingController {
            let controller = UICloudSharingController(share: share, container: container)
            controller.availablePermissions = [.allowPrivate, .allowReadWrite, .allowReadOnly]
            controller.delegate = context.coordinator
            return controller
        }
        func updateUIViewController(_ controller: UICloudSharingController, context: Context) {}
        @MainActor
        final class Coordinator: NSObject, UICloudSharingControllerDelegate {
            let changed: (FamilySharingControlEvent) -> Void
            init(_ changed: @escaping (FamilySharingControlEvent) -> Void) { self.changed = changed }
            func itemTitle(for csc: UICloudSharingController) -> String? { "Scaduto!" }
            func cloudSharingController(_ csc: UICloudSharingController, failedToSaveShareWithError error: Error) { changed(.failed(error)) }
            func cloudSharingControllerDidSaveShare(_ csc: UICloudSharingController) { changed(.saved) }
            func cloudSharingControllerDidStopSharing(_ csc: UICloudSharingController) { changed(.stopped) }
        }
    }
#else
    private struct NativeFamilySharing: View {
        let share: CKShare
        let container: CKContainer
        let changed: (Error?) -> Void
        @Environment(\.dismiss) private var dismiss
        @StateObject private var coordinator = MacFamilySharingCoordinator()
        var body: some View {
            VStack(spacing: 18) {
                Text(L10n.text("Invitations and participants")).font(.headline)
                Button(L10n.text("Open sharing controls")) { coordinator.open(share: share, container: container, changed: changed) }
                Button(L10n.text("Done")) { dismiss() }
            }.padding(28)
                .onAppear { coordinator.open(share: share, container: container, changed: changed) }
        }
    }
    @MainActor
    private final class MacFamilySharingCoordinator: NSObject, ObservableObject, NSCloudSharingServiceDelegate {
        private var service: NSSharingService?
        private var changed: ((Error?) -> Void)?
        func open(share: CKShare, container: CKContainer, changed: @escaping (Error?) -> Void) {
            self.changed = changed
            let provider = NSItemProvider()
            provider.registerCloudKitShare(share, container: container)
            let service = NSSharingService(named: .cloudSharing)
            service?.delegate = self
            self.service = service
            service?.perform(withItems: [provider])
        }
        nonisolated func options(for sharingService: NSSharingService, share: NSItemProvider) -> NSSharingService.CloudKitOptions {
            [.allowPrivate, .allowReadOnly, .allowReadWrite]
        }
        nonisolated func sharingService(_ sharingService: NSSharingService, didCompleteForItems items: [Any], error: Error?) {
            Task { @MainActor [weak self] in self?.changed?(error) }
        }
        nonisolated func sharingService(_ sharingService: NSSharingService, didSave share: CKShare) {
            Task { @MainActor [weak self] in self?.changed?(nil) }
        }
        nonisolated func sharingService(_ sharingService: NSSharingService, didStopSharing share: CKShare) {
            Task { @MainActor [weak self] in self?.changed?(nil) }
        }
    }
#endif

/// Explicit local recovery after a confirmed participant-zone removal.
struct FamilyAccessEndedView: View {
    @EnvironmentObject private var store: ProductStore
    @State private var busy = false
    @State private var error: String?
    @State private var personalPlan: StorageMigrationPlan?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(L10n.text("Family sharing ended"), systemImage: "person.2.slash")
                .font(.headline).accessibilityIdentifier("family.accessEnded")
            Text(L10n.text("Family access has ended. Your data and unsent changes are kept on this device. Continue with a local copy, move to personal iCloud, or accept a new invitation."))
                .font(.subheadline)
            Button(L10n.text("Use only this device")) {
                busy = true
                Task { @MainActor in
                    defer { busy = false }
                    do { try await store.keepEndedFamilyCopy() } catch { self.error = error.localizedDescription }
                }
            }
            .buttonStyle(.bordered).disabled(busy || store.isStorageBusy)
            .accessibilityIdentifier("family.keepEndedCopy")
            Button(L10n.text("Use personal iCloud")) {
                busy = true
                error = nil
                Task { @MainActor in
                    defer { busy = false }
                    do { personalPlan = try await store.prepareDefaultCloud(reviewPersonalReplacement: true) }
                    catch { self.error = error.localizedDescription }
                }
            }
            .buttonStyle(.bordered)
            .disabled(busy || store.isStorageBusy || store.connectivity != .available)
            .accessibilityIdentifier("family.usePersonalCloud")
            if busy { ProgressView() }
            if let error { Text(error).foregroundStyle(Color("ErrorText")) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(item: $personalPlan) { plan in
            StorageMigrationReview(plan: plan, initialStrategy: .merge) { strategy in
                do {
                    try await store.activateStorageFolder(plan, strategy: strategy)
                    return true
                } catch {
                    self.error = error.localizedDescription
                    return false
                }
            }.environmentObject(store)
        }
    }
}

/// Shared presentation for Settings and the invitation manager on every platform.
private struct FamilyMemberRow: View {
    let member: FamilyMember
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: member.name)
            if let contact = member.contact { Text(verbatim: contact).font(.subheadline) }
            Text(L10n.text(member.statusKey) + " · " + L10n.text(member.permissionKey))
                .font(.caption).foregroundStyle(Color("SecondaryText"))
            if let key = member.identityNoteKey {
                Text(L10n.text(key)).font(.footnote).foregroundStyle(Color("SecondaryText"))
            }
        }
    }
}
