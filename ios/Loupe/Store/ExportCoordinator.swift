import Foundation
import Observation
import Photos

/// Dedicated domain coordinator for JPEG / resized (GPS-stripped) / RAW+XMP export staging.
/// Manages validated file collection, temporary staging directory lifecycle, direct Photos Library
/// saving (`.addOnly`), screen wake lock, and background task protection.
@MainActor
@Observable
final class ExportCoordinator {
    static let tempDirectoryPrefix = "loupe-export-"

    var sheetPresented: Bool = false
    private(set) var phase: ExportPhase = .idle
    private(set) var photoSaveState: PhotoLibrarySaveState = .idle
    private(set) var deliveryFeedback: ExportDeliveryFeedback?

    private let engineProvider: () -> (any PhotoEngineProtocol)?
    private let idleTimer: IdleTimerManager

    private var exportTask: Task<Void, Never>?
    private var photoSaveTask: Task<Void, Never>?
    private var stagedDirectory: URL?

    init(
        engineProvider: @escaping () -> (any PhotoEngineProtocol)?,
        idleTimer: IdleTimerManager? = nil
    ) {
        self.engineProvider = engineProvider
        self.idleTimer = idleTimer ?? .shared
    }

    func open(for ids: [Int64]) {
        guard let engine = engineProvider(), !ids.isEmpty else { return }
        photoSaveTask?.cancel()
        photoSaveTask = nil
        photoSaveState = .idle
        deliveryFeedback = nil
        cleanupTempDirectory()
        sheetPresented = true
        phase = .planning
        exportTask?.cancel()
        exportTask = Task { [weak self] in
            guard let self else { return }
            do {
                let plan = try await engine.exportPlan(ids: ids)
                guard !Task.isCancelled else { return }
                self.phase = .ready(ids: ids, plan: plan)
            } catch {
                guard !Task.isCancelled else { return }
                self.phase = .failed(Self.mapError(error))
            }
        }
    }

    func run(mode: LoupeExportMode, longEdge: Int, quality: Int, dateNames: Bool) {
        guard let engine = engineProvider(), case let .ready(ids, _) = phase else { return }
        photoSaveTask?.cancel()
        photoSaveTask = nil
        photoSaveState = .idle
        deliveryFeedback = nil
        cleanupTempDirectory()

        let outDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(Self.tempDirectoryPrefix)\(UUID().uuidString)", isDirectory: true)
        stagedDirectory = outDir
        phase = .running(done: 0, total: ids.count)

        let wakeToken = idleTimer.acquire(reason: "photo-export")
        exportTask = Task { [weak self] in
            guard let self else {
                wakeToken.release()
                return
            }
            defer { wakeToken.release() }
            await BackgroundTaskGuard.run(
                name: "io.github.mj-best.loupe.export",
                onExpire: { [weak self] in
                    self?.cancel()
                }
            ) {
                do {
                    let result = try await engine.exportPhotos(
                        ids: ids,
                        destDir: outDir.path,
                        mode: mode,
                        longEdge: longEdge,
                        quality: quality,
                        dateNames: dateNames
                    ) { [weak self] done, total in
                        Task { @MainActor [weak self] in
                            guard let self, case .running = self.phase else { return }
                            self.phase = .running(done: done, total: total)
                        }
                    }
                    guard !Task.isCancelled else {
                        self.cleanupTempDirectory()
                        return
                    }
                    if result.cancelled {
                        self.cleanupTempDirectory()
                        self.phase = .done(result: result, outputDirectory: outDir, files: [], mode: mode)
                        LoupeLog.exporter.info("Export cancelled by user")
                        return
                    }

                    let files = Self.collectExportFiles(in: outDir)
                    if result.files > 0 && files.isEmpty {
                        self.cleanupTempDirectory()
                        self.phase = .failed(.notFound("내보낸 파일을 찾지 못했습니다. 다시 시도해 주세요."))
                        LoupeLog.exporter.error("Export reported \(result.files) files but staging folder was empty")
                        return
                    }

                    self.phase = .done(result: result, outputDirectory: outDir, files: files, mode: mode)
                    LoupeLog.exporter.info(
                        "Export finished: reported=\(result.files) staged=\(files.count) bytes=\(result.bytes)"
                    )
                } catch {
                    self.cleanupTempDirectory()
                    guard !Task.isCancelled else { return }
                    self.phase = .failed(Self.mapError(error))
                }
            }
        }
    }

    func cancel() {
        Task { [weak self] in
            await self?.engineProvider()?.cancelExport()
        }
    }

    func recordDeliveryFeedback(_ text: String, tone: ExportDeliveryFeedback.Tone) {
        deliveryFeedback = ExportDeliveryFeedback(text: text, tone: tone)
    }

