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
import Security

/// Only the user-selected folder grant is stored here. Provider credentials stay with iOS.
enum StorageAccess {
    private static let service = "org.example.Scaduto.storage"
    static func save(_ bookmark: Data, id: UUID) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: id.uuidString,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: bookmark,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        if status == errSecDuplicateItem {
            guard SecItemUpdate(query as CFDictionary, attributes as CFDictionary) == errSecSuccess else { throw StorageFailure.permission }
        } else if status != errSecSuccess {
            throw StorageFailure.permission
        }
    }
    static func remove(_ id: UUID) {
        SecItemDelete(
            [
                kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                kSecAttrAccount as String: id.uuidString,
            ] as CFDictionary)
    }
    /// Enumerate identifiers only, scoped to this app's folder-grant service.
    /// Never enumerate account credentials or other keychain services.
    static func recoverableIDs() throws -> [UUID] {
        var result: CFTypeRef?
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let rows = result as? [[String: Any]] else { throw StorageFailure.permission }
        guard rows.count <= 128 else { throw StorageFailure.tooLarge }
        return rows.compactMap { ($0[kSecAttrAccount as String] as? String).flatMap(UUID.init(uuidString:)) }
            .sorted { $0.uuidString < $1.uuidString }
    }

    static func resolve(_ id: UUID, allowStale: Bool = false) throws -> URL {
        var result: CFTypeRef?
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString, kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else {
            throw StorageFailure.permission
        }
        var stale = false
        #if os(macOS)
            let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
        #else
            let options: URL.BookmarkResolutionOptions = [.withoutUI]
        #endif
        let url = try URL(resolvingBookmarkData: data, options: options, relativeTo: nil, bookmarkDataIsStale: &stale)
        guard !stale || allowStale, url.isFileURL else { throw StorageFailure.permission }
        return url
    }
    static func bookmark(_ url: URL) throws -> Data {
        #if os(macOS)
            return try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        #else
            return try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        #endif
    }
    static func begin(_ url: URL, appContainer: Bool = false) throws -> Bool {
        guard url.isFileURL else { throw StorageFailure.permission }
        let accessed = url.startAccessingSecurityScopedResource()
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).resolvingSymlinksInPath().path + "/"
        guard appContainer || accessed || url.resolvingSymlinksInPath().path.hasPrefix(home) else { throw StorageFailure.permission }
        return accessed
    }
}

protocol StorageGrantVault {
    func save(_ bookmark: Data, id: UUID) throws
    func resolve(_ id: UUID) throws -> URL
    func remove(_ id: UUID)
    func recoverableIDs() throws -> [UUID]
    func resolveForRecovery(_ id: UUID) throws -> URL
}
extension StorageGrantVault {
    func recoverableIDs() throws -> [UUID] { [] }
    func resolveForRecovery(_ id: UUID) throws -> URL { try resolve(id) }
}

struct KeychainStorageGrantVault: StorageGrantVault {
    func recoverableIDs() throws -> [UUID] { try StorageAccess.recoverableIDs() }
    func resolveForRecovery(_ id: UUID) throws -> URL { try StorageAccess.resolve(id, allowStale: true) }
    func save(_ bookmark: Data, id: UUID) throws { try StorageAccess.save(bookmark, id: id) }
    func resolve(_ id: UUID) throws -> URL { try StorageAccess.resolve(id) }
    func remove(_ id: UUID) { StorageAccess.remove(id) }
}

enum StorageMigrationStrategy: String, CaseIterable { case merge, replaceLocal, replaceCloud }

