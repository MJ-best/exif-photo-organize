import SwiftUI
import UIKit
import XCTest
@testable import Loupe

@MainActor
final class LibraryStoreTests: XCTestCase {
    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "loupe.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func makeStore(
        sampleCount: Int = 12,
        userDefaults: UserDefaults? = nil,
        suppressAutoOnboarding: Bool = true,
        idleTimer: IdleTimerManager? = nil,
        photoLibrary: any PhotoLibrarySourceProtocol = SystemPhotoLibrarySource.shared
    ) -> (LibraryStore, MockPhotoEngine) {
        let mock = MockPhotoEngine(sampleCount: sampleCount)
        let store = LibraryStore(
            engine: mock,
            userDefaults: userDefaults ?? makeIsolatedDefaults(),
            suppressAutoOnboarding: suppressAutoOnboarding,
            idleTimer: idleTimer ?? IdleTimerManager(applyDisabled: { _ in }),
            photoLibrary: photoLibrary,
            learnDebounceNanoseconds: 20_000_000,
            engineFactory: { _ in mock }
        )
        return (store, mock)
    }

    func testBootstrapLoadsAtomicSnapshotAndFirstWindow() async {
        let (store, _) = makeStore(sampleCount: 15)
        await store.bootstrap()

        XCTAssertTrue(store.isReady)
        XCTAssertEqual(store.visibleIDs.count, 15)
        XCTAssertEqual(store.counts.all, 15)
        XCTAssertEqual(store.summaries.count, 15)
        XCTAssertFalse(store.rules.isEmpty)
    }

    func testOptimisticRatingUpdatesImmediatelyAndRollsBackOnFailure() async {
        let (store, mock) = makeStore(sampleCount: 6)
        await store.bootstrap()

        let targetID = try! XCTUnwrap(store.visibleIDs.first)
        let originalRating = store.summaries[targetID]?.rating ?? 0

        await mock.setInjectedError(.io("디스크 쓰기 실패"))
        store.rate(ids: [targetID], rating: 5)
        XCTAssertEqual(store.summaries[targetID]?.rating, 5)

        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(store.summaries[targetID]?.rating, originalRating)
        XCTAssertFalse(store.canUndo)
        XCTAssertNotNil(store.recoveryAlert)
    }

    func testUndoRestoresSingleAndBulkDecisionsAtomically() async {
        let (store, mock) = makeStore(sampleCount: 6)
        await store.bootstrap()

        let ids = Array(store.visibleIDs.prefix(3))
        let original = ids.map { id in
            (id: id, rating: store.summaries[id]?.rating ?? 0, flag: store.summaries[id]?.flag ?? 0)
        }

        // Single rating followed by bulk reject.
        store.rate(ids: [ids[0]], rating: 5)
        XCTAssertTrue(store.canUndo)
        XCTAssertEqual(store.summaries[ids[0]]?.rating, 5)

        store.flag(ids: ids, flag: -1)
        XCTAssertEqual(store.toast?.undoAvailable, true)
        for id in ids {
            XCTAssertEqual(store.summaries[id]?.flag, -1)
        }

        // Undo bulk reject -> restores all 3 flags while keeping ids[0]'s 5-star rating.
        store.undoLastDecision()
        try? await Task.sleep(nanoseconds: 100_000_000)
        for orig in original {
            XCTAssertEqual(store.summaries[orig.id]?.flag, orig.flag)
        }
        XCTAssertEqual(store.summaries[ids[0]]?.rating, 5)

        // Undo single rating -> restores ids[0]'s original rating.
        store.undoLastDecision()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(store.summaries[ids[0]]?.rating, original[0].rating)
        XCTAssertFalse(store.canUndo)

        let restores = await mock.restoreCallCount
        XCTAssertEqual(restores, 2)
    }

    func testBackgroundSuspendDropsDBAndReleasesMLModels() async {
        let (store, mock) = makeStore(sampleCount: 8)
        await store.bootstrap()

        await store.handleScenePhase(.background)
        let suspends = await mock.suspendCallCount
        let releases = await mock.releaseModelsCallCount
        XCTAssertTrue(store.isSuspended)
        XCTAssertEqual(suspends, 1)
        XCTAssertEqual(releases, 1)

        await store.handleScenePhase(.active)
        let resumes = await mock.resumeCallCount
        XCTAssertFalse(store.isSuspended)
        XCTAssertEqual(resumes, 1)
    }

    func testBackgroundSuspendPreservesPendingBackgroundAnalysisFlag() async {
        let (store, mock) = makeStore(sampleCount: 6)
        await mock.setPendingAnalysis(10)
        await mock.setAnalyzeStepDelay(50_000_000)
        await store.bootstrap()

        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertNotNil(store.analyzer.progress)

        // Transitioning to background cancels foreground analysis (clearing UI progress)
        // while preserving `hasPendingBackgroundAnalysis` for `BGProcessingTask` scheduling.
        await store.handleScenePhase(.background)
        XCTAssertTrue(store.isSuspended)
        XCTAssertNil(store.analyzer.progress)
        XCTAssertTrue(store.hasPendingBackgroundAnalysis)
    }

    func testImportAndExportCoordinatorsManageLifecycleAndWakeLock() async {
        var idleDisabledHistory: [Bool] = []
        let wakeManager = IdleTimerManager { disabled in
            idleDisabledHistory.append(disabled)
        }
        let (store, _) = makeStore(sampleCount: 4, idleTimer: wakeManager)
        await store.bootstrap()

        let dummyFolder = FileManager.default.temporaryDirectory
        store.importer.scanCardFolder(url: dummyFolder, includeVideos: true)
        try? await Task.sleep(nanoseconds: 60_000_000)
        if case .ready = store.importer.phase {
            store.importer.startImport()
            try? await Task.sleep(nanoseconds: 80_000_000)
        } else {
            XCTFail("Expected ImportCoordinator to reach .ready")
        }
        if case .done(let result) = store.importer.phase {
            XCTAssertEqual(result.added, 12)
        } else {
            XCTFail("Expected ImportCoordinator to reach .done")
        }

        // Export flow
        store.exporter.open(for: [store.visibleIDs[0], store.visibleIDs[1]])
        try? await Task.sleep(nanoseconds: 60_000_000)
        if case .ready = store.exporter.phase {
            store.exporter.run(mode: .jpegOnly, longEdge: 2048, quality: 88, dateNames: true)
            try? await Task.sleep(nanoseconds: 80_000_000)
        } else {
            XCTFail("Expected ExportCoordinator to reach .ready")
        }
        if case let .done(res, outDir, files, exportMode) = store.exporter.phase {
            XCTAssertEqual(res.files, 2)
            XCTAssertEqual(files.count, 2)
            XCTAssertEqual(exportMode, .jpegOnly)
            XCTAssertTrue(FileManager.default.fileExists(atPath: outDir.path))
            XCTAssertEqual(SystemExportPresenter.validatedExistingFiles(files).count, 2)
            store.exporter.onSheetDismissed()
            XCTAssertFalse(FileManager.default.fileExists(atPath: outDir.path))
            XCTAssertEqual(store.exporter.phase, .idle)
        } else {
            XCTFail("Expected ExportCoordinator to reach .done")
        }

        // Wake lock was acquired and cleanly restored to activeCount == 0.
        XCTAssertEqual(wakeManager.activeCount, 0)
        XCTAssertEqual(idleDisabledHistory.first, true)
        XCTAssertEqual(idleDisabledHistory.last, false)
    }

    func testInsufficientStorageProducesTargetedRecoveryAlert() async {
        let alert = RecoveryAlert.from(.insufficientStorage(requiredBytes: 1_000_000_000, availableBytes: 100_000_000))
        XCTAssertEqual(alert.primaryAction, .openSettingsToEmptyTrash)
        XCTAssertNotNil(alert.primaryActionTitle)

        let permAlert = RecoveryAlert.from(.permissionDenied("bookmark expired"))
        XCTAssertEqual(permAlert.primaryAction, .pickLibraryFolder)
    }

    func testDeleteUpdatesViewerSessionAndPrunesUndoStack() async {
        let (store, _) = makeStore(sampleCount: 5)
        await store.bootstrap()
        let first = store.visibleIDs[0]
        let second = store.visibleIDs[1]

        store.rate(ids: [first], rating: 4)
        XCTAssertTrue(store.canUndo)

        store.openViewer(at: first)
        XCTAssertEqual(store.viewer?.currentID, first)

        store.askDelete(ids: [first])
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertNotNil(store.deleteConfirmation)

        store.confirmDelete()
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(store.viewer?.currentID, second)
        XCTAssertEqual(store.counts.all, 4)
        XCTAssertGreaterThan(store.trashBytes, 0)
        XCTAssertFalse(store.canUndo)
    }

    func testAutoFrameAndResetFramingBumpReloadToken() async {
        let (store, _) = makeStore(sampleCount: 3)
        await store.bootstrap()
        let first = store.visibleIDs[0]
        store.openViewer(at: first)
        try? await Task.sleep(nanoseconds: 40_000_000)

        let tokenBefore = store.imageReloadToken
        store.autoFrame(id: first, compose: true)
        try? await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertGreaterThan(store.imageReloadToken, tokenBefore)
        XCTAssertEqual(store.activeDetail?.summary.hasFraming, true)
        XCTAssertNotNil(store.activeDetail?.framing)

        let tokenAfterAuto = store.imageReloadToken
        store.resetFraming(id: first)
        try? await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertGreaterThan(store.imageReloadToken, tokenAfterAuto)
        XCTAssertEqual(store.activeDetail?.summary.hasFraming, false)
        XCTAssertNil(store.activeDetail?.framing)
    }

    func testOptimizeStorageCallsEngineAndShowsToast() async {
        let (store, mock) = makeStore(sampleCount: 4)
        await store.bootstrap()

        store.optimizeStorage()
        try? await Task.sleep(nanoseconds: 80_000_000)

        let calls = await mock.optimizeCallCount
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(store.isOptimizingStorage)
        XCTAssertNotNil(store.toast)
    }

    func testEmptyLibraryBootstrapSucceeds() async {
        let (store, _) = makeStore(sampleCount: 0)
        await store.bootstrap()

        XCTAssertTrue(store.isReady)
        XCTAssertTrue(store.visibleIDs.isEmpty)
        XCTAssertEqual(store.counts, .zero)
    }

    func testFirstRunOnboardingPresentedOnlyForEmptyUnseenLibrary() async {
        let defaults = makeIsolatedDefaults()
        let (store, _) = makeStore(
            sampleCount: 0,
            userDefaults: defaults,
            suppressAutoOnboarding: false
        )
        await store.bootstrap()

        XCTAssertTrue(store.onboardingPresented)

        store.completeOnboarding()
        XCTAssertFalse(store.onboardingPresented)
        XCTAssertTrue(defaults.bool(forKey: LibraryStore.onboardingCompletedKey))

        let (secondStore, _) = makeStore(
            sampleCount: 0,
            userDefaults: defaults,
            suppressAutoOnboarding: false
        )
        await secondStore.bootstrap()
        XCTAssertFalse(secondStore.onboardingPresented)
    }

    func testOnboardingSuppressedWhenLibraryAlreadyHasPhotos() async {
        let defaults = makeIsolatedDefaults()
        let (store, _) = makeStore(
            sampleCount: 5,
            userDefaults: defaults,
            suppressAutoOnboarding: false
        )
        await store.bootstrap()

        XCTAssertFalse(store.onboardingPresented)
    }

    func testViewerGestureTipDismissesAndPersists() async {
        let defaults = makeIsolatedDefaults()
        let (store, _) = makeStore(sampleCount: 3, userDefaults: defaults)
        await store.bootstrap()

        XCTAssertFalse(store.hasDismissedViewerGestureTip)
        store.dismissViewerGestureTip()
        XCTAssertTrue(store.hasDismissedViewerGestureTip)
        XCTAssertTrue(defaults.bool(forKey: LibraryStore.viewerGestureTipSeenKey))

        let (secondStore, _) = makeStore(sampleCount: 3, userDefaults: defaults)
        XCTAssertTrue(secondStore.hasDismissedViewerGestureTip)
    }

    func testSampleModeEntersIsolatedLibraryAndExitsCleanly() async {
        let defaults = makeIsolatedDefaults()
        let store = LibraryStore(
            engine: MockPhotoEngine(sampleCount: 0),
            userDefaults: defaults,
            suppressAutoOnboarding: false,
            idleTimer: IdleTimerManager(applyDisabled: { _ in }),
            learnDebounceNanoseconds: 20_000_000,
            engineFactory: { path in
                MockPhotoEngine(sampleCount: path.contains("LOUPE-Sample") ? 5 : 0)
            }
        )
        await store.bootstrap()
        XCTAssertTrue(store.onboardingPresented)
        XCTAssertFalse(store.isSampleMode)

        let dummySampleDir = FileManager.default.temporaryDirectory
        await store.enterSampleMode(sampleDirectory: dummySampleDir)

        XCTAssertTrue(store.isSampleMode)
        XCTAssertFalse(store.onboardingPresented)
        XCTAssertEqual(store.counts.all, 5)
        XCTAssertEqual(store.libraryDisplayName, "견본 사진 체험")

        await store.exitSampleMode()

        XCTAssertFalse(store.isSampleMode)
        XCTAssertEqual(store.counts.all, 0)
        XCTAssertEqual(store.libraryDisplayName, "이 기기 · LOUPE")
    }

    func testOpenImportDuringSampleModeExitsSampleModeFirst() async {
        let defaults = makeIsolatedDefaults()
        let store = LibraryStore(
            engine: MockPhotoEngine(sampleCount: 0),
            userDefaults: defaults,
            suppressAutoOnboarding: true,
            idleTimer: IdleTimerManager(applyDisabled: { _ in }),
            learnDebounceNanoseconds: 20_000_000,
            engineFactory: { path in
                MockPhotoEngine(sampleCount: path.contains("LOUPE-Sample") ? 5 : 0)
            }
        )
        await store.bootstrap()

        await store.enterSampleMode(sampleDirectory: FileManager.default.temporaryDirectory)
        XCTAssertTrue(store.isSampleMode)

        store.openImport()
        try? await Task.sleep(nanoseconds: 120_000_000)

        XCTAssertFalse(store.isSampleMode)
        XCTAssertTrue(store.importer.sheetPresented)
    }

    func testCollectExportFilesFiltersHiddenAndDirectoriesAndSortsNaturally() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("loupe-test-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let subDir = tmp.appendingPathComponent("subdir", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try Data("hidden".utf8).write(to: tmp.appendingPathComponent(".DS_Store"))
        try Data("part".utf8).write(to: tmp.appendingPathComponent(".IMG_0001.jpg.part"))
        try Data("a".utf8).write(to: tmp.appendingPathComponent("IMG_10.jpg"))
        try Data("b".utf8).write(to: tmp.appendingPathComponent("IMG_2.jpg"))
        try Data("c".utf8).write(to: tmp.appendingPathComponent("IMG_1.CR3"))
        try Data("d".utf8).write(to: tmp.appendingPathComponent("IMG_1.xmp"))

        let collected = ExportCoordinator.collectExportFiles(in: tmp)
        XCTAssertEqual(
            collected.map(\.lastPathComponent),
            ["IMG_1.CR3", "IMG_1.xmp", "IMG_2.jpg", "IMG_10.jpg"]
        )

        let photoLibraryOnly = ExportCoordinator.photoLibraryCompatibleURLs(from: collected)
        XCTAssertEqual(
            photoLibraryOnly.map(\.lastPathComponent),
            ["IMG_2.jpg", "IMG_10.jpg"]
        )
    }

    func testCleanupOrphanedExportTempDirectoriesRemovesOnlyStaleFolders() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("loupe-test-orphans-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let stale = base.appendingPathComponent("\(ExportCoordinator.tempDirectoryPrefix)stale", isDirectory: true)
        let fresh = base.appendingPathComponent("\(ExportCoordinator.tempDirectoryPrefix)fresh", isDirectory: true)
        let unrelated = base.appendingPathComponent("other-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)

        let now = Date()
        let oldDate = now.addingTimeInterval(-24 * 3600)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: stale.path)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: unrelated.path)

        let (store, _) = makeStore(sampleCount: 2)
        store.exporter.cleanupOrphanedTempDirectories(in: base, olderThan: 12 * 3600, now: now)

        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
    }

    func testGridLayoutMetricsComputesColumnsAndHitTestsAccurately() {
        // 390pt iPhone width -> 3 columns with 8pt padding and 6pt spacing.
        let phone = GridLayoutMetrics(containerWidth: 390, minCellSize: 112, spacing: 6, padding: 8)
        XCTAssertEqual(phone.columnCount, 3)
        XCTAssertEqual(phone.cellSize, (390 - 16 - 12) / 3, accuracy: 0.01)

        let stride = phone.cellSize + phone.spacing
        let cell0Center = CGPoint(x: phone.padding + phone.cellSize * 0.5, y: phone.padding + phone.cellSize * 0.5)
        let cell4Center = CGPoint(x: phone.padding + stride + phone.cellSize * 0.5, y: phone.padding + stride + phone.cellSize * 0.5)
        let trailingEmptySlot = CGPoint(x: phone.padding + stride * 2 + phone.cellSize * 0.5, y: phone.padding + stride + phone.cellSize * 0.5)

        XCTAssertEqual(phone.strictIndex(at: cell0Center, itemCount: 5), 0)
        XCTAssertEqual(phone.strictIndex(at: cell4Center, itemCount: 5), 4)
        // Strict hit-test ignores trailing empty slot on incomplete last row.
        XCTAssertNil(phone.strictIndex(at: trailingEmptySlot, itemCount: 5))
        // Clamped hit-test during active drag clamps trailing space to the last valid photo.
        XCTAssertEqual(phone.clampedIndex(at: trailingEmptySlot, itemCount: 5), 4)
        XCTAssertEqual(phone.clampedIndex(at: CGPoint(x: -20, y: -10), itemCount: 5), 0)
    }

    func testDragSelectionSessionSupportsForwardReverseRewindAndDeselectWhilePreservingPriorSelection() {
        let ids: [Int64] = [10, 20, 30, 40, 50, 60]
        // Prior selection outside the dragged span (ID 60) must stay preserved.
        var session = DragSelectionSession(anchorIndex: 1, anchorID: 20, baseSelection: [60])
        XCTAssertTrue(session.shouldSelect)

        // Drag forward from index 1 to 4 -> selects 20, 30, 40, 50 while keeping 60.
        XCTAssertEqual(session.selection(visibleIDs: ids, currentIndex: 4), [20, 30, 40, 50, 60])
        // Rewind back to index 2 -> 40 and 50 revert cleanly while 60 remains selected.
        XCTAssertEqual(session.selection(visibleIDs: ids, currentIndex: 2), [20, 30, 60])
        // Drag backward past anchor to index 0 -> selects 10 and 20, reverts 30, keeps 60.
        XCTAssertEqual(session.selection(visibleIDs: ids, currentIndex: 0), [10, 20, 60])

        // Starting on an already selected photo enters deselect mode.
        var deselectSession = DragSelectionSession(anchorIndex: 3, anchorID: 40, baseSelection: [10, 20, 30, 40, 50])
        XCTAssertFalse(deselectSession.shouldSelect)
        XCTAssertEqual(deselectSession.selection(visibleIDs: ids, currentIndex: 1), [10, 50])
        // Rewinding deselect restores index 1 (ID 20) back to selected.
        XCTAssertEqual(deselectSession.selection(visibleIDs: ids, currentIndex: 2), [10, 20, 50])
    }

    func testAutoScrollSpeedActivatesOnlyNearTopAndBottomEdges() {
        let middle = AutoScrollSpeed.velocityPointsPerSecond(viewportY: 300, visibleTop: 0, visibleBottom: 700)
        XCTAssertEqual(middle, 0)

        let nearTop = AutoScrollSpeed.velocityPointsPerSecond(viewportY: 12, visibleTop: 0, visibleBottom: 700)
        XCTAssertLessThan(nearTop, -140)

        let nearBottom = AutoScrollSpeed.velocityPointsPerSecond(viewportY: 690, visibleTop: 0, visibleBottom: 700)
        XCTAssertGreaterThan(nearBottom, 140)
    }

    func testSelectionModePersistsWhenEmptiedAndSupportsDragApply() async {
        let (store, _) = makeStore(sampleCount: 6)
        await store.bootstrap()

        store.enterSelectionMode()
        XCTAssertTrue(store.isSelectionMode)

        let first = store.visibleIDs[0]
        store.toggleSelection(id: first)
        XCTAssertEqual(store.selectedIDs, [first])

        // Deselecting the last item keeps selection mode active (matches Apple Photos).
        store.toggleSelection(id: first)
        XCTAssertTrue(store.selectedIDs.isEmpty)
        XCTAssertTrue(store.isSelectionMode)

        // Batch drag selection applies smoothly and deselectAll preserves selection mode.
        let batch = Set(store.visibleIDs.prefix(4))
        store.applySelection(batch)
        XCTAssertEqual(store.selectedIDs, batch)

        store.deselectAll()
        XCTAssertTrue(store.selectedIDs.isEmpty)
        XCTAssertTrue(store.isSelectionMode)

        // Only explicit clearSelection ("완료") exits selection mode.
        store.clearSelection()
        XCTAssertFalse(store.isSelectionMode)
    }

    func testImportJpegOnlyToggleUpdatesReadyPhase() async {
        let (store, _) = makeStore(sampleCount: 2)
        await store.bootstrap()

        let dummyFolder = FileManager.default.temporaryDirectory
        store.importer.scanCardFolder(url: dummyFolder, includeVideos: false, jpegOnly: false)
        try? await Task.sleep(nanoseconds: 60_000_000)

        guard case let .ready(fullInfo, includeVideosBefore, jpegOnlyBefore, _) = store.importer.phase else {
            XCTFail("Expected ImportCoordinator to reach .ready")
            return
        }
        XCTAssertFalse(includeVideosBefore)
        XCTAssertFalse(jpegOnlyBefore)
        XCTAssertEqual(fullInfo.rawPairs, 12)
        XCTAssertEqual(fullInfo.newFiles, 24)

        store.importer.setJpegOnly(true)
        try? await Task.sleep(nanoseconds: 60_000_000)

        guard case let .ready(jpegInfo, includeVideosAfter, jpegOnlyAfter, _) = store.importer.phase else {
            XCTFail("Expected ImportCoordinator to remain in .ready after toggling jpegOnly")
            return
        }
        XCTAssertFalse(includeVideosAfter)
        XCTAssertTrue(jpegOnlyAfter)
        XCTAssertEqual(jpegInfo.rawPairs, 0)
        XCTAssertEqual(jpegInfo.newFiles, 12)
        XCTAssertLessThan(jpegInfo.newBytes, fullInfo.newBytes)
    }

    func testPhotoAlbumImportFlowStagesBatchesAndCleansTempFolder() async {
        let album = PhotoAlbumSummary(
            id: "album-jeju",
            title: "제주도 출사",
            kind: .userAlbum,
            photoCount: 25,
            videoCount: 2,
            coverAssetID: nil
        )
        let mockPhotos = MockPhotoLibrarySource(
            accessStatus: .authorized,
            albums: [album],
            assetIDsByAlbum: ["album-jeju": (1...25).map { "asset-\($0)" }],
            skippedCloudOnlyPerBatch: 1,
            skippedRawOnlyPerBatch: 0
        )
        let (store, _) = makeStore(sampleCount: 2, photoLibrary: mockPhotos)
        await store.bootstrap()

        // 1. Open album picker
        store.importer.openPhotoAlbumPicker()
        try? await Task.sleep(nanoseconds: 60_000_000)
        guard case let .albumPicker(albums, access) = store.importer.phase else {
            XCTFail("Expected .albumPicker, got \(store.importer.phase)")
            return
        }
        XCTAssertEqual(access, .authorized)
        XCTAssertEqual(albums, [album])

        // 2. Select album & toggle JPEG-only + videos
        store.importer.selectPhotoAlbum(album)
        guard case let .photoAlbumReady(selected, includeVideos0, jpegOnly0, limit0, _) = store.importer.phase else {
            XCTFail("Expected .photoAlbumReady")
            return
        }
        XCTAssertEqual(selected.id, "album-jeju")
        XCTAssertFalse(includeVideos0)
        XCTAssertFalse(jpegOnly0)
        XCTAssertEqual(limit0, .all)

        store.importer.setPhotoAlbumJpegOnly(true)
        store.importer.setPhotoAlbumIncludeVideos(true)
        guard case let .photoAlbumReady(_, includeVideos1, jpegOnly1, _, _) = store.importer.phase else {
            XCTFail("Expected .photoAlbumReady after toggling options")
            return
        }
        XCTAssertTrue(includeVideos1)
        XCTAssertTrue(jpegOnly1)

        // 3. Run album import (25 assets -> 2 batches of 20 + 5)
        store.importer.startPhotoAlbumImport()
        try? await Task.sleep(nanoseconds: 160_000_000)

        guard case let .done(result) = store.importer.phase else {
            XCTFail("Expected .done after photo album import, got \(store.importer.phase)")
            return
        }
        XCTAssertFalse(result.cancelled)
        XCTAssertEqual(result.added, 24) // MockPhotoEngine returns 12 per batch * 2 batches
        XCTAssertNotNil(store.importer.lastImportNote)
        XCTAssertTrue(store.importer.lastImportNote?.contains("iCloud") ?? false)

        // Verify staging directories were cleaned up
        let remaining = (try? FileManager.default.contentsOfDirectory(
            at: FileManager.default.temporaryDirectory,
            includingPropertiesForKeys: nil
        ))?.filter { $0.lastPathComponent.hasPrefix(ImportCoordinator.tempPhotosDirectoryPrefix) } ?? []
        XCTAssertTrue(remaining.isEmpty)
    }

    func testPhotoAlbumAccessDeniedShowsDeniedState() async {
        let mockPhotos = MockPhotoLibrarySource(accessStatus: .denied, albums: [], assetIDsByAlbum: [:])
        let (store, _) = makeStore(sampleCount: 2, photoLibrary: mockPhotos)
        await store.bootstrap()

        store.importer.openPhotoAlbumPicker()
        try? await Task.sleep(nanoseconds: 60_000_000)

        guard case let .albumPicker(albums, access) = store.importer.phase else {
            XCTFail("Expected .albumPicker with .denied access")
            return
        }
        XCTAssertEqual(access, .denied)
        XCTAssertTrue(albums.isEmpty)
    }

    func testPhotoImageConverterAndLimitsWorkDeterministically() throws {
        // Limit defaults
        XCTAssertEqual(PhotoImportLimit.defaultLimit(for: 80), .all)
        XCTAssertEqual(PhotoImportLimit.defaultLimit(for: 500), .recent100)
        XCTAssertEqual(PhotoImportLimit.recent100.effectiveCount(for: 500), 100)
        XCTAssertEqual(PhotoImportLimit.recent100.effectiveCount(for: 40), 40)

        // Stem sanitization & collision avoidance
        XCTAssertEqual(PhotoImageConverter.sanitizedStem("DCIM/IMG_0001.HEIC", fallback: "F"), "IMG_0001")
        var used = Set<String>()
        let s1 = PhotoImageConverter.allocateStem(preferredStem: "IMG_0001", assetID: "AAA111/L0/001", usedStems: &used)
        let s2 = PhotoImageConverter.allocateStem(preferredStem: "img_0001", assetID: "BBB222/L0/001", usedStems: &used)
        XCTAssertEqual(s1, "IMG_0001")
        XCTAssertEqual(s2, "img_0001_BBB222")

        // Real ImageIO conversion (PNG -> JPEG) and RAW skipping under jpegOnly
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("loupe-converter-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 48))
        let img = renderer.image { ctx in
            UIColor.systemOrange.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        }
        let pngURL = tmp.appendingPathComponent("sample.png")
        try XCTUnwrap(img.pngData()).write(to: pngURL)

        let jpgOut = tmp.appendingPathComponent("converted.jpg")
        try PhotoImageConverter.convertToJPEGPreservingEXIF(sourceURL: pngURL, destinationURL: jpgOut)
        let jpgData = try Data(contentsOf: jpgOut)
        XCTAssertGreaterThan(jpgData.count, 100)
        XCTAssertEqual(jpgData[0], 0xFF)
        XCTAssertEqual(jpgData[1], 0xD8)

        let rawURL = tmp.appendingPathComponent("IMG_9999.DNG")
        try Data([0x49, 0x49, 0x2A, 0x00]).write(to: rawURL)
        let stageDir = tmp.appendingPathComponent("stage", isDirectory: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)

        let skipped = try PhotoImageConverter.stageLocalFile(
            from: rawURL,
            originalFilename: "IMG_9999.DNG",
            into: stageDir,
            stem: "IMG_9999",
            isVideo: false,
            jpegOnly: true
        )
        XCTAssertFalse(skipped)

        let kept = try PhotoImageConverter.stageLocalFile(
            from: rawURL,
            originalFilename: "IMG_9999.DNG",
            into: stageDir,
            stem: "IMG_9999",
            isVideo: false,
            jpegOnly: false
        )
        XCTAssertTrue(kept)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stageDir.appendingPathComponent("IMG_9999.DNG").path))

        // Orphan temp directory cleanup
        let orphan = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(ImportCoordinator.tempPhotosDirectoryPrefix)orphan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
        let (store, _) = makeStore(sampleCount: 1)
        store.importer.cleanupOrphanedTempDirectories()
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
    }
}

