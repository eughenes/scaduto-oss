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

import CryptoKit
import Foundation
import ImageIO

/// Shared storage retains immutable revision batches: devices never overwrite each other's files.
struct StorageRevision: Codable, Equatable, Comparable {
    var counter: UInt64
    var writer: UUID
    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.counter == rhs.counter ? lhs.writer.uuidString < rhs.writer.uuidString : lhs.counter < rhs.counter
    }
}

struct StorageRecord: Codable, Equatable {
    enum Kind: String, Codable { case catalogue, instance }
    var kind: Kind
    var id: UUID
    var revision: StorageRevision
    var payload: Data?
    var key: String { kind.rawValue + ":" + id.uuidString }

    func validate() throws {
        guard revision.counter > 0, revision.counter < UInt64.max / 2,
            (payload?.count ?? 0) <= 1_048_576
        else { throw StorageFailure.invalidArchive }
        if let payload {
            switch kind {
            case .catalogue:
                let value = try JSONDecoder().decode(ProductIdentity.self, from: payload)
                guard value.id == id, value.photoID.map(StoragePaths.validPhotoID) ?? true else { throw StorageFailure.invalidArchive }
            case .instance:
                let value = try JSONDecoder().decode(Product.self, from: payload)
                guard value.id == id, value.catalogID != nil, value.subscription?.isValid ?? true else {
                    throw StorageFailure.invalidArchive
                }
            }
        } else if kind == .catalogue {
            throw StorageFailure.invalidArchive
        }
    }
}

struct StorageBatch: Codable {
    var version = 1
    var records: [StorageRecord]
}

struct StorageConnection: Codable, Equatable {
    var id: UUID
    var folderName: String
    var archiveID: UUID
    var family: Bool?
    var familyWasShared: Bool?
    var familyCloud: FamilyCloudLocation?
    var familySelectionPending: Bool?
    var familyAccessEnded: Bool?
    var pendingFamilyExitSource: FamilyCloudLocation?
    var defaultICloud: Bool?
    var cloudAccount: String?
    var cloudRelativePath: [String]?
    var storageConfigurationID: String?
    var isDefaultICloud: Bool { defaultICloud == true }
    var isFamily: Bool { family == true && familyAccessEnded != true }
}

struct ArchiveDifferences: Sendable {
    var localOnly = 0
    var modified = 0
    var destinationOnly = 0

    var hasLocalDifferences: Bool { localOnly > 0 || modified > 0 }

    init() {}

    init(current: ProductArchive, destination: ProductArchive) throws {
        var remote = Dictionary(destination.products.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for var local in current.products {
            guard var match = remote.removeValue(forKey: local.id) else {
                localOnly += 1
                continue
            }
            // Catalogue IDs can differ even when the user sees the same package data.
            local.catalogID = nil
            match.catalogID = nil
            if try StorageState.encode(local) != StorageState.encode(match) { modified += 1 }
        }
        destinationOnly = remote.count
    }
}

struct StorageState: Codable {
    var records: [String: StorageRecord] = [:]
    var pending: [String: StorageRevision] = [:]
    var counter: UInt64 = 0

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    mutating func merge(_ incoming: [StorageRecord]) throws {
        var next = self
        try next.mergeValidated(incoming)
        self = next
    }

    private mutating func mergeValidated(_ incoming: [StorageRecord]) throws {
        for record in incoming {
            try record.validate()
            counter = max(counter, record.revision.counter)
            if let old = records[record.key] {
                if old.revision == record.revision && old != record { throw StorageFailure.invalidArchive }
                if old.revision >= record.revision { continue }
            }
            records[record.key] = record
            pending.removeValue(forKey: record.key)
            guard records.count <= 100_000 else { throw StorageFailure.tooLarge }
        }
    }

    mutating func stage(_ archive: ProductArchive, writer: UUID) throws {
        var desired: [String: (StorageRecord.Kind, UUID, Data)] = [:]
        for value in archive.catalogue {
            let key = StorageRecord.Kind.catalogue.rawValue + ":" + value.id.uuidString
            desired[key] = (.catalogue, value.id, try Self.encode(value))
        }
        for value in archive.instances {
            let key = StorageRecord.Kind.instance.rawValue + ":" + value.id.uuidString
            desired[key] = (.instance, value.id, try Self.encode(value))
        }
        for key in desired.keys.sorted() {
            let (kind, id, payload) = desired[key]!
            if records[key]?.payload == payload { continue }
            try update(kind: kind, id: id, payload: payload, writer: writer)
        }
        // Keep unused catalogue entries: an offline device may still reference them.
        for record in Array(records.values) where record.kind == .instance && record.payload != nil && desired[record.key] == nil {
            try update(kind: .instance, id: record.id, payload: nil, writer: writer)
        }
        guard records.count <= 100_000 else { throw StorageFailure.tooLarge }
    }

