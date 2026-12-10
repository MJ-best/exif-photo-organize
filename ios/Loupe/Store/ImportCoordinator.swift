import Foundation
import Observation

/// Dedicated domain coordinator for importing photos into LOUPE from:
/// 1. System Photos Library albums / camera roll (album-by-album or PHPicker direct selection)
/// 2. SD cards / USB-C drives / Files folders (checksum-verified direct scan & copy)
///
/// Manages security-scoped folder access, bounded-disk batch staging (`batchSize = 20`) with
/// guaranteed temp cleanup, screen wake lock (`IdleTimerManager`), and iOS background task
/// assertions (`BackgroundTaskGuard`) independently of `LibraryStore`.
@MainActor
@Observable
final class ImportCoordinator {
    static let tempPhotosDirectoryPrefix = "loupe-photos-import-"
    static let photoBatchSize = 20

    var sheetPresented: Bool = false
    private(set) var phase: ImportPhase = .idle
    /// Supplemental note shown on the completion screen (e.g. skipped iCloud-only or RAW-only items).
    private(set) var lastImportNote: String?

    private let engineProvider: () -> (any PhotoEngineProtocol)?
    private let photoLibrary: any PhotoLibrarySourceProtocol
    private let onImportCompleted: () async -> Void
    private let onPresentError: (LoupeError) -> Void
    private let idleTimer: IdleTimerManager

    private var activeImportAccess: SecurityScopedAccess?
    private var lastImportURL: URL?
    private var cachedAlbums: [PhotoAlbumSummary] = []
    private var cachedAccessStatus: PhotoLibraryAccessStatus = .notDetermined
    private var importTask: Task<Void, Never>?

    init(
        engineProvider: @escaping () -> (any PhotoEngineProtocol)?,
        photoLibrary: any PhotoLibrarySourceProtocol = SystemPhotoLibrarySource.shared,
        onImportCompleted: @escaping () async -> Void,
        onPresentError: @escaping (LoupeError) -> Void,
        idleTimer: IdleTimerManager? = nil
    ) {
        self.engineProvider = engineProvider
        self.photoLibrary = photoLibrary
        self.onImportCompleted = onImportCompleted
        self.onPresentError = onPresentError
        self.idleTimer = idleTimer ?? .shared
    }

    func open() {
        if case .done = phase {
            phase = .idle
            lastImportNote = nil
        }
        if case .failed = phase {
            phase = .idle
            lastImportNote = nil
        }
        sheetPresented = true
    }

    func returnToIdle() {
        importTask?.cancel()
        importTask = nil
        activeImportAccess = nil
        lastImportNote = nil
        phase = .idle
    }

    // MARK: - SD Card / Files Folder Import

    func scanCardFolder(url: URL, includeVideos: Bool = true, jpegOnly: Bool = false) {
        guard let engine = engineProvider() else { return }
        lastImportURL = url
        lastImportNote = nil
        let access = SecurityScopedAccess(url: url)
        activeImportAccess = access
        let label = url.lastPathComponent
        phase = .scanning(label: label)

        importTask?.cancel()
        importTask = Task { [weak self] in
            guard let self else { return }
            do {
                let info = try await engine.scanDirectory(
                    path: url.path,
                    label: label,
                    includeVideos: includeVideos,
                    jpegOnly: jpegOnly
                )
                guard !Task.isCancelled else { return }
                let destURL = URL(fileURLWithPath: engine.rootPath)
                let freeBytes = BookmarkStore.availableCapacityBytes(at: destURL)
                self.phase = .ready(info: info, includeVideos: includeVideos, jpegOnly: jpegOnly, freeBytes: freeBytes)
            } catch {
                guard !Task.isCancelled else { return }
                let mapped = Self.mapError(error)
                self.phase = .failed(mapped)
            }
        }
    }

    func setIncludeVideos(_ includeVideos: Bool) {
        let jpegOnly: Bool
        if case let .ready(_, _, currentJpegOnly, _) = phase {
            jpegOnly = currentJpegOnly
        } else {
            jpegOnly = false
        }
        if let url = lastImportURL {
            scanCardFolder(url: url, includeVideos: includeVideos, jpegOnly: jpegOnly)
        }
    }

