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

#if os(iOS)
    import AVFoundation
    import VisionKit
    import Vision
    import ImageIO

    enum ScanMode: String, Identifiable {
        case barcode, name, expiry, nutrition
        var id: String { rawValue }
        var title: String {
            switch self {
            case .barcode: return L10n.text("Scan barcode")
            case .name: return L10n.text("Scan name")
            case .expiry: return L10n.text("Scan expiry date")
            case .nutrition: return L10n.text("Scan nutrition facts")
            }
        }
    }

    struct ProductScanner: View {
        let mode: ScanMode
        let onCapture: (String) -> Void
        @Environment(\.dismiss) private var dismiss
        @Environment(\.scenePhase) private var scenePhase
        @State private var ready = false
        @State private var cameraGranted = false
        @State private var error: String?
        @State private var retryRequest = 0
        @State private var showingPhotoCamera = false
        @State private var pendingPhoto: UIImage?
        @State private var nutritionPhoto: NutritionPhoto?
        @State private var nutritionResult: String?

        var body: some View {
            NavigationStack {
                VStack(spacing: 12) {
                    Text(
                        L10n.text(
                            mode == .expiry
                                ? "Frame and tap the expiry date. You can review it before applying it."
                                : mode == .nutrition
                                    ? "Tap highlighted text to read the nutrients. To select a crop, tap Photograph nutrition label and take a photo with the camera."
                                    : "Frame and tap the code or text. Recognition runs on your device.")
                    )
                    .font(.subheadline).padding(.horizontal)
                    if let error {
                        ScannerErrorNotice(message: error)
                        Button(L10n.text("Retry scanning")) {
                            ready = false
                            self.error = nil
                            retryRequest += 1
                        }.accessibilityIdentifier("nutrition.scan.retry")
                    }
                    if ready && !showingPhotoCamera && nutritionPhoto == nil {
                        ScannerCamera(
                            mode: mode,
                            onCapture: { value in
                                error = nil
                                onCapture(value)
                            },
                            onSelectionFailure: { error = $0 },
                            onFailure: {
                                error = $0
                                ready = false
                            }
                        )
                        .id(retryRequest)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.black)
                    } else if error == nil {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Spacer()
                    }
                    if mode == .nutrition && cameraGranted {
                        Button {
                            error = nil
                            ready = false
                            showingPhotoCamera = true
                        } label: {
                            Label(L10n.text("Photograph nutrition label"), systemImage: "camera")
                        }
                        .buttonStyle(.borderedProminent).padding()
                        .accessibilityIdentifier("nutrition.scan.photo")
                    }

                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle(mode.title)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(L10n.text("Cancel")) { dismiss() } } }
                .task(id: retryRequest) {
                    let granted = await AVCaptureDevice.requestAccess(for: .video)
                    guard !Task.isCancelled else { return }
                    cameraGranted = granted && UIImagePickerController.isSourceTypeAvailable(.camera)
                    guard granted, DataScannerViewController.isSupported, DataScannerViewController.isAvailable else {
                        error = L10n.text("Camera unavailable. Check permissions in Settings.")
                        return
                    }
                    ready = true
                }
                .fullScreenCover(
                    isPresented: $showingPhotoCamera,
                    onDismiss: {
                        if let image = pendingPhoto {
                            pendingPhoto = nil
                            nutritionPhoto = NutritionPhoto(image: image)
                        } else {
                            ready = true
                        }
                    }
                ) {
                    ProductCamera { image in pendingPhoto = image
                    }.ignoresSafeArea()
                }
                .fullScreenCover(
                    item: $nutritionPhoto,
                    onDismiss: {
                        if let result = nutritionResult {
                            nutritionResult = nil
                            onCapture(result)
                        } else {
                            ready = true
                        }
                    }
                ) { photo in
                    NutritionPhotoSelection(image: photo.image) { text in
                        nutritionResult = text
                        nutritionPhoto = nil
                    }
                }
                .onChange(of: scenePhase) { _, phase in if phase == .background { dismiss() } }
            }
        }
    }

    private struct ScannerCamera: UIViewControllerRepresentable {
        let mode: ScanMode
        let onCapture: (String) -> Void
        let onSelectionFailure: (String) -> Void
        let onFailure: (String) -> Void

        func makeCoordinator() -> Coordinator {
            Coordinator(mode: mode, onCapture: onCapture, onSelectionFailure: onSelectionFailure, onFailure: onFailure)
        }
        func makeUIViewController(context: Context) -> ScannerHostController {
            ScannerHostController(mode: mode, coordinator: context.coordinator)
        }

        func updateUIViewController(_ controller: ScannerHostController, context: Context) {}

        static func dismantleUIViewController(_ controller: ScannerHostController, coordinator: Coordinator) {
            controller.shutdown()
        }

        final class ScannerHostController: UIViewController {
            private let scanner: DataScannerViewController
            private let coordinator: Coordinator
            private var startTask: Task<Void, Never>?
            private var appeared = false
            private var tornDown = false

            init(mode: ScanMode, coordinator: Coordinator) {
                self.coordinator = coordinator
                let types: Set<DataScannerViewController.RecognizedDataType> =
                    mode == .barcode
                    ? [.barcode(symbologies: [.ean8, .ean13, .qr, .dataMatrix, .code128])]
                    : [
                        .text(
                            languages: NutritionLabelParser.recognitionLanguages(
                                supported: DataScannerViewController.supportedTextRecognitionLanguages),
                            textContentType: mode == .expiry ? .dateTimeDuration : nil)
                    ]
                scanner = DataScannerViewController(
                    recognizedDataTypes: types, qualityLevel: .accurate,
                    recognizesMultipleItems: true, isHighFrameRateTrackingEnabled: false,
                    isPinchToZoomEnabled: true, isGuidanceEnabled: true, isHighlightingEnabled: true)
                super.init(nibName: nil, bundle: nil)
                scanner.delegate = coordinator
            }

            required init?(coder: NSCoder) { fatalError("Use init(mode:coordinator:)") }

            override func viewDidLoad() {
                super.viewDidLoad()
                view.backgroundColor = .black
                addChild(scanner)
                scanner.view.translatesAutoresizingMaskIntoConstraints = false
                view.addSubview(scanner.view)
                NSLayoutConstraint.activate([
                    scanner.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                    scanner.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                    scanner.view.topAnchor.constraint(equalTo: view.topAnchor),
                    scanner.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                ])
                scanner.didMove(toParent: self)
            }

            override func viewDidAppear(_ animated: Bool) {
                super.viewDidAppear(animated)
                appeared = true
                startTask?.cancel()
                startTask = Task { @MainActor [weak self] in
                    // Let presentation and child-view layout finish before opening the camera.
                    await Task.yield()
                    guard !Task.isCancelled, let self, self.appeared, !self.tornDown,
                        self.view.window != nil, !self.coordinator.finished
                    else { return }
                    guard DataScannerViewController.isAvailable else {
                        self.coordinator.fail()
                        return
                    }
                    do {
                        if !self.scanner.isScanning { try self.scanner.startScanning() }
                    } catch { self.coordinator.fail() }
                }
            }

            override func viewWillDisappear(_ animated: Bool) {
                appeared = false
                startTask?.cancel()
                scanner.stopScanning()
                super.viewWillDisappear(animated)
            }

            func shutdown() {
                tornDown = true
                appeared = false
                startTask?.cancel()
                scanner.stopScanning()
                scanner.delegate = nil
            }
        }

        final class Coordinator: NSObject, DataScannerViewControllerDelegate {
            let mode: ScanMode
            var recognized: [RecognizedItem] = []
            let onSelectionFailure: (String) -> Void
            let onCapture: (String) -> Void
            let onFailure: (String) -> Void
            var finished = false
            init(
                mode: ScanMode, onCapture: @escaping (String) -> Void,
                onSelectionFailure: @escaping (String) -> Void, onFailure: @escaping (String) -> Void
            ) {
                self.mode = mode
                self.onSelectionFailure = onSelectionFailure
                self.onCapture = onCapture
                self.onFailure = onFailure
            }
            func dataScanner(_ dataScanner: DataScannerViewController, didTapOn item: RecognizedItem) {
                guard !finished else { return }
                if mode == .nutrition {
                    readNutrition(item, scanner: dataScanner)
                    return
                }
                let value: String
                switch item {
                case .barcode(let barcode): value = barcode.payloadStringValue ?? ""
                case .text(let text): value = text.transcript
                @unknown default: return
                }
                guard !value.isEmpty, value.count <= 2048 else { return }
                complete(value, scanner: dataScanner)
            }
            func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
                recognized = Array(allItems.prefix(200))
            }
            func dataScanner(_ scanner: DataScannerViewController, didUpdate items: [RecognizedItem], allItems: [RecognizedItem]) {
                recognized = Array(allItems.prefix(200))
            }
            func dataScanner(_ scanner: DataScannerViewController, didRemove items: [RecognizedItem], allItems: [RecognizedItem]) {
                recognized = Array(allItems.prefix(200))
            }
            private func readNutrition(_ tapped: RecognizedItem, scanner: DataScannerViewController) {
                func line(_ item: RecognizedItem) -> NutritionTextLine? {
                    guard case .text(let text) = item else { return nil }
                    let bounds = text.bounds
                    let points = [bounds.topLeft, bounds.topRight, bounds.bottomLeft, bounds.bottomRight]
                    let width = scanner.view.bounds.width
                    let height = scanner.view.bounds.height
                    guard width > 0, height > 0 else { return nil }
                    let minX = points.map(\.x).min()!
                    let maxX = points.map(\.x).max()!
                    let minY = points.map(\.y).min()!
                    let maxY = points.map(\.y).max()!
                    return NutritionTextLine(
                        text: String(text.transcript.prefix(8000)),
                        bounds: CGRect(
                            x: minX / width, y: 1 - maxY / height,
                            width: (maxX - minX) / width, height: (maxY - minY) / height))
                }
                guard let anchor = line(tapped) else { return }
                let lines = recognized.filter { $0.id != tapped.id }.compactMap(line) + [anchor]
                let text = NutritionLabelParser.selectedText(in: lines, around: anchor)
                let basis = NutritionLabelParser.detectedBasis(in: text) ?? .serving
                guard !NutritionLabelParser.values(in: text, basis: basis, allowUnspecifiedBasis: true).isEmpty else {
                    onSelectionFailure(
                        L10n.text(
                            "Names and values could not be matched in the selected area. Frame the entire table or use Photograph nutrition label to crop it."
                        ))
                    return
                }
                complete(text, scanner: scanner)
            }
            func dataScanner(
                _ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable
            ) { fail() }
            func complete(_ value: String, scanner: DataScannerViewController) {
                guard !finished else { return }
                finished = true
                scanner.stopScanning()
                onCapture(value)
            }
            func fail(_ message: String? = nil) {
                guard !finished else { return }
                finished = true
                // Avoid publishing SwiftUI state during a representable update.
                Task { @MainActor in onFailure(message ?? L10n.text("Camera unavailable. Check permissions in Settings."))
                }
            }
        }
    }

    struct ScannerErrorNotice: View {
        let message: String
        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                Label(L10n.text("Capture unsuccessful"), systemImage: "exclamationmark.triangle.fill")
                    .font(.headline).foregroundStyle(Color("ErrorText"))
                Text(message).font(.subheadline).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding()
            .background(.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(.red.opacity(0.5)))
            .padding(.horizontal).accessibilityElement(children: .combine).accessibilityIdentifier("scanner.error")
        }
    }

    enum NutritionImageReader {
        static func recognize(_ image: UIImage, automaticFocus: Bool = true) async throws -> [NutritionTextLine] {
            guard let cgImage = image.cgImage else { throw SourceError.invalidResponse }
            let orientation: CGImagePropertyOrientation
            switch image.imageOrientation {
            case .up: orientation = .up
            case .down: orientation = .down
            case .left: orientation = .left
            case .right: orientation = .right
            case .upMirrored: orientation = .upMirrored
            case .downMirrored: orientation = .downMirrored
            case .leftMirrored: orientation = .leftMirrored
            case .rightMirrored: orientation = .rightMirrored
            @unknown default: orientation = .up
            }
            let work = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                func makeRequest() throws -> VNRecognizeTextRequest {
                    let request = VNRecognizeTextRequest()
                    request.recognitionLevel = .accurate
                    request.automaticallyDetectsLanguage = true
                    request.recognitionLanguages = NutritionLabelParser.recognitionLanguages(
                        supported: try request.supportedRecognitionLanguages())
                    request.usesLanguageCorrection = false
                    return request
                }
                func lines(_ observations: [VNRecognizedTextObservation], minimumConfidence: Float = 0.5) -> [NutritionTextLine] {
                    observations.prefix(200).compactMap { observation in
                        guard let candidate = observation.topCandidates(1).first, candidate.confidence >= minimumConfidence else {
                            return nil
                        }
                        return NutritionTextLine(text: String(candidate.string.prefix(1000)), bounds: observation.boundingBox)
                    }
                }
                let request = try makeRequest()
                let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation)
                try handler.perform([request])
                try Task.checkCancellation()
                let original = lines(request.results ?? [])
                guard automaticFocus, let region = NutritionLabelParser.focusRegion(in: lines(request.results ?? [], minimumConfidence: 0))
                else {
                    return original
                }
                let focused = try makeRequest()
                focused.regionOfInterest = region
                do { try handler.perform([focused]) } catch {
                    try Task.checkCancellation()
                    return original
                }
                try Task.checkCancellation()
                let refined = lines(focused.results ?? [])
                let originalText = NutritionLabelParser.readingOrderText(original)
                let refinedText = NutritionLabelParser.readingOrderText(refined)
                let originalBasis = NutritionLabelParser.detectedBasis(in: originalText)
                let refinedBasis = NutritionLabelParser.detectedBasis(in: refinedText)
                // Do not trade a known printed basis for a guessed one.
                guard originalBasis == nil || originalBasis == refinedBasis else { return original }
                let before = NutritionLabelParser.values(in: originalText, basis: originalBasis ?? .serving, allowUnspecifiedBasis: true)
                    .count
                let after = NutritionLabelParser.values(in: refinedText, basis: refinedBasis ?? .serving, allowUnspecifiedBasis: true).count
                return after > before ? refined : original
            }
            return try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
        }
    }
