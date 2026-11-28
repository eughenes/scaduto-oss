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

struct ProductEditor: View {
    @EnvironmentObject private var store: ProductStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State var product: Product
    @AppStorage("privacy.externalLookupAllowed") private var externalLookupAllowed = false
    @AppStorage("privacy.externalLookupDecided") private var externalLookupDecided = false
    @State private var showingLookupPrivacy = false
    @State private var pendingPrivateLookup: String?
    @State private var saving = false
    @State private var expiryConfirmed: Bool
    @State private var usesDefaultReminder: Bool
    @State private var selectedCategory: ProductCategory?
    @State private var editorError: String?
    @State private var notificationMessage: String?
    @State private var barcode = ""
    @State private var scanMessage: String?
    @State private var suggestion: ScanSuggestion?
    @State private var nutritionDraft: NutritionLabelDraft?
    @State private var lookupID: String?
    @State private var activeLookupID: String?
    @State private var barcodeInFlight: String?
    @State private var automaticLookupCode: String?
    private var isLookingUp: Bool { activeLookupID != nil }
    @State private var localChoices: [Product] = []
    @State private var showingLocalChoices = false
    @State private var chosenLocalProduct: Product?
    #if os(iOS)
        @State private var photoSelection: PhotosPickerItem?
        @State private var showingCamera = false
        @State private var photoMessage: String?
        @State private var photoBusy = false
        @State private var remotePhotoURL: URL?
    #endif
    #if os(iOS)
        @State private var scanMode: ScanMode?
        @State private var pendingCapture: (String, ScanMode)?
    #endif