    func setJpegOnly(_ jpegOnly: Bool) {
        let includeVideos: Bool
        if case let .ready(_, currentIncludeVideos, _, _) = phase {
            includeVideos = currentIncludeVideos
        } else {
            includeVideos = true
        }
        if let url = lastImportURL {
            scanCardFolder(url: url, includeVideos: includeVideos, jpegOnly: jpegOnly)
        }
    }

    func startImport() {
        guard let engine = engineProvider(), case let .ready(info, _, _, freeBytes) = phase else { return }
        lastImportNote = nil
        phase = .copying(
            status: LoupeImportStatus(filesDone: 0, filesTotal: info.newFiles, bytesDone: 0, bytesTotal: info.newBytes, current: ""),
            label: info.label
        )
        let wakeToken = idleTimer.acquire(reason: "sd-import")

        importTask = Task { [weak self] in
            guard let self else {
                wakeToken.release()
                return
            }
            defer {
                wakeToken.release()
                self.activeImportAccess = nil
            }
            await BackgroundTaskGuard.run(
                name: "io.github.mj-best.loupe.import",
                onExpire: { [weak self] in
                    self?.cancel()
                }
            ) {
                do {
                    let result = try await engine.importScanned(availableBytes: freeBytes) { [weak self] status in
                        Task { @MainActor [weak self] in
                            guard let self, case .copying(_, let lbl) = self.phase else { return }
                            self.phase = .copying(status: status, label: lbl)
                        }
                    }
                    guard !Task.isCancelled else { return }
                    self.phase = .done(result)
                    LoupeLog.importer.info("Import finished: added=\(result.added) dup=\(result.duplicates) cancelled=\(result.cancelled)")
                    await self.onImportCompleted()
                } catch {
                    guard !Task.isCancelled else { return }
                    let mapped = Self.mapError(error)
                    self.phase = .failed(mapped)
                    if case .insufficientStorage = mapped {
                        self.onPresentError(mapped)
                    }
                }
            }
        }
    }

    // MARK: - System Photos Library (Album-by-Album)

    func openPhotoAlbumPicker() {
        lastImportNote = nil
        phase = .loadingAlbums
        importTask?.cancel()
        importTask = Task { [weak self] in
            guard let self else { return }
            let access = await self.photoLibrary.requestReadAccess()
            guard !Task.isCancelled else { return }
            self.cachedAccessStatus = access
            guard access == .authorized || access == .limited else {
                self.cachedAlbums = []
                self.phase = .albumPicker(albums: [], accessStatus: access)
                return
            }
            let albums = await self.photoLibrary.fetchAlbums()
            guard !Task.isCancelled else { return }
            self.cachedAlbums = albums
            self.phase = .albumPicker(albums: albums, accessStatus: access)
        }
    }

    func reloadPhotoAlbums() {
        openPhotoAlbumPicker()
    }

    func selectPhotoAlbum(_ album: PhotoAlbumSummary) {
        guard let engine = engineProvider() else { return }
        let destURL = URL(fileURLWithPath: engine.rootPath)
        let freeBytes = BookmarkStore.availableCapacityBytes(at: destURL)
        let defaultLimit = PhotoImportLimit.defaultLimit(for: album.photoCount)
        lastImportNote = nil
        phase = .photoAlbumReady(
            album: album,
            includeVideos: false,
            jpegOnly: false,
            limit: defaultLimit,
            freeBytes: freeBytes
        )
    }

    func backToAlbumPicker() {
        if cachedAlbums.isEmpty && cachedAccessStatus == .notDetermined {
            openPhotoAlbumPicker()
        } else {
            phase = .albumPicker(albums: cachedAlbums, accessStatus: cachedAccessStatus)
        }
    }

    func setPhotoAlbumIncludeVideos(_ includeVideos: Bool) {
        guard case let .photoAlbumReady(album, _, jpegOnly, limit, freeBytes) = phase else { return }
        phase = .photoAlbumReady(
            album: album,
            includeVideos: includeVideos,
            jpegOnly: jpegOnly,
            limit: limit,
            freeBytes: freeBytes
        )
    }

