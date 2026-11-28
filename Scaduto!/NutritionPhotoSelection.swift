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
    import UIKit

    struct NutritionPhoto: Identifiable {
        let id = UUID()
        let image: UIImage
    }

    /// The photograph is transient and is never written to the archive or sent to a service.
    struct NutritionPhotoSelection: View {
        let image: UIImage
        let onCapture: (String) -> Void
        @Environment(\.dismiss) private var dismiss
        @State private var upright: UIImage?
        @State private var region = CGRect(x: 0.04, y: 0.04, width: 0.92, height: 0.92)
        @State private var gestureStart: CGRect?
        @State private var edited = false
        @State private var processing = false
        @State private var suggesting = true
        @State private var error: String?
        @State private var readTask: Task<Void, Never>?

        var body: some View {
            NavigationStack {
                VStack(spacing: 12) {
                    Text(
                        L10n.text(
                            "Include only the nutrients, basis (100 g or serving) and units. Drag the corners to adjust the frame; you do not need to select each row."
                        )
                    )
                    .font(.subheadline).padding(.horizontal)
                    photoSelection
                    selectionActions

                }
                .navigationTitle(L10n.text("Select nutrition area"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(L10n.text("Retake photo")) { dismiss() }.disabled(processing)
                    }
                }
                .interactiveDismissDisabled(processing)
                .task { await preparePhoto() }
                .onDisappear { readTask?.cancel() }
            }
        }

        private var photoSelection: some View {
            GeometryReader { geometry in
                if let photo = upright {
                    let scale = min(geometry.size.width / photo.size.width, geometry.size.height / photo.size.height)
                    let size = CGSize(width: photo.size.width * scale, height: photo.size.height * scale)
                    ZStack {
                        Color.black
                        ZStack(alignment: .topLeading) {
                            Image(uiImage: photo).resizable().frame(width: size.width, height: size.height)
                            Path { path in
                                path.addRect(CGRect(origin: .zero, size: size))
                                path.addRect(displayRect(size))
                            }.fill(.black.opacity(0.55), style: FillStyle(eoFill: true)).allowsHitTesting(false)
                            Rectangle().stroke(.cyan, lineWidth: 3)
                                .background(Color.clear.contentShape(Rectangle()))
                                .frame(width: region.width * size.width, height: region.height * size.height)
                                .position(x: region.midX * size.width, y: region.midY * size.height)
                                .gesture(drag(size: size, corner: nil))
                                .accessibilityLabel(L10n.text("Nutrition area"))
                            ForEach(0..<4) { corner in
                                Circle().fill(.cyan).frame(width: 18, height: 18)
                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                                    .position(
                                        x: (corner % 2 == 0 ? region.minX : region.maxX) * size.width,
                                        y: (corner < 2 ? region.minY : region.maxY) * size.height
                                    )
                                    .highPriorityGesture(drag(size: size, corner: corner))
                                    .accessibilityLabel(L10n.text("Frame corner") + " \(corner + 1)")
                                    .accessibilityAdjustableAction { direction in
                                        edited = true
                                        let step: CGFloat = direction == .increment ? 0.025 : -0.025
                                        region = NutritionCropGeometry.adjusted(region, dx: step, dy: step, corner: corner)
                                    }
                            }
                        }.frame(width: size.width, height: size.height)
                    }.frame(width: geometry.size.width, height: geometry.size.height)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.accessibilityIdentifier("nutrition.crop")
        }

        @ViewBuilder private var selectionActions: some View {
            if suggesting {
                ProgressView(L10n.text("Finding the nutrition area…")).accessibilityIdentifier("nutrition.crop.finding")
            }
            if let error {
                ScannerErrorNotice(message: error).accessibilityIdentifier("nutrition.crop.error")
            }
            Button {
                readSelection()
            } label: {
                if processing { ProgressView() } else { Label(L10n.text("Read selected area"), systemImage: "text.viewfinder") }
            }.buttonStyle(.borderedProminent).disabled(processing || upright == nil)
                .accessibilityIdentifier("nutrition.crop.read")
            Button(L10n.text("Select entire photo")) {
                edited = true
                region = CGRect(x: 0, y: 0, width: 1, height: 1)
            }.disabled(processing).padding(.bottom)
        }

        private func preparePhoto() async {
            defer { suggesting = false }
            do {
                let pixels = try await PhotoPreparation.thumbnail(image)
                try Task.checkCancellation()
                let normalized = UIImage(cgImage: pixels)
                upright = normalized
                let lines = try await NutritionImageReader.recognize(normalized, automaticFocus: false)
                guard !Task.isCancelled, !edited, !processing,
                    let suggestion = NutritionLabelParser.focusRegion(in: lines)
                else { return }
                // Vision uses a bottom-left origin; the photo editor uses top-left.
                region = CGRect(
                    x: suggestion.minX, y: 1 - suggestion.maxY,
                    width: suggestion.width, height: suggestion.height)
            } catch {
                // OCR failure still permits manual cropping of the prepared image.
                if !Task.isCancelled && upright == nil {
                    self.error = L10n.text("The photo is unavailable. Please try taking it again.")
                }
            }
        }


        private func displayRect(_ size: CGSize) -> CGRect {
            CGRect(
                x: region.minX * size.width, y: region.minY * size.height,
                width: region.width * size.width, height: region.height * size.height)
        }

        private func drag(size: CGSize, corner: Int?) -> some Gesture {
            DragGesture(minimumDistance: 0).onChanged { value in
                guard !processing, size.width > 0, size.height > 0 else { return }
                edited = true
                if gestureStart == nil { gestureStart = region }
                region = NutritionCropGeometry.adjusted(
                    gestureStart ?? region,
                    dx: value.translation.width / size.width, dy: value.translation.height / size.height, corner: corner)
            }.onEnded { _ in gestureStart = nil }
        }

        private func readSelection() {
            guard let pixels = upright?.cgImage else { return }
            let rect = CGRect(
                x: region.minX * CGFloat(pixels.width), y: region.minY * CGFloat(pixels.height),
                width: region.width * CGFloat(pixels.width), height: region.height * CGFloat(pixels.height)
            ).integral
            guard let crop = pixels.cropping(to: rect) else { return }
            let selectedImage = UIImage(cgImage: crop)
            processing = true
            error = nil
            readTask = Task { @MainActor in
                defer { processing = false }
                do {
                    // OCR only the selected pixels: unrelated text cannot contaminate the result.
                    let lines = try await NutritionImageReader.recognize(selectedImage, automaticFocus: false)
                    try Task.checkCancellation()
                    let text = NutritionLabelParser.readingOrderText(lines)
                    let basis = NutritionLabelParser.detectedBasis(in: text) ?? .serving
                    guard !NutritionLabelParser.values(in: text, basis: basis, allowUnspecifiedBasis: true).isEmpty else {
                        self.error = L10n.text(
                            "No complete values were recognized. Include names, numbers and units in the same frame, or take another photo closer to the label."
                        )
                        return
                    }
                    onCapture(text)
                } catch {
                    guard !Task.isCancelled else { return }
                    self.error = L10n.text(
                        "Unable to read the nutrition label. Move the camera closer or enter the values manually.")
                }
            }
        }
    }
#endif