#endif

struct ScanSuggestion: Identifiable {
    let id = UUID()
    var name: String?
    var details: ProductDetails?
    var expiry: Date?
    var dateCandidates: [Date] = []
    var recognizedDateText: String?
    var sourceName: String?
    var attributionURL: URL?
    var isFood = true
    var imageURL: URL?
    var localTemplate: Product?
}

struct ScanSuggestionView: View {
    @State var suggestion: ScanSuggestion
    let onApply: (ScanSuggestion) -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(L10n.text("Check the recognized details before applying them to the product."))
                    if suggestion.name != nil {
                        EditableTextField(
                            L10n.text("Product name"),
                            text: Binding(get: { suggestion.name ?? "" }, set: { suggestion.name = $0 }),
                            axis: .vertical
                        )
                        .accessibilityIdentifier("scan.name")
                    }
                    if let text = suggestion.recognizedDateText {
                        LabeledContent(L10n.text("Recognized text"), value: text)
                    }
                    if suggestion.dateCandidates.count > 1 {
                        Text(
                            L10n.text(
                                "The suggested date follows your device region settings. You can select the alternative or edit it."
                            )
                        )
                        .font(.subheadline).foregroundStyle(Color("SecondaryText"))
                        ForEach(Array(suggestion.dateCandidates.enumerated()), id: \.offset) { index, date in
                            Button {
                                suggestion.expiry = date
                            } label: {
                                HStack {
                                    Text(date, format: .dateTime.day().month(.wide).year())
                                    Spacer()
                                    if suggestion.expiry == date { Image(systemName: "checkmark") }
                                }
                            }.accessibilityIdentifier("scan.dateChoice.\(index)")
                                .accessibilityValue(L10n.text(suggestion.expiry == date ? "Selected" : "Alternative"))
                                .accessibilityAddTraits(suggestion.expiry == date ? .isSelected : [])
                        }
                    }
                    if suggestion.expiry != nil {
                        ExplicitDateField(
                            title: "Printed expiry date",
                            selection: Binding(get: { suggestion.expiry ?? Date() }, set: { suggestion.expiry = $0 }),
                            identifier: "scan.expiry")
                    }
                }
                if let template = suggestion.localTemplate {
                    Section {
                        ProductThumbnail(product: template, size: 100)
                        Text(
                            L10n.text(
                                "Reuse the product photo and information. Expiry, opening date, location and price stay separate for this package."
                            ))
                    }
                }
                if let details = suggestion.details { ProductDetailsSections(details: details, isFood: suggestion.isFood) }
                if let source = suggestion.sourceName {
                    Section {
                        Text(L10n.format("Data from %@. Check the packaging.", source))
                        if let url = suggestion.attributionURL {
                            Link("Open Food Facts · ODbL", destination: url)
                        }
                    }
                }
            }
            .navigationTitle(L10n.text("Review scan"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L10n.text("Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("Apply")) {
                        onApply(suggestion)
                        dismiss()
                    }
                    .disabled(suggestion.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true)
                }
            }
        }
    }
}