    func setPhotoAlbumJpegOnly(_ jpegOnly: Bool) {
        guard case let .photoAlbumReady(album, includeVideos, _, limit, freeBytes) = phase else { return }
        phase = .photoAlbumReady(
            album: album,
            includeVideos: includeVideos,
            jpegOnly: jpegOnly,
            limit: limit,
            freeBytes: freeBytes
        )
    }

    func setPhotoAlbumLimit(_ limit: PhotoImportLimit) {
        guard case let .photoAlbumReady(album, includeVideos, jpegOnly, _, freeBytes) = phase else { return }
        phase = .photoAlbumReady(
            album: album,
            includeVideos: includeVideos,
            jpegOnly: jpegOnly,
            limit: limit,
            freeBytes: freeBytes
        )
    }

    func startPhotoAlbumImport() {
        guard let engine = engineProvider(),
              case let .photoAlbumReady(album, includeVideos, jpegOnly, limit, _) = phase
        else { return }

        lastImportNote = nil
        let targetCount = limit.effectiveCount(for: album.itemCount(includeVideos: includeVideos))
        phase = .copying(
            status: LoupeImportStatus(filesDone: 0, filesTotal: max(targetCount, 1), bytesDone: 0, bytesTotal: 0, current: "앨범 목록을 준비하는 중…"),
            label: album.title
        )

        let wakeToken = idleTimer.acquire(reason: "photos-album-import")
        importTask?.cancel()
        importTask = Task { [weak self] in
            guard let self else {
                wakeToken.release()
                return
            }
            defer { wakeToken.release() }

            await BackgroundTaskGuard.run(
                name: "io.github.mj-best.loupe.import",
                onExpire: { [weak self] in
                    self?.cancel()
                }
            ) {
                await self.runPhotoAlbumImportPipeline(
                    engine: engine,
                    album: album,
                    includeVideos: includeVideos,
                    jpegOnly: jpegOnly,
                    limit: limit
                )
            }
        }
    }

