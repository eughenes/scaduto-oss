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
import UserNotifications

#if os(iOS)
    import PhotosUI
    import AVFoundation
#endif

private struct StorageNoticeContext: Identifiable {
    let choice: SharedStorageChoice
    let initial: Bool
    var id: UUID { choice.id }
}

private struct ProductDraft: Identifiable {
    let product: Product
    var isDuplicate = false
    var id: UUID { product.id }
}

struct ContentView: View {
    @EnvironmentObject private var store: ProductStore
    @EnvironmentObject private var preferences: CloudPreferences
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.undoManager) private var undoManager
    #if os(iOS)
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var calendarDay = Calendar.current.startOfDay(for: Date())
    @StateObject private var notificationAccess = NotificationAccess.shared
    @ObservedObject private var familyInvitations = FamilyInvitationCenter.shared
    @State private var search = ""
    @AppStorage("dashboard.expiryWindow") private var expiryWindowRaw = ExpiryWindow.sevenDays.rawValue
    @State private var category: ProductCategory?
    @State private var editing: ProductDraft?
    @State private var showingSettings = false
    @State private var importNotice: UUID?
    @State private var storageNotice: StorageNoticeContext?
    @State private var selectedProductID: UUID?
    @State private var preferredColumn = NavigationSplitViewColumn.sidebar
    @State private var columnVisibility = NavigationSplitViewVisibility.all

    private var notificationBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(L10n.text(notificationAccess.noticeTitleKey), systemImage: "bell.slash")
                .font(.headline)
            Text(L10n.text(notificationAccess.noticeMessageKey))
                .font(.caption)
            #if os(iOS)
                Button(L10n.text("Enable notifications")) {
                    Task {
                        if notificationAccess.authorization == .notDetermined {
                            _ = try? await NotificationAccess.requestPermission()
                            await notificationAccess.refresh(products: store.products)
                        } else if let url = URL(string: UIApplication.openSettingsURLString) {
                            await UIApplication.shared.open(url)
                        }
                    }
                }.accessibilityIdentifier("notifications.openSettings")
            #else
                Text(L10n.text("Enable Scaduto! in macOS Notification settings.")).font(.caption)
            #endif
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12)).padding(.horizontal)
        .accessibilityElement(children: .contain).accessibilityIdentifier("notifications.disabled")
    }

    private var filtered: [Product] {
        InventoryOrdering.sorted(
            store.products.filter {
                (category == nil || $0.category == category)
                    && InventorySearch.matches($0, query: search)
            }, asOf: calendarDay)
    }

    var body: some View {
        inventoryBody
            .onAppear { updateCalendarDay() }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in
                updateCalendarDay()
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange).receive(on: RunLoop.main)) { _ in
                updateCalendarDay()
            }
            .task { await notificationAccess.refresh(products: store.products) }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    updateCalendarDay()
                    Task { await notificationAccess.refresh(products: store.products) }
                }
            }
    }
    private func updateCalendarDay() { calendarDay = Calendar.current.startOfDay(for: Date()) }
    private var inventoryBody: some View {
        let visibleProducts = filtered
        return NavigationSplitView(columnVisibility: $columnVisibility, preferredCompactColumn: $preferredColumn) {
            inventorySidebar(visibleProducts)
                .navigationSplitViewColumnWidth(min: 340, ideal: 400, max: 520)
        } detail: {
            NavigationStack {
                if let product = store.products.first(where: { $0.id == selectedProductID }) {
                    productSummary(product)
                } else {
                    ContentUnavailableView(
                        L10n.text("Product information"), systemImage: "shippingbox",
                        description: Text(L10n.text("Select a product to view its details."))
                    ).accessibilityIdentifier("inventory.noSelection")
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: visibleProducts.map(\.id)) { _, ids in
            if let selectedProductID, !ids.contains(selectedProductID) {
                self.selectedProductID = nil
                preferredColumn = .sidebar
            }
        }
        .onAppear { presentStorageNotice() }
        .onChange(of: store.pendingCloudMigration?.id) { _, id in if id != nil { showingSettings = true } }
        .onChange(of: store.receivedFamilyFolder) { _, url in if url != nil { showingSettings = true } }
        .onChange(of: expiryWindowRaw) { _, raw in
            if let window = ExpiryWindow(rawValue: raw) { preferences.recordWindow(window) }
        }
        .onChange(of: preferences.pendingStorageChoice?.id) { _, id in
            if id == nil && storageNotice?.initial != true { storageNotice = nil }
            presentStorageNotice()
        }
        .onChange(of: preferences.initialSetupChoice?.id) { _, id in
            if id == nil && storageNotice?.initial == true { storageNotice = nil }
            presentStorageNotice()
        }
        .onChange(of: preferences.initialNeedsDataDecision) { _, needed in
            if !needed && storageNotice?.initial == true { storageNotice = nil }
            presentStorageNotice()
        }
        .sheet(item: $storageNotice, onDismiss: { presentStorageNotice() }) { notice in
            StorageReconciliation(choice: notice.choice, initialSetup: notice.initial).environmentObject(store).environmentObject(
                preferences)
        }
        .sheet(isPresented: $showingSettings, onDismiss: { presentStorageNotice() }) {
            StorageSettings(onImportCompleted: {
                showingSettings = false
                preferredColumn = .sidebar
                columnVisibility = .all
                importNotice = UUID()
            }).environmentObject(store)
        }
        .task(id: importNotice) {
            guard let notice = importNotice else { return }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            if importNotice == notice { importNotice = nil }
        }
        .sheet(item: $editing, onDismiss: { presentStorageNotice() }) { draft in
            ProductEditor(
                product: draft.product, isExisting: store.products.contains(where: { $0.id == draft.id }),
                isDuplicate: draft.isDuplicate
            ).environmentObject(store)
        }
        .alert(
            L10n.text("Something went wrong"),
            isPresented: Binding(
                get: { store.errorMessage != nil && editing == nil && !showingSettings }, set: { if !$0 { store.errorMessage = nil } })
        ) {
            Button(L10n.text("OK")) { store.errorMessage = nil }
        } message: {
            Text(store.errorMessage ?? "")
        }
        .tint(Color("AccentColor"))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !store.isInventoryReadOnly {
                InventoryDeletionBanner(session: store.deletionUndo, store: store, manager: inventoryUndoManager)
            }
        }
        #if os(iOS)
            .background(
                InventoryUndoResponder(session: store.deletionUndo, enabled: !store.isInventoryReadOnly && editing == nil && !showingSettings && storageNotice == nil)
                    .allowsHitTesting(false))
        #endif
    }

    private var inventoryTitle: String {
        if store.storageConnection?.isFamily == true { return L10n.text("Scaduto! · Family") }
        if store.storageConnection == nil && store.storageStartChoice == .local { return L10n.text("Scaduto! · Local only") }
        return "Scaduto!"
    }

    private func inventorySidebar(_ visibleProducts: [Product]) -> some View {
        VStack(spacing: 0) {
            if !dynamicTypeSize.isAccessibilitySize { fixedHeader }
            if importNotice != nil {
                Label(L10n.text("Import completed."), systemImage: "checkmark.circle.fill")
                    .font(.subheadline).foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    .background(.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal).padding(.vertical, 6)
                    .accessibilityIdentifier("inventory.importCompleted")
            }
            if familyInvitations.invitation != nil && !familyInvitations.presentInRoot {
                Button(L10n.text(familyInvitations.hasAcceptedInvitation ? "Review family archive" : "Review family invitation")) { familyInvitations.presentInRoot = true }
                    .font(.footnote).padding(.horizontal).padding(.vertical, 6)
                    .accessibilityIdentifier("family.reviewInvitation")
            }
            if store.canReviewDeferredFamily && store.pendingFamilyJoin == nil {
                Button(L10n.text("Review family archive")) {
                    Task {
                        do { store.pendingFamilyJoin = try await store.prepareDeferredFamilyReview() }
                        catch { familyInvitations.message = error.localizedDescription }
                    }
                }
                .font(.footnote).padding(.horizontal).padding(.vertical, 6)
                .disabled(store.isStorageBusy)
                .accessibilityIdentifier("family.reviewDeferred")
            }
            if store.hasActiveFamilyArchive && store.hasOtherFamilyArchives {
                Button(L10n.text("A family archive is available. Open Settings to review it.")) { showingSettings = true }
                    .font(.footnote).padding(.horizontal).padding(.vertical, 6)
                    .accessibilityIdentifier("family.available")
            }
            if notificationAccess.needsAttention && store.products.contains(where: \.reminderEnabled) {
                notificationBanner
            }
            if !store.usesManagedStorageOnly && store.recoveredStorageAccess && store.storageConnection?.isDefaultICloud != true {
                VStack(alignment: .leading, spacing: 5) {
                    Text(L10n.text("Previous archive found"))
                    Button(L10n.text("Make this archive available on other devices")) {
                        Task {
                            do { store.pendingCloudMigration = try await store.prepareDefaultCloud() } catch {
                                store.errorMessage = error.localizedDescription
                            }
                        }
                    }
                }.font(.caption).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal).padding(.bottom, 6)
            }
            if store.isInventoryReadOnly && store.storageConnection?.familyAccessEnded != true {
                Label(L10n.text("Read only"), systemImage: "pencil.slash")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal).padding(.vertical, 8)
                    .background(Color.orange.opacity(0.12))
                    .accessibilityIdentifier("inventory.readOnly")
            }
            if store.cloudStorageRequested && !store.archiveReadBlocked { CloudSyncBanner() }
            List {
                if dynamicTypeSize.isAccessibilitySize {
                    fixedHeader
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                }
                if store.archiveReadBlocked {
                    VStack(alignment: .leading, spacing: 12) {
                        Label(L10n.text("Archive recovery needed"), systemImage: "externaldrive.badge.exclamationmark")
                            .font(.headline)
                        Text(StorageFailure.unreadableLocalArchive.localizedDescription).font(.subheadline)
                        Button(L10n.text("Open Settings")) { showingSettings = true }
                    }.padding(.vertical, 16).accessibilityElement(children: .contain)
                        .accessibilityIdentifier("inventory.archiveReadBlocked")
                } else if visibleProducts.isEmpty && store.products.isEmpty
                    && (store.awaitingSharedArchive || store.waitsForManagedCloud)
                {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(L10n.text("iCloud products have not loaded yet"), systemImage: "icloud.and.arrow.down")
                            .font(.headline).accessibilityIdentifier("storage.waitingForProducts")
                        Text(
                            L10n.text(
                                "This device is waiting for the existing archive. An empty view here does not mean that products on the other device were deleted."
                            )
                        )
                        .font(.subheadline).foregroundStyle(Color("SecondaryText"))
                        if preferences.initialSetupChoice != nil && !preferences.initialNeedsDataDecision {
                            Button(L10n.text("Reconnect the original archive")) { preferences.reviewSharedChoice() }
                                .accessibilityIdentifier("storage.reconnectOriginal")
                        }
                        Button(L10n.text("Retry connection")) {
                            if store.usesManagedStorageOnly {
                                Task { await store.bootstrapDefaultCloud() }
                            } else {
                                preferences.refresh()
                                preferences.retryInitialArchiveIfNeeded()
                            }
                        }
                        .disabled(store.connectivity == .offline || store.isStorageBusy)
                    }.padding(.vertical, 16)
                } else if visibleProducts.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(
                            store.products.isEmpty ? L10n.text("Everything, at the right time") : L10n.text("No results"),
                            systemImage: "calendar.badge.clock"
                        )
                        .font(.headline)
                        Text(
                            store.products.isEmpty
                                ? L10n.text("Add food, medicine or a sensor and keep track of expiry dates.")
                                : L10n.text("Try another category or search.")
                        )
                        .font(.subheadline).foregroundStyle(Color("SecondaryText"))
                        if store.products.isEmpty {
                            Button(L10n.text("Add your first product")) { editing = ProductDraft(product: Product()) }
                                .disabled(store.isInventoryReadOnly).padding(.top, 4)
                        }
                    }.padding(.vertical, 16)
                }
                ForEach(visibleProducts) { product in
                    Button {
                        #if os(iOS)
                            if horizontalSizeClass == .compact && !store.isInventoryReadOnly {
                                editing = ProductDraft(product: product)
                            } else {
                                selectedProductID = product.id
                                preferredColumn = .detail
                            }
                        #else
                            selectedProductID = product.id
                            preferredColumn = .detail
                        #endif
                    } label: {
                        HStack(spacing: 14) {
                            ProductThumbnail(product: product)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(product.name).font(.headline).foregroundStyle(.primary)
                                Text(product.location.isEmpty ? product.category.title : product.location)
                                    .font(.caption).foregroundStyle(Color("SecondaryText"))
                                Text(product.effectiveExpiry(asOf: calendarDay), style: .date).font(.caption).foregroundStyle(Color("SecondaryText"))
                            }
                            Spacer()
                            Text(product.status(asOf: calendarDay)).font(.caption.weight(.semibold))
                                .foregroundStyle(
                                    product.remainingDays(from: calendarDay) < 0
                                        ? Color("ErrorText")
                                        : expiryWindow.contains(product.effectiveExpiry(asOf: calendarDay), from: calendarDay)
                                            ? Color("WarningText") : Color("AccentColor"))
                        }.padding(.vertical, 5)
                    }
                    .listRowBackground(selectedProductID == product.id ? Color.teal.opacity(0.10) : nil)
                    .accessibilityAddTraits(selectedProductID == product.id ? .isSelected : [])
                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                        if !store.isInventoryReadOnly {
                            Button {
                                editing = ProductDraft(product: product.duplicated(), isDuplicate: true)
                            } label: {
                                Label(L10n.text("Duplicate"), systemImage: "doc.on.doc")
                            }.tint(Color("AccentColor"))
                        }
                    }
                    .contextMenu {
                        if !store.isInventoryReadOnly {
                            Button {
                                editing = ProductDraft(product: product.duplicated(), isDuplicate: true)
                            } label: {
                                Label(L10n.text("Duplicate"), systemImage: "doc.on.doc")
                            }
                        }
                    }
                    .swipeActions {
                        if !store.isInventoryReadOnly {
                            Button {
                                requestDeletion(of: product)
                            } label: {
                                Label(L10n.text("Delete"), systemImage: "trash")
                            }
                            .tint(.red)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .accessibilityIdentifier("inventory.list")
            .modifier(CloudInventoryRefresh(store: store))
        }
        .navigationTitle(inventoryTitle)
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(
                text: $search, placement: .navigationBarDrawer(displayMode: .always),
                prompt: L10n.text("Search name, location, brand, barcode or notes"))
        #else
            .searchable(text: $search, prompt: L10n.text("Search name, location, brand, barcode or notes"))
        #endif
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    showingSettings = true
                } label: {
                    Label(L10n.text("Settings"), systemImage: "gearshape")
                }
                .accessibilityIdentifier("settings.open")
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    editing = ProductDraft(product: Product())
                } label: {
                    Label(L10n.text("Add product"), systemImage: "plus")
                }
                .disabled(store.archiveReadBlocked || store.isInventoryReadOnly)
                .accessibilityIdentifier("inventory.add")
            }
        }
    }

    private var showsActionsInProductDetails: Bool {
        #if os(iOS)
            UIDevice.current.userInterfaceIdiom == .pad
        #else
            false
        #endif
    }

    private func editSelectedProduct(_ product: Product) -> some View {
        Button { editing = ProductDraft(product: product) } label: {
            Label(L10n.text("Edit product"), systemImage: "pencil")
        }
        .disabled(store.archiveReadBlocked || store.isInventoryReadOnly)
        .accessibilityIdentifier("inventory.editSelected")
    }

    private func deleteSelectedProduct(_ product: Product) -> some View {
        Button(role: .destructive) {
            requestDeletion(of: product)
        } label: {
            Label(L10n.text("Delete"), systemImage: "trash")
        }
        .disabled(store.archiveReadBlocked || store.isStorageBusy || store.isInventoryReadOnly)
        .accessibilityIdentifier("inventory.deleteSelected")
    }

    private func productSummary(_ product: Product) -> some View {
        Form {
            Section {
                if showsActionsInProductDetails {
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        editSelectedProduct(product)
                            .frame(minWidth: 44, minHeight: 44)
                        deleteSelectedProduct(product)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                }
                HStack(alignment: .top, spacing: 16) {
                    ProductThumbnail(product: product, size: 88)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(product.name).font(.title2.bold()).textSelection(.enabled)
                            .accessibilityIdentifier("inventory.selectedName")
                        Text(product.category.title).foregroundStyle(Color("SecondaryText"))
                        Text(product.status(asOf: calendarDay)).font(.headline)
                    }
                }.padding(.vertical, 8)
                if !product.location.isEmpty {
                    LabeledContent(L10n.text("Location (e.g. fridge, cabinet)"), value: product.location)
                }
                LabeledContent(L10n.text("Printed expiry date")) {
                    Text(product.expiry, style: .date)
                }
                if product.effectiveExpiry(asOf: calendarDay) != product.expiry {
                    LabeledContent(L10n.text("Final expiry date")) {
                        Text(product.effectiveExpiry(asOf: calendarDay), style: .date)
                    }
                }
                if let opened = product.openedOn {
                    LabeledContent(L10n.text("Opening / activation date")) { Text(opened, style: .date) }
                }
                if product.category != .subscription {
                    LabeledContent(L10n.text("After opening"), value: L10n.count("duration_days", product.useWithinDays))
                }
                if let price = product.purchasePrice {
                    LabeledContent(L10n.text(product.category == .subscription ? "Cost per period" : "Price paid per pack")) {
                        Text(PriceFormatStyle(locale: locale).currency(price, code: product.priceCurrency ?? locale.currency?.identifier ?? "EUR"))
                    }
                }
            }
            if let details = product.details {
                ProductDetailsSections(details: details, isFood: product.category == .food)
            }
            if let terms = product.subscription {
                Section(L10n.text("Subscriptions")) {
                    LabeledContent(L10n.text("Start date")) { Text(terms.startDate, style: .date) }
                    Toggle(L10n.text("Automatic renewal"), isOn: .constant(terms.autoRenew)).disabled(true)
                    if let end = terms.trialEnd() {
                        LabeledContent(L10n.text("Free trial ends")) { Text(end, style: .date) }
                    }
                }
            }
            if !product.notes.isEmpty {
                Section(L10n.text("Notes")) { Text(product.notes).textSelection(.enabled) }
            }
        }
        .accessibilityIdentifier("inventory.detail")
        .navigationTitle(L10n.text("Product information"))
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if !showsActionsInProductDetails {
                ToolbarItem(placement: .primaryAction) {
                    editSelectedProduct(product)
                }
                ToolbarItem(placement: .primaryAction) {
                    deleteSelectedProduct(product)
                }
            }
        }
    }

    private func presentStorageNotice() {
        guard editing == nil, !showingSettings, storageNotice == nil else { return }
        if let choice = preferences.initialSetupChoice, preferences.initialNeedsDataDecision {
            storageNotice = StorageNoticeContext(choice: choice, initial: true)
        } else if let choice = preferences.pendingStorageChoice {
            storageNotice = StorageNoticeContext(choice: choice, initial: false)
        }
    }

    private var inventoryUndoManager: UndoManager {
        #if os(iOS)
            store.deletionUndo.manager
        #else
            undoManager ?? store.deletionUndo.manager
        #endif
    }

    private func requestDeletion(of product: Product) {
        guard !store.isInventoryReadOnly else { return }
        Task {
            if let deletion = await store.deleteWithUndoAsync(product, undoManager: inventoryUndoManager) {
                store.deletionUndo.show(deletion)
            }
        }
    }

    private var expiryWindow: ExpiryWindow { ExpiryWindow(rawValue: expiryWindowRaw) ?? .sevenDays }

    private var windowPicker: some View {
        Picker(L10n.text("Expiry window"), selection: $expiryWindowRaw) {
            ForEach(ExpiryWindow.allCases) { Text($0.optionTitle).tag($0.rawValue) }
        }
    }

    private var fixedHeader: some View {
        let expired = store.products.filter { $0.remainingDays(from: calendarDay) < 0 }.count
        let upcoming = store.products.filter { expiryWindow.contains($0.effectiveExpiry(asOf: calendarDay), from: calendarDay) }.count
        return VStack(alignment: .leading, spacing: 16) {
            if dynamicTypeSize.isAccessibilitySize {
                accessibleDashboard(expired: expired, upcoming: upcoming)
            } else {
                dashboard(expired: expired, upcoming: upcoming)
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    listHeading.fixedSize()
                    Spacer(minLength: 0)
                    categoryMenu.fixedSize()
                }
                VStack(alignment: .leading, spacing: 8) {
                    listHeading
                    HStack {
                        Spacer(minLength: 0)
                        categoryMenu
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background)
        .overlay(alignment: .bottom) { Divider() }
    }

    // Large labels scroll with the inventory instead of capping the user's size.
    private func accessibleDashboard(expired: Int, upcoming: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            summaryRow(L10n.text("Expired"), count: expired, color: Color("ErrorText"), identifier: "inventory.expiredCount")
            Menu { windowPicker } label: {
                LabeledContent {
                    HStack {
                        Text("\(upcoming)").bold().foregroundStyle(Color("WarningText"))
                        Image(systemName: "chevron.down").font(.caption)
                    }
                } label: {
                    Text(expiryWindow.title).textCase(.uppercase).bold()
                }
            }
            .accessibilityLabel(expiryWindow.title)
            .accessibilityValue("\(upcoming)")
            .accessibilityIdentifier("inventory.window")
            summaryRow(L10n.text("Total"), count: store.products.count, color: Color("AccentColor"), identifier: "inventory.totalCount")
        }.font(.body)
    }

    private func dashboard(expired: Int, upcoming: Int) -> some View {
        Grid(horizontalSpacing: 12, verticalSpacing: 6) {
            GridRow(alignment: .bottom) {
                Text(L10n.text("Expired")).textCase(.uppercase).bold().frame(maxWidth: .infinity)
                    .accessibilityHidden(true)
                Menu { windowPicker } label: {
                    HStack(spacing: 4) {
                        Text(expiryWindow.title).textCase(.uppercase).bold()
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .foregroundStyle(Color("AccentColor"))
                .accessibilityLabel(L10n.text("Expiry window"))
                .accessibilityValue(expiryWindow.title)
                .accessibilityIdentifier("inventory.window")
                Text(L10n.text("Total")).textCase(.uppercase).bold().frame(maxWidth: .infinity)
                    .accessibilityHidden(true)
            }
            .font(.caption)
            .foregroundStyle(Color("SecondaryText"))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            GridRow {
                dashboardNumber(expired, color: Color("ErrorText"), label: L10n.text("Expired"), identifier: "inventory.expiredCount")
                dashboardNumber(upcoming, color: Color("WarningText"), label: expiryWindow.title, identifier: "inventory.upcomingCount")
                dashboardNumber(store.products.count, color: Color("AccentColor"), label: L10n.text("Total"), identifier: "inventory.totalCount")
            }
        }
    }

    private func summaryRow(_ title: String, count: Int, color: Color, identifier: String) -> some View {
        LabeledContent {
            Text("\(count)").bold().foregroundStyle(color)
        } label: {
            Text(title).textCase(.uppercase).bold()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title).accessibilityValue("\(count)")
        .accessibilityIdentifier(identifier)
    }

    private var listHeading: some View {
        Text(L10n.text("Use first"))
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("inventory.heading")
    }

    private var categoryMenu: some View {
        Menu {
            Picker(L10n.text("Category"), selection: $category) {
                Text(L10n.text("All")).tag(nil as ProductCategory?)
                ForEach(ProductCategory.allCases) { Text($0.title).tag(Optional($0)) }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                Text(category?.title ?? L10n.text("All"))
                #if os(iOS)
                    Image(systemName: "chevron.down").font(.caption2)
                #endif
            }.font(.subheadline)
        }
        .accessibilityLabel(L10n.text("Category") + ": " + (category?.title ?? L10n.text("All")))
        .accessibilityIdentifier("inventory.category")
    }

    private func dashboardNumber(_ count: Int, color: Color, label: String, identifier: String) -> some View {
        Text("\(count)")
            .font(.title.bold()).foregroundStyle(color)
            .monospacedDigit()
            .frame(maxWidth: .infinity)
            .accessibilityLabel(label).accessibilityValue("\(count)")
            .accessibilityIdentifier(identifier)
    }

}

private struct CloudSyncBanner: View {
    @EnvironmentObject private var store: ProductStore
    @EnvironmentObject private var preferences: CloudPreferences
    @State private var manuallyRefreshing = false
    @State private var evaluatedAt = Date()

    var body: some View {
        VStack(spacing: 0) {
            if store.storageConnection?.familyAccessEnded == true {
                FamilyAccessEndedView().padding(.horizontal, 16).padding(.vertical, 10)
                    .background(Color.orange.opacity(0.10))
            } else if let notice = store.cloudSyncNotice(at: max(evaluatedAt, Date())) {
                VStack(alignment: .leading, spacing: 5) {
                    Label(L10n.text(notice.titleKey), systemImage: notice.symbol)
                        .font(.subheadline.weight(.semibold))
                        .accessibilityIdentifier(notice == .offline ? "storage.offlineBanner" : "storage.syncTitle")
                    HStack(spacing: 10) {
                        Button(L10n.text("Update now")) {
                            manuallyRefreshing = true
                            Task { @MainActor in
                                defer { manuallyRefreshing = false }
                                preferences.refresh()
                                preferences.retryInitialArchiveIfNeeded()
                                await store.refreshCloudFromInventory()
                            }
                        }
                        .buttonStyle(.bordered).controlSize(.small)
                        .frame(minHeight: 44)
                        .disabled(manuallyRefreshing || !store.canRefreshCloud)
                        .accessibilityIdentifier("storage.refreshFromInventory")
                        if manuallyRefreshing || store.cloudExchangeStartedAt != nil {
                            ProgressView().controlSize(.small).accessibilityIdentifier("storage.syncProgress")
                        }
                        Spacer(minLength: 0)
                    }
                    DisclosureGroup(L10n.text("Details")) {
                        Text(L10n.text(notice.detailKey)).font(.caption).foregroundStyle(Color("SecondaryText"))
                        if let last = store.lastStorageSync {
                            Text(L10n.format("Last successful update: %@", last.formatted(date: .abbreviated, time: .shortened)))
                                .font(.caption2).foregroundStyle(Color("SecondaryText"))
                        }
                        if let error = store.storageMessage { Text(error).font(.caption).foregroundStyle(Color("SecondaryText")) }
                    }.font(.caption).accessibilityIdentifier("storage.syncDetails")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 8)
                .background((notice == .checking ? Color.teal : Color.orange).opacity(0.10))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("storage.syncBanner")
            }
        }
        .task(id: store.cloudNoticeDeadline) {
            guard let deadline = store.cloudNoticeDeadline else { return }
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) } catch { return }
            guard !Task.isCancelled else { return }
            evaluatedAt = Date()
        }
    }
}

