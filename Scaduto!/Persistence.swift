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
import Network
import UserNotifications

#if os(iOS) && DEBUG
    import UIKit
#endif

struct ProductDeletion: Identifiable {
    let id = UUID()
    let product: Product
    fileprivate let generation: UUID
}

@MainActor
final class ProductUndoSession: ObservableObject {
    let manager = UndoManager()
    @Published private(set) var notice: ProductDeletion?
    @Published private(set) var focusRequest = UUID()
    private var expiration: Task<Void, Never>?

    init() { manager.levelsOfUndo = 20 }

    func show(_ deletion: ProductDeletion) {
        expiration?.cancel()
        notice = deletion
        focusRequest = UUID()
        let id = deletion.id
        expiration = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            if self?.notice?.id == id { self?.notice = nil }
        }
    }

    func didRestore(_ productID: UUID) {
        guard notice?.product.id == productID else { return }
        expiration?.cancel()
        notice = nil
    }

    func reset() {
        expiration?.cancel()
        notice = nil
        manager.removeAllActions()
    }
}

@MainActor
final class ProductStore: ObservableObject {
    let deletionUndo = ProductUndoSession()
    func configureNotificationHandling() {
        InventoryNotificationHandler.shared.bind(to: self)
        InventoryNotificationHandler.shared.configure(allowsInventoryChanges: !isInventoryReadOnly)
    }
    @Published private(set) var archiveReadBlocked = false
    @Published private(set) var products: [Product] = []
    @Published var errorMessage: String?
    private let repository = ArchiveRepository()
    private let syncEngine: any CloudExchanging
    let familyCloud: any FamilyCloudTransport
    @Published private(set) var familyCloudStatus: FamilyCloudStatus?
    @Published private(set) var availableFamilyArchives: [FamilyCloudLocation] = []
    private var familyDiscoveryAt: Date?
    private var resolvingFamilyExit = false
    private var reviewedFamilyExitArchiveID: UUID?
    private var familyRetryAt: Date?
    private var lastFamilyExchange: (connectionID: UUID, date: Date)?
    private var familyRetryDeferred: Bool { familyRetryAt.map { $0 > Date() } ?? false }
    @Published private(set) var deferredFamilyLocation: FamilyCloudLocation?
    @Published var pendingFamilyJoin: FamilyJoinPlan?
    @Published private(set) var unavailablePreferredFamily: FamilyCloudLocation?
    private var localWriteInProgress = false
    private var localWriteWaiters: [CheckedContinuation<Void, Never>] = []
    private let fileURL: URL
    let usesManagedStorageOnly: Bool
    let storageConfiguration: StorageConfiguration
    private let storageConfigurationError: Error?
    @Published private(set) var checkingManagedCloud = false
    @Published private(set) var managedCloudUnavailable = false
    @Published private(set) var pendingCloudTransfer = false
    private let writerID = UUID()
    private let grantVault: StorageGrantVault
    private let automaticallySync: Bool
    private let defaultCloud: any DefaultCloudProviding
    private let folderStatusReader: @Sendable (URL) throws -> CloudFolderStatus
    @Published private(set) var storageStartChoice: StorageStartChoice = .automatic
    @Published private(set) var cloudFolderStatus = CloudFolderStatus()
    @Published var pendingCloudMigration: StorageMigrationPlan?
    @Published var receivedFamilyFolder: URL?
    @Published var awaitingSharedArchive = false
    @Published private(set) var recoveredStorageAccess = false
    @Published private(set) var previousGrantRecoveryState = "not-attempted"
    @Published private(set) var recoveryFolderHint: URL?
    private var syncState = StorageState()
    private var undoGeneration = UUID()
    private var debounceSync: Task<Void, Never>?
    @Published private(set) var preparingLocalCopy = false
    private var bootstrappingCloud = false
    @Published private(set) var storageConnection: StorageConnection?
    @Published private(set) var isStorageBusy = false {
        didSet { if !isStorageBusy { drainConnectivityRetry() } }
    }
    @Published private(set) var connectivity = StorageConnectivity.checking
    private var pathMonitor: NWPathMonitor?
    private var connectivityEpoch = 0
    private var reconnectRequested = false
    private var retryEpoch = -1
    private var retryCounter: UInt64 = 0
    private var reconnectTask: Task<Void, Never>?
    private var applicationActive = true
    private var preferredFamilyCheckAt: Date?
    @Published private(set) var storageMessage: String?
    @Published private(set) var photoCacheRevision = 0
    func notifyPhotoCacheChanged() { photoCacheRevision &+= 1 }
    @Published private(set) var lastStorageSync: Date?
    @Published private(set) var cloudExchangeStartedAt: Date?
    var pendingStorageChanges: Int { syncState.pending.count + (storageConnection?.familySelectionPending == true ? 1 : 0) }
    var isInventoryReadOnly: Bool {
        guard let connection = storageConnection else { return false }
        if connection.familyAccessEnded == true { return true }
        if let family = connection.familyCloud { return !(familyCloudStatus?.canWrite ?? family.canWrite) }
        return cloudFolderStatus.known && cloudFolderStatus.shared && cloudFolderStatus.readOnly
    }

    var familyBlocksLocalStorage: Bool {
        guard let connection = storageConnection, connection.familyAccessEnded != true else { return false }
        return connection.isFamily || (connection.familyCloud != nil && familyCloudStatus?.shared == true)
            || (connection.familyCloud == nil && cloudFolderStatus.shared)
    }
    var familyLocalStorageExplanationKey: String {
        if let location = storageConnection?.familyCloud {
            return location.isOwner ? "Stop family sharing before choosing Local only." : "Leave the family before choosing Local only."
        }
        if cloudFolderStatus.known {
            return cloudFolderStatus.owner ? "Stop family sharing before choosing Local only." : "Leave the family before choosing Local only."
        }
        return "Stop sharing or leave the family before choosing Local only."
    }
    var onStorageSelectionChanged: ((StorageConnection?) -> Void)?

    init(
        fileURL: URL? = nil, grantVault: StorageGrantVault = KeychainStorageGrantVault(), automaticallySync: Bool = true,
        defaultCloud: any DefaultCloudProviding = SystemDefaultCloud(),
        folderStatusReader: @escaping @Sendable (URL) throws -> CloudFolderStatus = { url in try CloudFolderStatus.read(url) },
        managedStorageOnly: Bool = false, configuration: StorageConfiguration? = nil, syncEngine: any CloudExchanging = CloudSyncEngine(),
        familyCloud: (any FamilyCloudTransport)? = nil
    ) {
        self.syncEngine = syncEngine
        self.familyCloud = familyCloud ?? CloudKitFamilyTransport(containerIdentifier: (configuration ?? .app).iCloudContainerIdentifier)
        self.usesManagedStorageOnly = managedStorageOnly
        self.storageConfiguration = configuration ?? .app
        self.storageConfigurationError = configuration == nil ? StorageConfiguration.appError : nil
        self.folderStatusReader = folderStatusReader
        self.defaultCloud = defaultCloud
        self.grantVault = grantVault
        self.automaticallySync = automaticallySync
        self.fileURL = fileURL ?? self.storageConfiguration.localArchiveURL
        do {
            if FileManager.default.fileExists(atPath: self.fileURL.path) {
                let info = try self.fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true else { throw StorageFailure.invalidArchive }
                guard (info.fileSize ?? Int.max) <= ProtectedBackup.maxFileBytes else { throw StorageFailure.tooLarge }
                let data = try Data(contentsOf: self.fileURL)
                if let archive = try? JSONDecoder().decode(ProductArchive.self, from: data) {
                    guard archive.version == 1, archive.instances.count <= 10_000, archive.catalogue.count <= 10_000,
                        Set(archive.instances.map(\.id)).count == archive.instances.count,
                        Set(archive.catalogue.map(\.id)).count == archive.catalogue.count
                    else { throw StorageFailure.invalidArchive }
                    if let state = archive.syncState {
                        guard state.records.count <= 100_000,
                            state.records.allSatisfy({ $0.key == $0.value.key }),
                            state.pending.allSatisfy({ state.records[$0.key]?.revision == $0.value })
                        else { throw StorageFailure.invalidArchive }
                        for record in state.records.values { try record.validate() }
                    }
                    products = archive.products
                    syncState = archive.syncState ?? StorageState()
                    if let family = archive.storageConnection?.familyCloud { try family.validate() }
                    storageConnection = archive.storageConnection
                } else {
                    products = ProductArchive.make(try JSONDecoder().decode([Product].self, from: data)).products
                }
            }
        } catch {
            archiveReadBlocked = true
            errorMessage = L10n.format("Could not load saved products: %@", error.localizedDescription)
        }
        let choiceURL = self.fileURL.deletingLastPathComponent().appendingPathComponent("storage-choice.json")
        if let data = try? Data(contentsOf: choiceURL), let choice = try? JSONDecoder().decode(StorageStartChoice.self, from: data) {
            storageStartChoice = choice
        } else if FileManager.default.fileExists(atPath: self.fileURL.path) {
            // Existing installations keep their deliberate archive choice.
            storageStartChoice = storageConnection == nil ? .local : .cloud
        }
        if usesManagedStorageOnly { initializeManagedPolicy() }
    }

    private func initializeManagedPolicy() {
        guard !archiveReadBlocked else { return }
        if let error = storageConfigurationError {
            storageStartChoice = .local
            managedCloudUnavailable = true
            storageMessage = error.localizedDescription
            return
        }
        let marker = fileURL.deletingLastPathComponent().appendingPathComponent("managed-storage.json")
        let prior = (try? Data(contentsOf: marker)).flatMap { try? JSONDecoder().decode(String.self, from: $0) }
        let canonical =
            storageConnection.map {
                ($0.familyCloud != nil || $0.isDefaultICloud) && ($0.cloudRelativePath == nil || $0.cloudRelativePath == [storageConfiguration.cloudDocumentsFolder])
                    && ($0.storageConfigurationID == nil || $0.storageConfigurationID == storageConfiguration.locationID)
            } ?? true
        if prior != storageConfiguration.locationID || !canonical {
            if !canonical {
                storageConnection = nil
                syncState = StorageState()
            }
            recordStorageChoice(storageConnection == nil ? (storageConfiguration.defaultCloud ? .automatic : .local) : .cloud)
        }
        if var connection = storageConnection {
            connection.cloudRelativePath = nil
            connection.storageConfigurationID = storageConfiguration.locationID
            storageConnection = connection
        }
        do {
            try writeArchive(currentArchive(), state: syncState, connection: storageConnection)
            #if os(iOS)
                try StorageState.encode(storageConfiguration.locationID).write(to: marker, options: [.atomic, .completeFileProtection])
            #else
                try StorageState.encode(storageConfiguration.locationID).write(to: marker, options: .atomic)
            #endif
        } catch { errorMessage = error.localizedDescription }
    }

    deinit {
        pathMonitor?.cancel()
        debounceSync?.cancel()
        reconnectTask?.cancel()
    }

    static func forApplication() -> ProductStore {
        return ProductStore(managedStorageOnly: true)
    }