    private func runPhotoAlbumImportPipeline(
        engine: any PhotoEngineProtocol,
        album: PhotoAlbumSummary,
        includeVideos: Bool,
        jpegOnly: Bool,
        limit: PhotoImportLimit
    ) async {
        let assetIDs = await photoLibrary.fetchAssetIdentifiers(
            inAlbumID: album.id,
            includeVideos: includeVideos,
            limit: limit.count
        )
        guard !Task.isCancelled else {
            phase = .done(LoupeImportResult(added: 0, updated: 0, duplicates: 0, bytes: 0, failures: [], cancelled: true))
            return
        }
        guard !assetIDs.isEmpty else {
            lastImportNote = "선택한 앨범에 가져올 항목이 없습니다."
            phase = .done(LoupeImportResult(added: 0, updated: 0, duplicates: 0, bytes: 0, failures: [], cancelled: false))
            return
        }

        let stagingRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(Self.tempPhotosDirectoryPrefix)\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stagingRoot) }

        let totalCount = assetIDs.count
        let batchSize = Self.photoBatchSize
        let destURL = URL(fileURLWithPath: engine.rootPath)

        var totalAdded = 0
        var totalUpdated = 0
        var totalDuplicates = 0
        var totalBytes: Int64 = 0
        var allFailures: [String] = []
        var totalSkippedCloud = 0
        var totalSkippedRaw = 0
        var wasCancelled = false

        var offset = 0
        var batchIndex = 0
        while offset < totalCount {
            if Task.isCancelled {
                wasCancelled = true
                break
            }

            let end = min(offset + batchSize, totalCount)
            let batchIDs = Array(assetIDs[offset..<end])
            let batchDir = stagingRoot.appendingPathComponent("batch-\(batchIndex)", isDirectory: true)
            let completedBeforeBatch = offset
            let bytesBeforeBatch = totalBytes

            do {
                let staged = try await photoLibrary.stageAssets(
                    identifiers: batchIDs,
                    into: batchDir,
                    includeVideos: includeVideos,
                    jpegOnly: jpegOnly
                ) { [weak self] idx, _, filename in
                    Task { @MainActor [weak self] in
                        guard let self, case .copying(_, let lbl) = self.phase else { return }
                        self.phase = .copying(
                            status: LoupeImportStatus(
                                filesDone: completedBeforeBatch + idx - 1,
                                filesTotal: totalCount,
                                bytesDone: bytesBeforeBatch,
                                bytesTotal: 0,
                                current: "사진 준비 중 · \(filename)"
                            ),
                            label: lbl
                        )
                    }
                }
                totalSkippedCloud += staged.skippedCloudOnly
                totalSkippedRaw += staged.skippedRawOnly
                allFailures.append(contentsOf: staged.failures)

                if Task.isCancelled {
                    try? FileManager.default.removeItem(at: batchDir)
                    wasCancelled = true
                    break
                }

                if staged.stagedAssets > 0 {
                    _ = try await engine.scanDirectory(
                        path: batchDir.path,
                        label: album.title,
                        includeVideos: includeVideos,
                        jpegOnly: jpegOnly
                    )
                    let freeBytes = BookmarkStore.availableCapacityBytes(at: destURL)
                    let batchResult = try await engine.importScanned(availableBytes: freeBytes) { [weak self] status in
                        Task { @MainActor [weak self] in
                            guard let self, case .copying(_, let lbl) = self.phase else { return }
                            let doneCount = min(totalCount, completedBeforeBatch + status.filesDone)
                            self.phase = .copying(
                                status: LoupeImportStatus(
                                    filesDone: doneCount,
                                    filesTotal: totalCount,
                                    bytesDone: bytesBeforeBatch + status.bytesDone,
                                    bytesTotal: 0,
                                    current: status.current
                                ),
                                label: lbl
                            )
                        }
                    }

                    totalAdded += batchResult.added
                    totalUpdated += batchResult.updated
                    totalDuplicates += batchResult.duplicates
                    totalBytes += batchResult.bytes
                    allFailures.append(contentsOf: batchResult.failures)
                    if batchResult.cancelled {
                        try? FileManager.default.removeItem(at: batchDir)
                        wasCancelled = true
                        break
                    }
                }

                try? FileManager.default.removeItem(at: batchDir)
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: batchDir)
                wasCancelled = true
                break
            } catch {
                try? FileManager.default.removeItem(at: batchDir)
                let mapped = Self.mapError(error)
                phase = .failed(mapped)
                if case .insufficientStorage = mapped {
                    onPresentError(mapped)
                }
                return
            }

            offset = end
            batchIndex += 1
            phase = .copying(
                status: LoupeImportStatus(
                    filesDone: offset,
                    filesTotal: totalCount,
                    bytesDone: totalBytes,
                    bytesTotal: 0,
                    current: ""
                ),
                label: album.title
            )
        }

        lastImportNote = Self.buildImportNote(
            skippedCloudOnly: totalSkippedCloud,
            skippedRawOnly: totalSkippedRaw
        )
        let finalResult = LoupeImportResult(
            added: totalAdded,
            updated: totalUpdated,
            duplicates: totalDuplicates,
            bytes: totalBytes,
            failures: allFailures,
            cancelled: wasCancelled
        )
        phase = .done(finalResult)
        LoupeLog.importer.info(
            "Photo album import finished: album=\(album.title) added=\(totalAdded) dup=\(totalDuplicates) cloudSkipped=\(totalSkippedCloud) cancelled=\(wasCancelled)"
        )
        if totalAdded > 0 || totalUpdated > 0 {
            await onImportCompleted()
        }
    }

    // MARK: - Direct Photo Picker Import (PHPicker — No Full Library Permission Required)

    func beginPreparingPickedPhotos(count: Int, label: String = "사진 앱 선택") {
        guard count > 0 else { return }
        lastImportNote = nil
        phase = .copying(
            status: LoupeImportStatus(
                filesDone: 0,
                filesTotal: count,
                bytesDone: 0,
                bytesTotal: 0,
                current: "사진 앱에서 \(LoupeFormat.count(count))장 불러오는 중…"
            ),
            label: label
        )
    }

    func importPickedPhotos(_ items: [PickedPhotoItem], stagingFolderToCleanup: URL?, label: String = "사진 앱 선택") {
        guard let engine = engineProvider() else {
            if let stagingFolderToCleanup { try? FileManager.default.removeItem(at: stagingFolderToCleanup) }
            phase = .idle
            return
        }
        guard !items.isEmpty else {
            if let stagingFolderToCleanup { try? FileManager.default.removeItem(at: stagingFolderToCleanup) }
            phase = .failed(.io("선택한 사진을 불러오지 못했습니다. 기기에 저장된 사진인지 확인한 뒤 다시 시도해 주세요."))
            return
        }

        lastImportNote = nil
        phase = .copying(
            status: LoupeImportStatus(filesDone: 0, filesTotal: items.count, bytesDone: 0, bytesTotal: 0, current: "선택한 사진을 준비하는 중…"),
            label: label
        )

        let wakeToken = idleTimer.acquire(reason: "photos-picker-import")
        importTask?.cancel()
        importTask = Task { [weak self] in
            guard let self else {
                if let stagingFolderToCleanup { try? FileManager.default.removeItem(at: stagingFolderToCleanup) }
                wakeToken.release()
                return
            }
            defer {
                if let stagingFolderToCleanup { try? FileManager.default.removeItem(at: stagingFolderToCleanup) }
                wakeToken.release()
            }

            await BackgroundTaskGuard.run(
                name: "io.github.mj-best.loupe.import",
                onExpire: { [weak self] in
                    self?.cancel()
                }
            ) {
                await self.runPickedPhotosImportPipeline(engine: engine, items: items, label: label)
            }
        }
    }

    private func runPickedPhotosImportPipeline(
        engine: any PhotoEngineProtocol,
        items: [PickedPhotoItem],
        label: String
    ) async {
        let normalizedRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(Self.tempPhotosDirectoryPrefix)\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: normalizedRoot) }

        let totalCount = items.count
        let batchSize = Self.photoBatchSize
        let destURL = URL(fileURLWithPath: engine.rootPath)
        let creationDates = SystemPhotoLibrarySource.creationDates(
            for: items.compactMap(\.assetIdentifier)
        )

        var totalAdded = 0
        var totalUpdated = 0
        var totalDuplicates = 0
        var totalBytes: Int64 = 0
        var allFailures: [String] = []
        var wasCancelled = false

        var offset = 0
        var batchIndex = 0
        while offset < totalCount {
            if Task.isCancelled {
                wasCancelled = true
                break
            }

            let end = min(offset + batchSize, totalCount)
            let batch = Array(items[offset..<end])
            let batchDir = normalizedRoot.appendingPathComponent("batch-\(batchIndex)", isDirectory: true)
            let completedBeforeBatch = offset
            let bytesBeforeBatch = totalBytes

            do {
                try FileManager.default.createDirectory(at: batchDir, withIntermediateDirectories: true)
                var usedStems = Set<String>()
                var stagedCount = 0

                for (idx, item) in batch.enumerated() {
                    try Task.checkCancellation()
                    let fallback = "PHOTO_\(completedBeforeBatch + idx + 1)"
                    let stem = PhotoImageConverter.allocateStem(
                        preferredStem: PhotoImageConverter.sanitizedStem(item.originalFilename, fallback: fallback),
                        assetID: item.assetIdentifier ?? "\(completedBeforeBatch + idx)",
                        usedStems: &usedStems
                    )
                    let creationDate = item.assetIdentifier.flatMap { creationDates[$0] }
                    phase = .copying(
                        status: LoupeImportStatus(
                            filesDone: completedBeforeBatch + idx,
                            filesTotal: totalCount,
                            bytesDone: bytesBeforeBatch,
                            bytesTotal: 0,
                            current: "사진 준비 중 · \(item.originalFilename)"
                        ),
                        label: label
                    )
                    do {
                        let staged = try PhotoImageConverter.stageLocalFile(
                            from: item.fileURL,
                            originalFilename: item.originalFilename,
                            into: batchDir,
                            stem: stem,
                            isVideo: item.isVideo,
                            jpegOnly: false,
                            creationDate: creationDate
                        )
                        if staged { stagedCount += 1 }
                    } catch {
                        allFailures.append("\(item.originalFilename): \(error.localizedDescription)")
                    }
                }

                if stagedCount > 0 {
                    _ = try await engine.scanDirectory(
                        path: batchDir.path,
                        label: label,
                        includeVideos: true,
                        jpegOnly: false
                    )
                    let freeBytes = BookmarkStore.availableCapacityBytes(at: destURL)
                    let batchResult = try await engine.importScanned(availableBytes: freeBytes) { [weak self] status in
                        Task { @MainActor [weak self] in
                            guard let self, case .copying(_, let lbl) = self.phase else { return }
                            self.phase = .copying(
                                status: LoupeImportStatus(
                                    filesDone: min(totalCount, completedBeforeBatch + status.filesDone),
                                    filesTotal: totalCount,
                                    bytesDone: bytesBeforeBatch + status.bytesDone,
                                    bytesTotal: 0,
                                    current: status.current
                                ),
                                label: lbl
                            )
                        }
                    }
                    totalAdded += batchResult.added
                    totalUpdated += batchResult.updated
                    totalDuplicates += batchResult.duplicates
                    totalBytes += batchResult.bytes
                    allFailures.append(contentsOf: batchResult.failures)
                    if batchResult.cancelled {
                        try? FileManager.default.removeItem(at: batchDir)
                        wasCancelled = true
                        break
                    }
                }

                try? FileManager.default.removeItem(at: batchDir)
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: batchDir)
                wasCancelled = true
                break
            } catch {
                try? FileManager.default.removeItem(at: batchDir)
                let mapped = Self.mapError(error)
                phase = .failed(mapped)
                if case .insufficientStorage = mapped {
                    onPresentError(mapped)
                }
                return
            }

            offset = end
            batchIndex += 1
        }

        let finalResult = LoupeImportResult(
            added: totalAdded,
            updated: totalUpdated,
            duplicates: totalDuplicates,
            bytes: totalBytes,
            failures: allFailures,
            cancelled: wasCancelled
        )
        phase = .done(finalResult)
        if totalAdded > 0 || totalUpdated > 0 {
            await onImportCompleted()
        }
    }

    // MARK: - Cancellation & Cleanup

    func cancel() {
        importTask?.cancel()
        Task { [weak self] in
            await self?.engineProvider()?.cancelImport()
        }
    }

    func resetForLibrarySwitch() {
        importTask?.cancel()
        importTask = nil
        activeImportAccess = nil
        lastImportURL = nil
        lastImportNote = nil
        cachedAlbums = []
        phase = .idle
    }

    /// Removes orphaned `loupe-photos-import-*` staging folders left behind by forced termination.
    func cleanupOrphanedTempDirectories() {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
        guard let entries = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) else {
            return
        }
        for url in entries where url.lastPathComponent.hasPrefix(Self.tempPhotosDirectoryPrefix) {
            try? fm.removeItem(at: url)
        }
    }

    static func buildImportNote(skippedCloudOnly: Int, skippedRawOnly: Int) -> String? {
        var parts: [String] = []
        if skippedCloudOnly > 0 {
            parts.append("기기에 내려받지 않은 iCloud 사진 \(LoupeFormat.count(skippedCloudOnly))장은 건너뛰었습니다. 사진 앱에서 먼저 열어 내려받은 뒤 다시 가져올 수 있습니다.")
        }
        if skippedRawOnly > 0 {
            parts.append("JPEG가 없는 RAW 단독 사진 \(LoupeFormat.count(skippedRawOnly))장은 'JPEG만 가져오기' 설정으로 제외했습니다.")
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    private static func mapError(_ error: Error) -> LoupeError {
        if let loupe = error as? LoupeError { return loupe }
        return .other(error.localizedDescription)
    }
}
