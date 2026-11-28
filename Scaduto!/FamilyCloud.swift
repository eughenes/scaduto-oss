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
import Foundation

struct FamilyCloudLocation: Codable, Hashable, Sendable, Identifiable {
    let archiveID: UUID
    let zoneName: String
    let ownerName: String
    let accountID: String
    let isOwner: Bool
    var canWrite: Bool
    var id: UUID { archiveID }
    func validate() throws {
        guard zoneName == "ScadutoFamily." + archiveID.uuidString,
            !ownerName.isEmpty, ownerName.count <= 300, !accountID.isEmpty, accountID.count <= 300
        else { throw StorageFailure.invalidArchive }
    }
}

struct FamilyMember: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let statusKey: String
    let permissionKey: String
    var contact: String? = nil
    var identityNoteKey: String? = nil

    /// Use only identity data supplied with this share. Do not discover contacts,
    /// persist recipient addresses, or infer delivery from a pending link.
    static func display(id: String, name: String?, email: String?, phone: String?, isOwner: Bool,
                        statusKey: String, permissionKey: String, isPendingLink: Bool) -> FamilyMember {
        func nonempty(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
            return trimmed
        }
        let name = nonempty(name)
        let contact = nonempty(email) ?? nonempty(phone)
        let unidentifiedLink = isPendingLink && !isOwner && name == nil && contact == nil
        let title = name ?? contact ?? L10n.text(isOwner ? "Owner" : unidentifiedLink ? "Invitation link" : "Participant")
        return FamilyMember(id: id, name: title,
                            statusKey: unidentifiedLink ? "Awaiting acceptance via link" : statusKey,
                            permissionKey: permissionKey,
                            contact: name != nil && contact != name ? contact : nil,
                            identityNoteKey: unidentifiedLink
                                ? "Apple has not provided a recipient for this invitation link. Sending or delivery is not confirmed."
                                : (!isOwner && name == nil && contact == nil ? "Participant identity is unavailable from Apple." : nil))
    }
}

struct FamilyCloudStatus: Equatable, Sendable {
    var shared: Bool
    var canWrite: Bool
    var members: [FamilyMember]
}

struct FamilyCloudSnapshot: Sendable {
    var state: StorageState
    var status: FamilyCloudStatus
    var uploadPending = false
}

struct FamilyJoinPlan: Identifiable {
    let id = UUID()
    let location: FamilyCloudLocation
    let originalDigest: String
    let originalConnectionID: UUID?
    let snapshot: FamilyCloudSnapshot
    let currentCount: Int
    let mergedCount: Int
    let possibleDuplicateCount: Int
    let destinationCount: Int
    var differences = ArchiveDifferences()
}

enum FamilyFailure: Error, LocalizedError {
    case account, invitation, publicSharing, readOnly, unavailable, accessEnded, changed, requiresFamilyExit, ownsActiveFamily
    var errorDescription: String? {
        switch self {
        case .ownsActiveFamily: L10n.text("Stop sharing your own family archive before accepting another family's invitation. Your archive and a safety backup are kept.")
        case .requiresFamilyExit: L10n.text("Stop sharing or leave the family before choosing Local only.")
        case .account:
            L10n.text("The iCloud account changed. The family copy is kept on this device; reconnect using the original account.")
        case .invitation: L10n.text("This invitation is not for this app’s family archive.")
        case .publicSharing:
            L10n.text("Public links cannot be used for a family archive. Ask the owner for a private invitation.")
        case .readOnly: L10n.text("This family archive is read-only. Ask the owner for editing permission.")
        case .unavailable: L10n.text("Family access is unavailable. Your local copy is kept; check the invitation, account or connection.")
        case .accessEnded: L10n.text("Family sharing ended")
        case .changed: L10n.text("The archive changed while preparing family sharing. Review it again.")
        }
    }
}

