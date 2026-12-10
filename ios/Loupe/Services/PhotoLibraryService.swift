import Foundation
import ImageIO
import Photos
import PhotosUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Domain Models (Sendable · Pure Value Types)

enum PhotoAlbumKind: Equatable, Hashable, Sendable {
    case userAlbum
    case smartAlbum
}

struct PhotoAlbumSummary: Equatable, Hashable, Identifiable, Sendable {
    let id: String
    let title: String
    let kind: PhotoAlbumKind
    let photoCount: Int
    let videoCount: Int
    let coverAssetID: String?

    var totalCount: Int { photoCount + videoCount }

    func itemCount(includeVideos: Bool) -> Int {
        includeVideos ? totalCount : photoCount
    }
}

enum PhotoImportLimit: Equatable, Hashable, Sendable, CaseIterable, Identifiable {
    case recent50
    case recent100
    case recent300
    case all

    var id: Self { self }

    var count: Int? {
        switch self {
        case .recent50: return 50
        case .recent100: return 100
        case .recent300: return 300
        case .all: return nil
        }
    }

    func effectiveCount(for total: Int) -> Int {
        if let limit = count {
            return min(limit, total)
        }
        return total
    }

    func label(total: Int) -> String {
        switch self {
        case .recent50: return "최근 50장"
        case .recent100: return "최근 100장"
        case .recent300: return "최근 300장"
        case .all: return "전체 (\(LoupeFormat.count(total))장)"
        }
    }

    static func defaultLimit(for total: Int) -> PhotoImportLimit {
        total > 200 ? .recent100 : .all
    }
}

enum PhotoLibraryAccessStatus: Equatable, Sendable {
    case notDetermined
    case authorized
    case limited
    case denied
}

struct PhotoStagingBatchResult: Equatable, Sendable {
    let stagedAssets: Int
    let skippedCloudOnly: Int
    let skippedRawOnly: Int
    let failures: [String]
}

struct PickedPhotoItem: Equatable, Sendable {
    let fileURL: URL
    let originalFilename: String
    let assetIdentifier: String?
    let isVideo: Bool
}

// MARK: - Image Format Normalization & Deterministic Naming (Pure · Unit-Testable)

enum PhotoImageConverter {
    static let heifExtensions: Set<String> = ["heic", "heif", "hif", "avif"]
    static let jpegExtensions: Set<String> = ["jpg", "jpeg", "jpe"]
    static let rawExtensions: Set<String> = [
        "cr2", "cr3", "crw", "nef", "nrw", "arw", "srf", "sr2", "raf", "orf",
        "rw2", "dng", "pef", "srw", "x3f", "3fr", "iiq", "rwl", "erf", "mef",
        "mos", "mrw", "kdc", "dcr", "gpr", "raw",
    ]

    static func isHEIFExtension(_ ext: String) -> Bool {
        heifExtensions.contains(ext.lowercased())
    }

    static func isJPEGExtension(_ ext: String) -> Bool {
        jpegExtensions.contains(ext.lowercased())
    }

    static func isRAWExtension(_ ext: String) -> Bool {
        rawExtensions.contains(ext.lowercased())
    }

    static func isRAWUTI(_ uti: String) -> Bool {
        guard let type = UTType(uti) else { return false }
        return type.conforms(to: .rawImage)
    }

    static func isHEIFUTI(_ uti: String) -> Bool {
        guard let type = UTType(uti) else { return false }
        return type == .heic || type == .heif || type.identifier.lowercased().contains("heic")
            || type.identifier.lowercased().contains("heif")
    }

    static func sanitizedStem(_ filename: String, fallback: String) -> String {
        let base = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
        let forbidden = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleaned = base.components(separatedBy: forbidden).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? fallback : cleaned
    }

