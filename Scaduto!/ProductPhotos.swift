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
import SwiftUI

#if os(iOS)
    import UIKit
    import PhotosUI
    import ImageIO

    /// Content-addressed, metadata-free thumbnails. Products share references, never image blobs.
    enum ProductPhotos {
        static var directory: URL { StoragePaths.photos }

        static func validID(_ id: String) -> Bool {
            id.count == 64 && id.allSatisfy { "0123456789abcdef".contains($0) }
        }
        static func url(_ id: String) -> URL? {
            guard validID(id) else { return nil }
            return directory.appendingPathComponent(id + ".jpg")
        }
        static func store(_ data: Data) throws -> String {
            guard data.count <= 20_000_000,
                let source = CGImageSourceCreateWithData(data as CFData, nil),
                let image = CGImageSourceCreateThumbnailAtIndex(
                    source, 0,
                    [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 600,
                    ] as CFDictionary)
            else { throw SourceError.invalidResponse }
            // Re-encode pixels only: GPS, EXIF and other source metadata aren't retained.
            let renderer = UIGraphicsImageRenderer(
                size: CGSize(width: image.width, height: image.height),
                format: {
                    let format = UIGraphicsImageRendererFormat()
                    format.scale = 1
                    format.opaque = true
                    return format
                }())
            let clean = renderer.image { context in
                UIColor.white.setFill()
                context.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
                UIImage(cgImage: image).draw(in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            guard let jpeg = clean.jpegData(compressionQuality: 0.82) else { throw SourceError.invalidResponse }
            let id = SHA256.hash(data: jpeg).map { String(format: "%02x", $0) }.joined()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let target = url(id), !FileManager.default.fileExists(atPath: target.path) {
                try jpeg.write(to: target, options: [.atomic, .completeFileProtection])
            }
            return id
        }
        static func permittedRemoteURL(_ url: URL) -> Bool {
            url.scheme == "https" && url.host == "images.openfoodfacts.org" && url.user == nil && url.password == nil && url.query == nil
                && url.fragment == nil && (url.port == nil || url.port == 443) && url.path.hasPrefix("/images/products/")
        }
        static func download(
            _ url: URL,
            accessAllowed: @MainActor @Sendable () -> Bool = { OnlineProductAccess.isAllowed() }
        ) async throws -> String {
            guard await accessAllowed() else { throw SourceError.onlineAccessDisabled }
            guard permittedRemoteURL(url) else { throw SourceError.invalidResponse }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpShouldSetCookies = false
            configuration.httpCookieStorage = nil
            configuration.urlCredentialStorage = nil
            configuration.urlCache = nil
            configuration.timeoutIntervalForResource = 20
            let session = URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let (bytes, response) = try await session.bytes(for: URLRequest(url: url, timeoutInterval: 12))
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                ["image/jpeg", "image/png", "image/webp"].contains(http.mimeType ?? ""),
                response.expectedContentLength <= 2_000_000
            else { throw SourceError.invalidResponse }
            var data = Data()
            for try await byte in bytes {
                try Task.checkCancellation()
                guard data.count < 2_000_000 else { throw SourceError.invalidResponse }
                data.append(byte)
            }
            return try store(data)
        }
    }
#endif

#if os(iOS)
    /// Immutable, fully decoded pixels can cross executors; UIKit view state stays on MainActor.
    final class DecodedProductThumbnail: NSObject, @unchecked Sendable {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    actor ProductThumbnailCache {
        static let shared = ProductThumbnailCache()
        private let cache = NSCache<NSString, DecodedProductThumbnail>()
        private let read: @Sendable (URL) throws -> Data

        init(
            read: @escaping @Sendable (URL) throws -> Data = { url in
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
                guard size <= 2_000_000 else { throw SourceError.invalidResponse }
                return try Data(contentsOf: url)
            }
        ) {
            self.read = read
            cache.countLimit = 128
            cache.totalCostLimit = 24 * 1024 * 1024
        }
        func image(id: String, pixels: Int, directory: URL? = nil) -> DecodedProductThumbnail? {
            guard ProductPhotos.validID(id), !Task.isCancelled else { return nil }
            let root = directory ?? ProductPhotos.directory
            let pixels = min(max(pixels, 64), 600)
            let key = (root.path + "/" + id + ":" + String(pixels)) as NSString
            if let image = cache.object(forKey: key) { return image }
            guard let data = try? read(root.appendingPathComponent(id + ".jpg")), data.count <= 2_000_000,
                !Task.isCancelled,
                let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                let image = CGImageSourceCreateThumbnailAtIndex(
                    source, 0,
                    [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: pixels,
                        kCGImageSourceShouldCacheImmediately: true,
                    ] as CFDictionary)
            else { return nil }
            let result = DecodedProductThumbnail(image)
            cache.setObject(result, forKey: key, cost: image.bytesPerRow * image.height)
            return result
        }
    }
#endif

struct ProductThumbnail: View {
    @EnvironmentObject private var store: ProductStore
    let product: Product
    var size: CGFloat = 48
    #if os(iOS)
        @Environment(\.displayScale) private var displayScale
        @State private var loaded: (key: String, thumbnail: DecodedProductThumbnail)?
        private var pixelSize: Int { max(64, min(600, Int((size * displayScale / 64).rounded(.up)) * 64)) }
        private var thumbnailKey: String { (product.photoID ?? "") + ":" + String(pixelSize) + ":" + String(store.photoCacheRevision) }
    #endif
    var body: some View {
        Group {
            #if os(iOS)
                if let loaded, loaded.key == thumbnailKey {
                    Image(decorative: loaded.thumbnail.image, scale: displayScale).resizable().scaledToFill()
                } else {
                    placeholder
                }
            #else
                placeholder
            #endif
        }
        .frame(width: size, height: size)
        .background(.teal.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .accessibilityHidden(true)
        #if os(iOS)
            .task(id: thumbnailKey) {
                guard let id = product.photoID else {
                    loaded = nil
                    return
                }
                let key = thumbnailKey
                let image = await ProductThumbnailCache.shared.image(id: id, pixels: pixelSize)
                guard !Task.isCancelled else { return }
                loaded = image.map { (key, $0) }
            }
        #endif
    }
    private var placeholder: some View {
        Image(systemName: product.category.symbol).font(.title2).foregroundStyle(Color("AccentColor"))
    }
}

#if os(iOS)
    /// Immutable source pixels can cross executors; UIKit view state cannot.
    private final class PhotoPixels: @unchecked Sendable {
        let image: CGImage
        let orientation: CGImagePropertyOrientation
        init(_ image: CGImage, orientation: CGImagePropertyOrientation) {
            self.image = image
            self.orientation = orientation
        }
    }

    enum PhotoPreparation {
        @MainActor
        static func thumbnail(_ image: UIImage, maxPixel: Int = 3000) async throws -> CGImage {
            guard let cg = image.cgImage, (1...3000).contains(maxPixel) else { throw SourceError.invalidResponse }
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
            let source = PhotoPixels(cg, orientation: orientation)
            let task = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                let ratio = min(1, Double(maxPixel) / Double(max(source.image.width, source.image.height)))
                let width = max(1, min(maxPixel, Int((Double(source.image.width) * ratio).rounded())))
                let height = max(1, min(maxPixel, Int((Double(source.image.height) * ratio).rounded())))
                guard
                    let context = CGContext(
                        data: nil, width: width, height: height, bitsPerComponent: 8,
                        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                else {
                    throw SourceError.invalidResponse
                }
                context.interpolationQuality = .high
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.draw(source.image, in: CGRect(x: 0, y: 0, width: width, height: height))
                guard let bounded = context.makeImage() else { throw SourceError.invalidResponse }
                // Encode bounded pixels only, then let ImageIO apply all EXIF rotations/mirroring.
                // The source metadata (including GPS) is never copied.
                let data = NSMutableData()
                guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
                    throw SourceError.invalidResponse
                }
                CGImageDestinationAddImage(
                    destination, bounded,
                    [
                        kCGImagePropertyOrientation: source.orientation.rawValue,
                        kCGImageDestinationLossyCompressionQuality: 0.98,
                    ] as CFDictionary)
                guard CGImageDestinationFinalize(destination), let encoded = CGImageSourceCreateWithData(data, nil),
                    let result = CGImageSourceCreateThumbnailAtIndex(
                        encoded, 0,
                        [
                            kCGImageSourceCreateThumbnailFromImageAlways: true,
                            kCGImageSourceCreateThumbnailWithTransform: true,
                            kCGImageSourceShouldCacheImmediately: true,
                            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                        ] as CFDictionary)
                else { throw SourceError.invalidResponse }
                try Task.checkCancellation()
                return result
            }
            return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
        }
    }

    struct ProductCamera: UIViewControllerRepresentable {
        let onPhoto: (UIImage) -> Void
        @Environment(\.dismiss) private var dismiss
        func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
        func makeUIViewController(context: Context) -> UIImagePickerController {
            let picker = UIImagePickerController()
            picker.sourceType = .camera
            picker.cameraCaptureMode = .photo
            picker.delegate = context.coordinator
            return picker
        }
        func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}
        final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
            let parent: ProductCamera
            init(parent: ProductCamera) { self.parent = parent }
            func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
            func imagePickerController(
                _ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
            ) {
                if let image = info[.originalImage] as? UIImage { parent.onPhoto(image) }
                parent.dismiss()
            }
        }
    }
#endif