    private mutating func update(kind: StorageRecord.Kind, id: UUID, payload: Data?, writer: UUID) throws {
        guard counter < UInt64.max - 100_001 else { throw StorageFailure.invalidArchive }
        counter += 1
        let record = StorageRecord(kind: kind, id: id, revision: StorageRevision(counter: counter, writer: writer), payload: payload)
        try record.validate()
        records[record.key] = record
        pending[record.key] = record.revision
    }

    var pendingRecords: [StorageRecord] { pending.keys.sorted().compactMap { records[$0] } }
    mutating func acknowledge(_ uploaded: [StorageRecord]) {
        for record in uploaded where pending[record.key] == record.revision { pending.removeValue(forKey: record.key) }
    }
    mutating func reapply(_ editedDuringSync: [StorageRecord], writer: UUID) throws {
        for record in editedDuringSync where records[record.key]?.payload != record.payload {
            try update(kind: record.kind, id: record.id, payload: record.payload, writer: writer)
        }
    }

    func archive() throws -> ProductArchive {
        var catalogue: [ProductIdentity] = []
        var instances: [Product] = []
        for record in records.values {
            guard let payload = record.payload else { continue }
            switch record.kind {
            case .catalogue: catalogue.append(try JSONDecoder().decode(ProductIdentity.self, from: payload))
            case .instance: instances.append(try JSONDecoder().decode(Product.self, from: payload))
            }
        }
        let ids = Set(catalogue.map(\.id))
        guard instances.allSatisfy({ $0.catalogID.map(ids.contains) == true }) else { throw StorageFailure.incompleteArchive }
        let usedCatalogueIDs = Set(instances.compactMap(\.catalogID))
        catalogue.removeAll { !usedCatalogueIDs.contains($0.id) }
        catalogue.sort { $0.id.uuidString < $1.id.uuidString }
        instances.sort { $0.id.uuidString < $1.id.uuidString }
        return ProductArchive(catalogue: catalogue, instances: instances)
    }

    static func possibleDuplicates(current: ProductArchive, destination: ProductArchive) -> Int {
        current.products.filter { local in
            destination.products.contains { remote in
                guard local.id != remote.id, local.category == remote.category else { return false }
                if let code = ProductIdentity.barcodeKey(local.barcode), code == ProductIdentity.barcodeKey(remote.barcode) { return true }
                let name = ProductIdentity.nameKey(local.name)
                return !name.isEmpty && name == ProductIdentity.nameKey(remote.name)
            }
        }.count
    }

    /// Explicit replacement retains remote history, but tombstones every remote
    /// package absent from the reviewed local copy at a newer revision.
    static func replacingCloud(current: ProductArchive, localCounter: UInt64, destination: StorageState, writer: UUID) throws -> StorageState {
        var state = destination
        state.pending.removeAll()
        state.counter = max(state.counter, localCounter)
        try state.stage(current, writer: writer)
        return state
    }