struct StorageMigrationPlan: Identifiable {
    let id = UUID()
    let url: URL
    let bookmark: Data
    let destinationArchiveID: UUID?
    let current: ProductArchive
    let originalDigest: String
    let state: StorageState
    let currentCount: Int
    let destinationCount: Int
    let mergedCount: Int
    let differences: ArchiveDifferences
    let possibleDuplicateCount: Int
    var family: Bool = false
    var defaultICloud: Bool = false
    var cloudAccount: String?
    var cloudRelativePath: [String]?
    var recoveredGrantID: UUID?
    var reconnectingPreviousArchive = false
    var previousCloudConnection: StorageConnection?
    var previousCloudDigest: String?
    var originalStateDigest: String?
    var familyExitConnectionID: UUID?
    var familyExitSource: FamilyCloudLocation?
    var reviewedPersonalCloudDigest: String?
    var canReplaceCloud: Bool {
        if reviewedPersonalCloudDigest != nil { return !family && defaultICloud && destinationArchiveID != nil }
        guard !family, let previousCloudConnection, previousCloudConnection.familyAccessEnded != true else { return false }
        if let location = previousCloudConnection.familyCloud { return location.isOwner }
        return previousCloudConnection.isDefaultICloud && !previousCloudConnection.isFamily
    }
}

/// A local choice is never shared as a folder grant or silently reversed at launch.
enum StorageStartChoice: String, Codable { case automatic, local, cloud }

struct DefaultCloudLocation: Sendable {
    let url: URL
    let account: String
    var relativePath: [String]?
}
protocol DefaultCloudProviding: Sendable {
    func location() throws -> DefaultCloudLocation?
}
struct SystemDefaultCloud: DefaultCloudProviding {
    static var container: String { StorageConfiguration.app.iCloudContainerIdentifier }
    func location() throws -> DefaultCloudLocation? {
        let configuration = try StorageConfiguration.load()
        let manager = FileManager.default
        guard let token = manager.ubiquityIdentityToken,
            let container = manager.url(forUbiquityContainerIdentifier: configuration.iCloudContainerIdentifier)
        else { return nil }
        // Apple guarantees NSCoding for this trusted opaque token. Only its hash is persisted; it is never decoded.
        let encoded = try NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: false)
        let url = container.appendingPathComponent("Documents", isDirectory: true).appendingPathComponent(
            configuration.cloudDocumentsFolder, isDirectory: true)
        try manager.createDirectory(at: url, withIntermediateDirectories: true)
        return DefaultCloudLocation(url: url, account: StoragePaths.hash(encoded))
    }
}

struct CloudFolderStatus: Sendable {
    var isICloud = false
    var shared = false
    var owner = false
    var readOnly = false
    var known = false
    static func read(_ originalURL: URL) throws -> Self {
        var url = originalURL
        url.removeAllCachedResourceValues()
        let values = try url.resourceValues(forKeys: [
            .isUbiquitousItemKey, .ubiquitousItemIsSharedKey, .ubiquitousSharedItemCurrentUserRoleKey,
            .ubiquitousSharedItemCurrentUserPermissionsKey,
        ])
        return Self(
            isICloud: values.isUbiquitousItem == true, shared: values.ubiquitousItemIsShared == true,
            owner: values.ubiquitousSharedItemCurrentUserRole != .participant,
            readOnly: values.ubiquitousSharedItemCurrentUserPermissions == .readOnly, known: values.ubiquitousItemIsShared != nil)
    }
}

/// Wait for the iCloud metadata catalogue before deciding that a fresh device has no archive.
@MainActor
private final class CloudMetadataDiscovery {
    private let query = NSMetadataQuery()
    private var observer: NSObjectProtocol?
    private var timeout: Task<Void, Never>?
    private var continuation: CheckedContinuation<[URL], Error>?