private struct CloudInventoryRefresh: ViewModifier {
    let store: ProductStore
    @ViewBuilder
    func body(content: Content) -> some View {
        if store.cloudStorageRequested && !store.archiveReadBlocked {
            content.refreshable { [store] in await store.refreshCloudFromInventory() }
        } else {
            content
        }
    }
}

private struct InventoryDeletionBanner: View {
    @ObservedObject var session: ProductUndoSession
    let store: ProductStore
    let manager: UndoManager

    var body: some View {
        if let deletion = session.notice {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.text("Product deleted")).font(.subheadline.weight(.semibold))
                    Text(deletion.product.name).font(.caption).lineLimit(2)
                }.frame(maxWidth: .infinity, alignment: .leading)
                Button(L10n.text("Undo deletion")) {
                    if manager.canUndo { manager.undo() } else { Task { await store.undoDeletionAsync(deletion) } }
                }
                .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                .accessibilityIdentifier("inventory.undoDeletion")
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal).padding(.vertical, 8)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("inventory.deletionNotice")
        }
    }
}

#if os(iOS)
    private struct InventoryUndoResponder: UIViewRepresentable {
        @ObservedObject var session: ProductUndoSession
        let enabled: Bool

        func makeUIView(context: Context) -> ResponderView { ResponderView(manager: session.manager) }
        func updateUIView(_ view: ResponderView, context: Context) {
            let changed = view.focusRequest != session.focusRequest || view.enabled != enabled
            view.focusRequest = session.focusRequest
            view.enabled = enabled
            if changed { view.activateIfNeeded() }
        }

        final class ResponderView: UIView {
            let manager: UndoManager
            var focusRequest: UUID?
            var enabled = false
            init(manager: UndoManager) {
                self.manager = manager
                super.init(frame: .zero)
            }
            required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
            override var canBecomeFirstResponder: Bool { true }
            override var undoManager: UndoManager? { manager }
            override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .default }
            override func didMoveToWindow() {
                super.didMoveToWindow()
                activateIfNeeded()
            }
            func activateIfNeeded() {
                if !enabled {
                    if isFirstResponder { resignFirstResponder() }
                    return
                }
                guard manager.canUndo || manager.canRedo else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.enabled, self.window != nil else { return }
                    self.becomeFirstResponder()
                }
            }
            @objc func undoProductDeletion(_ sender: Any?) { if manager.canUndo { manager.undo() } }
            override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
                if action == #selector(undoProductDeletion(_:)) { return enabled && manager.canUndo }
                return super.canPerformAction(action, withSender: sender)
            }
        }
    }
#endif