    init(product: Product, isExisting: Bool = false, isDuplicate: Bool = false) {
        var initial = product
        if initial.category == .subscription && initial.subscription == nil {
            initial.subscription = SubscriptionTerms(startDate: initial.expiry)
        }
        if !isExisting && !isDuplicate {
            initial.reminderEnabled = true
            let settings = ReminderSettings.load()
            initial.reminderDays = ReminderPolicy.defaultDays(
                expiry: initial.effectiveExpiry, preferredDays: settings.leadDays, hour: settings.hour, minute: settings.minute)
        }
        _expiryConfirmed = State(initialValue: isExisting || isDuplicate)
        _product = State(initialValue: initial)
        _usesDefaultReminder = State(initialValue: !isExisting && !isDuplicate)
        _selectedCategory = State(initialValue: isExisting || isDuplicate ? product.category : .food)
        _barcode = State(initialValue: product.barcode ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                categorySection
                if selectedCategory != nil {
                    identitySection
                    if product.category == .subscription {
                        SubscriptionFields(
                            terms: Binding(
                                get: { product.subscription ?? SubscriptionTerms(startDate: product.expiry) },
                                set: { product.subscription = $0 }))
                    }
                    #if os(iOS)
                        photoSection
                    #endif
                    productDetails
                    if product.category != .subscription {
                        Section {
                            Stepper(L10n.count("duration_days", product.useWithinDays), value: $product.useWithinDays, in: 1...730)
                                .accessibilityIdentifier("product.useWithinDays")
                            HStack {
                                TextField(L10n.text("Number of days"), value: $product.useWithinDays, format: .number)
                                    #if os(iOS)
                                        .keyboardType(.numberPad)
                                    #endif
                                    .frame(maxWidth: 100).accessibilityIdentifier("product.durationInput")
                                Spacer()
                                Menu(L10n.text("Common durations")) {
                                    ForEach([3, 7, 14, 30, 90, 180, 365], id: \.self) { days in
                                        Button(L10n.count("duration_days", days)) { product.useWithinDays = days }
                                    }
                                }.accessibilityIdentifier("product.durationPresets")
                            }
                            if !(1...730).contains(product.useWithinDays) {
                                Label(
                                    L10n.text("Enter a duration from 1 to 730 days to save."), systemImage: "exclamationmark.circle"
                                )
                                .font(.footnote).foregroundStyle(Color("ErrorText")).accessibilityIdentifier("product.durationValidation")
                            }
                            Toggle(
                                L10n.text("Opened or activated"),
                                isOn: Binding(get: { product.openedOn != nil }, set: { product.openedOn = $0 ? Date() : nil })
                            )
                            .accessibilityIdentifier("product.opened")
                            if product.openedOn != nil {
                                ExplicitDateField(
                                    title: "Opening / activation date",
                                    selection: Binding(get: { product.openedOn ?? Date() }, set: { product.openedOn = $0 }),
                                    latestDate: Date(), identifier: "product.openedOn")
                                LabeledContent(
                                    L10n.text("Use by"),
                                    value: product.effectiveExpiry.formatted(date: .abbreviated, time: .omitted))
                            }
                        } header: {
                            Text(L10n.text("After opening"))
                        } footer: {
                            Text(
                                L10n.text(
                                    "You can set the duration while the package is still closed. The countdown starts only from the opening date; the earlier expiry still applies."
                                ))
                        }
                    }
                    Section {
                        Toggle(L10n.text("Remind me before expiry"), isOn: $product.reminderEnabled)
                            .accessibilityIdentifier("product.reminderEnabled")
                        if product.reminderEnabled {
                            Stepper(
                                L10n.count("reminder_days", product.reminderDays),
                                value: Binding(
                                    get: { product.reminderDays },
                                    set: {
                                        usesDefaultReminder = false
                                        product.reminderDays = $0
                                    }), in: 0...30
                            )
                            .accessibilityIdentifier("product.reminderDays")
                            if let date = ReminderPolicy.notificationDate(
                                expiry: product.effectiveExpiry, daysBefore: product.reminderDays, hour: ReminderSettings.load().hour,
                                minute: ReminderSettings.load().minute)
                            {
                                LabeledContent(L10n.text("Scheduled reminder"), value: date.formatted(date: .abbreviated, time: .shortened))
                            } else {
                                Text(L10n.text("There are no future reminder times for this expiry date.")).font(.footnote).foregroundStyle(Color("SecondaryText"))
                            }
                        }
                    } header: {
                        Text(L10n.text("Reminders"))
                    } footer: {
                        Text(
                            L10n.format(
                                "Reminder at %@ on the selected day, if still in the future. The nearest 64 reminders are scheduled. All expiry dates remain visible in the list.",
                                ReminderSettings.load().formattedTime()
                            ))
                    }
                    metadataSection
                    Section(L10n.text("Notes")) {
                        EditableTextField(L10n.text("Quantity, packaging or other information"), text: $product.notes, axis: .vertical).lineLimit(
                            3...6).accessibilityIdentifier("product.notes")
                    }
                }
                if let notificationMessage { Section { Text(notificationMessage).foregroundStyle(Color("SecondaryText")) } }
                if let error = editorError { Section { Text(error).foregroundStyle(Color("ErrorText")).accessibilityIdentifier("product.error") } }
            }
            .safeAreaInset(edge: .top) {
                if let scanMessage { ScanFeedbackBanner(message: scanMessage) { self.scanMessage = nil } }
            }
            #if os(iOS)
                .scrollDismissesKeyboard(.interactively)
            #endif
            .accessibilityIdentifier("product.form")
            .disabled(saving || store.isInventoryReadOnly)
            .safeAreaInset(edge: .top, spacing: 0) {
                if store.isInventoryReadOnly {
                    Label(FamilyFailure.readOnly.localizedDescription, systemImage: "pencil.slash")
                        .font(.subheadline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                        .background(Color.orange.opacity(0.12))
                        .accessibilityIdentifier("product.readOnly")
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    save(addAnother: true)
                } label: {
                    Text(L10n.text("Save + New"))
                        .frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("product.saveAndNew")
                .disabled(!canSave)
                .frame(maxWidth: 500)
                .padding(.horizontal).padding(.vertical, 8)
                .frame(maxWidth: .infinity).background(.bar)
            }
            .navigationTitle(
                store.products.contains(where: { $0.id == product.id }) ? L10n.text("Edit product") : L10n.text("New product")
            )
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L10n.text("Cancel")) { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("Save")) { save() }.disabled(!canSave).accessibilityIdentifier("product.save")
                }
            }
        }
        #if os(macOS)
            .formStyle(.grouped)
            .frame(minWidth: 560, idealWidth: 680, minHeight: 480, idealHeight: 640)
        #endif
        .tint(Color("AccentColor"))
        .alert(L10n.text("Search online product databases?"), isPresented: $showingLookupPrivacy) {
            Button(L10n.text("privacy.online_search.keep_local"), role: .cancel) {
                externalLookupDecided = true
                externalLookupAllowed = false
                pendingPrivateLookup = nil
            }
            Button(L10n.text("Allow online search")) {
                externalLookupAllowed = true
                externalLookupDecided = true
                if pendingPrivateLookup == barcode { lookupID = UUID().uuidString }
                pendingPrivateLookup = nil
            }
        } message: {
            Text(
                L10n.text(
                    "The food barcode and language are sent to Open Food Facts, which also receives your IP address. Your photos and expiry dates stay in your archive. You can change this choice in Privacy settings."
                ))
        }
        .sheet(item: $nutritionDraft) { draft in
            NutritionLabelReview(text: draft.text, existing: product.details?.nutrition) { nutrition in
                guard selectedCategory == .food else { return }
                var details = product.details ?? ProductDetails()
                details.nutrition = nutrition.isEmpty ? nil : nutrition
                product.details = details
            }
        }
        .sheet(item: $suggestion) { proposal in
            ScanSuggestionView(suggestion: proposal) { accepted in
                guard selectedCategory != nil else { return }
                if let template = accepted.localTemplate { applyLocal(template) }
                if let name = accepted.name {
                    product.name = name
                    if let sourceName = accepted.sourceName, accepted.localTemplate == nil {
                        product.details = product.category == .food ? accepted.details : accepted.details?.excludingFoodInformation
                        product.dataSourceName = sourceName
                        product.openFoodFactsAttribution = accepted.attributionURL != nil
                    }
                }
                #if os(iOS)
                    if let url = accepted.imageURL, product.photoID == nil { remotePhotoURL = url }
                #endif
                if let expiry = accepted.expiry {
                    product.expiry = expiry
                    expiryConfirmed = true
                }
            }
        }
        #if os(iOS)
            .onChange(of: scanMode) { _, mode in
                if mode != nil {
                    automaticLookupCode = nil
                    lookupID = nil
                }
            }
            .sheet(
                item: $scanMode,
                onDismiss: {
                    if let pendingCapture {
                        self.pendingCapture = nil
                        handleCapture(pendingCapture.0, mode: pendingCapture.1)
                    }
                }
            ) { mode in
                ProductScanner(mode: mode) { value in
                    pendingCapture = (value, mode)
                    scanMode = nil
                }
            }
        #endif
        .sheet(
            isPresented: $showingLocalChoices,
            onDismiss: {
                if let chosen = chosenLocalProduct {
                    chosenLocalProduct = nil
                    proposeLocal(chosen)
                }
            }
        ) {
            NavigationStack {
                List(localChoices) { candidate in
                    Button {
                        chosenLocalProduct = candidate
                        showingLocalChoices = false
                    } label: {
                        HStack {
                            ProductThumbnail(product: candidate)
                            Text(candidate.name)
                            Spacer()
                            Text(candidate.barcode ?? "").font(.caption)
                        }
                    }
                }
                .navigationTitle(L10n.text("Saved products"))
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(L10n.text("Cancel")) { showingLocalChoices = false } } }
            }
        }
        #if os(iOS)
            .fullScreenCover(isPresented: $showingCamera) {
                ProductCamera { image in receiveCameraPhoto(image) }
                    .ignoresSafeArea()
            }
            .task(id: photoSelection) {
                guard let selection = photoSelection else { return }
                photoBusy = true
                defer { photoBusy = false }
                do {
                    guard let data = try await selection.loadTransferable(type: Data.self) else { throw SourceError.invalidResponse }
                    try Task.checkCancellation()
                    receivePhoto(data)
                } catch is CancellationError {} catch {
                    photoMessage = L10n.text("Unable to load the photo. Choose another image or try again.")
                }
            }
            .task(id: remotePhotoURL) {
                guard externalLookupAllowed, let url = remotePhotoURL else { return }
                photoBusy = true
                defer { photoBusy = false }
                do {
                    let id = try await ProductPhotos.download(url)
                    try Task.checkCancellation()
                    product.photoID = id
                    product.photoFromOpenFoodFacts = true
                } catch is CancellationError {} catch {
                    photoMessage = L10n.text("Photo unavailable. You can still use the product information.")
                }
            }
        #endif
        .interactiveDismissDisabled(saving)
        .onChange(of: product.effectiveExpiry) { _, expiry in
            if usesDefaultReminder {
                product.reminderDays = ReminderPolicy.defaultDays(
                    expiry: expiry, preferredDays: ReminderSettings.load().leadDays, hour: ReminderSettings.load().hour,
                    minute: ReminderSettings.load().minute)
            }
        }
        .onChange(of: selectedCategory) { old, category in
            scanMessage = nil
            automaticLookupCode = nil
            lookupID = nil
            suggestion = nil
            nutritionDraft = nil
            #if os(iOS)
                scanMode = nil
                pendingCapture = nil
                remotePhotoURL = nil
            #endif
            guard let category else { return }
            if old != category {
                product.catalogID = nil
                barcode = ""
                product.barcode = nil
                product.details = nil
                product.dataSourceName = nil
                product.openFoodFactsAttribution = nil
                if product.photoFromOpenFoodFacts == true {
                    product.photoID = nil
                    product.photoFromOpenFoodFacts = nil
                }
            }
            product.category = category
            if category == .subscription {
                product.openedOn = nil
                product.subscription = product.subscription ?? SubscriptionTerms(startDate: Date())
            } else {
                product.subscription = nil
            }
        }
        .onChange(of: product.category) { _, category in
            if category != .food {
                product.details = product.details?.excludingFoodInformation
                nutritionDraft = nil
            }
        }
        .task(id: automaticLookupCode) {
            guard let code = automaticLookupCode else { return }
            do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
            guard !Task.isCancelled, selectedCategory == .food, code == barcode else { return }
            requestLookup()
        }
        .task(id: lookupID) {
            guard let requestID = lookupID else { return }
            await lookupBarcode(requestID: requestID)
        }
    }

    private var defaultCurrency: String { Locale.current.currency?.identifier ?? "EUR" }

    private var metadataSection: some View {
        Section {
            EditableTextField(
                L10n.text(product.category == .subscription ? "Provider (optional)" : "Manufacturer (optional)"),
                text: Binding(get: { product.manufacturer ?? "" }, set: { product.manufacturer = $0.isEmpty ? nil : $0 }))
                .accessibilityIdentifier("product.manufacturer")
            TextField(
                L10n.text(product.category == .subscription ? "Cost per period" : "Price paid per pack"),
                value: $product.purchasePrice,
                format: PriceFormatStyle(locale: locale))
            Picker(
                L10n.text("Currency"),
                selection: Binding(get: { product.priceCurrency ?? defaultCurrency }, set: { product.priceCurrency = $0 })
            ) {
                ForEach(
                    Array(
                        Set([defaultCurrency, product.priceCurrency ?? defaultCurrency, "EUR", "USD", "GBP", "CHF", "CAD", "AUD", "JPY"])
                    ).sorted(), id: \.self
                ) { Text($0).tag($0) }
            }
        } header: {
            Text(L10n.text(product.category == .subscription ? "Service and cost" : "Purchase and manufacturer details"))
        } footer: {
            Text(
                L10n.text(
                    product.category == .subscription
                        ? "The optional cost applies to one paid period and is entered by you."
                        : "Manufacturer and price are optional and entered by you. The brand is not necessarily the manufacturer. Prices vary by shop and date."
                ))
        }
    }

    private var categorySection: some View {
        Section {
            Picker(L10n.text("Category"), selection: $selectedCategory) {
                if selectedCategory == nil { Text(L10n.text("Choose category")).tag(nil as ProductCategory?) }
                ForEach(ProductCategory.allCases) { category in
                    Label(category.title, systemImage: category.symbol).tag(Optional(category))
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("product.category")
        } footer: {
            if selectedCategory == nil { Text(L10n.text("Choose a category first to display the product fields.")) }
        }
    }

    private var identitySection: some View {
        Section {
            if product.category == .food {
                HStack(spacing: 4) {
                    EditableTextField(L10n.text("Barcode (you can also type it)"), text: Binding(get: { barcode }, set: { changeBarcode($0) }))
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("product.barcode")
                        .onSubmit { requestLookup() }
                    #if os(iOS)
                        iconAction("Scan barcode", symbol: "barcode.viewfinder") { scanMode = .barcode }
                    #endif
                    if isLookingUp || automaticLookupCode != nil {
                        ProgressView().frame(width: 44)
                    } else {
                        iconAction("Search sources", symbol: "magnifyingglass") { requestLookup() }
                            .disabled(!BarcodeParser.isValidGTIN(barcode))
                    }
                }
            }
            HStack(spacing: 4) {
                EditableTextField(L10n.text(product.category == .subscription ? "Subscription name" : "Product name"), text: $product.name)
                    .accessibilityIdentifier("product.name")
                #if os(iOS)
                    iconAction("Scan name", symbol: "text.viewfinder") { scanMode = .name }
                #endif
                iconAction("Reuse a saved product", symbol: "clock.arrow.circlepath") { findLocal() }
                    .disabled(
                        product.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            && !(product.category == .food && BarcodeParser.isValidGTIN(barcode)))
            }
            EditableTextField(
                L10n.text(product.category == .subscription ? "Reference (optional)" : "Location (e.g. fridge, cabinet)"),
                text: $product.location)
                .accessibilityIdentifier("product.location")
            if product.category != .subscription {
                HStack(spacing: 4) {
                    ExplicitDateField(
                        title: "Printed expiry date", selection: $product.expiry, identifier: "product.expiry",
                        placeholder: expiryConfirmed ? nil : "Not set", onCommit: { expiryConfirmed = true })
                    #if os(iOS)
                        iconAction("Scan expiry date", symbol: "viewfinder") { startExpiryScan() }
                    #endif
                }
            }
            if product.category != .subscription && !expiryConfirmed {
                Text(L10n.text("Set or confirm the expiry date to save the product."))
                    .font(.footnote).foregroundStyle(Color("SecondaryText")).accessibilityIdentifier("product.expiryValidation")
            }
            if let source = product.dataSourceName {
                Text(L10n.format("Data from %@. Check the packaging.", source)).font(.footnote).foregroundStyle(Color("SecondaryText"))
            }
            if product.openFoodFactsAttribution == true {
                Link("Open Food Facts · ODbL", destination: URL(string: "https://world.openfoodfacts.org/terms-of-use")!).font(.footnote)
            }
        } header: {
            Text(L10n.text("Product"))
        } footer: {
            if product.category == .food {
                Text(
                    L10n.text(
                        "Scan or enter the barcode: search starts automatically after a short pause. The icons beside the fields scan the name and expiry separately."
                    ))
            }
        }
    }

    private var productDetails: some View {
        ProductDetailsSections(
            details: product.details ?? ProductDetails(), isFood: product.category == .food,
            showSourceNotice: product.dataSourceName != nil,
            onScanNutrition: nutritionScanAction,
            onEnterNutrition: { nutritionDraft = NutritionLabelDraft(text: "") },
            ingredientsText: foodDetailText(\.ingredients), allergensText: foodDetailText(\.allergens))
    }

    private func foodDetailText(_ keyPath: WritableKeyPath<ProductDetails, String?>) -> Binding<String> {
        Binding(
            get: { product.details?[keyPath: keyPath] ?? "" },
            set: { value in
                var details = product.details ?? ProductDetails()
                details[keyPath: keyPath] = value.isEmpty ? nil : value
                product.details = details
            })
    }

    private var nutritionScanAction: (() -> Void)? {
        #if os(iOS)
            {
                scanMode = .nutrition
            }
        #else
            nil
        #endif
    }

    private func iconAction(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(L10n.text(title), systemImage: symbol)
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(L10n.text(title))
    }

    private func requestLookup() {
        guard selectedCategory == .food, BarcodeParser.isValidGTIN(barcode) else { return }
        automaticLookupCode = nil
        guard !isLookingUp || barcodeInFlight != barcode else { return }
        lookupID = UUID().uuidString
    }

    private func changeBarcode(_ input: String, automaticallySearch: Bool = true) {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value != barcode else { return }
        scanMessage = nil
        automaticLookupCode = nil
        lookupID = nil
        product.catalogID = nil
        #if os(iOS)
            remotePhotoURL = nil
            if product.photoFromOpenFoodFacts == true {
                product.photoID = nil
                product.photoFromOpenFoodFacts = nil
            }
        #endif
        barcode = value
        product.details = nil
        product.dataSourceName = nil
        product.openFoodFactsAttribution = nil
        if automaticallySearch, selectedCategory == .food, BarcodeParser.isValidGTIN(value) { automaticLookupCode = value }
    }

    #if os(iOS)
        private func startExpiryScan() {
            scanMode = .expiry
        }

        private func handleCapture(_ value: String, mode: ScanMode) {
            guard selectedCategory != nil else { return }
            scanMessage = nil
            switch mode {
            case .barcode:
                guard selectedCategory == .food else { return }
                guard let parsed = BarcodeParser.parse(value) else {
                    scanMessage = SourceError.invalidCode.localizedDescription
                    return
                }
                changeBarcode(parsed.gtin, automaticallySearch: false)
                let matches = store.localMatches(barcode: parsed.gtin, name: "", category: product.category)
                if matches.count == 1, let existing = matches.first {
                    proposeLocal(existing, expiry: parsed.expiry)
                } else if matches.count > 1 {
                    localChoices = matches
                    showingLocalChoices = true
                } else {
                    if let expiry = parsed.expiry {
                        product.expiry = expiry
                        expiryConfirmed = true
                    }
                    lookupID = UUID().uuidString
                }
            case .name:
                let name = String(value.prefix(300))
                let matches = store.localMatches(barcode: nil, name: name, category: product.category)
                if matches.count == 1 {
                    proposeLocal(matches[0])
                } else if matches.count > 1 {
                    localChoices = matches
                    showingLocalChoices = true
                } else {
                    suggestion = ScanSuggestion(name: name)
                }
            case .nutrition:
                guard product.category == .food else { return }
                nutritionDraft = NutritionLabelDraft(text: value)
            case .expiry:
                let dates = ExpiryParser.candidates(in: value)
                guard let first = dates.first else {
                    scanMessage = L10n.text("No complete date recognized. Move the camera closer or enter the date manually.")
                    return
                }
                suggestion = ScanSuggestion(expiry: first, dateCandidates: dates, recognizedDateText: value)
            }
        }
    #endif

    private func lookupBarcode(requestID: String) async {
        guard !Task.isCancelled, lookupID == requestID, selectedCategory == .food, BarcodeParser.isValidGTIN(barcode) else { return }
        let requestedCode = barcode
        activeLookupID = requestID
        barcodeInFlight = requestedCode
        scanMessage = nil
        defer {
            if activeLookupID == requestID {
                activeLookupID = nil
                barcodeInFlight = nil
            }
        }
        let matches = store.localMatches(barcode: barcode, name: "", category: product.category)
        if matches.count == 1, let existing = matches.first {
            proposeLocal(existing)
            return
        }
        if matches.count > 1 {
            localChoices = matches
            showingLocalChoices = true
            return
        }
        guard externalLookupAllowed else {
            if !externalLookupDecided {
                pendingPrivateLookup = requestedCode
                showingLookupPrivacy = true
            } else {
                scanMessage = L10n.text(
                    "Online search is off. Enable it in Settings → Privacy or enter the details manually.")
            }
            return
        }
        do {
            let result: ProductLookupResult?
                result = try await ProductLookupService.shared.lookup(requestedCode)
            guard !Task.isCancelled, selectedCategory == .food, barcode == requestedCode else { return }
            if let result {
                suggestion = ScanSuggestion(
                    name: result.name, details: result.details, sourceName: result.sourceName, attributionURL: result.attributionURL,
                    isFood: product.category == .food, imageURL: result.imageURL)
            } else {
                scanMessage = L10n.text("Product not found. Scan the name or enter it manually.")
            }
        } catch is CancellationError {} catch { if !Task.isCancelled { scanMessage = error.localizedDescription } }
    }

    private var importingPhoto: Bool {
        #if os(iOS)
            photoBusy
        #else
            false
        #endif
    }

    private func proposeLocal(_ template: Product, expiry: Date? = nil) {
        suggestion = ScanSuggestion(
            name: template.name, details: template.details, expiry: expiry,
            sourceName: L10n.text("Local archive"), isFood: product.category == .food,
            localTemplate: template)
    }

    private func applyLocal(_ template: Product) {
        let identity = ProductIdentity(template, id: template.catalogID ?? UUID())
        product = identity.applying(to: product)
        barcode = template.barcode ?? ""
    }

    private func findLocal() {
        let matches = store.localMatches(barcode: product.category == .food ? barcode : nil, name: product.name, category: product.category)
        if matches.count == 1 {
            proposeLocal(matches[0])
        } else if matches.count > 1 {
            localChoices = matches
            showingLocalChoices = true
        } else {
            scanMessage = L10n.text("No matching product in the local archive.")
        }
    }

    #if os(iOS)
        private var photoSection: some View {
            Section {
                HStack(spacing: 8) {
                    ProductThumbnail(product: product, size: 56)
                    Spacer(minLength: 0)
                    PhotosPicker(selection: $photoSelection, matching: .images, photoLibrary: .shared()) {
                        Label(L10n.text("Choose photo"), systemImage: "photo")
                            .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                    }.buttonStyle(.borderless).disabled(photoBusy).help(L10n.text("Choose photo"))
                    iconAction("Take photo", symbol: "camera") { Task { await openCamera() } }
                        .disabled(photoBusy || !UIImagePickerController.isSourceTypeAvailable(.camera))
                    if product.photoID != nil {
                        iconAction("Use category icon", symbol: "arrow.uturn.backward") {
                            remotePhotoURL = nil
                            product.photoID = nil
                            product.photoFromOpenFoodFacts = nil
                        }.disabled(photoBusy)
                    }
                }
                if photoBusy { ProgressView() }
                if let photoMessage { Text(photoMessage).font(.footnote).foregroundStyle(Color("SecondaryText")) }
                if product.photoFromOpenFoodFacts == true {
                    Link("Photo: Open Food Facts · CC BY-SA", destination: URL(string: "https://world.openfoodfacts.org/terms-of-use")!)
                        .font(.footnote)
                }
            } header: {
                Text(L10n.text("Product photo"))
            } footer: {
                Text(L10n.text("Photo shared between packages of the same product and synced when the archive uses cloud storage."))
            }
        }
        private func receiveCameraPhoto(_ image: UIImage) {
            photoBusy = true
            Task { @MainActor in
                defer { photoBusy = false }
                do {
                    let pixels = try await PhotoPreparation.thumbnail(image, maxPixel: 600)
                    guard let data = UIImage(cgImage: pixels).jpegData(compressionQuality: 0.9) else { throw SourceError.invalidResponse }
                    receivePhoto(data)
                } catch {
                    photoMessage = L10n.text("Unable to load the photo. Choose another image or try again.")
                }
            }
        }

        private func receivePhoto(_ data: Data) {
            do {
                product.photoID = try ProductPhotos.store(data)
                product.photoFromOpenFoodFacts = false
                photoMessage = nil
                remotePhotoURL = nil
                store.notifyPhotoCacheChanged()
            } catch { photoMessage = L10n.text("Unable to load the photo. Choose another image or try again.") }
        }
        private func openCamera() async {
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            var permitted = status == .authorized
            if status == .notDetermined { permitted = await AVCaptureDevice.requestAccess(for: .video) }
            if permitted {
                automaticLookupCode = nil
                lookupID = nil
                // The focused field can otherwise keep its keyboard over the camera.
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                showingCamera = true
            } else {
                photoMessage = L10n.text("Allow camera access in iOS Settings.")
            }
        }
    #endif

    private var canSave: Bool {
        (product.category == .subscription || expiryConfirmed) && (1...730).contains(product.useWithinDays) && selectedCategory != nil
            && !product.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !saving && !isLookingUp
            && automaticLookupCode == nil && !importingPhoto && !store.isInventoryReadOnly
    }

    private func startNextProduct() {
        let next = Product.newEntry(category: product.category, location: product.location)
        automaticLookupCode = nil
        lookupID = nil
        activeLookupID = nil
        barcodeInFlight = nil
        barcode = ""
        localChoices = []
        chosenLocalProduct = nil
        suggestion = nil
        nutritionDraft = nil
        scanMessage = nil
        #if os(iOS)
            photoSelection = nil
            remotePhotoURL = nil
            photoMessage = nil
            pendingCapture = nil
            scanMode = nil
        #endif
        product = next
        selectedCategory = next.category
        usesDefaultReminder = true
        expiryConfirmed = false
    }

    private func save(addAnother: Bool = false) {
        guard canSave else { return }
        editorError = nil
        if let price = product.purchasePrice, !price.isFinite || price < 0 {
            editorError = L10n.text("Enter a valid price of zero or more.")
            return
        }
        if product.category == .subscription {
            guard let terms = product.subscription, terms.isValid, let due = terms.dueDate() else {
                editorError = L10n.text("Check the subscription dates and periods.")
                return
            }
            product.expiry = due
        }
        if product.purchasePrice != nil && product.priceCurrency == nil { product.priceCurrency = defaultCurrency }
        product.barcode = product.category == .food && BarcodeParser.isValidGTIN(barcode) ? barcode : nil
        product.name = product.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if usesDefaultReminder {
            product.reminderDays = ReminderPolicy.defaultDays(
                expiry: product.effectiveExpiry, preferredDays: ReminderSettings.load().leadDays, hour: ReminderSettings.load().hour,
                minute: ReminderSettings.load().minute)
        }
        saving = true
        Task { @MainActor in
            defer { saving = false }
            if product.reminderEnabled {
                do {
                    let granted = try await NotificationAccess.requestPermission()
                    if !granted {
                        notificationMessage = L10n.text(
                            "Notifications are not authorized. Your reminder preference stays saved: enable notifications in the device settings."
                        )
                    }
                } catch {
                    notificationMessage = L10n.format("Could not enable notifications: %@", error.localizedDescription)
                }
            }
            guard await store.saveAsync(product) else {
                editorError = store.errorMessage
                store.errorMessage = nil
                return
            }
            await NotificationAccess.shared.refresh(products: store.products)
            if addAnother { startNextProduct() } else { dismiss() }
        }
    }

}

/// Date edits are committed only with Done; cancelling leaves the product untouched.
struct ExplicitDateField: View {
    let title: String
    @Binding var selection: Date
    var latestDate: Date? = nil
    var identifier = "date.field"
    var placeholder: String? = nil
    var onCommit: () -> Void = {}
    @State private var showingCalendar = false

    var body: some View {
        Button {
            showingCalendar = true
        } label: {
            HStack {
                Text(L10n.text(title)).foregroundStyle(.primary)
                Spacer()
                if let placeholder {
                    Text(L10n.text(placeholder)).foregroundStyle(Color("SecondaryText"))
                } else {
                    Text(selection, format: .dateTime.day().month(.abbreviated).year()).multilineTextAlignment(.trailing)
                }
            }.contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier(identifier)
        .accessibilityValue(L10n.text(placeholder == nil ? "Confirmed" : "Required"))
        .sheet(isPresented: $showingCalendar) {
            ExplicitDateSelection(title: title, selection: $selection, latestDate: latestDate, onCommit: onCommit)
                .interactiveDismissDisabled()
                #if os(iOS)
                    .presentationDetents([.height(520), .large])
                #endif
        }
    }
}

private struct ExplicitDateSelection: View {
    let title: String
    @Binding var selection: Date
    let latestDate: Date?
    let onCommit: () -> Void
    @State private var draft: Date
    @Environment(\.dismiss) private var dismiss

    init(title: String, selection: Binding<Date>, latestDate: Date?, onCommit: @escaping () -> Void) {
        self.title = title
        _selection = selection
        self.latestDate = latestDate
        self.onCommit = onCommit
        _draft = State(initialValue: selection.wrappedValue)
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    Text(draft, format: .dateTime.day().month(.wide).year()).font(.headline)
                        .accessibilityIdentifier("date.preview")
                    if let latestDate {
                        DatePicker(L10n.text(title), selection: $draft, in: ...latestDate, displayedComponents: .date)
                            .datePickerStyle(.graphical)
                    } else {
                        DatePicker(L10n.text(title), selection: $draft, displayedComponents: .date)
                            .datePickerStyle(.graphical)
                    }
                }.padding()
            }
            .navigationTitle(L10n.text(title))
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("Cancel")) { dismiss() }.accessibilityIdentifier("date.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("Confirm")) {
                        selection = draft
                        onCommit()
                        dismiss()
                    }.accessibilityIdentifier("date.confirm")
                }
            }
        }
        #if os(macOS)
            .frame(minWidth: 380, minHeight: 440)
        #endif
    }
}