    private func applyingSave(_ product: Product) -> [Product] {
        var product = product.enforcingCategory
        var updated = products
        if product.catalogID == nil, let old = products.first(where: { $0.id == product.id }),
            old.category == product.category, ProductIdentity.nameKey(old.name) == ProductIdentity.nameKey(product.name),
            ProductIdentity.barcodeKey(old.barcode) == ProductIdentity.barcodeKey(product.barcode)
        {
            product.catalogID = old.catalogID
        }
        if let old = products.first(where: { $0.id == product.id }),
            old.expiry != product.expiry || old.reminderDays != product.reminderDays
        {
            product.snoozedUntil = nil
        }
        // A changed identifier/category detaches this instance from its previous catalogue entry.
        if let old = products.first(where: { $0.id == product.id }),
            old.category != product.category || ProductIdentity.barcodeKey(old.barcode) != ProductIdentity.barcodeKey(product.barcode)
                || (old.barcode == nil && ProductIdentity.nameKey(old.name) != ProductIdentity.nameKey(product.name))
        {
            product.catalogID = nil
        }
        // A package rename is independent even when its barcode stays the same.
        // This also covers a duplicate renamed before its first save.
        let previous = products.first { $0.id == product.id }
            ?? product.catalogID.flatMap { id in products.first { $0.catalogID == id } }
        if let previous, previous.name != product.name {
            product.catalogID = UUID()
        }
        if product.catalogID == nil, let code = ProductIdentity.barcodeKey(product.barcode),
            let existing = products.first(where: { ProductIdentity.barcodeKey($0.barcode) == code && $0.category == product.category })
        {
            // Reusing photo/nutrient data does not require sharing a mutable name.
            if existing.name == product.name { product.catalogID = existing.catalogID }
            if product.details == nil { product.details = existing.details }
            if product.manufacturer == nil { product.manufacturer = existing.manufacturer }
            if product.photoID == nil {
                product.photoID = existing.photoID
                product.photoFromOpenFoodFacts = existing.photoFromOpenFoodFacts
            }
            if product.dataSourceName == nil {
                product.dataSourceName = existing.dataSourceName
                product.openFoodFactsAttribution = existing.openFoodFactsAttribution
            }
        }
        if let id = product.catalogID {
            let identity = ProductIdentity(product, id: id)
            updated = updated.map { $0.catalogID == id ? identity.applying(to: $0) : $0 }
        }
        if let index = updated.firstIndex(where: { $0.id == product.id }) { updated[index] = product } else { updated.append(product) }
        return updated
    }

    func localMatches(barcode: String?, name: String, category: ProductCategory) -> [Product] {
        var seen: Set<UUID> = []
        return products.filter { item in
            guard item.category == category else { return false }
            let matches: Bool
            if let code = ProductIdentity.barcodeKey(barcode) {
                matches = code == ProductIdentity.barcodeKey(item.barcode)
            } else {
                matches = !ProductIdentity.nameKey(name).isEmpty && ProductIdentity.nameKey(name) == ProductIdentity.nameKey(item.name)
            }
            return matches && seen.insert(item.catalogID ?? item.id).inserted
        }
    }

    private func acquireLocalWrite() async {
        if !localWriteInProgress {
            localWriteInProgress = true
            return
        }
        await withCheckedContinuation { localWriteWaiters.append($0) }
    }

    private func releaseLocalWrite() {
        if localWriteWaiters.isEmpty { localWriteInProgress = false } else { localWriteWaiters.removeFirst().resume() }
    }

    private func commitArchiveAsync(_ updated: [Product]) async throws {
        try requireReadableArchive()
        guard !isInventoryReadOnly else { throw FamilyFailure.readOnly }
        let committed = try await repository.commit(
            updated, state: syncState, writer: writerID,
            connection: storageConnection, to: fileURL)
        syncState = committed.state
        products = committed.archive.products
        notifyPhotoCacheChanged()
        errorMessage = nil
        refreshReminders()
        scheduleStorageSync()
    }

    func saveAsync(_ product: Product) async -> Bool {
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        do {
            try await commitArchiveAsync(applyingSave(product))
            return true
        } catch {
            errorMessage = L10n.format("Could not save: %@", error.localizedDescription)
            return false
        }
    }

    func deleteWithUndoAsync(_ product: Product, undoManager: UndoManager? = nil) async -> ProductDeletion? {
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        guard let current = products.first(where: { $0.id == product.id }) else { return nil }
        let deletion = ProductDeletion(product: current, generation: undoGeneration)
        do { try await commitArchiveAsync(products.filter { $0.id != current.id }) } catch {
            errorMessage = error.localizedDescription
            return nil
        }
        if let undoManager { registerAsyncRestore(deletion, manager: undoManager) }
        return deletion
    }

