//
//  CompatPhotoPicker.swift
//  Minis
//
//  PHPicker-backed wrapper for `PhotosPicker` / `.photosPicker(...)`.
//
//  Call sites still use this wrapper's concrete `loadData()` / `loadFileURL()`
//  replacement API; it is availability-free and runs on iOS 16+. It is a thin
//  representable plus a value type that mirrors the parts of `PhotosPickerItem`
//  the app actually touches:
//
//    supportedContentTypes  -> provider.registeredTypeIdentifiers as UTTypes
//    itemIdentifier         -> PHPickerResult.assetIdentifier
//    loadTransferable(Data) -> loadData()
//    loadTransferable(URL)  -> loadFileURL()
//
//  Two call sites used `loadTransferable(type: VideoFileTransferable.self)` /
//  `(type: Data.self)`; they were rewritten against these two concrete loaders.
//  Byte-for-byte the same
//  payloads arrive: `loadDataRepresentation` returns the original encoded
//  file, and `loadFileRepresentation` is copied out of the sandbox because the
//  provider deletes its temp file as soon as the handler returns.
//

import Foundation
import SwiftUI
import PhotosUI
import Photos
import UniformTypeIdentifiers

// MARK: - Picked item

/// Stand-in for iOS 16's `PhotosPickerItem`.
struct CompatPhotoItem: Identifiable, Equatable {
    let id = UUID()
    /// `PHPickerResult.assetIdentifier` — nil for items that did not come from
    /// the photo library (shared albums, files).
    let itemIdentifier: String?
    /// Every UTI the underlying provider can vend, in provider order.
    let supportedContentTypes: [UTType]
    /// `true` when the provider can vend a movie — mirrors the
    /// `supportedContentTypes.contains { $0.conforms(to: .movie) }` check the
    /// call sites already do.
    let isVideo: Bool
    /// Filename extension of the preferred image representation, when known.
    let preferredImageFileExtension: String?

    private let provider: NSItemProvider

    init(provider: NSItemProvider, itemIdentifier: String?) {
        self.provider = provider
        self.itemIdentifier = itemIdentifier
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        self.supportedContentTypes = types
        let isMovie = types.contains { $0.conforms(to: .movie) }
        self.isVideo = isMovie
        self.preferredImageFileExtension = types
            .first(where: { $0.conforms(to: .image) })?
            .preferredFilenameExtension
    }

    static func == (lhs: CompatPhotoItem, rhs: CompatPhotoItem) -> Bool {
        lhs.id == rhs.id
    }

    private func preferredType(conformingTo type: UTType) -> UTType? {
        supportedContentTypes.first(where: { $0.conforms(to: type) })
    }

    /// Original encoded bytes of the picked item (PNG/HEIC/GIF, EXIF intact).
    func loadData() async -> Data? {
        guard let type = preferredType(conformingTo: .image) ?? supportedContentTypes.first else {
            return nil
        }
        return await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
                continuation.resume(returning: data)
            }
        }
    }

    /// Copy of the picked video/item in a temp file the caller owns.
    func loadFileURL() async -> URL? {
        guard let type = preferredType(conformingTo: .movie)
                ?? preferredType(conformingTo: .video)
                ?? supportedContentTypes.first else {
            return nil
        }
        return await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                guard let url else {
                    continuation.resume(returning: nil)
                    return
                }
                let ext = type.preferredFilenameExtension ?? url.pathExtension
                let name = ext.isEmpty ? UUID().uuidString : "\(UUID().uuidString).\(ext)"
                let destination = FileManager.default.temporaryDirectory.appendingPathComponent(name)
                do {
                    try FileManager.default.copyItem(at: url, to: destination)
                    continuation.resume(returning: destination)
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

// MARK: - PHPicker bridge

private struct CompatPHPickerRepresentable: UIViewControllerRepresentable {
    let selectionLimit: Int
    let filter: PHPickerFilter?
    let photoLibrary: PHPhotoLibrary?
    let onPicked: ([CompatPhotoItem]) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration(photoLibrary: photoLibrary ?? .shared())
        configuration.filter = filter
        configuration.selectionLimit = selectionLimit
        // `.current` keeps the original encoded asset (no transcode), which is
        // what the attachments path relies on.
        configuration.preferredAssetRepresentationMode = .current
        let controller = PHPickerViewController(configuration: configuration)
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPicked: onPicked, onCancel: onCancel)
    }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        private let onPicked: ([CompatPhotoItem]) -> Void
        private let onCancel: () -> Void

        init(onPicked: @escaping ([CompatPhotoItem]) -> Void, onCancel: @escaping () -> Void) {
            self.onPicked = onPicked
            self.onCancel = onCancel
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard !results.isEmpty else {
                onCancel()
                return
            }
            let items = results.map { result in
                CompatPhotoItem(provider: result.itemProvider,
                                itemIdentifier: result.assetIdentifier)
            }
            onPicked(items)
        }
    }
}

// MARK: - .photosPicker replacements

extension View {
    /// `.photosPicker(isPresented:selection:maxSelectionCount:matching:)`
    /// (iOS 16) for a multi-selection binding.
    func compatPhotoPicker(
        isPresented: Binding<Bool>,
        selection: Binding<[CompatPhotoItem]>,
        maxSelectionCount: Int = 0,
        matching filter: PHPickerFilter? = nil,
        photoLibrary: PHPhotoLibrary? = nil
    ) -> some View {
        self.sheet(isPresented: isPresented) {
            CompatPHPickerRepresentable(
                selectionLimit: maxSelectionCount,
                filter: filter,
                photoLibrary: photoLibrary,
                onPicked: { items in
                    selection.wrappedValue = items
                    isPresented.wrappedValue = false
                },
                onCancel: {
                    isPresented.wrappedValue = false
                }
            )
        }
    }

    /// `.photosPicker(isPresented:selection:matching:)` (iOS 16) for a
    /// single-item binding — the item is handed back through `selection`.
    func compatPhotoPicker(
        isPresented: Binding<Bool>,
        selection: Binding<CompatPhotoItem?>,
        matching filter: PHPickerFilter? = nil,
        photoLibrary: PHPhotoLibrary? = nil
    ) -> some View {
        self.sheet(isPresented: isPresented) {
            CompatPHPickerRepresentable(
                selectionLimit: 1,
                filter: filter,
                photoLibrary: photoLibrary,
                onPicked: { items in
                    selection.wrappedValue = items.first
                    isPresented.wrappedValue = false
                },
                onCancel: {
                    isPresented.wrappedValue = false
                }
            )
        }
    }
}