private struct SubscriptionFields: View {
    @Binding var terms: SubscriptionTerms
    var body: some View {
        Section {
            ExplicitDateField(title: "Start date", selection: $terms.startDate, identifier: "subscription.start")
            SubscriptionPeriodFields(title: "Paid period", period: $terms.billingPeriod, identifier: "subscription.billing")
            Toggle(L10n.text("Automatic renewal"), isOn: Binding(get: { terms.autoRenew }, set: { terms = terms.settingAutoRenew($0) }))
                .accessibilityIdentifier("subscription.autoRenew")
            if !terms.autoRenew, terms.finalDueDate != nil {
                ExplicitDateField(
                    title: "Final expiry date",
                    selection: Binding(get: { terms.finalDueDate ?? terms.dueDate() ?? terms.startDate }, set: { terms.finalDueDate = $0 }),
                    identifier: "subscription.finalDue")
            }
            Toggle(
                L10n.text("Initial free trial"),
                isOn: Binding(
                    get: { terms.trialPeriod != nil },
                    set: {
                        terms.trialPeriod = $0 ? SubscriptionPeriod(count: 7, unit: .day) : nil
                    })
            ).accessibilityIdentifier("subscription.trial")
            if terms.trialPeriod != nil {
                SubscriptionPeriodFields(
                    title: "Free trial duration",
                    period: Binding(
                        get: { terms.trialPeriod ?? SubscriptionPeriod(count: 7, unit: .day) }, set: { terms.trialPeriod = $0 }),
                    identifier: "subscription.trialPeriod")
                if let end = terms.trialEnd() {
                    LabeledContent(L10n.text("Free trial ends"), value: end.formatted(date: .abbreviated, time: .omitted))
                }
                if !terms.autoRenew, let final = terms.finalDueDate, let trial = terms.trialEnd(),
                    Calendar.current.startOfDay(for: final) <= Calendar.current.startOfDay(for: trial)
                {
                    Text(L10n.text("The final expiry date is on or before the end of the free trial."))
                        .font(.footnote).foregroundStyle(Color("SecondaryText"))
                } else {
                    Text(
                        L10n.text(
                            "The first paid period starts when the trial ends. Automatic renewal indicates whether further paid periods follow."
                        )
                    )
                    .font(.footnote).foregroundStyle(Color("SecondaryText"))
                }
            }
            if let due = terms.dueDate() {
                LabeledContent(L10n.text("Next due date"), value: due.formatted(date: .abbreviated, time: .omitted))
                    .accessibilityIdentifier("subscription.due")
            }
        } header: {
            Text(L10n.text("Subscription"))
        } footer: {
            Text(
                L10n.text(
                    "Enter the service terms. The app updates renewal dates; it does not manage payments, activation, or cancellation."
                ))
        }
    }
}