    /// Saves staged image files directly into the system Photos Library using `.addOnly` permission.
    /// Processes in batches of 10 with `shouldMoveFile = false` so staged files remain available for
    /// AirDrop / Files export right afterward.
    func saveToPhotoLibrary(urls: [URL]) {
        let imageURLs = Self.photoLibraryCompatibleURLs(from: urls)
        guard !imageURLs.isEmpty else {
            photoSaveState = .failed("사진 앱에 저장할 수 있는 이미지 파일이 없습니다.")
            return
        }
        if case .saving = photoSaveState { return }

        photoSaveTask?.cancel()
        photoSaveState = .saving(done: 0, total: imageURLs.count)
        deliveryFeedback = nil

        let wakeToken = idleTimer.acquire(reason: "photo-library-save")
        photoSaveTask = Task { [weak self] in
            guard let self else {
                wakeToken.release()
                return
            }
            defer { wakeToken.release() }

            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard !Task.isCancelled else { return }
            guard status == .authorized || status == .limited else {
                self.photoSaveState = .failed("사진 앱 저장 권한이 꺼져 있습니다. 설정 → LOUPE → 사진에서 '사진 추가만'을 허용해 주세요.")
                return
            }

            let batchSize = 10
            var saved = 0
            do {
                var offset = 0
                while offset < imageURLs.count {
                    guard !Task.isCancelled else { return }
                    let end = min(offset + batchSize, imageURLs.count)
                    let batch = Array(imageURLs[offset..<end])
                    try await PHPhotoLibrary.shared().performChanges {
                        for url in batch {
                            let request = PHAssetCreationRequest.forAsset()
                            let options = PHAssetResourceCreationOptions()
                            options.shouldMoveFile = false
                            options.originalFilename = url.lastPathComponent
                            request.addResource(with: .photo, fileURL: url, options: options)
                        }
                    }
                    saved += batch.count
                    offset = end
                    self.photoSaveState = .saving(done: saved, total: imageURLs.count)
                }
                self.photoSaveState = .saved(count: saved)
                self.recordDeliveryFeedback("사진 앱(앨범)에 \(saved)장을 저장했습니다.", tone: .success)
                LoupeLog.exporter.info("Saved \(saved) photos to Photos Library")
            } catch {
                guard !Task.isCancelled else { return }
                let msg = saved > 0
                    ? "\(saved)장 저장 후 중단되었습니다: \(error.localizedDescription)"
                    : "사진 앱에 저장하지 못했습니다: \(error.localizedDescription)"
                self.photoSaveState = .failed(msg)
                LoupeLog.exporter.error("Photo library save failed after \(saved): \(error.localizedDescription)")
            }
        }
    }

    /// Called by `RootView`'s `.sheet(isPresented:onDismiss:)` only after the entire Export sheet
    /// has actually closed (never while a child Share Sheet or Files picker is active).
    func onSheetDismissed() {
        if case .running = phase {
            cancel()
        }
        exportTask?.cancel()
        exportTask = nil
        photoSaveTask?.cancel()
        photoSaveTask = nil
        cleanupTempDirectory()
        phase = .idle
        photoSaveState = .idle
        deliveryFeedback = nil
    }

    func cleanupTempDirectory() {
        if let dir = stagedDirectory {
            try? FileManager.default.removeItem(at: dir)
            stagedDirectory = nil
        }
        if case let .done(_, outDir, _, _) = phase {
            try? FileManager.default.removeItem(at: outDir)
        }
    }

    /// Removes stale `loupe-export-*` directories left behind if the app was terminated mid-export.
    func cleanupOrphanedTempDirectories(
        in baseDirectory: URL? = nil,
        olderThan maxAge: TimeInterval = 12 * 3600,
        now: Date = Date()
    ) {
        let fm = FileManager.default
        let root = baseDirectory ?? fm.temporaryDirectory
        guard let entries = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let activePath = stagedDirectory?.standardizedFileURL.path
        for entry in entries {
            guard entry.lastPathComponent.hasPrefix(Self.tempDirectoryPrefix) else { continue }
            if entry.standardizedFileURL.path == activePath { continue }
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
            guard values?.isDirectory == true else { continue }
            let modified = values?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(modified) >= maxAge {
                try? fm.removeItem(at: entry)
            }
        }
    }

    func resetForLibrarySwitch() {
        exportTask?.cancel()
        exportTask = nil
        photoSaveTask?.cancel()
        photoSaveTask = nil
        cleanupTempDirectory()
        phase = .idle
        photoSaveState = .idle
        deliveryFeedback = nil
    }

    /// Collects non-hidden regular files from a staging directory sorted deterministically by name.
    static func collectExportFiles(in directory: URL) -> [URL] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return entries
            .filter { url in
                (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }
            .sorted { lhs, rhs in
                lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
            }
    }

    /// Filters staged URLs to standard still-image formats accepted by `PHAssetCreationRequest`.
    static func photoLibraryCompatibleURLs(from urls: [URL]) -> [URL] {
        let supported: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "tif", "tiff"]
        return urls.filter { supported.contains($0.pathExtension.lowercased()) }
    }

    private static func mapError(_ error: Error) -> LoupeError {
        if let loupe = error as? LoupeError { return loupe }
        return .other(error.localizedDescription)
    }
}