    static func files(in folder: URL) async throws -> [URL] {
        let discovery = CloudMetadataDiscovery()
        let urls: [URL] = try await withCheckedThrowingContinuation { continuation in
            discovery.continuation = continuation
            discovery.query.searchScopes = [
                NSMetadataQueryUbiquitousDocumentsScope, NSMetadataQueryAccessibleUbiquitousExternalDocumentsScope,
            ]
            discovery.query.predicate = NSPredicate(format: "%K LIKE %@", NSMetadataItemFSNameKey, "*")
            discovery.observer = NotificationCenter.default.addObserver(
                forName: .NSMetadataQueryDidFinishGathering, object: discovery.query, queue: .main
            ) { _ in
                Task { @MainActor in
                    // Snapshot cached metadata here; path resolution may block on a file provider.
                    let urls = discovery.query.results.compactMap {
                        ($0 as? NSMetadataItem)?.value(forAttribute: NSMetadataItemURLKey) as? URL
                    }
                    discovery.finish(.success(urls))
                }
            }
            discovery.timeout = Task { @MainActor in
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                discovery.finish(.failure(StorageFailure.incompleteArchive))
            }
            if !discovery.query.start() { discovery.finish(.failure(StorageFailure.cloudUnavailable)) }
        }
        return try await CloudFileDiscovery.matchingURLs(urls, in: folder)
    }
    private func finish(_ result: Result<[URL], Error>) {
        guard let continuation else { return }
        self.continuation = nil
        query.stop()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        timeout?.cancel()
        timeout = nil
        continuation.resume(with: result)
    }
}

enum CloudDownloads {
    static func discover(_ folder: URL) async throws {
        let files = try await CloudMetadataDiscovery.files(in: folder)
        try Task.checkCancellation()
        try await Task.detached(priority: .utility) {
            var waiting = false
            let rejected =
                folder.appendingPathComponent(StorageFolderIO.folderName).appendingPathComponent("Quarantine").standardizedFileURL.path
                + "/"
            for url in files {
                if url.standardizedFileURL.path.hasPrefix(rejected) { continue }
                let values = try url.resourceValues(forKeys: [
                    .isRegularFileKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemUploadingErrorKey,
                    .ubiquitousItemDownloadingErrorKey,
                ])
                if values.ubiquitousItemUploadingError != nil || values.ubiquitousItemDownloadingError != nil {
                    throw StorageFailure.cloudTransfer
                }
                if values.isRegularFile == true, let status = values.ubiquitousItemDownloadingStatus, status != .current {
                    try FileManager.default.startDownloadingUbiquitousItem(at: url)
                    waiting = true
                }
            }
            if waiting { throw StorageFailure.incompleteArchive }
        }.value
    }
}

enum StorageConnectivity: Sendable { case checking, available, offline }

struct StorageConfiguration: Sendable, Equatable {
    let identifier: String
    let iCloudContainerIdentifier: String
    let cloudDocumentsFolder: String
    let cloudArchiveFolder: String
    let localDirectoryName: String
    let localArchiveFileName: String
    let defaultCloud: Bool
    static let defaults = StorageConfiguration(
        identifier: "managed-storage-v1",
        iCloudContainerIdentifier: "iCloud.org.example.Scaduto",
        cloudDocumentsFolder: "Scaduto!", cloudArchiveFolder: "ScadutoArchive",
        localDirectoryName: "Scaduto", localArchiveFileName: "products.json", defaultCloud: true)
    private static let configured = Result { try load() }
    static var app: Self { (try? configured.get()) ?? defaults }
    static var appError: Error? {
        if case .failure(let error) = configured { return error }
        return nil
    }
    var locationID: String {
        identifier + ":"
            + StoragePaths.hash(Data((iCloudContainerIdentifier + "/Documents/" + cloudDocumentsFolder + "/" + cloudArchiveFolder).utf8))
            .prefix(16)
    }
    var localArchiveURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(localDirectoryName, isDirectory: true).appendingPathComponent(localArchiveFileName)
    }
    static func load(bundle: Bundle = .main) throws -> Self {
        guard let raw = bundle.object(forInfoDictionaryKey: "StorageConfiguration") as? [String: Any] else { return defaults }
        return try parse(raw)
    }
    static func parse(_ raw: [String: Any]) throws -> Self {
        func component(_ key: String) throws -> String {
            guard let value = raw[key] as? String, !value.isEmpty, value.count <= 200,
                value != ".", value != "..", !value.contains("/"), !value.contains("\\"), !value.contains("\0")
            else { throw StorageConfigurationFailure.invalid }
            return value
        }
        guard raw["SchemaVersion"] as? Int == 1,
            let container = raw["ICloudContainerIdentifier"] as? String, container.hasPrefix("iCloud."), container.count <= 250,
            container.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || ".-_".unicodeScalars.contains($0) }),
            let mode = raw["DefaultMode"] as? String, ["cloud", "local"].contains(mode)
        else { throw StorageConfigurationFailure.invalid }
        let file = try component("LocalArchiveFileName")
        guard file.lowercased().hasSuffix(".json") else { throw StorageConfigurationFailure.invalid }
        return try Self(
            identifier: component("Identifier"), iCloudContainerIdentifier: container,
            cloudDocumentsFolder: component("CloudDocumentsFolder"), cloudArchiveFolder: component("CloudArchiveFolder"),
            localDirectoryName: component("LocalDirectoryName"), localArchiveFileName: file, defaultCloud: mode == "cloud")
    }
}