private struct SubscriptionPeriodFields: View {
    let title: String
    @Binding var period: SubscriptionPeriod
    let identifier: String
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.text(title)).font(.subheadline).foregroundStyle(Color("SecondaryText"))
            Stepper(value: Binding(get: { period.count }, set: { period.count = min(max($0, 1), 1000) }), in: 1...1000) {
                HStack {
                    Text(L10n.text("Number"))
                    Spacer()
                    TextField(
                        L10n.text("Number"), value: Binding(get: { period.count }, set: { period.count = min(max($0, 1), 1000) }),
                        format: .number.grouping(.never)
                    )
                    .multilineTextAlignment(.trailing).frame(width: 70)
                    #if os(iOS)
                        .keyboardType(.numberPad)
                    #endif
                    .accessibilityIdentifier(identifier + ".count")
                }
            }.accessibilityIdentifier(identifier + ".stepper")
            Picker(L10n.text("Unit"), selection: $period.unit) {
                ForEach(SubscriptionUnit.allCases) { Text($0.title).tag($0) }
            }.accessibilityIdentifier(identifier + ".unit")
        }
    }
}

private struct ScanFeedbackBanner: View {
    let message: String
    let dismiss: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle.fill").foregroundStyle(Color("WarningText")).font(.title3)
            Text(message).font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("product.scanNoticeText")
            Button(action: dismiss) { Image(systemName: "xmark").frame(width: 44, height: 44) }
                .buttonStyle(.borderless).accessibilityLabel(L10n.text("Dismiss notice"))
                .accessibilityIdentifier("product.dismissScanNotice")
        }
        .padding(12)
        .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal).padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("product.scanNotice")
    }
}