@MainActor
protocol FamilyCloudTransport: AnyObject {
    func create(state: StorageState, archiveID: UUID) async throws -> FamilyCloudLocation
    func exchange(location: FamilyCloudLocation, outgoing: [StorageRecord]) async throws -> FamilyCloudSnapshot
    func preview(location: FamilyCloudLocation) async throws -> FamilyCloudSnapshot
    func confirmsOwnerZoneMissing(location: FamilyCloudLocation) async throws -> Bool
    func status(location: FamilyCloudLocation) async throws -> FamilyCloudStatus
    func enableSharing(location: FamilyCloudLocation) async throws
    func discover() async throws -> [FamilyCloudLocation]
    func preferredLocation() async throws -> FamilyCloudLocation?
    func remember(location: FamilyCloudLocation) async throws
    func forgetPreferred(location: FamilyCloudLocation) async throws
    func stopSharing(location: FamilyCloudLocation) async throws
    func recordDriveAfterFamilyExit(location: FamilyCloudLocation, archiveID: UUID) async throws
    func driveAfterFamilyExit(location: FamilyCloudLocation) async throws -> UUID?
    func leave(location: FamilyCloudLocation) async throws
}

extension FamilyCloudTransport {
    func recordDriveAfterFamilyExit(location: FamilyCloudLocation, archiveID: UUID) async throws {}
    func driveAfterFamilyExit(location: FamilyCloudLocation) async throws -> UUID? { nil }

    func confirmsOwnerZoneMissing(location: FamilyCloudLocation) async throws -> Bool { false }

    // Synthetic transports have no photo-repair side effects.
    func preview(location: FamilyCloudLocation) async throws -> FamilyCloudSnapshot {
        try await exchange(location: location, outgoing: [])
    }
}

/// The private/shared databases are selected exclusively from a verified account-bound location.
/// One conditional record per catalogue/package retains tombstones without growing event history.
/// Incremental tokens are kept only with their matching in-memory record snapshot.
@MainActor
final class CloudKitFamilyTransport: FamilyCloudTransport {
    let container: CKContainer
    private let io = BlockingIOQueue(label: "Scaduto.family-io")
    private final class PhotoVerification: @unchecked Sendable {
        // Accessed only inside the serial Family I/O queue.
        let files = VerifiedStoragePhotos()
    }
    private let photoVerification = PhotoVerification()

    private struct Cache {
        var token: CKServerChangeToken?
        var records: [CKRecord.ID: CKRecord] = [:]
        var bytes = 0
        var photos: Set<CKRecord.ID> = []
    }
    private var caches: [FamilyCloudLocation: Cache] = [:]

    init(containerIdentifier: String) { container = CKContainer(identifier: containerIdentifier) }