    /// Migration combines live packages. Current-device values win only for identical IDs.
    static func migration(current: ProductArchive, destination: StorageState, writer: UUID) throws -> StorageState {
        var merged = destination
        let remote = try destination.archive()
        var products = Dictionary(uniqueKeysWithValues: remote.products.map { ($0.id, $0) })
        for product in current.products { products[product.id] = product }
        // A shared catalogue is updated consistently for every package during migration.
        let currentIdentities = Dictionary(uniqueKeysWithValues: current.catalogue.map { ($0.id, $0) })
        let combined = products.values.map { item in
            item.catalogID.flatMap { currentIdentities[$0] }?.applying(to: item) ?? item
        }.sorted { $0.id.uuidString < $1.id.uuidString }
        try merged.stage(ProductArchive.make(combined), writer: writer)
        return merged
    }
}

enum StorageFailure: Error, LocalizedError {
    case unreadableLocalArchive
    case cloudTransfer, localSyncIncomplete, invalidArchive, incompleteArchive, permission, missingPhoto, changed, tooLarge, wrongArchive, personalArchive,
        cloudUnavailable, cloudAccountChanged, stillShared, sharingUnknown, externalAuthorizationRequired
    var errorDescription: String? {
        switch self {
        case .unreadableLocalArchive:
            return L10n.text(
                "The saved archive cannot be read. Saving and syncing are paused to protect it. Reopen the app when the device is unlocked, or restore a backup in Settings."
            )
        case .externalAuthorizationRequired:
            return L10n.text(
                "The archive is in an external folder. On the connected device choose Settings → Advanced options → Use the default iCloud folder. Then try again here: you will not need to find a folder."
            )
        case .sharingUnknown:
            return L10n.text(
                "iCloud has not confirmed the sharing status yet. Try again shortly: family sharing has not been turned off.")
        case .stillShared:
            return L10n.text(
                "The folder is still shared on iCloud. Stop sharing in the Apple panel before returning to a personal archive."
            )
        case .cloudUnavailable:
            return L10n.text("iCloud Drive is unavailable. Products remain on this device; check iCloud access and try again.")
        case .cloudAccountChanged:
            return L10n.text(
                "The iCloud account changed. Local data is preserved: choose iCloud again in settings before syncing it to the new account."
            )
        case .personalArchive:
            return L10n.text(
                "This folder contains a personal archive. For family sharing, choose a new empty folder or an existing family archive."
            )
        case .wrongArchive:
            return L10n.text(
                "Choose the archive folder indicated by the other device. This folder contains a different archive or one that is not yet available."
            )
        case .invalidArchive: return L10n.text("The folder contains an invalid archive or an unsupported version.")
        case .localSyncIncomplete:
            return L10n.text("Cloud synchronization did not complete. Cloud storage is still selected. Try again, or choose the copy already on this device.")
        case .cloudTransfer:
            return L10n.text("iCloud reports a transfer error. Check your connection and iCloud storage, then try again.")
        case .incompleteArchive: return L10n.text("The provider has not made all data available yet. Try again shortly.")
        case .permission: return L10n.text("Folder access is unavailable. Connect it again in Settings.")
        case .missingPhoto: return L10n.text("A photo is not available yet. Try again before switching archives.")
        case .changed: return L10n.text("Data changed during preparation. Select the folder again.")
        case .tooLarge: return L10n.text("The archive exceeds this version’s limits. Local data remains available.")
        }
    }
}

enum StoragePaths {
    static var photos: URL {
        StorageConfiguration.app.localArchiveURL.deletingLastPathComponent().appendingPathComponent("photos", isDirectory: true)
    }
    static func validPhotoID(_ id: String) -> Bool { id.count == 64 && id.allSatisfy { "0123456789abcdef".contains($0) } }
    static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func validPhoto(_ data: Data, id: String) -> Bool {
        guard validPhotoID(id), data.count <= 2_000_000, hash(data) == id,
            let source = CGImageSourceCreateWithData(data as CFData, nil),
            CGImageSourceGetType(source) as String? == "public.jpeg",
            CGImageSourceGetCount(source) == 1,
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return false }
        return (1...600).contains(width) && (1...600).contains(height)
    }
}

struct StorageReadResult {
    var state: StorageState
    var photos: [String: Data]
    var archiveID: UUID?
    var family: Bool?
    var quarantinedFiles = 0
}

private struct StorageManifest: Codable {
    var format = "Scaduto"
    var version = 1
    var id = UUID()
    var family: Bool?
    static func decode(_ data: Data) throws -> StorageManifest {
        let value = try JSONDecoder().decode(Self.self, from: data)
        guard value.format == "Scaduto", [1, 2].contains(value.version) else { throw StorageFailure.invalidArchive }
        return value
    }
}

/// Every provider access is coordinated and runs off the main thread.
enum StorageFolderIO {
    static var folderName: String { StorageConfiguration.app.cloudArchiveFolder }