    @discardableResult
    func undoDeletionAsync(_ deletion: ProductDeletion) async -> Bool {
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        guard deletion.generation == undoGeneration else {
            errorMessage = L10n.text("The archive has changed: this deletion can no longer be undone.")
            return false
        }
        guard !products.contains(where: { $0.id == deletion.product.id }) else {
            deletionUndo.didRestore(deletion.product.id)
            return true
        }
        var restored = deletion.product
        if let id = restored.catalogID, let payload = syncState.records["catalogue:" + id.uuidString]?.payload,
            let identity = try? JSONDecoder().decode(ProductIdentity.self, from: payload)
        {
            restored = identity.applying(to: restored)
        }
        do {
            try await commitArchiveAsync(products + [restored])
            deletionUndo.didRestore(restored.id)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    // Inverse registration is synchronous inside UndoManager's callback, so redo
    // remains on the correct system stack while durable persistence is awaited.
    private func registerAsyncRestore(_ deletion: ProductDeletion, manager: UndoManager) {
        manager.registerUndo(withTarget: self) { [weak manager] store in
            if let manager { store.registerAsyncRemoval(deletion, manager: manager) }
            Task { @MainActor [weak store, weak manager] in
                guard let store else { return }
                if !(await store.undoDeletionAsync(deletion)) { manager?.removeAllActions(withTarget: store) }
            }
        }
        manager.setActionName(L10n.text("Product deletion"))
    }

    private func registerAsyncRemoval(_ deletion: ProductDeletion, manager: UndoManager) {
        manager.registerUndo(withTarget: self) { [weak manager] store in
            let current = ProductDeletion(product: deletion.product, generation: store.undoGeneration)
            if let manager { store.registerAsyncRestore(current, manager: manager) }
            Task { @MainActor [weak store, weak manager] in
                guard let store else { return }
                if let next = await store.deleteWithUndoAsync(deletion.product) {
                    store.deletionUndo.show(next)
                } else {
                    manager?.removeAllActions(withTarget: store)
                }
            }
        }
        manager.setActionName(L10n.text("Product deletion"))
    }

    private var backupDirectory: URL { fileURL.deletingLastPathComponent().appendingPathComponent("Backups", isDirectory: true) }

    func exportArchive(window: ExpiryWindow?, password: String? = nil) async throws -> Data {
        try requireReadableArchive()
        guard !isStorageBusy else { throw BackupFailure.busy }
        isStorageBusy = true
        defer { isStorageBusy = false }
        let archive = currentArchive()
        return try await BlockingIOQueue.provider.run {
            try ProtectedBackup.protect(PortableBackup.make(archive: archive, window: window).encoded(), password: password)
        }
    }

    func createBackup(window: ExpiryWindow?, password: String? = nil) async throws -> SavedBackup {
        try requireReadableArchive()
        guard !isStorageBusy else { throw BackupFailure.busy }
        isStorageBusy = true
        defer { isStorageBusy = false }
        let archive = currentArchive()
        let directory = backupDirectory
        return try await BlockingIOQueue.provider.run {
            let data = try ProtectedBackup.protect(PortableBackup.make(archive: archive, window: window).encoded(), password: password)
            return try BackupFiles.save(data, directory: directory)
        }
    }

    func exportUnreadableArchive(password: String? = nil) async throws -> Data {
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        guard archiveReadBlocked else { throw StorageFailure.changed }
        let original = try await repository.originalBytes(at: fileURL)
        return try await Task.detached(priority: .utility) { try ProtectedBackup.protect(original, password: password) }.value
    }

    func deleteSavedBackup(_ entry: SavedBackup) async throws {
        guard !isStorageBusy else { throw BackupFailure.busy }
        try await repository.removeBackup(entry, directory: backupDirectory)
    }

    func savedBackups() async throws -> [SavedBackup] {
        let directory = backupDirectory
        return try await BlockingIOQueue.provider.run { try BackupFiles.list(directory: directory) }
    }

    func exportSavedBackup(_ backup: SavedBackup) async throws -> Data {
        guard !isStorageBusy else { throw BackupFailure.busy }
        isStorageBusy = true
        defer { isStorageBusy = false }
        return try await BlockingIOQueue.provider.run {
            if backup.url.pathExtension == "scadutobackup" {
                let values = try backup.url.resourceValues(forKeys: [.isSymbolicLinkKey, .fileSizeKey, .isRegularFileKey])
                guard values.isSymbolicLink != true, values.isRegularFile == true,
                    (values.fileSize ?? Int.max) <= ProtectedBackup.maxFileBytes
                else { throw BackupFailure.invalid }
                return try Data(contentsOf: backup.url)
            }
            return try BackupFiles.read(backup.url).encoded()
        }
    }

    func prepareBackupImport(_ url: URL, password: String? = nil) async throws -> BackupImportPlan {
        guard !isStorageBusy else { throw BackupFailure.busy }
        isStorageBusy = true
        defer { isStorageBusy = false }
        let current = currentArchive()
        let digest = try await repository.digest(current)
        let backup = try await BlockingIOQueue.provider.run { try BackupFiles.read(url, password: password) }
        guard digest == (try await repository.digest(currentArchive())) else { throw BackupFailure.changed }
        let incoming = backup.archive.archive
        let matching = Set(current.instances.map(\.id)).intersection(incoming.instances.map(\.id)).count
        return BackupImportPlan(
            backup: backup, originalDigest: digest, currentCount: products.count,
            mergedCount: BackupImportPlan.merged(current: current, incoming: incoming).instances.count,
            matchingIDs: matching, possibleDuplicates: StorageState.possibleDuplicates(current: current, destination: incoming))
    }

    func applyBackupImport(_ plan: BackupImportPlan, strategy: BackupImportStrategy) async throws {
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        guard !isInventoryReadOnly else { throw FamilyFailure.readOnly }
        if archiveReadBlocked && strategy != .replace { throw StorageFailure.unreadableLocalArchive }
        guard !isStorageBusy else { throw BackupFailure.busy }
        guard plan.originalDigest == (try await repository.digest(currentArchive())) else { throw BackupFailure.changed }
        isStorageBusy = true
        defer { isStorageBusy = false }
        try plan.backup.validate()
        let current = currentArchive()
        let incoming = plan.backup.archive.archive
        let result = strategy == .merge ? BackupImportPlan.merged(current: current, incoming: incoming) : incoming
        // Preserve the old cache and its photo references before any replacement or merge.
        try await repository.safetyCopy(file: fileURL, recovery: archiveReadBlocked)
        try await BlockingIOQueue.provider.run { try StorageFolderIO.cachePhotos(plan.backup.photos) }
        guard plan.originalDigest == (try await repository.digest(currentArchive())) else { throw BackupFailure.changed }
        let wasBlocked = archiveReadBlocked
        archiveReadBlocked = false  // Explicit replacement, after preserving the original bytes.
        do { try await commitArchiveAsync(result.products) } catch {
            archiveReadBlocked = wasBlocked
            throw error
        }
        undoGeneration = UUID()
        deletionUndo.reset()
    }

    private func persistConnection(_ connection: StorageConnection) async throws {
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        try requireReadableArchive()
        guard storageConnection?.id == connection.id else { throw StorageFailure.changed }
        try await repository.write(currentArchive(), state: syncState, connection: connection, to: fileURL)
        storageConnection = connection
    }

    private func writeArchive(_ original: ProductArchive, state: StorageState, connection: StorageConnection?) throws {
        guard !localWriteInProgress else { throw StorageFailure.changed }
        try requireReadableArchive()
        var archive = original
        archive.syncState = state
        archive.storageConnection = connection
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try StorageState.encode(archive)
        #if os(iOS)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
        #else
            try data.write(to: fileURL, options: .atomic)
        #endif
    }

    private func currentArchive() -> ProductArchive { ProductArchive.make(products) }

    private func requireReadableArchive() throws {
        if archiveReadBlocked { throw StorageFailure.unreadableLocalArchive }
    }

    private func scheduleStorageSync() {
        guard storageConnection != nil, storageConnection?.familyAccessEnded != true, automaticallySync else { return }
        debounceSync?.cancel()
        debounceSync = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            // Debouncing applies only to the delay. A later edit must not cancel
            // the exchange once it has started; syncStorage queues a pass if busy.
            self.debounceSync = nil
            guard self.applicationActive else {
                self.reconnectRequested = true
                return
            }
            await self.syncStorage()
        }
    }

    func syncStorage() async {
        guard !preparingLocalCopy else { return }
        _ = await performStorageSync()
    }

    var canRecoverReadOnlyFamily: Bool {
        storageConnection?.familyCloud != nil && storageConnection?.familyAccessEnded != true &&
            isInventoryReadOnly && !syncState.pendingRecords.isEmpty
    }

    func recoverReadOnlyFamily() async throws {
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        try requireReadableArchive()
        guard canRecoverReadOnlyFamily, var connection = storageConnection, let location = connection.familyCloud,
              !isStorageBusy, !preparingLocalCopy, connectivity == .available else { throw FamilyFailure.unavailable }
        let networkEpoch = connectivityEpoch
        isStorageBusy = true
        defer {
            isStorageBusy = false
            recordManagedStorageStatus()
        }
        let snapshot = try await familyCloud.preview(location: location)
        guard snapshot.status.shared else { throw FamilyFailure.accessEnded }
        familyCloudStatus = snapshot.status
        guard !snapshot.status.canWrite, storageConnection?.id == connection.id,
              connectivity == .available, connectivityEpoch == networkEpoch else { throw FamilyFailure.changed }

        var state = snapshot.state
        state.pending.removeAll()
        state.counter = max(state.counter, syncState.counter)
        let archive = try await repository.archive(from: state)
        try await repository.safetyCopy(file: fileURL, recovery: false)
        connection.familyCloud?.canWrite = false
        try await repository.write(archive, state: state, connection: connection, to: fileURL)
        storageConnection = connection
        syncState = state
        products = archive.products
        pendingCloudTransfer = false
        storageMessage = nil
        lastStorageSync = Date()
        lastFamilyExchange = (connection.id, Date())
        undoGeneration = UUID()
        deletionUndo.reset()
        notifyPhotoCacheChanged()
        refreshReminders()
    }

    private func performStorageSync() async -> Bool {
        guard !archiveReadBlocked else {
            storageMessage = StorageFailure.unreadableLocalArchive.localizedDescription
            return false
        }
        guard let connection = storageConnection, connection.familyAccessEnded != true, connectivity != .offline else { return false }
        guard !isStorageBusy else {
            if automaticallySync { reconnectRequested = true }
            return false
        }
        if connection.familyCloud != nil && familyRetryDeferred { return false }
        let networkEpoch = connectivityEpoch
        isStorageBusy = true
        cloudExchangeStartedAt = Date()
        defer {
            cloudExchangeStartedAt = nil
            isStorageBusy = false
            recordManagedStorageStatus()
        }
        do {
            let outgoing = syncState.pendingRecords
            let captured = syncState
            let result: CloudExchange
            let managed = usesManagedStorageOnly && connection.isDefaultICloud
            if let location = connection.familyCloud {
                let remote = try await familyCloud.exchange(location: location, outgoing: outgoing)
                guard remote.status.shared else {
                    await markFamilyAccessEnded(connection)
                    return false
                }
                familyCloudStatus = remote.status
                if connection.familySelectionPending == true { try await familyCloud.remember(location: location) }
                result = CloudExchange(
                    incoming: StorageReadResult(state: remote.state, photos: [:], archiveID: location.archiveID),
                    archiveID: location.archiveID, uploadPending: remote.uploadPending)
            } else {
                let url = try await connectionURL(connection)
                if connection.isDefaultICloud, defaultCloud is SystemDefaultCloud { try await CloudDownloads.discover(url) }
                let accessed = try StorageAccess.begin(url, appContainer: connection.isDefaultICloud)
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                result = try await syncEngine.exchange(
                    url: url, connection: connection, captured: captured, outgoing: outgoing, managed: managed)
            }
            await acquireLocalWrite()
            defer { releaseLocalWrite() }
            guard storageConnection?.id == connection.id else { throw FamilyFailure.changed }
            if storageConnection?.familyAccessEnded == true { throw FamilyFailure.accessEnded }
            var merged = syncState
            let editsDuringSync = merged.pendingRecords.filter { captured.records[$0.key]?.revision != $0.revision }
            try merged.merge(Array(result.incoming.state.records.values))
            try merged.reapply(editsDuringSync, writer: writerID)
            // A provider write is not proof of server upload. Keep the outbox if the
            // network changed during this exchange so reconnection replays it safely.
            pendingCloudTransfer = result.uploadPending
            if connectivity != .offline && connectivityEpoch == networkEpoch && !result.uploadPending {
                merged.acknowledge(outgoing)
            } else if connectivity != .offline && connectivityEpoch != networkEpoch {
                reconnectRequested = true
            }
            // An upload still in progress is not a new connectivity event. Leave it
            // to the periodic/foreground retry rather than immediately draining again.
            var updatedConnection = connection
            if connection.familyCloud != nil, let status = familyCloudStatus {
                updatedConnection.family = status.shared ? true : nil
                updatedConnection.familyCloud?.canWrite = status.canWrite
                updatedConnection.familySelectionPending = nil
            }
            if managed { updatedConnection.archiveID = result.archiveID }
            if connection.familyCloud != nil, familyCloudStatus?.canWrite == false, !outgoing.isEmpty {
                try await repository.safetyCopy(file: fileURL, recovery: false)
            }
            let recordsChanged = merged.records != syncState.records
            let stateChanged = recordsChanged || merged.pending != syncState.pending || merged.counter != syncState.counter
            let connectionChanged = updatedConnection != connection
            if stateChanged || connectionChanged {
                let archive = try await repository.archive(from: merged)
                try await repository.write(archive, state: merged, connection: updatedConnection, to: fileURL)
                syncState = merged
                if recordsChanged {
                    products = archive.products
                    refreshReminders()
                }
                if connectionChanged { storageConnection = updatedConnection }
            }
            if connection.familyCloud != nil { lastFamilyExchange = (connection.id, Date()) }
            if !result.incoming.photos.isEmpty { notifyPhotoCacheChanged() }
            storageMessage =
                result.incoming.quarantinedFiles > 0
                ? L10n.text(
                    "Some inventory files are invalid and have been isolated. Available data is preserved, but the list needs review."
                ) : nil
            if connectivity != .offline && connectivityEpoch == networkEpoch && !result.uploadPending { lastStorageSync = Date() }
            if connection.familyCloud != nil, result.uploadPending, familyCloudStatus?.canWrite == false {
                storageMessage = L10n.text("Editing permission is unavailable. Unsent changes are kept on this device and in a local backup.")
            }
            // Edits made during I/O remain pending and are sent on the next scheduled pass.
            return storageMessage == nil && connectivity != .offline && connectivityEpoch == networkEpoch && !result.uploadPending
        } catch {
            if let location = connection.familyCloud, await familyAccessWasLost(error, location: location) {
                await markFamilyAccessEnded(connection)
            } else {
                guard storageConnection?.id == connection.id else { return false }
                let message = connection.familyCloud != nil ? familySyncMessage(error) : nil
                storageMessage = message ?? L10n.format("Sync failed: %@", error.localizedDescription)
            }
            return false
        }
    }

    private func familySyncMessage(_ error: Error, now: Date = Date()) -> String? {
        let response = CloudKitFamilyTransport.syncErrorDetails(error)
        if let seconds = response.retryAfter {
            let retryAt = now.addingTimeInterval(seconds)
            familyRetryAt = max(familyRetryAt ?? retryAt, retryAt)
        }
        if response.quotaExceeded {
            return L10n.text("iCloud storage is full. Free up space to sync. Unsent changes are kept on this device.")
        }
        if response.retryAfter != nil {
            return L10n.text("iCloud is busy. Sync will retry automatically. Unsent changes are kept on this device.")
        }
        return nil
    }

    private func familyAccessWasLost(_ error: Error, location: FamilyCloudLocation) async -> Bool {
        if (error as? FamilyFailure) == .accessEnded { return true }
        if !location.isOwner { return CloudKitFamilyTransport.confirmsAccessEnded(error, location: location) }
        guard CloudKitFamilyTransport.isMissingZone(error) else { return false }
        return (try? await familyCloud.confirmsOwnerZoneMissing(location: location)) == true
    }

    private func markFamilyAccessEnded(_ connection: StorageConnection) async {
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        guard storageConnection?.id == connection.id else { return }
        do {
            if storageConnection?.familyAccessEnded != true {
                try await repository.safetyCopy(file: fileURL, recovery: false)
                var ended = connection
                ended.familyAccessEnded = true
                ended.family = nil
                // Local edits require explicitly choosing the retained local copy.
                ended.familyCloud?.canWrite = false
                try await repository.write(currentArchive(), state: syncState, connection: ended, to: fileURL)
                storageConnection = ended
            }
            familyCloudStatus = nil
            pendingCloudTransfer = false
            debounceSync?.cancel()
            reconnectRequested = false
            storageMessage = FamilyFailure.accessEnded.localizedDescription
        } catch { storageMessage = error.localizedDescription }
    }

    func keepEndedFamilyCopy() async throws {
        guard storageConnection?.familyAccessEnded == true else { throw FamilyFailure.changed }
        // This local recovery must work offline and must not publish a storage
        // switch to other devices or upload cached products to personal iCloud.
        // Retain the account-level locator: another device may have accepted a
        // renewed invitation while this device was offline.
        try await useLocalStorageAsync(announce: false)
    }

    func prepareStorageFolder(
        _ url: URL, expectedArchiveID: UUID? = nil, family: Bool = false, defaultLocation: DefaultCloudLocation? = nil,
        requireExisting: Bool = false, reviewPersonalReplacement: Bool = false,
        familyExitConnection: StorageConnection? = nil
    ) async throws -> StorageMigrationPlan {
        try requireReadableArchive()
        guard !isStorageBusy else { throw StorageFailure.changed }
        isStorageBusy = true
        defer { isStorageBusy = false }
        let accessed = try StorageAccess.begin(url, appContainer: defaultLocation != nil)
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let bookmark = defaultLocation == nil ? try StorageAccess.bookmark(url) : Data()
        let local = currentArchive()
        let original: ProductArchive
        if let familyExitConnection, let source = familyExitConnection.familyCloud {
            let retained = try await refreshedFamilyExitState(source)
            original = try await repository.archive(from: retained)
        } else {
            original = local
        }
        let incoming = try await BlockingIOQueue.provider.run {
            let result = try StorageFolderIO.read(url)
            guard expectedArchiveID == nil || result.archiveID == expectedArchiveID else { throw StorageFailure.wrongArchive }
            guard !requireExisting || result.archiveID != nil else { throw StorageFailure.incompleteArchive }
            guard !family || result.archiveID == nil || result.family == true else { throw StorageFailure.personalArchive }
            try StorageFolderIO.cachePhotos(result.photos)
            return result
        }
        let originalDigest: String
        if let familyExitConnection {
            // The retained preview and the local store can enumerate packages in different orders.
            originalDigest = try await repository.familyReviewDigest(original.products)
            let localDigest = try await repository.familyReviewDigest(local.products)
            let currentDigest = try await repository.familyReviewDigest(products)
            guard storageConnection == familyExitConnection, localDigest == currentDigest else { throw StorageFailure.changed }
        } else {
            originalDigest = try await repository.digest(original)
            guard originalDigest == StoragePaths.hash(try StorageState.encode(currentArchive())) else { throw StorageFailure.changed }
        }
        try Task.checkCancellation()
        let remoteArchive = try incoming.state.archive()
        let candidate = try StorageState.migration(current: original, destination: incoming.state, writer: writerID)
        return StorageMigrationPlan(
            url: url, bookmark: bookmark, destinationArchiveID: incoming.archiveID, current: original, originalDigest: originalDigest,
            state: candidate,
            currentCount: original.products.count, destinationCount: remoteArchive.products.count,
            mergedCount: try candidate.archive().products.count, differences: try ArchiveDifferences(current: original, destination: remoteArchive),
            possibleDuplicateCount: StorageState.possibleDuplicates(current: original, destination: remoteArchive),
            family: family || incoming.family == true, defaultICloud: defaultLocation != nil, cloudAccount: defaultLocation?.account,
            cloudRelativePath: defaultLocation?.relativePath,
            familyExitConnectionID: familyExitConnection?.id,
            familyExitSource: familyExitConnection?.familyCloud,
            reviewedPersonalCloudDigest: reviewPersonalReplacement && incoming.quarantinedFiles == 0
                ? StoragePaths.hash(try StorageState.encode(incoming.state.records)) : nil)
    }

    func activateStorageFolder(_ plan: StorageMigrationPlan, strategy: StorageMigrationStrategy = .merge, announce: Bool = true)
        async throws
    {
        if plan.familyExitConnectionID != nil {
            try await confirmFamilyExitToPersonalCloud(plan, strategy: strategy, announce: announce)
            return
        }
        if plan.previousCloudConnection != nil {
            guard strategy == .merge || strategy == .replaceCloud else { throw StorageFailure.changed }
            try await activatePreviousCloudStorage(plan, strategy: strategy)
            return
        }
        await acquireLocalWrite()
        var ownsWrite = true
        defer { if ownsWrite { releaseLocalWrite() } }
        try requireReadableArchive()
        let currentDigest = plan.familyExitSource == nil
            ? StoragePaths.hash(try StorageState.encode(currentArchive()))
            : try await repository.familyReviewDigest(products)
        guard !isStorageBusy, plan.originalDigest == currentDigest else { throw StorageFailure.changed }
        isStorageBusy = true
        defer { isStorageBusy = false }
        if plan.defaultICloud {
            guard let location = try await ownedCloudLocation(relativePath: plan.cloudRelativePath), location.account == plan.cloudAccount,
                location.url == plan.url
            else { throw StorageFailure.cloudAccountChanged }
        }
        let exitSource = plan.familyExitSource ?? (storageConnection?.familyAccessEnded == true ? storageConnection?.familyCloud : nil)
        let accessed = try StorageAccess.begin(plan.url, appContainer: plan.defaultICloud)
        defer { if accessed { plan.url.stopAccessingSecurityScopedResource() } }
        try await repository.safetyCopy(file: fileURL, recovery: archiveReadBlocked)
        // Re-read just before publishing: another device may have edited the destination.
        let reader = folderStatusReader
        let directory = backupDirectory
        let localCounter = syncState.counter
        let replacing = strategy == .replaceCloud
        if replacing {
            guard plan.canReplaceCloud, connectivity == .available,
                  storageConnection == nil || storageConnection?.familyAccessEnded == true else { throw StorageFailure.changed }
        }
        let outcome = try await BlockingIOQueue.provider.run {
            let latest = try StorageFolderIO.read(plan.url)
            guard plan.destinationArchiveID == nil || latest.archiveID == plan.destinationArchiveID else { throw StorageFailure.changed }
            if plan.familyExitSource != nil {
                guard latest.archiveID == plan.destinationArchiveID, latest.family != true, latest.quarantinedFiles == 0,
                      plan.reviewedPersonalCloudDigest == StoragePaths.hash(try StorageState.encode(latest.state.records))
                else { throw StorageFailure.changed }
            }
            try StorageFolderIO.cachePhotos(latest.photos)
            if replacing {
                guard latest.family != true, latest.quarantinedFiles == 0,
                      plan.reviewedPersonalCloudDigest == StoragePaths.hash(try StorageState.encode(latest.state.records)),
                      let archiveID = latest.archiveID else { throw StorageFailure.changed }
                let outgoing = try StorageState.replacingCloud(
                    current: plan.current, localCounter: localCounter, destination: latest.state, writer: UUID())
                let result = try Self.replacePersonalDriveArchive(
                    outgoing, destination: latest.state, url: plan.url, archiveID: archiveID,
                    backupDirectory: directory, readStatus: reader)
                return (outgoing, archiveID, result.pending, result.state)
            }
            let state =
                strategy == .merge
                ? try StorageState.migration(current: plan.current, destination: latest.state, writer: UUID())
                : latest.state
            let archiveID = try StorageFolderIO.publish(
                state, records: state.pendingRecords, to: plan.url,
                verifyWrite: true, expectedArchiveID: latest.archiveID, family: plan.family)
            return (state, archiveID, false, state)
        }
        if replacing { try verifyCloudReplacement(outcome.3, expected: plan.current) }
        var connection = StorageConnection(
            id: UUID(), folderName: plan.url.lastPathComponent, archiveID: outcome.1, family: plan.family ? true : nil,
            defaultICloud: plan.defaultICloud ? true : nil, cloudAccount: plan.cloudAccount, cloudRelativePath: plan.cloudRelativePath,
            storageConfigurationID: usesManagedStorageOnly ? storageConfiguration.locationID : nil)
        if announce && connection.isDefaultICloud && !connection.isFamily {
            connection.pendingFamilyExitSource = exitSource
        }
        if !plan.defaultICloud { try grantVault.save(plan.bookmark, id: connection.id) }
        var committed = outcome.0
        if replacing { try committed.merge(Array(outcome.3.records.values)) }
        if !outcome.2 { committed.pending.removeAll() }
        let archive = try await repository.archive(from: committed)
        do { try await repository.write(archive, state: committed, connection: connection, to: fileURL) } catch {
            grantVault.remove(connection.id)
            throw error
        }
        if let old = storageConnection { grantVault.remove(old.id) }
        if let recovered = plan.recoveredGrantID, recovered != connection.id { grantVault.remove(recovered) }
        recoveredStorageAccess = plan.recoveredGrantID != nil || plan.reconnectingPreviousArchive
        recoveryFolderHint = nil
        syncState = committed
        // Merging or automatically connecting the same inventory must preserve undo.
        // Replacing the inventory deliberately invalidates its previous actions.
        if strategy == .replaceLocal {
            undoGeneration = UUID()
            deletionUndo.reset()
        }
        products = archive.products
        if plan.defaultICloud { managedCloudUnavailable = false }
        storageConnection = connection
        familyCloudStatus = nil
        pendingCloudTransfer = outcome.2
        notifyPhotoCacheChanged()
        storageMessage = nil
        lastStorageSync = outcome.2 ? nil : Date()
        refreshReminders()
        recordStorageChoice(.cloud)
        if outcome.2 { scheduleStorageSync() }
        ownsWrite = false
        releaseLocalWrite()
        await refreshCloudFolderStatus()
        recordManagedStorageStatus()
        if announce { onStorageSelectionChanged?(connection) }
    }

    func useLatestCloudArchiveLocally() async throws {
        try requireReadableArchive()
        guard !familyBlocksLocalStorage else { throw FamilyFailure.requiresFamilyExit }
        guard !isStorageBusy, !preparingLocalCopy, let original = storageConnection else { throw StorageFailure.changed }
        guard original.familyAccessEnded != true else { throw FamilyFailure.accessEnded }
        guard connectivity == .available else { throw StorageFailure.localSyncIncomplete }
        preparingLocalCopy = true
        defer {
            preparingLocalCopy = false
            drainConnectivityRetry()
        }
        // Keep the pre-sync copy as well as the final synchronized copy. A failed
        // exchange may still have safely merged some incoming records locally.
        try await repository.safetyCopy(file: fileURL, recovery: false)
        guard storageConnection?.id == original.id else { throw StorageFailure.changed }
        guard await performStorageSync() else { throw StorageFailure.localSyncIncomplete }
        try Task.checkCancellation()
        try await disconnectToLocalStorage(announce: true, expectedConnectionID: original.id)
    }

    func useLocalStorageAsync(announce: Bool = true) async throws {
        try await disconnectToLocalStorage(announce: announce, expectedConnectionID: nil)
    }

    private func disconnectToLocalStorage(announce: Bool, expectedConnectionID: UUID?, rememberPrevious: Bool = true) async throws {
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        try requireReadableArchive()
        guard !isStorageBusy, !preparingLocalCopy || expectedConnectionID != nil,
              expectedConnectionID == nil || storageConnection?.id == expectedConnectionID else { throw StorageFailure.changed }
        guard !familyBlocksLocalStorage else { throw FamilyFailure.requiresFamilyExit }
        try await repository.safetyCopy(file: fileURL, recovery: false)
        try await rememberCloudConnectionForLocalMode(rememberPrevious: rememberPrevious)
        try await repository.write(currentArchive(), state: syncState, connection: nil, to: fileURL)
        let old = storageConnection
        storageConnection = nil
        debounceSync?.cancel()
        if let old { grantVault.remove(old.id) }
        storageMessage = nil
        lastStorageSync = nil
        cloudFolderStatus = CloudFolderStatus()
        recordStorageChoice(.local)
        recordManagedStorageStatus()
        familyCloudStatus = nil
        if announce { onStorageSelectionChanged?(nil) }
    }

    private var previousCloudConnectionURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("previous-cloud-connection.json")
    }