    /// Produces a deterministic, collision-free stem within `directory`.
    /// When `stem` is already used by an unrelated asset in the same staging batch, appends a short
    /// deterministic suffix derived from `assetID` so RAW+JPEG pairs keep the same stem while
    /// distinct photos never collide.
    static func allocateStem(
        preferredStem: String,
        assetID: String,
        usedStems: inout Set<String>
    ) -> String {
        let upper = preferredStem.uppercased()
        if !usedStems.contains(upper) {
            usedStems.insert(upper)
            return preferredStem
        }
        let cleanedID = assetID.filter { $0.isLetter || $0.isNumber }
        let suffix = String(cleanedID.prefix(6))
        let baseCandidate = suffix.isEmpty ? preferredStem : "\(preferredStem)_\(suffix)"
        var candidate = baseCandidate
        var index = 1
        while usedStems.contains(candidate.uppercased()) {
            candidate = "\(baseCandidate)_\(index)"
            index += 1
        }
        usedStems.insert(candidate.uppercased())
        return candidate
    }

    /// Converts an iOS HEIC/HEIF image on disk to a high-quality JPEG via Apple ImageIO while
    /// preserving all EXIF / TIFF / Orientation / camera / lens metadata without loading the full
    /// uncompressed bitmap into app heap.
    static func convertToJPEGPreservingEXIF(
        sourceURL: URL,
        destinationURL: URL,
        quality: CGFloat = 0.92,
        creationDate: Date? = nil
    ) throws {
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else {
            throw NSError(
                domain: "Loupe.PhotoImageConverter",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "원본 이미지를 읽을 수 없습니다: \(sourceURL.lastPathComponent)"]
            )
        }
        guard let destination = CGImageDestinationCreateWithURL(
            destinationURL as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw NSError(
                domain: "Loupe.PhotoImageConverter",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "JPEG 출력 파일을 만들 수 없습니다: \(destinationURL.lastPathComponent)"]
            )
        }

        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
        ]
        CGImageDestinationAddImageFromSource(destination, source, 0, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: destinationURL)
            throw NSError(
                domain: "Loupe.PhotoImageConverter",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "HEIC → JPEG 변환에 실패했습니다: \(sourceURL.lastPathComponent)"]
            )
        }

        if let creationDate {
            try? FileManager.default.setAttributes(
                [.modificationDate: creationDate],
                ofItemAtPath: destinationURL.path
            )
        }
    }

    /// Stages a single already-on-disk file (e.g. from `PHPickerViewController`) into `directory`.
    /// HEIC/HEIF files are converted to EXIF-preserving JPEG so LOUPE's Rust thumbnail, AI culling,
    /// and JPEG export pipelines handle iPhone camera-roll shots seamlessly.
    static func stageLocalFile(
        from sourceURL: URL,
        originalFilename: String,
        into directory: URL,
        stem: String,
        isVideo: Bool,
        jpegOnly: Bool,
        creationDate: Date? = nil
    ) throws -> Bool {
        let ext = URL(fileURLWithPath: originalFilename).pathExtension.lowercased()
        let fallbackExt = sourceURL.pathExtension.lowercased()
        let effectiveExt = ext.isEmpty ? fallbackExt : ext

        if isVideo {
            let finalExt = effectiveExt.isEmpty ? "mov" : effectiveExt
            let dest = directory.appendingPathComponent("\(stem).\(finalExt)")
            try FileManager.default.copyItem(at: sourceURL, to: dest)
            if let creationDate {
                try? FileManager.default.setAttributes([.modificationDate: creationDate], ofItemAtPath: dest.path)
            }
            return true
        }

        if isRAWExtension(effectiveExt) {
            if jpegOnly {
                return false
            }
            let dest = directory.appendingPathComponent("\(stem).\(effectiveExt.uppercased())")
            try FileManager.default.copyItem(at: sourceURL, to: dest)
            if let creationDate {
                try? FileManager.default.setAttributes([.modificationDate: creationDate], ofItemAtPath: dest.path)
            }
            return true
        }

        if isHEIFExtension(effectiveExt) {
            let dest = directory.appendingPathComponent("\(stem).JPG")
            try convertToJPEGPreservingEXIF(
                sourceURL: sourceURL,
                destinationURL: dest,
                quality: 0.92,
                creationDate: creationDate
            )
            return true
        }

        let finalExt = effectiveExt.isEmpty ? "JPG" : effectiveExt.uppercased()
        let dest = directory.appendingPathComponent("\(stem).\(finalExt)")
        try FileManager.default.copyItem(at: sourceURL, to: dest)
        if let creationDate {
            try? FileManager.default.setAttributes([.modificationDate: creationDate], ofItemAtPath: dest.path)
        }
        return true
    }

    /// Detects whether an error from `PHAssetResourceManager` indicates an iCloud-only asset that
    /// is not downloaded locally (since LOUPE sets `isNetworkAccessAllowed = false`).
    static func isCloudOnlyError(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        while let err = current {
            if err.domain == PHPhotosError.errorDomain
                && err.code == PHPhotosError.Code.networkAccessRequired.rawValue
            {
                return true
            }
            if err.code == 3164 {
                return true
            }
            current = err.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }
}

