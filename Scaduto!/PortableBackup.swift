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
import SwiftUI
import UniformTypeIdentifiers

struct BackupArchive: Codable {
    var version = 1
    var catalogue: [ProductIdentity]
    var instances: [Product]
    init(_ archive: ProductArchive) {
        catalogue = archive.catalogue
        instances = archive.instances
    }
    var archive: ProductArchive { ProductArchive(catalogue: catalogue, instances: instances) }
}

/// Portable snapshots contain live data and deduplicated pictures, never storage grants/history.
struct PortableBackup: Codable {
    var format = "ScadutoBackup"
    var version = 1
    var createdAt = Date()
    var archive: BackupArchive
    var photos: [String: Data]
    var dashboardWindow: String?

    static let maxFileBytes = 134_217_728
    static let maxPhotoBytes = 67_108_864

    func validate() throws {
        guard format == "ScadutoBackup", version == 1, archive.version == 1,
            archive.instances.count <= 10_000, archive.catalogue.count <= 10_000,
            Set(archive.instances.map(\.id)).count == archive.instances.count,
            Set(archive.catalogue.map(\.id)).count == archive.catalogue.count
        else { throw BackupFailure.invalid }
        let identities = Dictionary(uniqueKeysWithValues: archive.catalogue.map { ($0.id, $0) })
        for instance in archive.instances {
            guard let id = instance.catalogID, let identity = identities[id],
                (-62_135_596_800.0...253_402_300_799.0).contains(instance.expiry.timeIntervalSince1970),
                instance.openedOn.map({ (-62_135_596_800.0...253_402_300_799.0).contains($0.timeIntervalSince1970) }) ?? true,
                instance.snoozedUntil.map({ (-62_135_596_800.0...253_402_300_799.0).contains($0.timeIntervalSince1970) }) ?? true,
                !identity.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                identity.name.count <= 1000, instance.location.count <= 10_000,
                instance.notes.count <= 1_000_000,
                instance.purchasePrice.map({ $0.isFinite && $0 >= 0 }) ?? true,
                (0...36500).contains(instance.useWithinDays), (0...36500).contains(instance.reminderDays),
                instance.subscription?.isValid ?? true
            else { throw BackupFailure.invalid }
        }
        let required = Set(archive.archive.products.compactMap(\.photoID))
        guard required == Set(photos.keys), photos.values.reduce(0, { $0 + $1.count }) <= Self.maxPhotoBytes else {
            throw BackupFailure.invalid
        }
        for (id, data) in photos { guard StoragePaths.validPhoto(data, id: id) else { throw BackupFailure.invalid } }
    }

    static func make(archive: ProductArchive, window: ExpiryWindow?, photoDirectory: URL = StoragePaths.photos) throws -> Self {
        guard archive.version == 1, Set(archive.instances.map(\.id)).count == archive.instances.count,
            Set(archive.catalogue.map(\.id)).count == archive.catalogue.count
        else { throw BackupFailure.invalid }
        let catalogueIDs = Set(archive.catalogue.map(\.id))
        guard archive.instances.allSatisfy({ $0.catalogID.map(catalogueIDs.contains) == true }) else { throw BackupFailure.invalid }
        let live = ProductArchive.make(archive.products)
        var photos: [String: Data] = [:]
        var total = 0
        for id in Set(live.products.compactMap(\.photoID)) {
            guard StoragePaths.validPhotoID(id) else { throw BackupFailure.invalid }
            let url = photoDirectory.appendingPathComponent(id + ".jpg")
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 2_000_000,
                let data = try? Data(contentsOf: url), StoragePaths.validPhoto(data, id: id)
            else { throw BackupFailure.missingPhotos }
            total += data.count
            guard total <= maxPhotoBytes else { throw BackupFailure.tooLarge }
            photos[id] = data
        }
        let value = Self(archive: BackupArchive(live), photos: photos, dashboardWindow: window?.rawValue)
        try value.validate()
        return value
    }

    func encoded() throws -> Data {
        try validate()
        let data = try StorageState.encode(self)
        guard data.count <= Self.maxFileBytes else { throw BackupFailure.tooLarge }
        return data
    }