    private func rememberCloudConnectionForLocalMode(rememberPrevious: Bool) async throws {
        let file = previousCloudConnectionURL
        // Revoked shares and external folder grants require explicit recovery;
        // never silently reconnect them through the managed Cloud switch.
        let previous = storageConnection.flatMap { connection in
            rememberPrevious && connection.familyAccessEnded != true && (connection.isDefaultICloud || connection.familyCloud != nil)
                ? connection : nil
        }
        try await BlockingIOQueue.provider.run {
            if let previous {
                let data = try StorageState.encode(previous)
                #if os(iOS)
                try data.write(to: file, options: [.atomic, .completeFileProtection])
                #else
                try data.write(to: file, options: .atomic)
                #endif
            } else if FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.removeItem(at: file)
            }
        }
    }

    /// Read the remembered backend without selecting it or uploading local edits.
    /// Preview the CRDT merge, including tombstones, rather than rebuilding live products.
    func preparePreviousCloudStorage() async throws -> StorageMigrationPlan? {
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        try requireReadableArchive()
        guard storageConnection == nil, !isStorageBusy, !preparingLocalCopy else { throw StorageFailure.changed }
        isStorageBusy = true
        defer { isStorageBusy = false }
        let file = previousCloudConnectionURL
        let previous = try await BlockingIOQueue.provider.run { () throws -> StorageConnection? in
            guard FileManager.default.fileExists(atPath: file.path) else { return nil }
            let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? 0) <= 100_000 else {
                throw StorageFailure.invalidArchive
            }
            return try JSONDecoder().decode(StorageConnection.self, from: Data(contentsOf: file))
        }
        guard let connection = previous else { return nil }
        let incoming: (state: StorageState, status: FamilyCloudStatus?, url: URL)
        do { incoming = try await readPreviousCloud(connection) }
        catch FamilyFailure.accessEnded where connection.familyCloud?.isOwner == true { return nil }
        let original = currentArchive()
        var merged = syncState
        try merged.merge(Array(incoming.state.records.values))
        let remote = try incoming.state.archive()
        return StorageMigrationPlan(
            url: incoming.url, bookmark: Data(), destinationArchiveID: connection.archiveID,
            current: original, originalDigest: try await repository.digest(original), state: merged,
            currentCount: original.products.count, destinationCount: remote.products.count,
            mergedCount: try merged.archive().products.count, differences: try ArchiveDifferences(current: original, destination: remote),
            possibleDuplicateCount: StorageState.possibleDuplicates(current: original, destination: remote),
            family: incoming.status?.shared == true, previousCloudConnection: connection,
            previousCloudDigest: StoragePaths.hash(try StorageState.encode(incoming.state.records)),
            originalStateDigest: StoragePaths.hash(try StorageState.encode(syncState)))
    }

    private func readPreviousCloud(_ connection: StorageConnection) async throws
        -> (state: StorageState, status: FamilyCloudStatus?, url: URL) {
        guard connection.familyAccessEnded != true,
              connection.storageConfigurationID == nil || connection.storageConfigurationID == storageConfiguration.locationID
        else { throw StorageFailure.changed }
        if let location = connection.familyCloud {
            try location.validate()
            let snapshot = try await familyCloud.preview(location: location)
            guard snapshot.status.shared else { throw FamilyFailure.accessEnded }
            guard !snapshot.uploadPending else { throw StorageFailure.cloudTransfer }
            return (snapshot.state, snapshot.status, URL(fileURLWithPath: connection.folderName))
        }
        guard connection.isDefaultICloud else { throw StorageFailure.changed }
        let url = try await connectionURL(connection) // Verify the original Apple account.
        if defaultCloud is SystemDefaultCloud { try await CloudDownloads.discover(url) }
        let incoming = try await BlockingIOQueue.provider.run {
            let result = try StorageFolderIO.read(url)
            guard result.archiveID == connection.archiveID else { throw StorageFailure.wrongArchive }
            try StorageFolderIO.cachePhotos(result.photos)
            return result.state
        }
        return (incoming, nil, url)
    }

    /// Confirmation resumes the exact backend and revisions reviewed by the user.
    /// A changed destination requires a fresh review; no local edits are uploaded first.
    private func activatePreviousCloudStorage(_ plan: StorageMigrationPlan, strategy: StorageMigrationStrategy) async throws {
        await acquireLocalWrite()
        var ownsWrite = true
        defer { if ownsWrite { releaseLocalWrite() } }
        try requireReadableArchive()
        guard var connection = plan.previousCloudConnection, storageConnection == nil,
              storageStartChoice == .local, !isStorageBusy, !preparingLocalCopy,
              plan.originalDigest == (try await repository.digest(currentArchive())),
              plan.originalStateDigest == StoragePaths.hash(try StorageState.encode(syncState))
        else { throw StorageFailure.changed }
        isStorageBusy = true
        var ownsBusy = true
        defer { if ownsBusy { isStorageBusy = false } }
        let latest = try await readPreviousCloud(connection)
        guard plan.previousCloudDigest == StoragePaths.hash(try StorageState.encode(latest.state.records)),
              plan.family == (latest.status?.shared == true) else {
            throw StorageFailure.changed
        }
        if let status = latest.status {
            guard status.canWrite || syncState.pendingRecords.isEmpty else { throw FamilyFailure.readOnly }
            connection.family = status.shared ? true : nil
            connection.familyCloud?.canWrite = status.canWrite
        }
        var state: StorageState
        var transferPending = false
        try await repository.safetyCopy(file: fileURL, recovery: false)
        if strategy == .replaceCloud {
            guard plan.canReplaceCloud, connectivity == .available else { throw StorageFailure.changed }
            state = try StorageState.replacingCloud(current: plan.current, localCounter: syncState.counter,
                                                   destination: latest.state, writer: writerID)
            if let location = connection.familyCloud {
                guard location.isOwner, latest.status?.shared == false, latest.status?.canWrite == true else {
                    throw StorageFailure.stillShared
                }
                let remoteArchive = try await repository.archive(from: latest.state)
                let directory = backupDirectory
                _ = try await BlockingIOQueue.provider.run {
                    try BackupFiles.save(PortableBackup.make(archive: remoteArchive, window: nil).encoded(), directory: directory)
                }
                let result = try await familyCloud.exchange(location: location, outgoing: state.pendingRecords)
                guard !result.status.shared, result.status.canWrite, !result.uploadPending else { throw StorageFailure.changed }
                try verifyCloudReplacement(result.state, expected: plan.current)
                state = result.state
                state.pending.removeAll()
            } else {
                let reader = folderStatusReader
                let outgoing = state
                let destinationArchiveID = connection.archiveID
                let directory = backupDirectory
                let result = try await BlockingIOQueue.provider.run {
                    try Self.replacePersonalDriveArchive(
                        outgoing, destination: latest.state, url: latest.url, archiveID: destinationArchiveID,
                        backupDirectory: directory, readStatus: reader)
                }
                try verifyCloudReplacement(result.state, expected: plan.current)
                try state.merge(Array(result.state.records.values))
                transferPending = result.pending
                if !transferPending { state.pending.removeAll() }
            }
        } else {
            state = syncState
            try state.merge(Array(latest.state.records.values))
        }
        let archive = try await repository.archive(from: state)
        try await repository.write(archive, state: state, connection: connection, to: fileURL)
        syncState = state
        products = archive.products
        storageConnection = connection
        familyCloudStatus = latest.status
        pendingCloudMigration = nil
        pendingCloudTransfer = transferPending
        awaitingSharedArchive = false
        storageMessage = nil
        lastStorageSync = nil
        recordStorageChoice(.cloud)
        notifyPhotoCacheChanged()
        refreshReminders()
        ownsWrite = false
        releaseLocalWrite()
        ownsBusy = false
        isStorageBusy = false
        await syncStorage()
        onStorageSelectionChanged?(storageConnection)
    }

    private nonisolated static func replacePersonalDriveArchive(
        _ outgoing: StorageState, destination: StorageState, url: URL, archiveID: UUID, backupDirectory: URL,
        readStatus: (URL) throws -> CloudFolderStatus
    ) throws -> (state: StorageState, pending: Bool) {
        let status = try readStatus(url)
        guard !status.shared, status.owner, !status.readOnly else { throw StorageFailure.stillShared }
        guard !status.isICloud || status.known else { throw StorageFailure.sharingUnknown }
        let remote = try destination.archive()
        _ = try BackupFiles.save(PortableBackup.make(archive: remote, window: nil).encoded(), directory: backupDirectory)
        let latest = try StorageFolderIO.read(url)
        guard latest.archiveID == archiveID, latest.family != true, latest.quarantinedFiles == 0,
              latest.state.records == destination.records else {
            throw StorageFailure.changed
        }
        _ = try StorageFolderIO.publish(outgoing, records: outgoing.pendingRecords, to: url,
                                       verifyWrite: true, expectedArchiveID: archiveID)
        return (try StorageFolderIO.read(url).state, try StorageFolderIO.hasPendingUploads(url))
    }

    private func verifyCloudReplacement(_ state: StorageState, expected: ProductArchive) throws {
        let actual: Data = try StorageState.encode(state.archive().products.sorted { $0.id.uuidString < $1.id.uuidString })
        let desired: Data = try StorageState.encode(expected.products.sorted { $0.id.uuidString < $1.id.uuidString })
        guard actual == desired else { throw StorageFailure.changed }
    }

    func refreshReminders() { ReminderScheduler.refresh(products) }
}