// MARK: - Anti-Corruption Protocol (Unit-Testable Without System Photos)

protocol PhotoLibrarySourceProtocol: Sendable {
    func currentReadAccessStatus() -> PhotoLibraryAccessStatus
    func requestReadAccess() async -> PhotoLibraryAccessStatus
    func fetchAlbums() async -> [PhotoAlbumSummary]
    func fetchAssetIdentifiers(inAlbumID albumID: String, includeVideos: Bool, limit: Int?) async -> [String]
    func stageAssets(
        identifiers: [String],
        into directory: URL,
        includeVideos: Bool,
        jpegOnly: Bool,
        onAssetPrepared: @Sendable @escaping (Int, Int, String) -> Void
    ) async throws -> PhotoStagingBatchResult
}

// MARK: - Production System Photos Implementation (100% On-Device · Zero Network)

final class SystemPhotoLibrarySource: PhotoLibrarySourceProtocol, @unchecked Sendable {
    static let shared = SystemPhotoLibrarySource()

    private init() {}

    func currentReadAccessStatus() -> PhotoLibraryAccessStatus {
        Self.mapStatus(PHPhotoLibrary.authorizationStatus(for: .readWrite))
    }

    func requestReadAccess() async -> PhotoLibraryAccessStatus {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        return Self.mapStatus(status)
    }