// Keep text selection attached to each field across draft updates.
struct EditableTextField: View {
    let title: String
    @Binding var text: String
    let axis: Axis

    init(_ title: String, text: Binding<String>, axis: Axis = .horizontal) {
        self.title = title
        _text = text
        self.axis = axis
    }

    var body: some View {
        #if os(iOS)
            if axis == .horizontal {
                SingleLineSelectedTextField(title: title, text: $text)
            } else {
                SelectedTextField(title: title, text: $text, axis: axis)
            }
        #else
            if #available(macOS 15.0, *) {
                SelectedTextField(title: title, text: $text, axis: axis)
            } else {
                TextField(title, text: $text, axis: axis)
            }
        #endif
    }
}

#if os(iOS)
private struct SingleLineSelectedTextField: View {
    let title: String
    @Binding var text: String
    @State private var selection: TextSelection?

    var body: some View {
        // Use the single-line overload so native horizontal selection scrolling
        // remains available while SwiftUI retains the insertion point.
        TextField(title, text: $text, selection: $selection)
    }
}
#endif

@available(macOS 15.0, *)
private struct SelectedTextField: View {
    let title: String
    @Binding var text: String
    let axis: Axis
    @State private var selection: TextSelection?

    var body: some View {
        TextField(title, text: $text, selection: $selection, axis: axis)
    }
}