/// Uses the bundle language chosen by iOS from the user's preferred languages.
/// English is the development language and fallback for unsupported preferences.
/// Keys are English source text or English semantic identifiers. Keep references
/// and Localizable.xcstrings aligned; localized display values are independent.
/// Locale.current handles regional formats. Persisted category IDs are not keys.
enum L10n {
    static func text(_ key: String) -> String {
        NSLocalizedString(key, comment: "")
    }

    static func format(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: text(key), locale: Locale.current, arguments: arguments)
    }

    static func count(_ key: String, _ count: Int) -> String {
        String.localizedStringWithFormat(text(key), count)
    }
}

extension ProductStore {
    private func recordStorageChoice(_ choice: StorageStartChoice) {
        do {
            let directory = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try StorageState.encode(choice)
            #if os(iOS)
                try data.write(to: directory.appendingPathComponent("storage-choice.json"), options: [.atomic, .completeFileProtection])
            #else
                try data.write(to: directory.appendingPathComponent("storage-choice.json"), options: .atomic)
            #endif
            storageStartChoice = choice
            // A later explicit cloud selection supersedes any detached locator.
            // The next local transition records the then-current connection.
            if choice == .cloud { try? FileManager.default.removeItem(at: previousCloudConnectionURL) }
        } catch { storageMessage = error.localizedDescription }
    }

    private func cloudLocation() async throws -> DefaultCloudLocation? {
        let provider = defaultCloud
        return try await BlockingIOQueue.provider.run { try provider.location() }
    }

    func prepareDefaultCloud(reviewPersonalReplacement: Bool = false) async throws -> StorageMigrationPlan {
        try requireReadableArchive()
        if let storageConfigurationError { throw storageConfigurationError }
        guard let location = try await cloudLocation() else { throw StorageFailure.cloudUnavailable }
        if defaultCloud is SystemDefaultCloud { try await CloudDownloads.discover(location.url) }
        let explicitlyLocal = storageConnection == nil && storageStartChoice == .local
        return try await prepareStorageFolder(
            location.url, defaultLocation: location, reviewPersonalReplacement: reviewPersonalReplacement || explicitlyLocal)
    }

    /// Only a fresh installation opts in automatically. A deliberate local choice remains local.
    func bootstrapDefaultCloud() async {
        guard !archiveReadBlocked else { return }
        guard automaticallySync, !awaitingSharedArchive, !bootstrappingCloud, storageConnection == nil, storageStartChoice == .automatic,
            !isStorageBusy,
            pendingCloudMigration == nil, errorMessage == nil
        else { return }
        bootstrappingCloud = true
        cloudExchangeStartedAt = Date()
        defer { cloudExchangeStartedAt = nil }
        checkingManagedCloud = usesManagedStorageOnly
        defer {
            checkingManagedCloud = false
            recordManagedStorageStatus()
        }
        if !FileManager.default.fileExists(atPath: fileURL.deletingLastPathComponent().appendingPathComponent("storage-choice.json").path) {
            recordStorageChoice(.automatic)
        }
        defer { bootstrappingCloud = false }
        guard connectivity != .offline else { return }
        do {
            if usesManagedStorageOnly, defaultCloud is SystemDefaultCloud {
                if try await restorePreferredFamilyIfNeeded() { return }
            }
            let plan = try await prepareDefaultCloud()
            guard !awaitingSharedArchive, storageStartChoice == .automatic else { return }
            managedCloudUnavailable = false
            if !usesManagedStorageOnly && plan.family && plan.currentCount > 0 {
                pendingCloudMigration = plan
                return
            }
            try await activateStorageFolder(plan, strategy: .merge, announce: false)
        } catch {
            managedCloudUnavailable = (error as? StorageFailure) == .cloudUnavailable
            storageMessage = error.localizedDescription
            // Keep automatic as the desired first-install choice; retry when iCloud becomes available.
        }
    }

    private func connectionURL(_ connection: StorageConnection) async throws -> URL {
        guard connection.familyCloud == nil else { throw FamilyFailure.unavailable }
        if connection.isDefaultICloud {
            guard let location = try await ownedCloudLocation(relativePath: connection.cloudRelativePath) else {
                throw StorageFailure.cloudUnavailable
            }
            guard location.account == connection.cloudAccount else { throw StorageFailure.cloudAccountChanged }
            return location.url
        }
        return try grantVault.resolve(connection.id)
    }

