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

struct ArchiveCommit {
    let archive: ProductArchive
    let state: StorageState
}

/// Blocking file-provider coordination must not occupy Swift's cooperative executor.
/// A queued durable write runs to completion even if its caller is cancelled;
/// reporting cancellation after a successful write would leave UI and disk disagreeing.
final class BlockingIOQueue: @unchecked Sendable {
    static let provider = BlockingIOQueue(label: "org.example.Scaduto.provider-io")
    private let queue: DispatchQueue
    init(label: String) { queue = DispatchQueue(label: label, qos: .utility) }
    func run<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: autoreleasepool { Result { try operation() } })
            }
        }
    }
}

/// A dedicated serial disk queue preserves writes without blocking cooperative threads.
actor ArchiveRepository {
    private let io = BlockingIOQueue(label: "org.example.Scaduto.archive-io")
    func commit(
        _ products: [Product], state: StorageState, writer: UUID,
        connection: StorageConnection?, to file: URL
    ) async throws -> ArchiveCommit {
        let result = try await io.run {
            let archive = ProductArchive.make(products)
            var staged = state
            try staged.stage(archive, writer: writer)
            try Self.writeFile(archive, state: staged, connection: connection, to: file)
            return (ArchiveCommit(archive: archive, state: staged), Thread.isMainThread)
        }
        return result.0
    }

    func write(
        _ original: ProductArchive, state: StorageState,
        connection: StorageConnection?, to file: URL
    ) async throws {
        let onMain = try await io.run {
            try Self.writeFile(original, state: state, connection: connection, to: file)
            return Thread.isMainThread
        }
            _ = onMain
    }

    private nonisolated static func writeFile(
        _ original: ProductArchive, state: StorageState,
        connection: StorageConnection?, to file: URL
    ) throws {
        var archive = original
        archive.syncState = state
        archive.storageConnection = connection
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try StorageState.encode(archive)
        #if os(iOS)
            try data.write(to: file, options: [.atomic, .completeFileProtection])
        #else
            try data.write(to: file, options: .atomic)
        #endif
    }

    func archive(from state: StorageState) throws -> ProductArchive { try state.archive() }
    func digest(_ archive: ProductArchive) throws -> String { StoragePaths.hash(try StorageState.encode(archive)) }

    func familyReviewDigest(_ products: [Product]) throws -> String {
        // Preparing a ProductArchive can assign fresh catalogue IDs to older products.
        let ordered = products.sorted { $0.id.uuidString < $1.id.uuidString }
        return StoragePaths.hash(try StorageState.encode(ordered))
    }

    func originalBytes(at file: URL) async throws -> Data {
        try await io.run {
            let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true else { throw BackupFailure.invalid }
            guard (info.fileSize ?? Int.max) <= ProtectedBackup.maxFileBytes else { throw BackupFailure.tooLarge }
            return try Data(contentsOf: file)
        }
    }

    func removeBackup(_ entry: SavedBackup, directory: URL) async throws {
        try await io.run {
            guard entry.url.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL,
                ["json", "scadutobackup"].contains(entry.url.pathExtension)
            else { throw BackupFailure.invalid }
            let info = try entry.url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true else { throw BackupFailure.invalid }
            try FileManager.default.removeItem(at: entry.url)
            let marker = entry.url.deletingPathExtension().appendingPathExtension("automatic")
            if FileManager.default.fileExists(atPath: marker.path) { try FileManager.default.removeItem(at: marker) }
        }
    }

    func safetyCopy(file: URL, recovery: Bool) async throws {
        try await io.run { try AutomaticArchiveBackups.safetyCopy(file: file, recovery: recovery) }
    }
}

struct CloudExchange {
    let incoming: StorageReadResult
    let archiveID: UUID
    let uploadPending: Bool
}

protocol CloudExchanging: Sendable {
    func exchange(
        url: URL, connection: StorageConnection, captured: StorageState,
        outgoing: [StorageRecord], managed: Bool
    ) async throws -> CloudExchange
}

actor CloudSyncEngine: CloudExchanging {
    // This cache is accessed exclusively on io's serial queue.
    private final class IOState: @unchecked Sendable {
        let photos = VerifiedStoragePhotos()
    }
    private let context = IOState()
    private let io = BlockingIOQueue(label: "org.example.Scaduto.cloud-io")

    func exchange(
        url: URL, connection: StorageConnection, captured: StorageState,
        outgoing: [StorageRecord], managed: Bool
    ) async throws -> CloudExchange {
        let context = context
        return try await io.run {
            let photos = context.photos
            if FileManager.default.fileExists(
                atPath: url.appendingPathComponent(StorageFolderIO.folderName).appendingPathComponent("revisions").path)
            {
                try StorageFolderIO.compactIfNeeded(url)
            }
            let incoming = try StorageFolderIO.read(url, verifiedPhotos: photos, reference: captured)
            guard managed || incoming.archiveID == connection.archiveID else { throw StorageFailure.changed }
            try StorageFolderIO.cachePhotos(incoming.photos)
            var merged = captured
            try merged.merge(Array(incoming.state.records.values))
            let records = managed && incoming.archiveID != connection.archiveID ? Array(merged.records.values) : outgoing
            let id = try StorageFolderIO.publish(
                merged, records: records, to: url, verifyWrite: managed,
                expectedArchiveID: managed ? incoming.archiveID : connection.archiveID, verifiedPhotos: photos, compactHistory: false)
            return CloudExchange(incoming: incoming, archiveID: id, uploadPending: try StorageFolderIO.hasPendingUploads(url))
        }
    }
}

enum AutomaticArchiveBackups {
    static func safetyCopy(file: URL, recovery: Bool) throws {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let directory = file.deletingLastPathComponent().appendingPathComponent(recovery ? "Recovery" : "Backups")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent(UUID().uuidString + ".json")
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true else { throw BackupFailure.invalid }
        if !recovery, let latest = automaticMarkers(in: directory).first {
            let previous = latest.deletingPathExtension().appendingPathExtension("json")
            if let attributes = try? previous.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                attributes.isRegularFile == true, attributes.isSymbolicLink != true,
                FileManager.default.contentsEqual(atPath: file.path, andPath: previous.path)
            { return }
        }
        // A corrupt original can be much larger than a valid archive. Copy on disk
        // instead of loading all of it into memory just to preserve evidence.
        try FileManager.default.copyItem(at: file, to: target)
        #if os(iOS)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: target.path)
        #endif
        // Automatic healthy backups are bounded; explicit backups and recovery evidence are retained.
        if !recovery {
            let marker = directory.appendingPathComponent(target.deletingPathExtension().lastPathComponent + ".automatic")
            // Retention is housekeeping: the durable new copy must not be invalidated
            // by a missing old file or a temporarily inaccessible cleanup entry.
            do { try Data().write(to: marker, options: .atomic) } catch { return }
            for marker in automaticMarkers(in: directory).dropFirst(10) {
                let backup = marker.deletingPathExtension().appendingPathExtension("json")
                if FileManager.default.fileExists(atPath: backup.path) {
                    do { try FileManager.default.removeItem(at: backup) } catch { continue }
                }
                try? FileManager.default.removeItem(at: marker)
            }
        }
    }
    private static func automaticMarkers(in directory: URL) -> [URL] {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return entries.filter { $0.pathExtension == "automatic" }.sorted {
            ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                > ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }
    }

}