    private static func coordinated<T>(_ url: URL, writing: Bool, _ action: (URL) throws -> T) throws -> T {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var result: Result<T, Error>?
        if writing {
            coordinator.coordinate(writingItemAt: url, options: [], error: &coordinationError) { actual in
                result = Result { try action(actual) }
            }
        } else {
            coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { actual in
                result = Result { try action(actual) }
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw StorageFailure.permission }
        return try result.get()
    }

    private static func check(_ url: URL) throws {
        guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw StorageFailure.invalidArchive }
    }
    private static func readFile(_ url: URL, limit: Int) throws -> Data {
        try coordinated(url, writing: false) { actual in
            try check(actual)
            let values = try actual.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .ubiquitousItemDownloadingStatusKey])
            if let status = values.ubiquitousItemDownloadingStatus, status != .current {
                try FileManager.default.startDownloadingUbiquitousItem(at: actual)
                throw StorageFailure.incompleteArchive
            }
            guard values.isRegularFile == true, (values.fileSize ?? limit + 1) <= limit else { throw StorageFailure.tooLarge }
            let data = try Data(contentsOf: actual)
            guard data.count <= limit else { throw StorageFailure.tooLarge }
            return data
        }
    }

    static func read(
        _ selected: URL, verifiedPhotos: VerifiedStoragePhotos? = nil, reference: StorageState? = nil, historyByteLimit: Int = 67_108_864,
        fileLimit: Int = 20_000
    ) throws -> StorageReadResult {
        try Task.checkCancellation()
        let root = selected.appendingPathComponent(folderName, isDirectory: true)
        let exists = try coordinated(selected, writing: false) { actual in
            try check(actual)
            let root = actual.appendingPathComponent(folderName, isDirectory: true)
            if FileManager.default.fileExists(atPath: root.path) {
                try check(root)
                return true
            }
            return false
        }
        if !exists { return StorageReadResult(state: StorageState(), photos: [:], archiveID: nil) }
        let manifest = try StorageManifest.decode(readFile(root.appendingPathComponent("manifest.json"), limit: 1024))
        let events = root.appendingPathComponent("revisions", isDirectory: true)
        let files = try coordinated(events, writing: false) { actual -> [URL] in
            try check(actual)
            guard
                let enumerator = FileManager.default.enumerator(
                    at: actual, includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants])
            else { throw StorageFailure.permission }
            var files: [URL] = []
            for case let file as URL in enumerator {
                guard files.count < fileLimit else { throw StorageFailure.tooLarge }
                files.append(file)
            }
            return files
        }
        guard files.count <= fileLimit else { throw StorageFailure.tooLarge }
        var state = try readCheckpoints(root, required: manifest.version == 2)
        var bytes = 0
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            try Task.checkCancellation()
            do {
                guard validRevisionName(file.lastPathComponent) else { throw StorageFailure.invalidArchive }
                let data = try readFile(file, limit: 8_388_608)
                bytes += data.count
                guard bytes <= historyByteLimit else { throw StorageFailure.tooLarge }
                let batch = try JSONDecoder().decode(StorageBatch.self, from: data)
                guard batch.version == 1, batch.records.count <= 10_000 else { throw StorageFailure.invalidArchive }
                if var trusted = reference { try trusted.merge(batch.records) }
                try state.merge(batch.records)
            } catch {
                let oversized =
                    (error as? StorageFailure) == .tooLarge
                    && ((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 8_388_608
                guard isInvalidHistory(error) || oversized else { throw error }
                try quarantine(file, root: root)
            }
        }
        let archive = try state.archive()
        var photos: [String: Data] = [:]
        var photoBytes = 0
        for id in Set(archive.products.compactMap(\.photoID)) {
            let local = StoragePaths.photos.appendingPathComponent(id + ".jpg")
            if verifiedPhotos?.contains(local) == true { continue }
            if let data = try? Data(contentsOf: local), StoragePaths.hash(data) == id {
                verifiedPhotos?.insert(local)
                continue
            }
            let data = try readFile(root.appendingPathComponent("photos/" + id + ".jpg"), limit: 2_000_000)
            guard StoragePaths.validPhoto(data, id: id) else { throw StorageFailure.invalidArchive }
            photoBytes += data.count
            guard photoBytes <= 67_108_864 else { throw StorageFailure.tooLarge }
            photos[id] = data
        }
        return StorageReadResult(
            state: state, photos: photos, archiveID: manifest.id, family: manifest.family, quarantinedFiles: try quarantineCount(root))
    }

    static func cachePhotos(_ photos: [String: Data], at directory: URL = StoragePaths.photos) throws {
        if photos.isEmpty { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (id, data) in photos {
            guard StoragePaths.validPhoto(data, id: id) else { throw StorageFailure.invalidArchive }
            #if os(iOS)
                try data.write(to: directory.appendingPathComponent(id + ".jpg"), options: [.atomic, .completeFileProtection])
            #else
                try data.write(to: directory.appendingPathComponent(id + ".jpg"), options: .atomic)
            #endif
        }
    }

    static func archiveIdentifier(in selected: URL) throws -> UUID? {
        let root = selected.appendingPathComponent(folderName, isDirectory: true)
        let exists = try coordinated(selected, writing: false) { actual in
            try check(actual)
            let root = actual.appendingPathComponent(folderName, isDirectory: true)
            guard FileManager.default.fileExists(atPath: root.path) else { return false }
            try check(root)
            return true
        }
        guard exists else { return nil }
        return try StorageManifest.decode(readFile(root.appendingPathComponent("manifest.json"), limit: 1024)).id
    }

    static func validCloudPath(_ path: [String]?) -> Bool {
        guard let path else { return true }
        return path.count <= 8
            && path.allSatisfy {
                !$0.isEmpty && $0.count <= 200 && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.contains("\\") && !$0.contains("\0")
            }
    }

    /// Search only the app's entitled Documents directory, never arbitrary user folders.
    static func locateArchive(_ id: UUID, in documents: URL) throws -> [String]? {
        guard
            let files = FileManager.default.enumerator(
                at: documents, includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey], options: [.skipsHiddenFiles])
        else { return nil }
        var found: [String]?
        var count = 0
        for case let url as URL in files {
            count += 1
            guard count <= 20_000 else { throw StorageFailure.tooLarge }
            try check(url)
            if ["photos", "revisions"].contains(url.lastPathComponent) {
                files.skipDescendants()
                continue
            }
            guard url.lastPathComponent == "manifest.json", url.deletingLastPathComponent().lastPathComponent == folderName else {
                continue
            }
            let manifest = try StorageManifest.decode(readFile(url, limit: 1024))
            guard manifest.id == id else { continue }
            let parent = url.deletingLastPathComponent().deletingLastPathComponent()
            let prefix = documents.standardizedFileURL.path + "/"
            let path: [String]
            if parent.standardizedFileURL == documents.standardizedFileURL {
                path = []
            } else {
                guard parent.standardizedFileURL.path.hasPrefix(prefix) else { throw StorageFailure.invalidArchive }
                path = String(parent.standardizedFileURL.path.dropFirst(prefix.count)).split(separator: "/").map(String.init)
            }
            guard validCloudPath(path), found == nil else { throw StorageFailure.invalidArchive }
            found = path
            files.skipDescendants()
        }
        return found
    }

    static func enableFamily(in selected: URL, expectedArchiveID: UUID) throws {
        try setFamily(true, in: selected, expectedArchiveID: expectedArchiveID)
    }

    static func setFamily(_ enabled: Bool, in selected: URL, expectedArchiveID: UUID) throws {
        let marker = selected.appendingPathComponent(folderName).appendingPathComponent("manifest.json")
        try coordinated(marker, writing: true) { actual in
            try check(actual)
            guard (try actual.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 1025) <= 1024 else { throw StorageFailure.invalidArchive }
            var manifest = try StorageManifest.decode(Data(contentsOf: actual))
            guard manifest.id == expectedArchiveID else { throw StorageFailure.changed }
            manifest.family = enabled ? true : nil
            try StorageState.encode(manifest).write(to: actual, options: .atomic)
        }
    }

    @discardableResult
    static func publish(
        _ state: StorageState, records: [StorageRecord], to selected: URL, photoDirectory: URL = StoragePaths.photos,
        verifyWrite: Bool = false, expectedArchiveID: UUID? = nil, family: Bool = false, verifiedPhotos: VerifiedStoragePhotos? = nil,
        compactHistory: Bool = true
    ) throws -> UUID {
        try Task.checkCancellation()
        let root = selected.appendingPathComponent(folderName, isDirectory: true)
        try coordinated(selected, writing: true) { actual in
            try check(actual)
            let root = actual.appendingPathComponent(folderName, isDirectory: true)
            if FileManager.default.fileExists(atPath: root.path) {
                try check(root)
            } else if expectedArchiveID != nil {
                throw StorageFailure.changed
            }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for child in ["photos", "revisions"] {
                let directory = root.appendingPathComponent(child, isDirectory: true)
                if FileManager.default.fileExists(atPath: directory.path) { try check(directory) }
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
        }
        let marker = root.appendingPathComponent("manifest.json")
        let archiveID = try coordinated(marker, writing: true) { actual -> UUID in
            if FileManager.default.fileExists(atPath: actual.path) {
                try check(actual)
                guard (try actual.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 1025) <= 1024 else {
                    throw StorageFailure.invalidArchive
                }
                let value = try StorageManifest.decode(Data(contentsOf: actual))
                guard expectedArchiveID == nil || expectedArchiveID == value.id else { throw StorageFailure.changed }
                guard !family || value.family == true else { throw StorageFailure.personalArchive }
                return value.id
            }
            guard expectedArchiveID == nil else { throw StorageFailure.changed }
            let manifest = StorageManifest(family: family ? true : nil)
            try StorageState.encode(manifest).write(to: actual, options: .atomic)
            return manifest.id
        }
        var photoIDs = Set(try state.archive().products.compactMap(\.photoID))
        for record in records where record.kind == .catalogue {
            if let payload = record.payload, let id = try JSONDecoder().decode(ProductIdentity.self, from: payload).photoID {
                photoIDs.insert(id)
            }
        }
        for id in photoIDs {
            try Task.checkCancellation()
            guard StoragePaths.validPhotoID(id) else { throw StorageFailure.invalidArchive }
            let target = root.appendingPathComponent("photos/" + id + ".jpg")
            let local = photoDirectory.appendingPathComponent(id + ".jpg")
            if verifiedPhotos?.contains(local) == true && verifiedPhotos?.contains(target) == true { continue }
            guard let data = try? Data(contentsOf: local), data.count <= 2_000_000,
                StoragePaths.validPhoto(data, id: id)
            else { throw StorageFailure.missingPhoto }
            try coordinated(target, writing: true) { actual in
                if FileManager.default.fileExists(atPath: actual.path) {
                    try check(actual)
                    guard (try actual.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 2_000_001) <= 2_000_000,
                        try Data(contentsOf: actual) == data
                    else { throw StorageFailure.invalidArchive }
                } else {
                    try data.write(to: actual, options: .atomic)
                }
            }
            verifiedPhotos?.insert(local)
            verifiedPhotos?.insert(target)
        }
        // A verified exchange must not append empty history. The manifest has
        // already been read and validated above; real batches are read back below.
        if records.isEmpty {
            if verifyWrite {
                let verified = try StorageManifest.decode(readFile(marker, limit: 1024))
                guard verified.id == archiveID else { throw StorageFailure.changed }
            }
            if compactHistory { try compactIfNeeded(selected) }
            return archiveID
        }
        let data = try StorageState.encode(StorageBatch(records: records.sorted { $0.key < $1.key }))
        guard data.count <= 8_388_608 else { throw StorageFailure.tooLarge }
        let hash = StoragePaths.hash(data)
        let raw = String(hash.prefix(32))
        let positions = [0, 8, 12, 16, 20, 32]
        let pieces = zip(positions, positions.dropFirst()).map { start, end in
            String(raw[raw.index(raw.startIndex, offsetBy: start)..<raw.index(raw.startIndex, offsetBy: end)])
        }
        guard let batchID = UUID(uuidString: pieces.joined(separator: "-")) else { throw StorageFailure.invalidArchive }
        let target = root.appendingPathComponent("revisions/" + batchID.uuidString + ".json")
        try Task.checkCancellation()
        try coordinated(target, writing: true) { actual in
            if FileManager.default.fileExists(atPath: actual.path) {
                try check(actual)
                guard (try actual.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max) <= 8_388_608,
                    try Data(contentsOf: actual) == data
                else { throw StorageFailure.invalidArchive }
            } else {
                try data.write(to: actual, options: .atomic)
            }
            guard try Data(contentsOf: actual) == data else { throw StorageFailure.invalidArchive }
        }
        if compactHistory { try compactIfNeeded(selected) }
        return archiveID
    }
}