    func fetchAlbums() async -> [PhotoAlbumSummary] {
        await Task.detached(priority: .userInitiated) {
            var userAlbums: [PhotoAlbumSummary] = []
            var smartAlbums: [PhotoAlbumSummary] = []
            var seenIDs = Set<String>()

            // 1. User-created albums (most useful for album-by-album photography culling).
            let userCollections = PHAssetCollection.fetchAssetCollections(
                with: .album,
                subtype: .any,
                options: nil
            )
            userCollections.enumerateObjects { collection, _, _ in
                guard !seenIDs.contains(collection.localIdentifier) else { return }
                if let summary = Self.summarize(collection: collection, kind: .userAlbum) {
                    seenIDs.insert(collection.localIdentifier)
                    userAlbums.append(summary)
                }
            }
            userAlbums.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }

            // 2. Curated smart albums (Camera Roll / Recents, Favorites, Portrait, RAW, Recently Added).
            let smartSubtypes: [PHAssetCollectionSubtype] = [
                .smartAlbumUserLibrary,
                .smartAlbumFavorites,
                .smartAlbumDepthEffect,
                .smartAlbumRAW,
                .smartAlbumRecentlyAdded,
            ]
            for subtype in smartSubtypes {
                let fetched = PHAssetCollection.fetchAssetCollections(
                    with: .smartAlbum,
                    subtype: subtype,
                    options: nil
                )
                fetched.enumerateObjects { collection, _, _ in
                    guard !seenIDs.contains(collection.localIdentifier) else { return }
                    if let summary = Self.summarize(collection: collection, kind: .smartAlbum) {
                        seenIDs.insert(collection.localIdentifier)
                        smartAlbums.append(summary)
                    }
                }
            }

            return userAlbums + smartAlbums
        }.value
    }

    func fetchAssetIdentifiers(inAlbumID albumID: String, includeVideos: Bool, limit: Int?) async -> [String] {
        await Task.detached(priority: .userInitiated) {
            let collections = PHAssetCollection.fetchAssetCollections(
                withLocalIdentifiers: [albumID],
                options: nil
            )
            guard let collection = collections.firstObject else { return [] }

            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            if includeVideos {
                options.predicate = NSPredicate(
                    format: "mediaType == %d || mediaType == %d",
                    PHAssetMediaType.image.rawValue,
                    PHAssetMediaType.video.rawValue
                )
            } else {
                options.predicate = NSPredicate(
                    format: "mediaType == %d",
                    PHAssetMediaType.image.rawValue
                )
            }
            if let limit, limit > 0 {
                options.fetchLimit = limit
            }

            let assets = PHAsset.fetchAssets(in: collection, options: options)
            var ids: [String] = []
            ids.reserveCapacity(assets.count)
            assets.enumerateObjects { asset, _, _ in
                ids.append(asset.localIdentifier)
            }
            return ids
        }.value
    }

    func stageAssets(
        identifiers: [String],
        into directory: URL,
        includeVideos: Bool,
        jpegOnly: Bool,
        onAssetPrepared: @Sendable @escaping (Int, Int, String) -> Void
    ) async throws -> PhotoStagingBatchResult {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        var assetByID: [String: PHAsset] = [:]
        fetchResult.enumerateObjects { asset, _, _ in
            assetByID[asset.localIdentifier] = asset
        }

        let orderedAssets = identifiers.compactMap { assetByID[$0] }
        let total = orderedAssets.count
        var stagedAssets = 0
        var skippedCloudOnly = 0
        var skippedRawOnly = 0
        var failures: [String] = []
        var usedStems = Set<String>()

        for (index, asset) in orderedAssets.enumerated() {
            try Task.checkCancellation()

            let resources = PHAssetResource.assetResources(for: asset)
            let fallbackName = "PHOTO_\(index + 1)"

            if asset.mediaType == .video {
                guard includeVideos else { continue }
                guard let videoResource = resources.first(where: { $0.type == .fullSizeVideo })
                    ?? resources.first(where: { $0.type == .video })
                else { continue }

                let rawName = videoResource.originalFilename
                let stem = PhotoImageConverter.allocateStem(
                    preferredStem: PhotoImageConverter.sanitizedStem(rawName, fallback: fallbackName),
                    assetID: asset.localIdentifier,
                    usedStems: &usedStems
                )
                let ext = URL(fileURLWithPath: rawName).pathExtension
                let finalExt = ext.isEmpty ? "MOV" : ext.uppercased()
                let destURL = directory.appendingPathComponent("\(stem).\(finalExt)")
                onAssetPrepared(index + 1, total, rawName)

                do {
                    try await Self.writeResourceLocally(videoResource, to: destURL, creationDate: asset.creationDate)
                    stagedAssets += 1
                } catch {
                    try? FileManager.default.removeItem(at: destURL)
                    if PhotoImageConverter.isCloudOnlyError(error) {
                        skippedCloudOnly += 1
                    } else {
                        failures.append("\(rawName): \(error.localizedDescription)")
                    }
                }
                continue
            }

            guard asset.mediaType == .image else { continue }

            // Separate primary photo resource and companion RAW resource (ignore Live Photo paired videos).
            let primaryPhoto = Self.selectPrimaryPhotoResource(from: resources)
            let companionRAW = Self.selectCompanionRAWResource(from: resources, excluding: primaryPhoto)

            guard let primary = primaryPhoto ?? companionRAW else { continue }

            let primaryIsRAW = Self.isRAWResource(primary)
            if jpegOnly && primaryIsRAW && companionRAW == nil {
                // RAW-only asset when JPEG-only is enabled -> skip consistently with SD card mode.
                skippedRawOnly += 1
                onAssetPrepared(index + 1, total, primary.originalFilename)
                continue
            }

            let preferredStem = PhotoImageConverter.sanitizedStem(
                (primaryIsRAW ? primary.originalFilename : (primaryPhoto?.originalFilename ?? primary.originalFilename)),
                fallback: fallbackName
            )
            let stem = PhotoImageConverter.allocateStem(
                preferredStem: preferredStem,
                assetID: asset.localIdentifier,
                usedStems: &usedStems
            )
            onAssetPrepared(index + 1, total, primary.originalFilename)

            var assetStaged = false
            do {
                if !primaryIsRAW {
                    try await Self.writeImageResourceLocally(
                        primary,
                        stem: stem,
                        into: directory,
                        creationDate: asset.creationDate
                    )
                    assetStaged = true
                } else if !jpegOnly {
                    try await Self.writeRAWResourceLocally(
                        primary,
                        stem: stem,
                        into: directory,
                        creationDate: asset.creationDate
                    )
                    assetStaged = true
                }

                if !jpegOnly, let rawRes = companionRAW {
                    do {
                        try await Self.writeRAWResourceLocally(
                            rawRes,
                            stem: stem,
                            into: directory,
                            creationDate: asset.creationDate
                        )
                        assetStaged = true
                    } catch {
                        if PhotoImageConverter.isCloudOnlyError(error) {
                            if !assetStaged { skippedCloudOnly += 1 }
                        } else {
                            failures.append("\(rawRes.originalFilename): \(error.localizedDescription)")
                        }
                    }
                }

                if assetStaged {
                    stagedAssets += 1
                }
            } catch {
                if PhotoImageConverter.isCloudOnlyError(error) {
                    skippedCloudOnly += 1
                } else {
                    failures.append("\(primary.originalFilename): \(error.localizedDescription)")
                }
            }
        }

        return PhotoStagingBatchResult(
            stagedAssets: stagedAssets,
            skippedCloudOnly: skippedCloudOnly,
            skippedRawOnly: skippedRawOnly,
            failures: failures
        )
    }

    // MARK: - Thumbnail Loader for Album List

    static func loadCoverThumbnail(assetID: String, targetSize: CGSize) async -> UIImage? {
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
        guard let asset = fetched.firstObject else { return nil }
        return await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = false
            options.isSynchronous = false
            var resumed = false
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: targetSize,
                contentMode: .aspectFill,
                options: options
            ) { image, _ in
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: image)
            }
        }
    }

    /// Looks up creation dates for `PHPickerResult` asset identifiers (when Read permission exists).
    static func creationDates(for assetIdentifiers: [String]) -> [String: Date] {
        guard !assetIdentifiers.isEmpty else { return [:] }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: assetIdentifiers, options: nil)
        var map: [String: Date] = [:]
        fetched.enumerateObjects { asset, _, _ in
            if let date = asset.creationDate {
                map[asset.localIdentifier] = date
            }
        }
        return map
    }

    // MARK: - Private Helpers

    private static func mapStatus(_ status: PHAuthorizationStatus) -> PhotoLibraryAccessStatus {
        switch status {
        case .authorized: return .authorized
        case .limited: return .limited
        case .notDetermined: return .notDetermined
        case .denied, .restricted: return .denied
        @unknown default: return .denied
        }
    }

    private static func summarize(collection: PHAssetCollection, kind: PhotoAlbumKind) -> PhotoAlbumSummary? {
        let imageOpts = PHFetchOptions()
        imageOpts.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        imageOpts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let images = PHAsset.fetchAssets(in: collection, options: imageOpts)

        let videoOpts = PHFetchOptions()
        videoOpts.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
        let videos = PHAsset.fetchAssets(in: collection, options: videoOpts)

        let photoCount = images.count
        let videoCount = videos.count
        guard photoCount + videoCount > 0 else { return nil }

        let coverID = images.firstObject?.localIdentifier ?? videos.firstObject?.localIdentifier
        let rawTitle = (collection.localizedTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let title = rawTitle.isEmpty ? "이름 없는 앨범" : rawTitle
        return PhotoAlbumSummary(
            id: collection.localIdentifier,
            title: title,
            kind: kind,
            photoCount: photoCount,
            videoCount: videoCount,
            coverAssetID: coverID
        )
    }

    private static func isRAWResource(_ resource: PHAssetResource) -> Bool {
        let ext = URL(fileURLWithPath: resource.originalFilename).pathExtension
        if PhotoImageConverter.isRAWExtension(ext) { return true }
        return PhotoImageConverter.isRAWUTI(resource.uniformTypeIdentifier)
    }

    private static func isHEIFResource(_ resource: PHAssetResource) -> Bool {
        let ext = URL(fileURLWithPath: resource.originalFilename).pathExtension
        if PhotoImageConverter.isHEIFExtension(ext) { return true }
        return PhotoImageConverter.isHEIFUTI(resource.uniformTypeIdentifier)
    }

    private static func selectPrimaryPhotoResource(from resources: [PHAssetResource]) -> PHAssetResource? {
        // Prefer edited full-size non-RAW photo, then original non-RAW photo, then any fullSizePhoto/photo.
        let candidates = resources.filter { $0.type == .fullSizePhoto || $0.type == .photo }
        if let editedNonRaw = candidates.first(where: { $0.type == .fullSizePhoto && !isRAWResource($0) }) {
            return editedNonRaw
        }
        if let origNonRaw = candidates.first(where: { $0.type == .photo && !isRAWResource($0) }) {
            return origNonRaw
        }
        return candidates.first(where: { $0.type == .fullSizePhoto }) ?? candidates.first
    }

    private static func selectCompanionRAWResource(
        from resources: [PHAssetResource],
        excluding primary: PHAssetResource?
    ) -> PHAssetResource? {
        resources.first { resource in
            if let primary, resource === primary { return false }
            guard resource.type == .alternatePhoto || resource.type == .photo || resource.type == .fullSizePhoto else {
                return false
            }
            return isRAWResource(resource)
        }
    }

    private static func writeImageResourceLocally(
        _ resource: PHAssetResource,
        stem: String,
        into directory: URL,
        creationDate: Date?
    ) async throws {
        if isHEIFResource(resource) {
            let tempHEIF = directory.appendingPathComponent(".\(stem).heic.tmp")
            let destJPEG = directory.appendingPathComponent("\(stem).JPG")
            defer { try? FileManager.default.removeItem(at: tempHEIF) }
            try await writeResourceLocally(resource, to: tempHEIF, creationDate: creationDate)
            try PhotoImageConverter.convertToJPEGPreservingEXIF(
                sourceURL: tempHEIF,
                destinationURL: destJPEG,
                quality: 0.92,
                creationDate: creationDate
            )
            return
        }

        let ext = URL(fileURLWithPath: resource.originalFilename).pathExtension
        let finalExt = ext.isEmpty ? "JPG" : ext.uppercased()
        let destURL = directory.appendingPathComponent("\(stem).\(finalExt)")
        try await writeResourceLocally(resource, to: destURL, creationDate: creationDate)
    }

    private static func writeRAWResourceLocally(
        _ resource: PHAssetResource,
        stem: String,
        into directory: URL,
        creationDate: Date?
    ) async throws {
        let ext = URL(fileURLWithPath: resource.originalFilename).pathExtension
        let finalExt = ext.isEmpty ? "DNG" : ext.uppercased()
        let destURL = directory.appendingPathComponent("\(stem).\(finalExt)")
        try await writeResourceLocally(resource, to: destURL, creationDate: creationDate)
    }

    private static func writeResourceLocally(
        _ resource: PHAssetResource,
        to destinationURL: URL,
        creationDate: Date?
    ) async throws {
        try? FileManager.default.removeItem(at: destinationURL)
        let options = PHAssetResourceRequestOptions()
        // Zero network traffic: strictly on-device local photos only.
        options.isNetworkAccessAllowed = false

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: resource, toFile: destinationURL, options: options) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }

        if let creationDate {
            try? FileManager.default.setAttributes(
                [.modificationDate: creationDate],
                ofItemAtPath: destinationURL.path
            )
        }
    }
}