enum StorageConfigurationFailure: Error, LocalizedError {
    case invalid
    var errorDescription: String? {
        L10n.text("The app storage configuration is invalid. Local data remains available.")
    }
}

/// Health of the last folder exchange, never a claim that the provider/server is current.
enum CloudSyncNotice: Equatable {
    case checking, failed, offline, unavailable, pending, slow, stale
    static func evaluate(
        requested: Bool, offline: Bool, unavailable: Bool, hasError: Bool,
        pending: Int, lastSuccess: Date?, exchangeStarted: Date?, now: Date
    ) -> Self? {
        guard requested else { return nil }
        if offline { return .offline }
        if unavailable { return .unavailable }
        if hasError { return .failed }
        if let started = exchangeStarted, now.timeIntervalSince(started) >= 15 { return .slow }
        if pending > 0 { return .pending }
        guard let lastSuccess else { return .checking }
        if now.timeIntervalSince(lastSuccess) >= 120 { return .stale }
        return nil
    }
    var titleKey: String {
        switch self {
        case .checking: "Checking list updates…"
        case .failed: "Sync problem"
        case .offline: "Offline · changes saved on this device"
        case .unavailable: "iCloud unavailable"
        case .pending: "Changes waiting"
        case .slow: "Sync delayed"
        case .stale: "Check syncing"
        }
    }
    var detailKey: String {
        switch self {
        case .checking: "The cloud copy needs checking. The local list may not include all changes."
        case .failed: "The list may be out of date. Data on this device remains available."
        case .offline: "You are using the copy on this device. Changes will transfer when you are back online."
        case .unavailable: "iCloud is unavailable. You are using the local copy; try again to check for updates."
        case .pending: "Local changes are waiting to transfer. Updates from other devices also need checking."
        case .slow: "Updating is taking longer than expected. The list may not include the latest changes."
        case .stale: "No recent cloud exchange has completed. The list may be out of date."
        }
    }
    var symbol: String {
        switch self {
        case .checking: "icloud.and.arrow.down"
        case .offline: "wifi.slash"
        case .pending: "icloud.and.arrow.up"
        case .slow, .stale: "clock"
        case .failed, .unavailable: "exclamationmark.icloud"
        }
    }
}

/// Canonical path checks preserve the folder boundary, but never block the UI executor.
enum CloudFileDiscovery {
    static func matchingURLs(
        _ candidates: [URL], in folder: URL,
        resolve: @escaping @Sendable (URL) throws -> URL = { $0.resolvingSymlinksInPath() }
    ) async throws -> [URL] {
        try await Task.detached(priority: .utility) {
            try Task.checkCancellation()
            let prefix = try resolve(folder).path + "/"
            return try candidates.filter { candidate in
                try Task.checkCancellation()
                return try resolve(candidate).path.hasPrefix(prefix)
            }
        }.value
    }
}