private final class MockPhotoLibrarySource: PhotoLibrarySourceProtocol, @unchecked Sendable {
    let accessStatus: PhotoLibraryAccessStatus
    let albums: [PhotoAlbumSummary]
    let assetIDsByAlbum: [String: [String]]
    let skippedCloudOnlyPerBatch: Int
    let skippedRawOnlyPerBatch: Int

    init(
        accessStatus: PhotoLibraryAccessStatus,
        albums: [PhotoAlbumSummary],
        assetIDsByAlbum: [String: [String]],
        skippedCloudOnlyPerBatch: Int = 0,
        skippedRawOnlyPerBatch: Int = 0
    ) {
        self.accessStatus = accessStatus
        self.albums = albums
        self.assetIDsByAlbum = assetIDsByAlbum
        self.skippedCloudOnlyPerBatch = skippedCloudOnlyPerBatch
        self.skippedRawOnlyPerBatch = skippedRawOnlyPerBatch
    }

    func currentReadAccessStatus() -> PhotoLibraryAccessStatus {
        accessStatus
    }

    func requestReadAccess() async -> PhotoLibraryAccessStatus {
        accessStatus
    }

    func fetchAlbums() async -> [PhotoAlbumSummary] {
        albums
    }

    func fetchAssetIdentifiers(inAlbumID albumID: String, includeVideos: Bool, limit: Int?) async -> [String] {
        let all = assetIDsByAlbum[albumID] ?? []
        if let limit, limit > 0 {
            return Array(all.prefix(limit))
        }
        return all
    }

    func stageAssets(
        identifiers: [String],
        into directory: URL,
        includeVideos: Bool,
        jpegOnly: Bool,
        onAssetPrepared: @Sendable @escaping (Int, Int, String) -> Void
    ) async throws -> PhotoStagingBatchResult {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (idx, id) in identifiers.enumerated() {
            onAssetPrepared(idx + 1, identifiers.count, "\(id).JPG")
        }
        return PhotoStagingBatchResult(
            stagedAssets: identifiers.count,
            skippedCloudOnly: skippedCloudOnlyPerBatch,
            skippedRawOnly: skippedRawOnlyPerBatch,
            failures: []
        )
    }
}