    private func ownedCloudLocation(relativePath: [String]?) async throws -> DefaultCloudLocation? {
        guard StorageFolderIO.validCloudPath(relativePath) else { throw StorageFailure.invalidArchive }
        guard let base = try await cloudLocation() else { return nil }
        guard let relativePath else { return base }
        let root = base.url.deletingLastPathComponent()
        let url = relativePath.reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }
        return DefaultCloudLocation(url: url, account: base.account, relativePath: relativePath)
    }

    /// Resolve the announced UUID inside this app's iCloud container; never create a
    /// substitute archive or trust a path as proof of archive identity.
    func prepareSharedCloudChoice(_ choice: SharedStorageChoice) async throws -> StorageMigrationPlan {
        try choice.validate()
        if usesManagedStorageOnly { return try await prepareDefaultCloud() }
        guard choice.mode == .folder, let archiveID = choice.archiveID else { throw StorageFailure.wrongArchive }
        guard connectivity != .offline else { throw StorageFailure.cloudUnavailable }
        guard !isStorageBusy else { throw StorageFailure.changed }
        if let current = storageConnection, current.archiveID == archiveID, !current.isDefaultICloud {
            let url = try await connectionURL(current)
            return try await prepareStorageFolder(url, expectedArchiveID: archiveID, requireExisting: true)
        }
        if choice.defaultICloud != true {
            do {
                if let recovered = try await recoverPreviousFolderGrant(archiveID: archiveID) { return recovered }
            } catch is CancellationError { throw CancellationError() } catch { previousGrantRecoveryState = "grant-unavailable" }
        }
        guard let base = try await ownedCloudLocation(relativePath: choice.cloudRelativePath) else { throw StorageFailure.cloudUnavailable }
        guard let standard = try await cloudLocation(), standard.account == base.account else { throw StorageFailure.cloudAccountChanged }
        let documents = standard.url.deletingLastPathComponent()
        if defaultCloud is SystemDefaultCloud { try await CloudDownloads.discover(documents) }
        let directID = try await BlockingIOQueue.provider.run { try StorageFolderIO.archiveIdentifier(in: base.url) }
        let target: DefaultCloudLocation
        if directID == archiveID {
            target = base
        } else {
            let path = try await BlockingIOQueue.provider.run { try StorageFolderIO.locateArchive(archiveID, in: documents) }
            guard let path else {
                if choice.defaultICloud == true { throw StorageFailure.incompleteArchive }
                throw StorageFailure.externalAuthorizationRequired
            }
            guard let found = try await ownedCloudLocation(relativePath: path) else { throw StorageFailure.cloudUnavailable }
            target = found
        }
        return try await prepareStorageFolder(target.url, expectedArchiveID: archiveID, defaultLocation: target, requireExisting: true)
    }

    /// A reinstall may leave the app's own grant records available on this device.
    /// Recover only a previously authorized folder whose manifest matches the announced UUID.
    private func recoverPreviousFolderGrant(archiveID: UUID) async throws -> StorageMigrationPlan? {
        let ids = try grantVault.recoverableIDs()
        previousGrantRecoveryState = ids.isEmpty ? "no-previous-grants" : "previous-grants-found"
        guard ids.count <= 128 else { throw StorageFailure.tooLarge }
        for id in ids {
            try Task.checkCancellation()
            guard let url = try? grantVault.resolveForRecovery(id) else {
                previousGrantRecoveryState = "grant-cannot-resolve"
                continue
            }
            do {
                let accessed = try StorageAccess.begin(url)
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let candidateID = try await BlockingIOQueue.provider.run { try StorageFolderIO.archiveIdentifier(in: url) }
                guard candidateID == archiveID else { continue }
                var plan = try await prepareStorageFolder(url, expectedArchiveID: archiveID, requireExisting: true)
                plan.recoveredGrantID = id
                previousGrantRecoveryState = "matched-original-archive"
                return plan
            } catch is CancellationError { throw CancellationError() } catch {
                // This URL is only a picker hint; iOS must authorize access again if needed.
                if recoveryFolderHint == nil { recoveryFolderHint = url }
                previousGrantRecoveryState = "folder-needs-verification"
                continue
            }
        }
        return nil
    }

    private func followFamilyExitIfNeeded(_ connection: StorageConnection, location: FamilyCloudLocation) async {
        guard connectivity == .available, !isStorageBusy, !resolvingFamilyExit,
              reviewedFamilyExitArchiveID != location.archiveID else { return }
        resolvingFamilyExit = true
        defer { resolvingFamilyExit = false }
        do {
            guard let destination = try await familyCloud.driveAfterFamilyExit(location: location),
                  storageConnection == connection else { return }
            let plan = try await prepareDefaultCloud(reviewPersonalReplacement: true)
            guard storageConnection == connection, plan.destinationArchiveID == destination, !plan.family else {
                throw StorageFailure.changed
            }
            if syncState.pending.isEmpty {
                try await activateStorageFolder(plan, strategy: .replaceLocal, announce: false)
            } else {
                reviewedFamilyExitArchiveID = location.archiveID
                pendingCloudMigration = plan
            }
        } catch {
            if storageConnection == connection { storageMessage = familySyncMessage(error) ?? error.localizedDescription }
        }
    }

    private func publishFamilyExitIfNeeded(_ connection: StorageConnection) async {
        guard let source = connection.pendingFamilyExitSource, connectivity == .available,
              !isStorageBusy, !resolvingFamilyExit, !pendingCloudTransfer else { return }
        resolvingFamilyExit = true
        defer { resolvingFamilyExit = false }
        do {
            try await familyCloud.recordDriveAfterFamilyExit(location: source, archiveID: connection.archiveID)
            guard var current = storageConnection, current.id == connection.id else { return }
            current.pendingFamilyExitSource = nil
            try await persistConnection(current)
        } catch {
            if storageConnection?.id == connection.id { storageMessage = familySyncMessage(error) ?? error.localizedDescription }
        }
    }

    func refreshCloudFolderStatus(force: Bool = true) async {
        if let connection = storageConnection, let location = connection.familyCloud {
            guard !familyRetryDeferred else { return }
            if connection.familyAccessEnded == true {
                if !force { await followFamilyExitIfNeeded(connection, location: location) }
                return
            }
            if !force, isStorageBusy || (lastFamilyExchange.map {
                $0.connectionID == connection.id && Date().timeIntervalSince($0.date) < 30
            } ?? false) { return }
            do {
                let status = try await familyCloud.status(location: location)
                if !status.shared {
                    await markFamilyAccessEnded(connection)
                    return
                }
                if var current = storageConnection, current.id == connection.id, current.familyAccessEnded != true {
                    familyCloudStatus = status
                    current.familyCloud?.canWrite = status.canWrite
                    current.family = status.shared ? true : nil
                    if current != storageConnection, !isStorageBusy { try await persistConnection(current) }
                }
            } catch {
                if await familyAccessWasLost(error, location: location) {
                    await markFamilyAccessEnded(connection)
                } else if storageConnection?.id == connection.id {
                    storageMessage = familySyncMessage(error) ?? error.localizedDescription
                }
            }
            return
        }
        guard let connection = storageConnection else {
            cloudFolderStatus = CloudFolderStatus()
            return
        }
        if connection.pendingFamilyExitSource != nil { await publishFamilyExitIfNeeded(connection) }
        do {
            let url = try await connectionURL(connection)
            let accessed = try StorageAccess.begin(url, appContainer: connection.isDefaultICloud)
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let reader = folderStatusReader
            let status = try await BlockingIOQueue.provider.run { try reader(url) }
            if storageConnection?.id == connection.id {
                var verified = status
                verified.isICloud = status.isICloud || connection.isDefaultICloud
                cloudFolderStatus = verified
                if !isStorageBusy && verified.known && verified.isICloud {
                    if verified.shared && connection.familyWasShared != true {
                        var updated = connection
                        updated.family = true
                        updated.familyWasShared = true
                        try await persistConnection(updated)
                    } else if !verified.shared && connection.familyWasShared == true {
                        try await disableCurrentFamily()
                    }
                }
                if !isStorageBusy && verified.isICloud { try await recognizeOwnedCloudFolder(url) }
            }
        } catch {
            cloudFolderStatus = CloudFolderStatus()
            storageMessage = error.localizedDescription
        }
    }

    /// Upgrade only access metadata for a folder already inside our entitled container.
    /// The folder, archive UUID, data and sharing permissions stay in place.
    private func recognizeOwnedCloudFolder(_ url: URL) async throws {
        guard let current = storageConnection, !current.isDefaultICloud, !isStorageBusy,
            let base = try await cloudLocation()
        else { return }
        let documents = base.url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let selected = url.resolvingSymlinksInPath().standardizedFileURL
        let path: [String]
        if selected == documents {
            path = []
        } else {
            let prefix = documents.path + "/"
            guard selected.path.hasPrefix(prefix) else { return }
            path = String(selected.path.dropFirst(prefix.count)).split(separator: "/").map(String.init)
        }
        guard StorageFolderIO.validCloudPath(path) else { return }
        let id = try await BlockingIOQueue.provider.run { try StorageFolderIO.archiveIdentifier(in: url) }
        guard id == current.archiveID else { throw StorageFailure.wrongArchive }
        guard !isStorageBusy, let latest = storageConnection, latest.id == current.id else { return }
        var updated = latest
        updated.defaultICloud = true
        updated.cloudAccount = base.account
        updated.cloudRelativePath = path
        try await persistConnection(updated)
        grantVault.remove(latest.id)
    }

    /// Holds the selected folder's grant until the system sharing UI closes.
    func familySharingFolder() async throws -> URL {
        guard let connection = storageConnection else { throw StorageFailure.cloudUnavailable }
        let url = try await connectionURL(connection)
        let accessed = try StorageAccess.begin(url, appContainer: connection.isDefaultICloud)
        do {
            let reader = folderStatusReader
            let status = try await BlockingIOQueue.provider.run { try reader(url) }
            guard status.isICloud || connection.isDefaultICloud, !status.readOnly else { throw StorageFailure.permission }
            try Task.checkCancellation()
            return url
        } catch {
            if accessed { url.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    func enableCurrentFamily() async throws {
        guard !isStorageBusy, let connection = storageConnection else { throw StorageFailure.changed }
        let url = try await familySharingFolder()
        defer { url.stopAccessingSecurityScopedResource() }
        isStorageBusy = true
        defer { isStorageBusy = false }
        try await repository.safetyCopy(file: fileURL, recovery: archiveReadBlocked)
        try await BlockingIOQueue.provider.run { try StorageFolderIO.enableFamily(in: url, expectedArchiveID: connection.archiveID) }
        guard storageConnection?.id == connection.id else { throw StorageFailure.changed }
        var updated = connection
        updated.family = true
        try await persistConnection(updated)
        onStorageSelectionChanged?(updated)
        await refreshCloudFolderStatus()
    }

    /// Clear the local intent only after iCloud confirms the folder is not shared.
    /// This method never claims to revoke permissions: that operation belongs to Apple's UI.
    func disableCurrentFamily() async throws {
        guard !isStorageBusy, let connection = storageConnection else { throw StorageFailure.changed }
        isStorageBusy = true
        defer { isStorageBusy = false }
        let url = try await familySharingFolder()
        defer { url.stopAccessingSecurityScopedResource() }
        let reader = folderStatusReader
        let status = try await BlockingIOQueue.provider.run { try reader(url) }
        guard status.known else { throw StorageFailure.sharingUnknown }
        guard !status.shared else { throw StorageFailure.stillShared }
        guard storageConnection?.id == connection.id else { throw StorageFailure.changed }
        try await BlockingIOQueue.provider.run {
            try StorageFolderIO.setFamily(false, in: url, expectedArchiveID: connection.archiveID)
        }
        var updated = connection
        updated.family = nil
        updated.familyWasShared = nil
        try await persistConnection(updated)
        cloudFolderStatus = status
        cloudFolderStatus.isICloud = status.isICloud || connection.isDefaultICloud
        onStorageSelectionChanged?(updated)
    }

}

extension ProductStore {
    var cloudStorageRequested: Bool { storageConnection != nil || storageStartChoice != .local || awaitingSharedArchive }
    func cloudSyncNotice(at now: Date = Date()) -> CloudSyncNotice? {
        CloudSyncNotice.evaluate(
            requested: cloudStorageRequested, offline: connectivity == .offline,
            unavailable: managedCloudUnavailable && storageConnection == nil, hasError: storageMessage != nil,
            pending: storageConnection == nil ? 0 : max(pendingStorageChanges, pendingCloudTransfer ? 1 : 0), lastSuccess: lastStorageSync,
            exchangeStarted: cloudExchangeStartedAt, now: now)
    }
    var cloudNoticeDeadline: Date? {
        guard cloudStorageRequested, connectivity != .offline, storageMessage == nil, !managedCloudUnavailable else { return nil }
        if let started = cloudExchangeStartedAt { return started.addingTimeInterval(15) }
        guard pendingStorageChanges == 0 && !pendingCloudTransfer else { return nil }
        return lastStorageSync?.addingTimeInterval(120)
    }
    var canRefreshCloud: Bool { storageConnection?.familyAccessEnded != true && cloudStorageRequested && connectivity != .offline && !isStorageBusy && cloudExchangeStartedAt == nil }
    func refreshCloudFromInventory() async {
        guard canRefreshCloud else { return }
        if storageConnection == nil { await bootstrapDefaultCloud() } else { await syncStorage() }
    }
    var hasCloudArchive: Bool { storageConnection != nil || (storageStartChoice == .automatic && !managedCloudUnavailable) }
    var waitsForManagedCloud: Bool {
        usesManagedStorageOnly && storageConnection == nil && storageStartChoice == .automatic && !managedCloudUnavailable
            && connectivity != .offline
    }
    var storageStatusKey: String {
        guard hasCloudArchive else { return "Local only" }
        if connectivity == .offline { return "Offline · changes saved on this device" }
        if awaitingSharedArchive || waitsForManagedCloud { return "Connecting to the iCloud archive…" }
        if isStorageBusy { return storageConnection?.familyCloud != nil ? "Synchronizing family archive…" : "Exchanging changes with the folder…" }
        if storageMessage != nil { return "Sync needs attention" }
        if pendingStorageChanges > 0 || pendingCloudTransfer { return "Changes waiting to be transferred" }
        if lastStorageSync != nil { return "Inventory updated" }
        return connectivity == .checking ? "Checking connection…" : "Waiting for the first exchange"
    }
    var showsOfflineBanner: Bool { hasCloudArchive && connectivity == .offline }

    func startConnectivityMonitoring() {
        guard automaticallySync, pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let state: StorageConnectivity = path.status == .satisfied ? .available : path.status == .unsatisfied ? .offline : .checking
            Task { @MainActor [weak self] in self?.updateConnectivity(state) }
        }
        monitor.start(queue: DispatchQueue(label: "Scaduto.Connectivity"))
    }

    func updateConnectivity(_ state: StorageConnectivity) {
        guard connectivity != state else { return }
        connectivityEpoch += 1
        connectivity = state
        if state == .available { requestConnectivityRetry() }
    }

    func requestForegroundSync() { requestConnectivityRetry() }

    // The scene restarts this loop on activation. Each tick reads current store
    // state; invitation discovery and provider status checks cannot stall it.
    func runForegroundSyncLoop(interval: Duration = .seconds(30)) async {
        while !Task.isCancelled {
            requestForegroundSync()
            do { try await Task.sleep(for: interval) } catch { return }
        }
    }

    func setApplicationActive(_ active: Bool) {
        let changed = applicationActive != active
        applicationActive = active
        if active && changed {
            preferredFamilyCheckAt = nil
            requestConnectivityRetry()
        }
    }

    private func requestConnectivityRetry() {
        guard automaticallySync, !preparingLocalCopy, storageConnection?.familyAccessEnded != true, cloudStorageRequested else { return }
        if reconnectTask != nil && retryEpoch == connectivityEpoch && retryCounter == syncState.counter { return }
        reconnectRequested = true
        drainConnectivityRetry()
    }

    private func drainConnectivityRetry() {
        guard automaticallySync, applicationActive, connectivity != .offline, !isStorageBusy,
            reconnectRequested, reconnectTask == nil, cloudStorageRequested, storageConnection?.familyAccessEnded != true, !preparingLocalCopy
        else { return }
        reconnectRequested = false
        retryEpoch = connectivityEpoch
        retryCounter = syncState.counter
        reconnectTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.reconnectTask = nil
                // Failures wait for the next scheduled event, without a busy loop.
                self.drainConnectivityRetry()
            }
            if self.applicationActive && self.connectivity != .offline {
                do {
                    if self.usesManagedStorageOnly, self.storageConnection?.isDefaultICloud == true,
                       self.preferredFamilyCheckAt.map({ Date().timeIntervalSince($0) >= 300 }) ?? true {
                        _ = try await self.restorePreferredFamilyIfNeeded()
                        self.preferredFamilyCheckAt = Date()
                    }
                } catch {
                    self.storageMessage = error.localizedDescription
                    return
                }
                await self.bootstrapDefaultCloud()
            }
            if self.applicationActive && self.connectivity != .offline { await self.syncStorage() }
        }
    }
}