private struct StorageCheckpoint: Codable {
    var version = 1
    var id: UUID
    var parents: [UUID]
    var chunks: [String: String]
    var retiredRevisions: [String]? = nil
}

extension StorageFolderIO {
    private static func validRevisionName(_ name: String) -> Bool {
        name.hasSuffix(".json") && UUID(uuidString: String(name.dropLast(5))) != nil
    }

    private static func isInvalidHistory(_ error: Error) -> Bool {
        if error is DecodingError { return true }
        guard let failure = error as? StorageFailure else { return false }
        return failure == .invalidArchive
    }

    private static func quarantine(_ file: URL, root: URL) throws {
        let directory = root.appendingPathComponent("Quarantine", isDirectory: true)
        try coordinated(directory, writing: true) { actual in
            if FileManager.default.fileExists(atPath: actual.path) { try check(actual) }
            try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: true)
        }
        try coordinated(file, writing: true) { actual in
            guard FileManager.default.fileExists(atPath: actual.path) else { return }
            // Moving retains the original bytes, including files too large to decode.
            try FileManager.default.moveItem(at: actual, to: directory.appendingPathComponent(UUID().uuidString + ".rejected"))
        }
    }

    private static func quarantineCount(_ root: URL) throws -> Int {
        let directory = root.appendingPathComponent("Quarantine")
        guard FileManager.default.fileExists(atPath: directory.path) else { return 0 }
        try check(directory)
        return try FileManager.default.contentsOfDirectory(atPath: directory.path).count
    }

    private static func checkpointDescriptors(_ root: URL) throws -> [(URL, StorageCheckpoint)] {
        let directory = root.appendingPathComponent("checkpoints")
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        try check(directory)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        guard files.count <= 20_000 else { throw StorageFailure.tooLarge }
        return try files.filter { $0.pathExtension == "checkpoint" }.map { url in
            let value = try JSONDecoder().decode(StorageCheckpoint.self, from: readFile(url, limit: 2_000_000))
            guard value.version == 1, value.id.uuidString == url.deletingPathExtension().lastPathComponent,
                value.parents.count <= 20_000, !value.parents.contains(value.id),
                !value.chunks.isEmpty, value.chunks.count <= 128,
                (value.retiredRevisions?.count ?? 0) <= 5_000,
                (value.retiredRevisions ?? []).allSatisfy({ validRevisionName($0) }),
                value.chunks.allSatisfy({ validRevisionName($0.key) && StoragePaths.validPhotoID($0.value) })
            else { throw StorageFailure.invalidArchive }
            return (url, value)
        }
    }

    private static func readCheckpoints(_ root: URL, required: Bool) throws -> StorageState {
        let descriptors = try checkpointDescriptors(root)
        let superseded = Set(descriptors.flatMap { $0.1.parents })
        let leaves = descriptors.filter { !superseded.contains($0.1.id) }
        guard !required || !leaves.isEmpty else { throw StorageFailure.incompleteArchive }
        var state = StorageState()
        var totalBytes = 0
        for (_, descriptor) in leaves.sorted(by: { $0.1.id.uuidString < $1.1.id.uuidString }) {
            for (name, hash) in descriptor.chunks.sorted(by: { $0.key < $1.key }) {
                let url = root.appendingPathComponent("checkpoints/" + name)
                guard FileManager.default.fileExists(atPath: url.path) else { throw StorageFailure.incompleteArchive }
                let data = try readFile(url, limit: 8_388_608)
                totalBytes += data.count
                guard totalBytes <= 67_108_864 else { throw StorageFailure.tooLarge }
                guard StoragePaths.hash(data) == hash else { throw StorageFailure.invalidArchive }
                let batch = try JSONDecoder().decode(StorageBatch.self, from: data)
                guard batch.version == 1, batch.records.count <= 10_000 else { throw StorageFailure.invalidArchive }
                try state.merge(batch.records)
            }
        }
        return state
    }

    /// Immutable checkpoint descriptors allow simultaneous compactions. Every leaf
    /// is merged; a later checkpoint names all known ancestors, including tombstones.
    static func compactIfNeeded(
        _ selected: URL, threshold: Int = 500,
        canRetire: (URL) throws -> Bool = { try uploadedOrLocal($0) }
    ) throws {
        let root = selected.appendingPathComponent(folderName)
        let revisions = root.appendingPathComponent("revisions")
        try check(root)
        try check(revisions)
        var prior = try checkpointDescriptors(root)
        let superseded = Set(prior.flatMap { $0.1.parents })
        let leaves = prior.filter { !superseded.contains($0.1.id) }
        var waiting = false
        for (url, checkpoint) in leaves {
            if try !retire(checkpoint, descriptorURL: url, root: root, prior: prior, canRetire: canRetire) { waiting = true }
        }
        guard !waiting else { return }
        prior = try checkpointDescriptors(root)
        let originals = try FileManager.default.contentsOfDirectory(at: revisions, includingPropertiesForKeys: nil)
        guard originals.count >= threshold else { return }
        let result = try read(selected, historyByteLimit: 67_108_864, fileLimit: 100_000)
        // Quarantined originals are outside history and are never retired here.
        let directory = root.appendingPathComponent("checkpoints")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var chunks: [String: String] = [:]
        var unpublishedChunks: [URL] = []
        var descriptorWriteStarted = false
        defer {
            // Failed preparation must not accumulate unreferenced cloud chunks.
            // Once a descriptor write starts, retain all chunks conservatively:
            // another device may already have observed the descriptor.
            if !descriptorWriteStarted {
                for url in unpublishedChunks {
                    try? coordinated(url, writing: true) { actual in
                        if FileManager.default.fileExists(atPath: actual.path) {
                            try check(actual)
                            try FileManager.default.removeItem(at: actual)
                        }
                    }
                }
            }
        }
        var records: [StorageRecord] = []
        var approximateBytes = 0
        var checkpointBytes = 0
        func flush() throws {
            try Task.checkCancellation()
            guard !records.isEmpty else { return }
            let data = try StorageState.encode(StorageBatch(records: records))
            checkpointBytes += data.count
            guard data.count <= 8_388_608, checkpointBytes <= 67_108_864 else { throw StorageFailure.tooLarge }
            let url = directory.appendingPathComponent(UUID().uuidString + ".json")
            unpublishedChunks.append(url)
            try coordinated(url, writing: true) { try data.write(to: $0, options: .atomic) }
            guard try readFile(url, limit: 8_388_608) == data else { throw StorageFailure.invalidArchive }
            chunks[url.lastPathComponent] = StoragePaths.hash(data)
            records = []
            approximateBytes = 0
        }
        for record in result.state.records.values.sorted(by: { $0.key < $1.key }) {
            let size = try StorageState.encode(record).count
            if records.count >= 5_000 || approximateBytes + size > 6_000_000 { try flush() }
            records.append(record)
            approximateBytes += size
        }
        if records.isEmpty && chunks.isEmpty {
            // Even an empty archive needs an explicit, verifiable checkpoint.
            let url = directory.appendingPathComponent(UUID().uuidString + ".json")
            let data = try StorageState.encode(StorageBatch(records: []))
            unpublishedChunks.append(url)
            try coordinated(url, writing: true) { try data.write(to: $0, options: .atomic) }
            guard try readFile(url, limit: 8_388_608) == data else { throw StorageFailure.invalidArchive }
            chunks[url.lastPathComponent] = StoragePaths.hash(data)
        } else {
            try flush()
        }
        let parents = Set(prior.flatMap { [$0.1.id] + $0.1.parents })
        guard parents.count <= 20_000 else { throw StorageFailure.tooLarge }
        let checkpoint = StorageCheckpoint(
            id: UUID(), parents: parents.sorted { $0.uuidString < $1.uuidString }, chunks: chunks,
            retiredRevisions: Array(
                originals.filter { validRevisionName($0.lastPathComponent) && FileManager.default.fileExists(atPath: $0.path) }
                    .prefix(5_000).map(\.lastPathComponent)))
        let descriptorURL = directory.appendingPathComponent(checkpoint.id.uuidString + ".checkpoint")
        let encoded = try StorageState.encode(checkpoint)
        descriptorWriteStarted = true
        try coordinated(descriptorURL, writing: true) { try encoded.write(to: $0, options: .atomic) }
        guard try readFile(descriptorURL, limit: 2_000_000) == encoded else { throw StorageFailure.invalidArchive }
        let marker = root.appendingPathComponent("manifest.json")
        try coordinated(marker, writing: true) { actual in
            var manifest = try StorageManifest.decode(Data(contentsOf: actual))
            guard manifest.id == result.archiveID else { throw StorageFailure.changed }
            manifest.version = 2
            try StorageState.encode(manifest).write(to: actual, options: .atomic)
        }
        _ = try retire(checkpoint, descriptorURL: descriptorURL, root: root, prior: prior, canRetire: canRetire)
    }

    /// Source history survives until every replacement file is confirmed uploaded.
    private static func retire(
        _ checkpoint: StorageCheckpoint, descriptorURL: URL, root: URL,
        prior: [(URL, StorageCheckpoint)], canRetire: (URL) throws -> Bool
    ) throws -> Bool {
        let directory = root.appendingPathComponent("checkpoints")
        let replacements =
            [descriptorURL, root.appendingPathComponent("manifest.json")]
            + checkpoint.chunks.keys.map { directory.appendingPathComponent($0) }
        for url in replacements { if try !canRetire(url) { return false } }
        var obsolete = (checkpoint.retiredRevisions ?? []).map { root.appendingPathComponent("revisions/" + $0) }
        let ancestors = Set(checkpoint.parents)
        for (url, old) in prior where ancestors.contains(old.id) {
            obsolete.append(contentsOf: old.chunks.keys.map { directory.appendingPathComponent($0) })
            obsolete.append(url)
        }
        for url in obsolete {
            try coordinated(url, writing: true) { actual in
                if FileManager.default.fileExists(atPath: actual.path) {
                    try check(actual)
                    try FileManager.default.removeItem(at: actual)
                }
            }
        }
        return true
    }

    static func uploadedOrLocal(_ url: URL) throws -> Bool {
        let info = try url.resourceValues(forKeys: [
            .isUbiquitousItemKey, .ubiquitousItemIsUploadedKey,
            .ubiquitousItemUploadingErrorKey, .ubiquitousItemDownloadingErrorKey,
        ])
        if info.ubiquitousItemUploadingError != nil || info.ubiquitousItemDownloadingError != nil { throw StorageFailure.cloudTransfer }
        return info.isUbiquitousItem != true || info.ubiquitousItemIsUploaded == true
    }

    static func hasPendingUploads(_ selected: URL) throws -> Bool {
        let root = selected.appendingPathComponent(folderName)
        guard
            let enumerator = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
        else { throw StorageFailure.permission }
        var count = 0
        var pending = false
        for case let url as URL in enumerator {
            if url.lastPathComponent == "Quarantine" {
                enumerator.skipDescendants()
                continue
            }
            count += 1
            guard count <= 100_000 else { throw StorageFailure.tooLarge }
            try check(url)
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                if try !uploadedOrLocal(url) { pending = true }
            }
        }
        return pending
    }
}

/// Owned by CloudSyncEngine. Entries expire whenever immutable file metadata changes.
final class VerifiedStoragePhotos {
    private struct Fingerprint: Equatable {
        let size: Int
        let modified: Date
        let identifier: String
    }
    private var files: [URL: Fingerprint] = [:]
    private func fingerprint(_ url: URL) -> Fingerprint? {
        guard
            let info = try? url.resourceValues(forKeys: [
                .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey,
            ]),
            info.isRegularFile == true, info.isSymbolicLink != true,
            let size = info.fileSize, let modified = info.contentModificationDate,
            let identifier = info.fileResourceIdentifier
        else { return nil }
        return Fingerprint(size: size, modified: modified, identifier: String(describing: identifier))
    }
    func contains(_ url: URL) -> Bool {
        guard let known = files[url], let current = fingerprint(url) else { return false }
        return known == current
    }
    func insert(_ url: URL) {
        if files.count >= 2_048 { files.removeAll(keepingCapacity: true) }
        files[url] = fingerprint(url)
    }
}