    static func decode(_ data: Data, photoDirectory: URL = StoragePaths.photos) throws -> Self {
        guard data.count <= maxFileBytes else { throw BackupFailure.tooLarge }
        struct Header: Decodable { var format: String? }
        if let header = try? JSONDecoder().decode(Header.self, from: data), header.format != nil {
            do {
                let value = try JSONDecoder().decode(Self.self, from: data)
                try value.validate()
                return value
            } catch let error as BackupFailure { throw error } catch { throw BackupFailure.invalid }
        }
        // Old private backups contain photo references. Restore them only if those blobs remain local.
        if let old = try? JSONDecoder().decode(BackupArchive.self, from: data) {
            guard old.version == 1 else { throw BackupFailure.invalid }
            return try make(archive: old.archive, window: nil, photoDirectory: photoDirectory)
        }
        if let old = try? JSONDecoder().decode([Product].self, from: data) {
            guard old.count <= 10_000, Set(old.map(\.id)).count == old.count else { throw BackupFailure.invalid }
            return try make(archive: ProductArchive.make(old), window: nil, photoDirectory: photoDirectory)
        }
        throw BackupFailure.invalid
    }
}

enum BackupFailure: Error, LocalizedError {
    case invalid, tooLarge, missingPhotos, changed, busy
    var errorDescription: String? {
        switch self {
        case .invalid: return L10n.text("The file is not a valid Scaduto! backup or contains unsupported data.")
        case .tooLarge: return L10n.text("The backup exceeds this version’s limits: 128 MB per file and 64 MB of photos.")
        case .missingPhotos:
            return L10n.text(
                "Some backup photos are unavailable. Older backups containing only references require the photos to still be present on this device."
            )
        case .changed: return L10n.text("The archive changed during preparation. Open the file again to update the summary.")
        case .busy: return L10n.text("Another archive operation is in progress. Wait and try again.")
        }
    }
}

enum BackupImportStrategy: String, CaseIterable { case merge, replace }

struct BackupImportPlan: Identifiable {
    let id = UUID()
    let backup: PortableBackup
    let originalDigest: String
    let currentCount: Int
    let mergedCount: Int
    let matchingIDs: Int
    let possibleDuplicates: Int
    var incomingCount: Int { backup.archive.instances.count }

    static func merged(current: ProductArchive, incoming: ProductArchive) -> ProductArchive {
        var combined = Dictionary(uniqueKeysWithValues: incoming.products.map { ($0.id, $0) })
        for item in current.products { combined[item.id] = item }
        let identities = Dictionary(uniqueKeysWithValues: current.catalogue.map { ($0.id, $0) })
        let products = combined.values.map { item in
            item.catalogID.flatMap { identities[$0] }?.applying(to: item) ?? item
        }.sorted { $0.id.uuidString < $1.id.uuidString }
        return ProductArchive.make(products)
    }
}

struct SavedBackup: Identifiable {
    let url: URL
    let date: Date
    let bytes: Int64
    var id: URL { url }
}

enum BackupFiles {
    static func fileName(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return "Scaduto-" + formatter.string(from: date)
    }

    static func read(_ url: URL, photoDirectory: URL = StoragePaths.photos, password: String? = nil) throws -> PortableBackup {
        let scoped = try StorageAccess.begin(url)
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<PortableBackup, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { actual in
            result = Result {
                let info = try actual.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true else { throw BackupFailure.invalid }
                guard let size = info.fileSize, size <= ProtectedBackup.maxFileBytes else { throw BackupFailure.tooLarge }
                let bytes = try Data(contentsOf: actual)
                return try PortableBackup.decode(ProtectedBackup.open(bytes, password: password), photoDirectory: photoDirectory)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw BackupFailure.invalid }
        return try result.get()
    }

    static func save(_ data: Data, directory: URL) throws -> SavedBackup {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(
            fileName() + "-" + UUID().uuidString + (ProtectedBackup.isEncrypted(data) ? ".scadutobackup" : ".scaduto.json"))
        #if os(iOS)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
        #else
            try data.write(to: url, options: .atomic)
        #endif
        return SavedBackup(url: url, date: Date(), bytes: Int64(data.count))
    }

    static func list(directory: URL) throws -> [SavedBackup] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles])
        return try files.filter { ["json", "scadutobackup"].contains($0.pathExtension) }.compactMap { url in
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true else { return nil }
            return SavedBackup(url: url, date: info.contentModificationDate ?? .distantPast, bytes: Int64(info.fileSize ?? 0))
        }.sorted { $0.date > $1.date }
    }
}

struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json, .scadutoBackup] }
    var contentType: UTType { ProtectedBackup.isEncrypted(data) ? .scadutoBackup : .json }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents, data.count <= ProtectedBackup.maxFileBytes else {
            throw BackupFailure.tooLarge
        }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}
