import Foundation
import UIKit

/// Native UIKit presenter for `UIActivityViewController` (AirDrop · Lightroom · Share Sheet) and
/// `UIDocumentPickerViewController` (Save to Files · external SSD).
///
/// Presenting directly from the topmost `UIViewController` avoids two notorious SwiftUI pitfalls:
/// 1. `.sheet(isPresented:)` capturing stale empty `@State` item arrays and rendering a completely
///    blank Share Sheet.
/// 2. Nested SwiftUI `.sheet` wrappers breaking `UIActivityViewController` height, iPad popover
///    anchoring, and completion callbacks.
@MainActor
final class SystemExportPresenter {
    static let shared = SystemExportPresenter()

    enum PresenterError: LocalizedError {
        case noExportableFiles
        case presenterUnavailable
        case alreadyPresenting

        var errorDescription: String? {
            switch self {
            case .noExportableFiles:
                return "공유할 파일이 없습니다. 내보내기를 다시 시도해 주세요."
            case .presenterUnavailable:
                return "공유 화면을 열 수 있는 창을 찾지 못했습니다."
            case .alreadyPresenting:
                return "다른 공유 화면이 이미 열려 있습니다."
            }
        }
    }

    private(set) var isPresenting: Bool = false
    private var activeDocumentDelegate: DocumentExportDelegate?

    private init() {}

    /// Presents the system Share Sheet with validated, existing on-disk file URLs.
    func presentShareSheet(
        items: [URL],
        onComplete: @escaping @MainActor (Result<Bool, Error>) -> Void
    ) {
        reconcilePresentationState()
        guard !isPresenting else {
            onComplete(.failure(PresenterError.alreadyPresenting))
            return
        }
        let validURLs = Self.validatedExistingFiles(items)
        guard !validURLs.isEmpty else {
            onComplete(.failure(PresenterError.noExportableFiles))
            return
        }
        guard let presenter = Self.topMostViewController() else {
            onComplete(.failure(PresenterError.presenterUnavailable))
            return
        }

        isPresenting = true
        let activityVC = UIActivityViewController(activityItems: validURLs, applicationActivities: nil)
        Self.configurePopoverIfNeeded(for: activityVC, in: presenter)
        activityVC.completionWithItemsHandler = { [weak self] _, completed, _, error in
            Task { @MainActor [weak self] in
                self?.isPresenting = false
                if let error {
                    LoupeLog.exporter.error("Share sheet failed: \(error.localizedDescription)")
                    onComplete(.failure(error))
                } else {
                    LoupeLog.exporter.info("Share sheet dismissed: completed=\(completed) files=\(validURLs.count)")
                    onComplete(.success(completed))
                }
            }
        }

        presenter.present(activityVC, animated: true)
    }

    /// Presents the native Files / external SSD exporter (`UIDocumentPickerViewController(forExporting:asCopy:true)`).
    /// Unlike `UIActivityViewController`, this streams directly to the chosen destination folder
    /// without SharingUI XPC memory overhead, making large multi-hundred-MB exports fast and reliable.
    func presentFilesExporter(
        urls: [URL],
        onComplete: @escaping @MainActor (Result<Int, Error>) -> Void
    ) {
        reconcilePresentationState()
        guard !isPresenting else {
            onComplete(.failure(PresenterError.alreadyPresenting))
            return
        }
        let validURLs = Self.validatedExistingFiles(urls)
        guard !validURLs.isEmpty else {
            onComplete(.failure(PresenterError.noExportableFiles))
            return
        }
        guard let presenter = Self.topMostViewController() else {
            onComplete(.failure(PresenterError.presenterUnavailable))
            return
        }

        isPresenting = true
        let picker = UIDocumentPickerViewController(forExporting: validURLs, asCopy: true)
        picker.shouldShowFileExtensions = true
        Self.configurePopoverIfNeeded(for: picker, in: presenter)

        let delegate = DocumentExportDelegate(fileCount: validURLs.count) { [weak self] exportedCount in
            Task { @MainActor [weak self] in
                self?.activeDocumentDelegate = nil
                self?.isPresenting = false
                LoupeLog.exporter.info("Files exporter finished: exported=\(exportedCount)")
                onComplete(.success(exportedCount))
            }
        }
        activeDocumentDelegate = delegate
        picker.delegate = delegate
        presenter.present(picker, animated: true)
    }

    /// Recovers cleanly if a previously presented system sheet was dismissed outside its callback.
    private func reconcilePresentationState() {
        guard isPresenting else { return }
        guard let top = Self.topMostViewController() else {
            isPresenting = false
            activeDocumentDelegate = nil
            return
        }
        if !(top is UIActivityViewController) && !(top is UIDocumentPickerViewController) {
            isPresenting = false
            activeDocumentDelegate = nil
        }
    }

    static func validatedExistingFiles(_ urls: [URL]) -> [URL] {
        let fm = FileManager.default
        return urls.filter { url in
            var isDir: ObjCBool = false
            return url.isFileURL && fm.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
        }
    }

    private static func configurePopoverIfNeeded(for vc: UIViewController, in presenter: UIViewController) {
        if let popover = vc.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(
                x: presenter.view.bounds.midX,
                y: presenter.view.bounds.midY,
                width: 1,
                height: 1
            )
            popover.permittedArrowDirections = []
        }
    }

    private static func topMostViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let preferredScene =
            scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })
            ?? scenes.first
        let keyWindow =
            preferredScene?.windows.first(where: \.isKeyWindow)
            ?? preferredScene?.windows.first
        guard var top = keyWindow?.rootViewController else { return nil }
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }
}

private final class DocumentExportDelegate: NSObject, UIDocumentPickerDelegate {
    private let fileCount: Int
    private let onFinish: (Int) -> Void
    private var finished = false

    init(fileCount: Int, onFinish: @escaping (Int) -> Void) {
        self.fileCount = fileCount
        self.onFinish = onFinish
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard !finished else { return }
        finished = true
        onFinish(max(urls.count, fileCount))
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        guard !finished else { return }
        finished = true
        onFinish(0)
    }
}
