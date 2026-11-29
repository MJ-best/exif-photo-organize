import SwiftUI

/// Export selected photos as JPEG-only, resized (GPS stripped), or originals (RAW + XMP),
/// then hand off via native UIKit Share Sheet (AirDrop · Lightroom), native Files exporter
/// (Save to Files · external SSD), or direct Photos Library saving.
struct ExportSheetView: View {
    @Bindable var exporter: ExportCoordinator
    @State private var mode: LoupeExportMode = .jpegOnly
    @State private var longEdge: Int = 2048
    @State private var quality: Int = 88
    @State private var dateNames: Bool = true

    @Environment(\.loupePalette) private var palette
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                switch exporter.phase {
                case .idle, .planning:
                    ProgressView("내보내기 준비 중…")
                        .tint(palette.accent)
                        .frame(maxHeight: .infinity)

                case let .ready(_, plan):
                    Form {
                        Section("형식") {
                            Picker("내보내기 형식", selection: $mode) {
                                ForEach(LoupeExportMode.allCases) { item in
                                    Text(item.title).tag(item)
                                }
                            }
                            .pickerStyle(.inline)
                        }

                        if mode == .resized {
                            Section("작게 내보내기 설정 (GPS 제거)") {
                                Picker("긴 변 크기", selection: $longEdge) {
                                    Text("1080 px (SNS)").tag(1080)
                                    Text("2048 px (웹 · 공유)").tag(2048)
                                    Text("4000 px (고화질)").tag(4000)
                                }
                                Picker("화질", selection: $quality) {
                                    Text("보통 (80)").tag(80)
                                    Text("높음 (88)").tag(88)
                                    Text("최고 (95)").tag(95)
                                }
                            }
                        }

                        Section("파일 이름") {
                            Toggle("앞에 촬영 일시 붙이기", isOn: $dateNames)
                                .tint(palette.accent)
                        }

                        Section("요약") {
                            LabeledContent("선택한 사진", value: "\(plan.photos)장")
                            if mode == .originals {
                                LabeledContent("예상 크기", value: LoupeFormat.bytes(plan.originalsBytes))
                            } else {
                                LabeledContent("카메라 JPEG", value: LoupeFormat.bytes(plan.jpegBytes))
                            }
                            if plan.rawOnly > 0 && mode != .originals {
                                Text("JPEG 짝이 없는 RAW \(plan.rawOnly)장은 RAW 내부 원본 크기 JPEG로 변환합니다.")
                                    .font(.caption)
                                    .foregroundStyle(palette.text2)
                            }
                            if plan.framedCount > 0 {
                                Text(
                                    mode == .originals
                                        ? "크롭 · 수평이 적용된 \(plan.framedCount)장은 원본 그대로 내보냅니다."
                                        : "크롭 · 수평이 적용된 \(plan.framedCount)장은 자른 모양으로 내보냅니다."
                                )
                                .font(.caption)
                                .foregroundStyle(palette.accent)
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)

                    Button {
                        exporter.run(mode: mode, longEdge: longEdge, quality: quality, dateNames: dateNames)
                    } label: {
                        Text("내보내기 준비하기")
                            .font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(palette.accent)
                    .controlSize(.large)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)

                case let .running(done, total):
                    VStack(spacing: 12) {
                        ProgressView(value: total > 0 ? Double(done) / Double(total) : 0)
                            .tint(palette.accent)
                        Text("내보내는 중… (\(done) / \(total))")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(palette.text)
                        Button("취소", role: .destructive) { exporter.cancel() }
                            .buttonStyle(.bordered)
                    }
                    .padding(24)
                    .frame(maxHeight: .infinity)

                case let .done(result, _, files, exportMode):
                    doneContent(result: result, files: files, exportMode: exportMode)

                case .failed(let error):
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 40))
                            .foregroundStyle(palette.danger)
                        Text(error.title)
                            .font(.headline)
                            .foregroundStyle(palette.danger)
                        Text(error.message)
                            .font(.subheadline)
                            .foregroundStyle(palette.text2)
                            .multilineTextAlignment(.center)
                    }
                    .padding(24)
                    .frame(maxHeight: .infinity)
                }
            }
            .background(palette.content)
            .navigationTitle("사진 내보내기")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if case .running = exporter.phase {
                        EmptyView()
                    } else {
                        Button("닫기") { dismiss() }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func doneContent(result: LoupeExportResult, files: [URL], exportMode: LoupeExportMode) -> some View {
        if result.cancelled {
            VStack(spacing: 12) {
                Image(systemName: "stop.circle.fill")
                    .font(.system(size: 46))
                    .foregroundStyle(palette.warning)
                Text("내보내기를 중지했습니다")
                    .font(.headline)
                    .foregroundStyle(palette.text)
                Button("닫기") { dismiss() }
                    .buttonStyle(.bordered)
                    .padding(.top, 4)
            }
            .padding(24)
            .frame(maxHeight: .infinity)
        } else {
            let imageFiles = ExportCoordinator.photoLibraryCompatibleURLs(from: files)
            let isLargeBatch = files.count >= 20 || result.bytes >= 200 * 1024 * 1024

            ScrollView {
                VStack(spacing: 16) {
                    Image(systemName: files.isEmpty ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 46))
                        .foregroundStyle(files.isEmpty ? palette.warning : palette.success)
                        .padding(.top, 12)

                    VStack(spacing: 4) {
                        Text(files.isEmpty ? "내보낼 파일이 없습니다" : "\(files.count)개 파일 준비 완료")
                            .font(.headline)
                            .foregroundStyle(palette.text)
                        Text(LoupeFormat.bytes(result.bytes))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(palette.text2)
                    }

                    if !result.skipped.isEmpty {
                        Text("건너뜀 \(result.skipped.count)건 (\(result.skipped.first ?? ""))")
                            .font(.caption)
                            .foregroundStyle(palette.warning)
                            .multilineTextAlignment(.center)
                    }

                    if !files.isEmpty {
                        VStack(spacing: 10) {
                            Button {
                                presentShareSheet(files: files)
                            } label: {
                                Label("AirDrop · Lightroom · 다른 앱으로 공유", systemImage: "square.and.arrow.up")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(palette.accent)
                            .controlSize(.large)

                            Button {
                                presentFilesExporter(files: files)
                            } label: {
                                Label("파일 앱 · 외장 SSD 폴더에 저장", systemImage: "folder.badge.plus")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 3)
                            }
                            .buttonStyle(.bordered)
                            .tint(palette.text)
                            .controlSize(.large)

                            if exportMode != .originals && !imageFiles.isEmpty {
                                photoLibraryButton(imageFiles: imageFiles)
                            }
                        }
                        .padding(.top, 4)

                        if let feedback = exporter.deliveryFeedback {
                            deliveryFeedbackBanner(feedback)
                        } else if case let .failed(msg) = exporter.photoSaveState {
                            deliveryFeedbackBanner(ExportDeliveryFeedback(text: msg, tone: .error))
                        }

                        if isLargeBatch {
                            Text("파일이 많거나 용량이 클 때는 「파일 앱 · 외장 SSD 폴더에 저장」 또는 「사진 앱에 저장」이 가장 빠르고 안정적입니다.")
                                .font(.caption)
                                .foregroundStyle(palette.text3)
                                .multilineTextAlignment(.center)
                                .padding(.top, 4)
                        }
                    }
                }
                .frame(maxWidth: 400)
                .padding(24)
                .frame(maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder
    private func photoLibraryButton(imageFiles: [URL]) -> some View {
        switch exporter.photoSaveState {
        case let .saving(done, total):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .tint(palette.accent)
                Text("사진 앱에 저장 중… (\(done) / \(total))")
                    .font(.subheadline.monospacedDigit().weight(.medium))
                    .foregroundStyle(palette.text)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(palette.panel, in: RoundedRectangle(cornerRadius: 12))

        case let .saved(count):
            Label("사진 앱(앨범)에 \(count)장 저장 완료", systemImage: "checkmark.circle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.success)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(palette.panel, in: RoundedRectangle(cornerRadius: 12))

        case .idle, .failed:
            Button {
                exporter.saveToPhotoLibrary(urls: imageFiles)
            } label: {
                Label("사진 앱(앨범)에 \(imageFiles.count)장 저장", systemImage: "photo.on.rectangle.angled")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 3)
            }
            .buttonStyle(.bordered)
            .tint(palette.text)
            .controlSize(.large)
        }
    }

    private func deliveryFeedbackBanner(_ feedback: ExportDeliveryFeedback) -> some View {
        let color: Color = {
            switch feedback.tone {
            case .success: return palette.success
            case .warning: return palette.warning
            case .error: return palette.danger
            }
        }()
        let icon: String = {
            switch feedback.tone {
            case .success: return "checkmark.circle.fill"
            case .warning: return "info.circle.fill"
            case .error: return "exclamationmark.triangle.fill"
            }
        }()

        return HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(color)
            Text(feedback.text)
                .font(.caption.weight(.medium))
                .foregroundStyle(palette.text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(palette.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(color.opacity(0.4), lineWidth: 1))
    }

    private func presentShareSheet(files: [URL]) {
        let exporter = self.exporter
        SystemExportPresenter.shared.presentShareSheet(items: files) { result in
            switch result {
            case .success(true):
                exporter.recordDeliveryFeedback("\(files.count)개 파일 공유를 마쳤습니다.", tone: .success)
            case .success(false):
                break
            case .failure(let error):
                exporter.recordDeliveryFeedback(error.localizedDescription, tone: .error)
            }
        }
    }

    private func presentFilesExporter(files: [URL]) {
        let exporter = self.exporter
        SystemExportPresenter.shared.presentFilesExporter(urls: files) { result in
            switch result {
            case .success(let count) where count > 0:
                exporter.recordDeliveryFeedback("파일 앱에 \(count)개 파일을 저장했습니다.", tone: .success)
            case .success:
                break
            case .failure(let error):
                exporter.recordDeliveryFeedback(error.localizedDescription, tone: .error)
            }
        }
    }
}