extension ProductStore {
    private func recordManagedStorageStatus() {
    }
}

extension ProductStore {
    var hasActiveFamilyArchive: Bool {
        storageConnection?.isFamily == true && storageConnection?.familyAccessEnded != true
            && familyCloudStatus?.shared != false
    }

    var reviewableFamilyArchives: [FamilyCloudLocation] {
        guard storageStartChoice != .local, !mustStopOwnedFamilyBeforeJoining else { return [] }
        return availableFamilyArchives.filter { $0.archiveID != storageConnection?.familyCloud?.archiveID }
    }

    var hasOtherFamilyArchives: Bool { !reviewableFamilyArchives.isEmpty }

    func discoverFamilyArchives(force: Bool = false) async {
        guard !familyRetryDeferred, connectivity != .offline else { return }
        if !force, let last = familyDiscoveryAt, Date().timeIntervalSince(last) < 300 { return }
        familyDiscoveryAt = Date()
        do { availableFamilyArchives = try await familyCloud.discover() }
        catch {
            // Discovery never blocks personal sync or claims that an unavailable share is empty.
            let message = familySyncMessage(error)
            if force { errorMessage = message ?? error.localizedDescription }
        }
    }

    func enableCloudFamily() async throws {
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        try requireReadableArchive()
        guard !isStorageBusy, let old = storageConnection,
            old.isDefaultICloud, old.pendingFamilyExitSource == nil,
            connectivity != .offline else { throw FamilyFailure.unavailable }
        isStorageBusy = true
        defer { isStorageBusy = false }
        try await repository.safetyCopy(file: fileURL, recovery: false)
        var staged = StorageState(counter: syncState.counter)
        try staged.stage(currentArchive(), writer: writerID)
        let location = try await familyCloud.create(state: staged, archiveID: old.id)
        staged = try await familyCloud.exchange(location: location, outgoing: []).state
        // Personal folder data is preserved. The active backend is switched only after a complete upload.
        staged.pending.removeAll()
        let status = try await familyCloud.status(location: location)
        let connection = StorageConnection(
            id: UUID(), folderName: "Scaduto!", archiveID: location.archiveID, family: true,
            familyCloud: location, familySelectionPending: true, storageConfigurationID: storageConfiguration.locationID)
        let archive = try await repository.archive(from: staged)
        try await repository.write(archive, state: staged, connection: connection, to: fileURL)
        syncState = staged
        storageConnection = connection
        familyCloudStatus = status
        pendingCloudTransfer = false
        pendingCloudMigration = nil
        storageMessage = nil
        lastStorageSync = Date()
        recordStorageChoice(.cloud)
        undoGeneration = UUID()
        deletionUndo.reset()
        scheduleStorageSync()
    }

    /// A private CloudKit locator follows this Apple account, never other family members' accounts.
    /// Adopting this account's existing selection keeps the old inventory in a safety backup.
    /// A deliberate local-only choice and unrelated external folders remain independent.
    func restorePreferredFamilyIfNeeded() async throws -> Bool {
        if pendingFamilyJoin != nil { return true }
        guard storageStartChoice != .local, !isStorageBusy,
              storageConnection == nil || storageConnection?.isDefaultICloud == true else { return false }
        guard !familyRetryDeferred else { return true }
        let originalConnection = storageConnection
        let preferred: FamilyCloudLocation?
        do { preferred = try await familyCloud.preferredLocation() }
        catch {
            if let message = familySyncMessage(error) { storageMessage = message; return true }
            throw error
        }
        guard storageConnection == originalConnection, storageStartChoice != .local else { throw FamilyFailure.changed }
        if preferred?.archiveID != deferredFamilyLocation?.archiveID { deferredFamilyLocation = nil }
        guard let location = preferred, deferredFamilyLocation == nil else { return false }
        let plan: FamilyJoinPlan
        do { plan = try await prepareFamilyJoin(location) }
        catch {
            if location.isOwner, (error as? FamilyFailure) == .accessEnded { return false }
            // A revoked participant preference must not block an already selected
            // personal Drive archive. Keep the account locator: another device
            // may accept a new invitation. Fresh installs, owner-zone failures,
            // account errors and transient failures retain explicit recovery.
            if originalConnection?.isDefaultICloud == true,
               CloudKitFamilyTransport.confirmsAccessEnded(error, location: location) {
                unavailablePreferredFamily = nil
                availableFamilyArchives.removeAll { $0.archiveID == location.archiveID }
                return false
            }
            unavailablePreferredFamily = location
            if let message = familySyncMessage(error) { storageMessage = message; return true }
            throw error
        }
        unavailablePreferredFamily = nil
        if plan.differences.hasLocalDifferences || !syncState.pending.isEmpty || pendingCloudTransfer {
            pendingFamilyJoin = plan
            return true
        }
        do {
            try await activateFamily(plan, strategy: .replaceLocal, automatic: true)
        } catch FamilyFailure.changed {
            guard storageConnection == originalConnection, storageStartChoice != .local else { throw FamilyFailure.changed }
            let refreshed = try await prepareFamilyJoin(location)
            if refreshed.differences.hasLocalDifferences || !syncState.pending.isEmpty || pendingCloudTransfer {
                pendingFamilyJoin = refreshed
            }
        }
        return true
    }

    func dismissPendingFamilyReview() {
        if let plan = pendingFamilyJoin {
            if storageConnection?.familyCloud?.archiveID != plan.location.archiveID {
                deferredFamilyLocation = plan.location
            }
            pendingFamilyJoin = nil
        }
    }

    var canReviewDeferredFamily: Bool {
        deferredFamilyLocation != nil && storageStartChoice != .local &&
            (storageConnection == nil || storageConnection?.isDefaultICloud == true)
    }

    func prepareDeferredFamilyReview() async throws -> FamilyJoinPlan {
        guard canReviewDeferredFamily, let location = deferredFamilyLocation else { throw FamilyFailure.changed }
        do {
            return try await prepareFamilyJoin(location)
        } catch FamilyFailure.accessEnded {
            if deferredFamilyLocation?.archiveID == location.archiveID { deferredFamilyLocation = nil }
            throw FamilyFailure.accessEnded
        }
    }

    func forgetUnavailableFamilySelection() async throws {
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        try requireReadableArchive()
        guard !isStorageBusy, storageConnection == nil, let location = unavailablePreferredFamily else { throw FamilyFailure.changed }
        isStorageBusy = true
        defer { isStorageBusy = false }
        try await repository.safetyCopy(file: fileURL, recovery: false)
        try await repository.write(currentArchive(), state: syncState, connection: nil, to: fileURL)
        let choiceFile = fileURL.deletingLastPathComponent().appendingPathComponent("storage-choice.json")
        try await BlockingIOQueue.provider.run {
            let data = try StorageState.encode(StorageStartChoice.local)
            #if os(iOS)
            try data.write(to: choiceFile, options: [.atomic, .completeFileProtection])
            #else
            try data.write(to: choiceFile, options: .atomic)
            #endif
        }
        storageStartChoice = .local
        try await familyCloud.forgetPreferred(location: location)
        unavailablePreferredFamily = nil
        pendingFamilyJoin = nil
        deferredFamilyLocation = nil
        availableFamilyArchives.removeAll { $0.archiveID == location.archiveID }
        storageMessage = nil
        managedCloudUnavailable = false
        recordStorageChoice(.local)
    }