    private func zone(_ location: FamilyCloudLocation) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: location.zoneName, ownerName: location.ownerName)
    }
    private func database(_ location: FamilyCloudLocation) -> CKDatabase {
        location.isOwner ? container.privateCloudDatabase : container.sharedCloudDatabase
    }
    private func checkAccount(_ location: FamilyCloudLocation) async throws {
        try location.validate()
        guard try await container.userRecordID().recordName == location.accountID else { throw FamilyFailure.account }
    }
    private func shareID(_ location: FamilyCloudLocation) -> CKRecord.ID {
        CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: zone(location))
    }
    private func save(_ record: CKRecord, database: CKDatabase) async throws -> CKRecord {
        let result = try await database.modifyRecords(saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged)
        guard let saved = result.saveResults[record.recordID] else { throw StorageFailure.invalidArchive }
        return try saved.get()
    }
    private func optionalRecord(_ id: CKRecord.ID, in db: CKDatabase) async throws -> CKRecord? {
        do { return try await db.record(for: id) } catch let error as CKError where error.code == .unknownItem { return nil }
    }

    func create(state: StorageState, archiveID: UUID) async throws -> FamilyCloudLocation {
        let account = try await container.userRecordID().recordName
        let id = archiveID
        let location = FamilyCloudLocation(
            archiveID: id, zoneName: "ScadutoFamily." + id.uuidString,
            ownerName: CKCurrentUserDefaultName, accountID: account, isOwner: true, canWrite: true)
        _ = try await container.privateCloudDatabase.save(CKRecordZone(zoneID: zone(location)))
        let markerID = CKRecord.ID(recordName: "archive", zoneID: zone(location))
        if let existing = try await optionalRecord(markerID, in: database(location)) {
            guard existing["format"] as? String == "ScadutoFamily-v1" else { throw StorageFailure.invalidArchive }
        } else {
            let marker = CKRecord(recordType: "ScadutoFamilyArchive", recordID: markerID)
            marker["format"] = "ScadutoFamily-v1" as CKRecordValue
            do { _ = try await save(marker, database: database(location)) } catch let error as CKError
                where error.code == .serverRecordChanged
            {
                let saved = try await database(location).record(for: markerID)
                guard saved["format"] as? String == "ScadutoFamily-v1" else { throw StorageFailure.invalidArchive }
            }
        }
        // No invitation exists until every initial entry/photo has reached the server.
        _ = try await exchange(location: location, outgoing: Array(state.records.values), readOnly: false, creating: true)
        _ = try await sharingRecord(location: location, createIfMissing: true)
        return location
    }

    func enableSharing(location: FamilyCloudLocation) async throws {
        _ = try await sharingRecord(location: location, createIfMissing: true)
    }

    func sharingRecord(location: FamilyCloudLocation, createIfMissing: Bool = false) async throws -> CKShare {
        try await checkAccount(location)
        if let share = try await optionalRecord(shareID(location), in: database(location)) as? CKShare { return share }
        guard location.isOwner, createIfMissing else { throw FamilyFailure.unavailable }
        let share = CKShare(recordZoneID: zone(location))
        share[CKShare.SystemFieldKey.title] = "Scaduto!" as CKRecordValue
        share.publicPermission = .none
        guard let saved = try await save(share, database: database(location)) as? CKShare else { throw StorageFailure.invalidArchive }
        return saved
    }

    /// Only missing participant zones/confirmed missing shares end access. Network,
    /// account and write-permission errors must not detach an archive.
    static func confirmsAccessEnded(_ error: Error, location: FamilyCloudLocation) -> Bool {
        guard !location.isOwner else { return false }
        if let failure = error as? FamilyFailure, case .accessEnded = failure { return true }
        guard let cloudError = error as? CKError else { return false }
        if [.zoneNotFound, .userDeletedZone].contains(cloudError.code) { return true }
        if cloudError.code == .partialFailure, let failures = cloudError.partialErrorsByItemID, !failures.isEmpty {
            return failures.values.allSatisfy { confirmsAccessEnded($0, location: location) }
        }
        return false
    }

    static func syncErrorDetails(_ error: Error) -> (quotaExceeded: Bool, retryAfter: Double?) {
        guard let error = error as? CKError else { return (false, nil) }
        if error.code == .partialFailure {
            let details = (error.partialErrorsByItemID ?? [:]).values.map { syncErrorDetails($0) }
            return (details.contains { $0.quotaExceeded }, details.compactMap { $0.retryAfter }.max())
        }
        let suggested = error.retryAfterSeconds
        let delay = [.requestRateLimited, .serviceUnavailable, .zoneBusy].contains(error.code)
            ? suggested.flatMap { $0 > 0 && $0.isFinite ? $0 : nil } : nil
        return (error.code == .quotaExceeded, delay)
    }

    static func isMissingZone(_ error: Error) -> Bool {
        guard let error = error as? CKError else { return false }
        return error.code == .zoneNotFound || error.code == .userDeletedZone
    }

    func confirmsOwnerZoneMissing(location: FamilyCloudLocation) async throws -> Bool {
        guard location.isOwner else { return false }
        try await checkAccount(location)
        do {
            _ = try await database(location).recordZone(for: zone(location))
            return false
        } catch where Self.isMissingZone(error) {
            try await checkAccount(location)
            return true
        }
    }

    func status(location: FamilyCloudLocation) async throws -> FamilyCloudStatus {
        try await checkAccount(location)
        guard let share = try await optionalRecord(shareID(location), in: database(location)) as? CKShare else {
            // A missing share is personal only for its owner, never a participant fallback.
            guard location.isOwner else { throw FamilyFailure.accessEnded }
            _ = try await database(location).recordZone(for: zone(location))
            return FamilyCloudStatus(shared: false, canWrite: true, members: [])
        }
        guard Self.permitsShare(share) else { throw FamilyFailure.publicSharing }
        let members = share.participants.map { member in
            let name = member.userIdentity.nameComponents.map { PersonNameComponentsFormatter.localizedString(from: $0, style: .default) }
            let status: String
            switch member.acceptanceStatus {
            case .accepted: status = "Accepted"
            case .pending: status = "Invitation pending"
            case .removed: status = "Removed"
            default: status = "Invitation status unknown"
            }
            let pendingLink: Bool
            if #available(iOS 26.0, macOS 26.0, *) {
                pendingLink = member.acceptanceStatus == .pending && share.oneTimeURL(for: member.participantID) != nil
            } else { pendingLink = false }
            return FamilyMember.display(
                id: member.participantID, name: name,
                email: member.userIdentity.lookupInfo?.emailAddress,
                phone: member.userIdentity.lookupInfo?.phoneNumber, isOwner: member.role == .owner,
                statusKey: member.role == .owner ? "Owner" : status,
                permissionKey: member.role == .owner || member.permission == .readWrite
                    ? "Can edit"
                    : (member.permission == .readOnly ? "Read only" : "No access"), isPendingLink: pendingLink)
        }
        let writable = location.isOwner || share.currentUserParticipant?.permission == .readWrite
        return FamilyCloudStatus(shared: true, canWrite: writable, members: members)
    }

    /// Lost responses do not prove failure or success. Recheck acceptance once,
    /// and recover only when fresh server metadata explicitly says accepted.
    static func reconcileAcceptance(
        perform: @MainActor () async throws -> CKShare,
        confirmedAccepted: @MainActor () async throws -> CKShare?
    ) async throws -> CKShare {
        do { return try await perform() }
        catch {
            guard let cloudError = error as? CKError,
                  [.networkFailure, .networkUnavailable, .serverResponseLost].contains(cloudError.code) else { throw error }
            if let accepted = try? await confirmedAccepted() { return accepted }
            throw error
        }
    }

    func accept(_ metadata: CKShare.Metadata) async throws -> FamilyCloudLocation {
        func validate(_ candidate: CKShare.Metadata) throws {
            guard candidate.containerIdentifier == container.containerIdentifier, Self.permitsShare(candidate.share),
                  candidate.share.recordID == metadata.share.recordID,
                  candidate.share.recordID.recordName == CKRecordNameZoneWideShare,
                  Self.archiveID(zoneName: candidate.share.recordID.zoneID.zoneName) != nil else { throw FamilyFailure.invitation }
        }
        try validate(metadata)
        let account = try await container.userRecordID().recordName
        // Original metadata may still say pending after an earlier successful request.
        let current: CKShare.Metadata
        if let url = metadata.share.url { current = try await container.shareMetadata(for: url) }
        else { current = metadata }
        try validate(current)
        let share = current.participantStatus == .accepted ? current.share : try await Self.reconcileAcceptance(
            perform: { try await self.container.accept(current) },
            confirmedAccepted: {
                guard let url = current.share.url else { return nil }
                let fresh = try await self.container.shareMetadata(for: url)
                try validate(fresh)
                return fresh.participantStatus == .accepted ? fresh.share : nil
            })
        guard try await container.userRecordID().recordName == account else { throw FamilyFailure.account }
        guard let id = Self.archiveID(zoneName: share.recordID.zoneID.zoneName) else { throw FamilyFailure.invitation }
        let isOwner = share.currentUserParticipant?.role == .owner
        return FamilyCloudLocation(
            archiveID: id, zoneName: share.recordID.zoneID.zoneName, ownerName: share.recordID.zoneID.ownerName,
            accountID: account, isOwner: isOwner,
            canWrite: isOwner || share.currentUserParticipant?.permission == .readWrite)
    }

    private var selectionID: CKRecord.ID { CKRecord.ID(recordName: "ScadutoFamilySelection-v1") }

    private func exitSelectionID(_ location: FamilyCloudLocation) -> CKRecord.ID {
        CKRecord.ID(recordName: "ScadutoFamilyExit-v1." + location.archiveID.uuidString)
    }

    func recordDriveAfterFamilyExit(location: FamilyCloudLocation, archiveID: UUID) async throws {
        try await checkAccount(location)
        let db = container.privateCloudDatabase
        let id = exitSelectionID(location)
        for _ in 0..<4 {
            let record = try await optionalRecord(id, in: db)
                ?? CKRecord(recordType: "ScadutoFamilySelection", recordID: id)
            record["location"] = try StorageState.encode(archiveID) as CKRecordValue
            do { _ = try await save(record, database: db); return }
            catch let error as CKError where error.code == .serverRecordChanged { continue }
        }
        throw FamilyFailure.changed
    }

    func driveAfterFamilyExit(location: FamilyCloudLocation) async throws -> UUID? {
        try await checkAccount(location)
        guard let record = try await optionalRecord(exitSelectionID(location), in: container.privateCloudDatabase),
              let data = record["location"] as? Data else { return nil }
        guard data.count <= 64 else { throw StorageFailure.invalidArchive }
        return try JSONDecoder().decode(UUID.self, from: data)
    }

    func preferredLocation() async throws -> FamilyCloudLocation? {
        let accountStatus = try await container.accountStatus()
        if accountStatus == .noAccount || accountStatus == .restricted { throw StorageFailure.cloudUnavailable }
        guard accountStatus == .available else { throw FamilyFailure.unavailable }
        guard let record = try await optionalRecord(selectionID, in: container.privateCloudDatabase),
            let data = record["location"] as? Data
        else { return nil }
        guard data.count <= 4096 else { throw StorageFailure.invalidArchive }
        let location = try JSONDecoder().decode(FamilyCloudLocation.self, from: data)
        try await checkAccount(location)
        return location
    }

    func remember(location: FamilyCloudLocation) async throws {
        try await checkAccount(location)
        let db = container.privateCloudDatabase
        let record =
            try await optionalRecord(selectionID, in: db)
            ?? CKRecord(recordType: "ScadutoFamilySelection", recordID: selectionID)
        record["location"] = try StorageState.encode(location) as CKRecordValue
        _ = try await save(record, database: db)
    }

    func forgetPreferred(location: FamilyCloudLocation) async throws {
        try await checkAccount(location)
        try await forgetIfSelected(location, requireMatch: true)
    }

    private func forgetIfSelected(_ location: FamilyCloudLocation, requireMatch: Bool = false) async throws {
        let db = container.privateCloudDatabase
        for _ in 0..<4 {
            guard let record = try await optionalRecord(selectionID, in: db),
                let data = record["location"] as? Data
            else { return }
            let selected = try JSONDecoder().decode(FamilyCloudLocation.self, from: data)
            guard selected.archiveID == location.archiveID else {
                if requireMatch { throw FamilyFailure.changed }
                return
            }
            record["location"] = nil
            do {
                _ = try await save(record, database: db)
                return
            } catch let error as CKError where error.code == .serverRecordChanged { continue }
        }
        throw FamilyFailure.changed
    }

    nonisolated static func permitsShare(_ share: CKShare) -> Bool {
        share.publicPermission == .none && share.recordID.recordName == CKRecordNameZoneWideShare
            && archiveID(zoneName: share.recordID.zoneID.zoneName) != nil
    }

    nonisolated static func archiveID(zoneName: String) -> UUID? {
        let prefix = "ScadutoFamily."
        guard zoneName.hasPrefix(prefix), let id = UUID(uuidString: String(zoneName.dropFirst(prefix.count))),
            zoneName == prefix + id.uuidString
        else { return nil }
        return id
    }

    func discover() async throws -> [FamilyCloudLocation] {
        let account = try await container.userRecordID().recordName
        var result: [FamilyCloudLocation] = []
        for owner in [true, false] {
            let db = owner ? container.privateCloudDatabase : container.sharedCloudDatabase
            for zone in try await db.allRecordZones() {
                guard let id = Self.archiveID(zoneName: zone.zoneID.zoneName) else { continue }
                let location = FamilyCloudLocation(
                    archiveID: id, zoneName: zone.zoneID.zoneName, ownerName: zone.zoneID.ownerName,
                    accountID: account, isOwner: owner, canWrite: owner)
                // Ignore unfinished creations; preserve permission/network errors for the user.
                let marker = try await optionalRecord(CKRecord.ID(recordName: "archive", zoneID: zone.zoneID), in: db)
                guard marker?["format"] as? String == "ScadutoFamily-v1" else { continue }
                let share = try await optionalRecord(shareID(location), in: db)
                guard share != nil else { continue }
                let state = try await status(location: location)
                var usable = location
                usable.canWrite = state.canWrite
                result.append(usable)
                guard result.count <= 100 else { throw StorageFailure.tooLarge }
            }
        }
        return result.sorted { $0.zoneName < $1.zoneName }
    }

    private func fetchedCache(location: FamilyCloudLocation, reset: Bool = false) async throws -> Cache {
        let db = database(location)
        var cache = reset ? Cache() : caches[location] ?? Cache()
        var processed = 0
        do {
            repeat {
                let page = try await db.recordZoneChanges(
                    inZoneWith: zone(location), since: cache.token, desiredKeys: ["payload", "format"], resultsLimit: 50)
                processed += page.modificationResultsByID.count
                guard processed <= 100_000 else { throw StorageFailure.tooLarge }
                for (id, result) in page.modificationResultsByID {
                    let record = try result.get().record
                    switch record.recordType {
                    case "ScadutoFamilyEntry":
                        guard let data = record["payload"] as? Data, data.count <= 800_000 else { throw StorageFailure.invalidArchive }
                        cache.bytes += data.count - ((cache.records[id]?["payload"] as? Data)?.count ?? 0)
                        guard cache.bytes <= 67_108_864 else { throw StorageFailure.tooLarge }
                        cache.records[id] = record
                    case "ScadutoFamilyArchive":
                        guard id.recordName == "archive", record["format"] as? String == "ScadutoFamily-v1" else {
                            throw StorageFailure.invalidArchive
                        }
                        cache.records[id] = record
                    case "ScadutoFamilyPhoto":
                        cache.photos.insert(id)
                    case CKRecord.SystemType.share:
                        continue
                    default: throw StorageFailure.invalidArchive
                    }
                }
                for deletion in page.deletions {
                    // Package deletions must be revisioned tombstones, not disappearing records.
                    if deletion.recordType == "ScadutoFamilyEntry" { throw StorageFailure.invalidArchive }
                    cache.records.removeValue(forKey: deletion.recordID)
                    cache.photos.remove(deletion.recordID)
                }
                guard cache.records.count + cache.photos.count <= 100_000 else { throw StorageFailure.tooLarge }
                cache.token = page.changeToken
                if !page.moreComing { break }
            } while true
        } catch let error as CKError where error.code == .changeTokenExpired && !reset {
            return try await fetchedCache(location: location, reset: true)
        }
        return cache
    }

    private func decodedState(_ cache: Cache, location: FamilyCloudLocation) async throws -> StorageState {
        let marker = CKRecord.ID(recordName: "archive", zoneID: zone(location))
        guard cache.records[marker]?["format"] as? String == "ScadutoFamily-v1" else { throw StorageFailure.invalidArchive }
        let entries = cache.records.values.filter { $0.recordType == "ScadutoFamilyEntry" }
        let payloads = try entries.map { entry -> (String, Data) in
            guard let data = entry["payload"] as? Data, data.count <= 800_000 else { throw StorageFailure.invalidArchive }
            return (entry.recordID.recordName, data)
        }
        return try await io.run {
            guard payloads.reduce(0, { $0 + $1.1.count }) <= 67_108_864 else { throw StorageFailure.tooLarge }
            let records = try payloads.map { name, data in
                let value = try JSONDecoder().decode(StorageRecord.self, from: data)
                guard name == "entry." + value.kind.rawValue + "." + value.id.uuidString else { throw StorageFailure.invalidArchive }
                return value
            }
            var state = StorageState()
            try state.merge(records)
            _ = try state.archive()
            return state
        }
    }

    func preview(location: FamilyCloudLocation) async throws -> FamilyCloudSnapshot {
        try await exchange(location: location, outgoing: [], readOnly: true)
    }

    func exchange(location: FamilyCloudLocation, outgoing: [StorageRecord]) async throws -> FamilyCloudSnapshot {
        try await exchange(location: location, outgoing: outgoing, readOnly: false)
    }

    private func exchange(location: FamilyCloudLocation, outgoing: [StorageRecord], readOnly: Bool, creating: Bool = false) async throws -> FamilyCloudSnapshot {
        try await checkAccount(location)
        let access = try await status(location: location)
        guard access.shared || creating else { throw FamilyFailure.accessEnded }
        let db = database(location)
        var cache = try await fetchedCache(location: location)
        var prospective = try await decodedState(cache, location: location)
        // A storage review must not repair/upload photos before confirmation.
        // Normal exchanges retain their existing photo-repair behavior.
        if access.canWrite && !readOnly {
            try prospective.merge(outgoing)
            cache.photos = try await uploadPhotos(prospective, location: location, known: cache.photos)
            var writes: [CKRecord] = []
            var uploadBytes = 0
            for value in outgoing {
                try value.validate()
                let id = CKRecord.ID(recordName: "entry." + value.kind.rawValue + "." + value.id.uuidString, zoneID: zone(location))
                let record =
                    cache.records[id].map { $0.copy() as! CKRecord }
                    ?? CKRecord(recordType: "ScadutoFamilyEntry", recordID: id)
                if let data = record["payload"] as? Data {
                    let server = try JSONDecoder().decode(StorageRecord.self, from: data)
                    guard server.key == value.key else { throw StorageFailure.invalidArchive }
                    if server.revision == value.revision && server != value { throw StorageFailure.invalidArchive }
                    if server.revision >= value.revision { continue }
                }
                let encoded = try StorageState.encode(value)
                uploadBytes += encoded.count
                guard encoded.count <= 800_000, uploadBytes <= 67_108_864 else { throw StorageFailure.tooLarge }
                record["payload"] = encoded as CKRecordValue
                writes.append(record)
            }
            for offset in stride(from: 0, to: writes.count, by: 100) {
                let batch = Array(writes[offset..<min(offset + 100, writes.count)])
                let response = try await db.modifyRecords(saving: batch, deleting: [], atomically: false)
                for record in batch {
                    guard let result = response.saveResults[record.recordID] else { throw StorageFailure.invalidArchive }
                    do { cache.records[record.recordID] = try result.get() } catch let error as CKError
                        where error.code == .serverRecordChanged
                    {
                        let saved = try await resolveConflict(record, database: db)
                        cache.records[saved.recordID] = saved
                    }
                }
            }
        }
        cache.bytes = cache.records.values.reduce(0) { $0 + (($1["payload"] as? Data)?.count ?? 0) }
        guard cache.bytes <= 67_108_864 else { throw StorageFailure.tooLarge }
        let state = try await decodedState(cache, location: location)
        try await downloadPhotos(state, location: location)
        // Publish tokens only after a complete validated snapshot and all required photos.
        if caches[location] == nil && caches.count >= 2 { caches.removeAll() }
        caches[location] = cache
        return FamilyCloudSnapshot(state: state, status: access, uploadPending: !access.canWrite && !outgoing.isEmpty)
    }

    private func resolveConflict(_ attempted: CKRecord, database db: CKDatabase) async throws -> CKRecord {
        guard let data = attempted["payload"] as? Data else { throw StorageFailure.invalidArchive }
        let local = try JSONDecoder().decode(StorageRecord.self, from: data)
        for _ in 0..<4 {
            let server = try await db.record(for: attempted.recordID)
            guard let data = server["payload"] as? Data else { throw StorageFailure.invalidArchive }
            let remote = try JSONDecoder().decode(StorageRecord.self, from: data)
            try remote.validate()
            guard remote.key == local.key else { throw StorageFailure.invalidArchive }
            if remote.revision == local.revision && remote != local { throw StorageFailure.invalidArchive }
            if remote.revision >= local.revision { return server }
            server["payload"] = attempted["payload"]
            do { return try await save(server, database: db) } catch let error as CKError where error.code == .serverRecordChanged {
                continue
            }
        }
        throw FamilyFailure.changed
    }

    private func uploadPhotos(
        _ state: StorageState, location: FamilyCloudLocation, known: Set<CKRecord.ID>
    ) async throws -> Set<CKRecord.ID> {
        let db = database(location)
        let ids = try await io.run { try Set(state.archive().products.compactMap(\.photoID)) }
        let zoneID = zone(location)
        let missing = ids.filter { !known.contains(CKRecord.ID(recordName: "photo." + $0, zoneID: zoneID)) }
        var verified = known
        let photoVerification = self.photoVerification
        // Recover assets missing from the zone before publishing entries that reference them.
        for id in missing {
            let recordID = CKRecord.ID(recordName: "photo." + id, zoneID: zoneID)
            let file = StoragePaths.photos.appendingPathComponent(id + ".jpg")
            try await io.run {
                if photoVerification.files.contains(file) { return }
                let data = try Data(contentsOf: file)
                guard StoragePaths.validPhoto(data, id: id) else { throw StorageFailure.invalidArchive }
                photoVerification.files.insert(file)
            }
            let record = CKRecord(recordType: "ScadutoFamilyPhoto", recordID: recordID)
            record["image"] = CKAsset(fileURL: file)
            do { _ = try await save(record, database: db) } catch let error as CKError where error.code == .serverRecordChanged
            { /* Same content-addressed photo. */ }
            verified.insert(recordID)
        }
        return verified
    }
    private func downloadPhotos(_ state: StorageState, location: FamilyCloudLocation) async throws {
        let ids = try await io.run { try Set(state.archive().products.compactMap(\.photoID)) }
        var bytes = 0
        let photoVerification = self.photoVerification
        for id in ids {
            let local = StoragePaths.photos.appendingPathComponent(id + ".jpg")
            let present = try await io.run {
                if photoVerification.files.contains(local) { return true }
                guard let data = try? Data(contentsOf: local), StoragePaths.validPhoto(data, id: id) else { return false }
                photoVerification.files.insert(local)
                return true
            }
            if present { continue }
            let record = try await database(location).record(for: CKRecord.ID(recordName: "photo." + id, zoneID: zone(location)))
            guard let asset = record["image"] as? CKAsset, let file = asset.fileURL else { throw StorageFailure.incompleteArchive }
            let count = try await io.run {
                let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
                guard size <= 2_000_000 else { throw StorageFailure.tooLarge }
                let data = try Data(contentsOf: file)
                try StorageFolderIO.cachePhotos([id: data])
                photoVerification.files.insert(local)
                return data.count
            }
            bytes += count
            guard bytes <= 67_108_864 else { throw StorageFailure.tooLarge }
        }
    }

    func stopSharing(location: FamilyCloudLocation) async throws {
        try await checkAccount(location)
        guard location.isOwner else { throw FamilyFailure.unavailable }
        do { _ = try await database(location).deleteRecord(withID: shareID(location)) }
        catch let error as CKError where error.code == .unknownItem {}
        try await forgetIfSelected(location)
        // Keep the custom zone: the owner continues using the same now-personal cloud archive.
        caches.removeValue(forKey: location)
    }
    /// Participants leave by deleting the share record in their shared database,
    /// not the record zone or any inventory records. Owners use stopSharing instead.
    static func removeParticipation(
        location: FamilyCloudLocation, deleteShare: @MainActor (CKRecord.ID) async throws -> Void
    ) async throws {
        try location.validate()
        guard !location.isOwner else { throw FamilyFailure.unavailable }
        let recordID = CKRecord.ID(recordName: CKRecordNameZoneWideShare,
                                   zoneID: CKRecordZone.ID(zoneName: location.zoneName, ownerName: location.ownerName))
        do { try await deleteShare(recordID) } catch let error as CKError
            where [.zoneNotFound, .userDeletedZone, .unknownItem].contains(error.code)
        { /* Already left or access was revoked. */ }
    }

    func leave(location: FamilyCloudLocation) async throws {
        try await checkAccount(location)
        try await Self.removeParticipation(location: location) { recordID in
            _ = try await self.container.sharedCloudDatabase.deleteRecord(withID: recordID)
        }
        try await forgetIfSelected(location)
        caches.removeValue(forKey: location)
    }
}
