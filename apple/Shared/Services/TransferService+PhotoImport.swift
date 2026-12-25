#if os(iOS)
import Foundation
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

extension TransferService {
    private enum PhotoImportResult: Sendable {
        case success(URL)
        case failure(String)
    }

    func stagePhotoAssets(_ assets: [PHAsset], autoSend: Bool = false) {
        guard !assets.isEmpty else { return }
        photoImportBatches += 1
        importingPhotoCount += assets.count
        importingPhotos = true
        if autoSend { pendingAutoSend = true }
        let root = self.root
        Task { [weak self] in
            guard let self else { return }
            var hadFailure = false
            var orderedResults: [Int: URL] = [:]
            await withTaskGroup(of: (Int, PhotoImportResult).self) { group in
                var nextIndex = 0
                let hasVideo = assets.contains { $0.mediaType == .video }
                let concurrentLimit = min(hasVideo ? 2 : 4, assets.count)
                for _ in 0..<concurrentLimit {
                    let index = nextIndex
                    let asset = assets[index]
                    nextIndex += 1
                    group.addTask {
                        do {
                            let url = try await MediaAssetExporter.exportOriginal(asset, root: root)
                            return (index, .success(url))
                        } catch {
                            return (index, .failure(error.localizedDescription))
                        }
                    }
                }
                while let (index, result) = await group.next() {
                    self.importingPhotoCount = max(0, self.importingPhotoCount - 1)
                    switch result {
                    case .success(let url):
                        if autoSend {
                            orderedResults[index] = url
                        } else {
                            self.attachments.append(url)
                        }
                    case .failure(let message):
                        hadFailure = true
                        self.error = "读取相册失败：\(message)"
                    }
                    if nextIndex < assets.count {
                        let next = nextIndex
                        let asset = assets[next]
                        nextIndex += 1
                        group.addTask {
                            do {
                                let url = try await MediaAssetExporter.exportOriginal(asset, root: root)
                                return (next, .success(url))
                            } catch {
                                return (next, .failure(error.localizedDescription))
                            }
                        }
                    }
                }
            }
            if autoSend && !orderedResults.isEmpty {
                let ordered = orderedResults.keys.sorted().compactMap { orderedResults[$0] }
                attachments.append(contentsOf: ordered)
            }
            finishPhotoImportBatch(hadFailure: hadFailure)
        }
    }

    func stagePhotos(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        photoImportBatches += 1
        importingPhotoCount += items.count
        importingPhotos = true
        let root = self.root
        let authStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let canUsePhotoKit = authStatus == .authorized || authStatus == .limited
        Task { [weak self] in
            guard let self else { return }
            var hadFailure = false
            await withTaskGroup(of: PhotoImportResult.self) { group in
                var nextIndex = 0
                let concurrentLimit = min(4, items.count)
                for _ in 0..<concurrentLimit {
                    let item = items[nextIndex]
                    nextIndex += 1
                    group.addTask { await Self.importPhoto(item, root: root, canUsePhotoKit: canUsePhotoKit) }
                }
                while let result = await group.next() {
                    self.importingPhotoCount = max(0, self.importingPhotoCount - 1)
                    switch result {
                    case .success(let url):
                        self.attachments.append(url)
                    case .failure(let message):
                        hadFailure = true
                        self.error = "读取相册失败：\(message)"
                    }
                    if nextIndex < items.count {
                        let item = items[nextIndex]
                        nextIndex += 1
                        group.addTask { await Self.importPhoto(item, root: root, canUsePhotoKit: canUsePhotoKit) }
                    }
                }
            }
            finishPhotoImportBatch(hadFailure: hadFailure)
        }
    }

    private func finishPhotoImportBatch(hadFailure: Bool) {
        if hadFailure {
            pendingAutoSend = false
        }
        photoImportBatches = max(0, photoImportBatches - 1)
        importingPhotos = photoImportBatches > 0
        if !importingPhotos {
            importingPhotoCount = 0
            if pendingAutoSend {
                pendingAutoSend = false
                if canSendToSelectedPeer && (!text.isEmpty || !attachments.isEmpty) {
                    send()
                }
            }
        }
    }

    private nonisolated static func importPhoto(
        _ item: PhotosPickerItem,
        root: URL,
        canUsePhotoKit: Bool
    ) async -> PhotoImportResult {
        if canUsePhotoKit, let id = item.itemIdentifier {
            if let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject {
                if let url = try? await MediaAssetExporter.exportOriginal(asset, root: root) {
                    return .success(url)
                }
            }
        }
        let isVideoItem = item.supportedContentTypes.contains {
            $0.conforms(to: .movie) || $0.conforms(to: .audiovisualContent)
        }
        do {
            if isVideoItem {
                if let video = try await item.loadTransferable(type: ImportedVideo.self) {
                    return .success(video.url)
                }
                if let photo = try await item.loadTransferable(type: ImportedPhoto.self) {
                    return .success(photo.url)
                }
            } else {
                if let photo = try await item.loadTransferable(type: ImportedPhoto.self) {
                    return .success(photo.url)
                }
                if let video = try await item.loadTransferable(type: ImportedVideo.self) {
                    return .success(video.url)
                }
            }
            return .failure("所选内容不可用")
        } catch {
            return .failure(error.localizedDescription)
        }
    }
}

struct ImportedPhoto: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { file in
            guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: TransferService.group) else {
                throw CocoaError(.fileNoSuchFile)
            }
            let url = try TransferService.copyToOutbox(
                file.file,
                root: container.appendingPathComponent("Library/Application Support/QuickTransfer")
            )
            return ImportedPhoto(url: url)
        }
    }
}

struct ImportedVideo: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { file in
            try Self.copyToGroupOutbox(file.file)
        }
        FileRepresentation(importedContentType: .audiovisualContent) { file in
            try Self.copyToGroupOutbox(file.file)
        }
    }

    private static func copyToGroupOutbox(_ source: URL) throws -> ImportedVideo {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: TransferService.group) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let url = try TransferService.copyToOutbox(
            source,
            root: container.appendingPathComponent("Library/Application Support/QuickTransfer")
        )
        return ImportedVideo(url: url)
    }
}
#endif