    var mustStopOwnedFamilyBeforeJoining: Bool {
        guard familyBlocksLocalStorage else { return false }
        if let location = storageConnection?.familyCloud { return location.isOwner }
        return cloudFolderStatus.owner
    }

    private func requireFamilyInvitationAllowed() throws {
        guard !mustStopOwnedFamilyBeforeJoining else { throw FamilyFailure.ownsActiveFamily }
    }

    /// Serialize the ownership precondition with the external acceptance call.
    /// Opening an invitation must never implicitly stop the owner's existing share.
    func resolveFamilyInvitation(
        _ resolve: @MainActor () async throws -> FamilyCloudLocation
    ) async throws -> FamilyCloudLocation {
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        try requireReadableArchive()
        try requireFamilyInvitationAllowed()
        guard !isStorageBusy, connectivity == .available else { throw FamilyFailure.unavailable }
        isStorageBusy = true
        defer { isStorageBusy = false }
        try Task.checkCancellation()
        return try await resolve()
    }

    /// Acceptance can overlap the personal archive's first automatic exchange.
    /// Rebuild the whole review from fresh local and remote snapshots after that
    /// exchange settles. This never activates or uploads to the Family archive.
    func prepareFamilyInvitationReview(_ location: FamilyCloudLocation) async throws -> FamilyJoinPlan {
        for attempt in 0..<3 {
            try Task.checkCancellation()
            do {
                let plan = try await prepareFamilyJoin(location)
                try Task.checkCancellation()
                return plan
            } catch {
                let failure = error as? FamilyFailure
                let retryable = failure == .changed || (failure == .unavailable && isStorageBusy)
                guard retryable, attempt < 2 else { throw error }
                try await Task.sleep(for: .milliseconds(500 * (attempt + 1)))
            }
        }
        throw FamilyFailure.changed
    }

    func prepareFamilyJoin(_ location: FamilyCloudLocation) async throws -> FamilyJoinPlan {
        try requireReadableArchive()
        try requireFamilyInvitationAllowed()
        try location.validate()
        guard !isStorageBusy, connectivity != .offline else { throw FamilyFailure.unavailable }
        let originalConnectionID = storageConnection?.id
        let originalProducts = products
        let digest = try await repository.familyReviewDigest(originalProducts)
        let snapshot = try await familyCloud.preview(location: location)
        guard snapshot.status.shared else { throw FamilyFailure.accessEnded }
        let current = ProductArchive.make(originalProducts)
        let destination = snapshot.state
        let preview = try await BlockingIOQueue.provider.run {
            let archive = try destination.archive()
            let merged = try StorageState.migration(current: current, destination: destination, writer: UUID()).archive()
            return (merged.instances.count, StorageState.possibleDuplicates(current: current, destination: archive),
                    archive.instances.count, try ArchiveDifferences(current: current, destination: archive))
        }
        let latestDigest = try await repository.familyReviewDigest(products)
        guard !isStorageBusy, originalConnectionID == storageConnection?.id,
              digest == latestDigest else { throw FamilyFailure.changed }
        try requireFamilyInvitationAllowed()
        return FamilyJoinPlan(location: location, originalDigest: digest, originalConnectionID: originalConnectionID,
                              snapshot: snapshot, currentCount: originalProducts.count, mergedCount: preview.0,
                              possibleDuplicateCount: preview.1, destinationCount: preview.2, differences: preview.3)
    }

    func activateFamily(_ plan: FamilyJoinPlan, strategy: StorageMigrationStrategy, automatic: Bool = false) async throws {
        guard strategy != .replaceCloud else { throw StorageFailure.changed }
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        try requireReadableArchive()
        try requireFamilyInvitationAllowed()
        let latestDigest = try await repository.familyReviewDigest(products)
        guard !isStorageBusy, plan.originalConnectionID == storageConnection?.id,
            plan.originalDigest == latestDigest,
            !automatic || (syncState.pending.isEmpty && !pendingCloudTransfer) else { throw FamilyFailure.changed }
        isStorageBusy = true
        defer { isStorageBusy = false }
        let latest = try await familyCloud.preview(location: plan.location)
        guard latest.status.shared else { throw FamilyFailure.accessEnded }
        guard strategy != .merge || latest.status.canWrite else { throw FamilyFailure.readOnly }
        if !automatic, latest.state.records != plan.snapshot.state.records { throw FamilyFailure.changed }
        let current = currentArchive()
        let writer = writerID
        let destination = latest.state
        let state = try await BlockingIOQueue.provider.run {
            if automatic {
                let differences = try ArchiveDifferences(current: current, destination: destination.archive())
                guard !differences.hasLocalDifferences else { throw FamilyFailure.changed }
            }
            return strategy == .merge ? try StorageState.migration(current: current, destination: destination, writer: writer) : destination
        }
        try await repository.safetyCopy(file: fileURL, recovery: false)
        var location = plan.location
        location.canWrite = latest.status.canWrite
        let connection = StorageConnection(
            id: UUID(), folderName: "Scaduto!", archiveID: location.archiveID, family: latest.status.shared ? true : nil,
            familyCloud: location, familySelectionPending: true, storageConfigurationID: storageConfiguration.locationID)
        let archive = try await repository.archive(from: state)
        // Persist the selection and pending merge before network writes. Failed uploads can safely retry.
        try await repository.write(archive, state: state, connection: connection, to: fileURL)
        syncState = state
        storageConnection = connection
        products = archive.products
        familyCloudStatus = latest.status
        pendingCloudMigration = nil
        deferredFamilyLocation = nil
        unavailablePreferredFamily = nil
        awaitingSharedArchive = false
        pendingCloudTransfer = false
        storageMessage = nil
        lastStorageSync = Date()
        recordStorageChoice(.cloud)
        undoGeneration = UUID()
        deletionUndo.reset()
        notifyPhotoCacheChanged()
        refreshReminders()
        scheduleStorageSync()
    }

    func stopCloudFamily() async throws {
        try requireReadableArchive()
        guard !isStorageBusy, !preparingLocalCopy, let original = storageConnection,
            original.familyCloud?.isOwner == true else { throw FamilyFailure.unavailable }
        guard connectivity == .available else { throw StorageFailure.localSyncIncomplete }
        preparingLocalCopy = true
        defer {
            preparingLocalCopy = false
            drainConnectivityRetry()
        }
        // Complete outgoing edits/deletions before removing the share. Otherwise
        // an immediate Local only transition can cancel their scheduled upload.
        try await repository.safetyCopy(file: fileURL, recovery: false)
        guard await performStorageSync() else { throw StorageFailure.localSyncIncomplete }
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        guard !isStorageBusy, let connection = storageConnection, connection.id == original.id,
            let location = connection.familyCloud, location.isOwner else { throw FamilyFailure.changed }
        guard connectivity == .available, syncState.pending.isEmpty, !pendingCloudTransfer else {
            throw StorageFailure.localSyncIncomplete
        }
        isStorageBusy = true
        defer { isStorageBusy = false }
        try await repository.safetyCopy(file: fileURL, recovery: false)
        try await familyCloud.stopSharing(location: location)
        var ended = connection
        ended.family = nil
        ended.familyAccessEnded = true
        ended.familyCloud?.canWrite = false
        try await repository.write(currentArchive(), state: syncState, connection: ended, to: fileURL)
        storageConnection = ended
        familyCloudStatus = nil
        availableFamilyArchives.removeAll { $0.archiveID == location.archiveID && $0.accountID == location.accountID }
        storageMessage = nil
    }

    func prepareFamilyExitToPersonalCloud() async throws -> StorageMigrationPlan {
        try requireReadableArchive()
        if let storageConfigurationError { throw storageConfigurationError }
        guard connectivity == .available, let connection = storageConnection, connection.isFamily, connection.familyCloud != nil
        else { throw FamilyFailure.unavailable }
        guard let location = try await cloudLocation() else { throw StorageFailure.cloudUnavailable }
        if defaultCloud is SystemDefaultCloud { try await CloudDownloads.discover(location.url) }
        guard storageConnection == connection else { throw StorageFailure.changed }
        let plan = try await prepareStorageFolder(
            location.url, defaultLocation: location, reviewPersonalReplacement: true, familyExitConnection: connection)
        guard !plan.family, plan.reviewedPersonalCloudDigest != nil else { throw StorageFailure.changed }
        return plan
    }

    private func confirmFamilyExitToPersonalCloud(
        _ plan: StorageMigrationPlan, strategy: StorageMigrationStrategy, announce: Bool
    ) async throws {
        guard let source = plan.familyExitSource, storageConnection?.id == plan.familyExitConnectionID,
              storageConnection?.familyCloud == source, strategy != .replaceCloud || plan.canReplaceCloud
        else { throw StorageFailure.changed }

        let latest = try await prepareFamilyExitToPersonalCloud()
        guard latest.familyExitConnectionID == plan.familyExitConnectionID,
              latest.originalDigest == plan.originalDigest, latest.destinationArchiveID == plan.destinationArchiveID,
              latest.reviewedPersonalCloudDigest == plan.reviewedPersonalCloudDigest,
              latest.cloudAccount == plan.cloudAccount, latest.url == plan.url
        else { throw StorageFailure.changed }

        if source.isOwner {
            try await stopCloudFamily()
        } else {
            try await leaveCloudFamilyKeepingCopy(awaitingPersonalCloud: true)
        }
        var continuation = plan
        continuation.familyExitConnectionID = nil
        try await activateStorageFolder(continuation, strategy: strategy, announce: announce)
    }

    private func refreshedFamilyExitState(_ location: FamilyCloudLocation) async throws -> StorageState {
        // Read the latest Family snapshot without sending this device's pending edits.
        let remote = try await familyCloud.preview(location: location)
        guard remote.status.shared else { throw FamilyFailure.accessEnded }
        var retained = syncState
        let unsent = retained.pendingRecords
        try retained.merge(Array(remote.state.records.values))
        try retained.reapply(unsent, writer: writerID)
        return retained
    }

    func leaveCloudFamilyKeepingCopy(awaitingPersonalCloud: Bool = false) async throws {
        await acquireLocalWrite()
        defer { releaseLocalWrite() }
        try requireReadableArchive()
        guard !isStorageBusy, let connection = storageConnection, let location = connection.familyCloud,
            !location.isOwner else { throw FamilyFailure.unavailable }
        guard connectivity == .available else { throw StorageFailure.localSyncIncomplete }
        isStorageBusy = true
        defer { isStorageBusy = false }
        try await repository.safetyCopy(file: fileURL, recovery: false)
        let retained = try await refreshedFamilyExitState(location)
        try Task.checkCancellation()
        guard storageConnection?.id == connection.id, connectivity == .available else { throw StorageFailure.changed }
        let archive = try await repository.archive(from: retained)
        try await repository.write(archive, state: retained, connection: connection, to: fileURL)
        syncState = retained
        products = archive.products
        notifyPhotoCacheChanged()
        refreshReminders()
        // If leaving fails, the synchronized copy remains attached and can retry.
        try await repository.safetyCopy(file: fileURL, recovery: false)
        try await familyCloud.leave(location: location)
        var ended = connection
        ended.family = nil
        ended.familyAccessEnded = true
        ended.familyCloud?.canWrite = false
        let next = awaitingPersonalCloud ? ended : nil
        try await repository.write(currentArchive(), state: syncState, connection: next, to: fileURL)
        storageConnection = next
        familyCloudStatus = nil
        pendingCloudTransfer = false
        storageMessage = nil
        lastStorageSync = nil
        availableFamilyArchives.removeAll { $0.archiveID == location.archiveID && $0.accountID == location.accountID }
        pendingFamilyJoin = nil
        unavailablePreferredFamily = nil
        if !awaitingPersonalCloud { recordStorageChoice(.local) }
        deletionUndo.reset()
        undoGeneration = UUID()
    }
}
