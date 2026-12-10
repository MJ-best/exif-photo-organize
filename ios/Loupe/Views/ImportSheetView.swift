import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Sheet for importing photos into LOUPE from:
/// 1. System Photos Library (album-by-album or camera roll)
/// 2. Direct multi-selection via `PHPickerViewController` (no full library permission required)
/// 3. SD cards / USB-C drives / Files folders (checksum-verified)
struct ImportSheetView: View {
    @Bindable var importer: ImportCoordinator
    var destinationName: String = "이 기기 · LOUPE"
    var isExternalLibrary: Bool = false
    var freeCapacityBytes: Int64 = -1
    var onChangeDestination: (() -> Void)? = nil

    @State private var folderPickerPresented = false
    @State private var photoPickerPresented = false
    @State private var showSDGuide = false
    @Environment(\.loupePalette) private var palette
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                switch importer.phase {
                case .idle:
                    idleContent

                case .scanning(let label):
                    VStack(spacing: 12) {
                        ProgressView().controlSize(.large).tint(palette.accent)
                        Text("'\(label)' 카드 살펴보는 중…")
                            .font(.headline)
                            .foregroundStyle(palette.text)
                        Text("EXIF 촬영 일시와 이미 가져온 사진을 확인하고 있습니다.")
                            .font(.caption)
                            .foregroundStyle(palette.text2)
                    }
                    .frame(maxHeight: .infinity)

                case let .ready(info, includeVideos, jpegOnly, freeBytes):
                    readyContent(info: info, includeVideos: includeVideos, jpegOnly: jpegOnly, freeBytes: freeBytes)

                case .loadingAlbums:
                    VStack(spacing: 12) {
                        ProgressView().controlSize(.large).tint(palette.accent)
                        Text("사진 앱 앨범 불러오는 중…")
                            .font(.headline)
                            .foregroundStyle(palette.text)
                        Text("앨범 목록과 사진 개수를 확인하고 있습니다.")
                            .font(.caption)
                            .foregroundStyle(palette.text2)
                    }
                    .frame(maxHeight: .infinity)

                case let .albumPicker(albums, accessStatus):
                    albumPickerContent(albums: albums, accessStatus: accessStatus)

                case let .photoAlbumReady(album, includeVideos, jpegOnly, limit, freeBytes):
                    photoAlbumReadyContent(
                        album: album,
                        includeVideos: includeVideos,
                        jpegOnly: jpegOnly,
                        limit: limit,
                        freeBytes: freeBytes
                    )

                case let .copying(status, label):
                    copyingContent(status: status, label: label)

                case .done(let result):
                    doneContent(result)

                case .failed(let error):
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.largeTitle)
                            .foregroundStyle(palette.danger)
                        Text(error.title)
                            .font(.headline)
                            .foregroundStyle(palette.text)
                        Text(error.message)
                            .font(.subheadline)
                            .foregroundStyle(palette.text2)
                            .multilineTextAlignment(.center)
                        HStack(spacing: 10) {
                            Button("처음으로") {
                                importer.returnToIdle()
                            }
                            .buttonStyle(.bordered)
                            Button("다른 폴더 고르기") {
                                folderPickerPresented = true
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(palette.accent)
                        }
                    }
                    .padding()
                    .frame(maxHeight: .infinity)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.content)
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if case .copying = importer.phase {
                        EmptyView()
                    } else if case .albumPicker = importer.phase {
                        Button("뒤로") { importer.returnToIdle() }
                    } else if case .photoAlbumReady = importer.phase {
                        Button("앨범 목록") { importer.backToAlbumPicker() }
                    } else {
                        Button("닫기") { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if case .albumPicker = importer.phase {
                        Button("닫기") { dismiss() }
                    } else if case .photoAlbumReady = importer.phase {
                        Button("닫기") { dismiss() }
                    }
                }
            }
            .sheet(isPresented: $folderPickerPresented) {
                FolderDocumentPicker { url in
                    importer.scanCardFolder(url: url, includeVideos: true)
                }
            }
            .sheet(isPresented: $photoPickerPresented) {
                SystemPhotoPicker(
                    onDismiss: { photoPickerPresented = false },
                    onStartPreparing: { count in
                        importer.beginPreparingPickedPhotos(count: count)
                    },
                    onComplete: { items, stagingDir in
                        importer.importPickedPhotos(items, stagingFolderToCleanup: stagingDir)
                    }
                )
            }
        }
    }

    private var navigationTitle: String {
        switch importer.phase {
        case .albumPicker, .loadingAlbums:
            return "사진 앱 앨범 선택"
        case .photoAlbumReady(let album, _, _, _, _):
            return album.title
        default:
            return "사진 가져오기"
        }
    }

    // MARK: - Idle Source Chooser

    private var idleContent: some View {
        ScrollView {
            VStack(spacing: 14) {
                // Destination library summary card
                HStack(spacing: 12) {
                    Image(systemName: isExternalLibrary ? "externaldrive.fill" : "iphone")
                        .font(.title3)
                        .foregroundStyle(palette.accent)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("어디에 저장되나요? (LOUPE 앱 공간)")
                            .font(.caption2)
                            .foregroundStyle(palette.text3)
                        Text(destinationSummaryText)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.text)
                            .lineLimit(2)
                    }
                    Spacer()
                    if let onChangeDestination {
                        Button("변경") {
                            onChangeDestination()
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accent)
                    }
                }
                .padding(14)
                .background(palette.panel, in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(palette.separator, lineWidth: 1))

                // 3 Clear Import Sources
                VStack(alignment: .leading, spacing: 10) {
                    Text("어디서 가져올까요?")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(palette.text)
                        .padding(.horizontal, 2)

                    importSourceCard(
                        icon: "photo.on.rectangle.angled",
                        title: "사진 앱 앨범에서 불러오기",
                        badge: "카메라롤 · 앨범",
                        detail: "기존 갤러리의 앨범이나 카메라롤을 통째로 불러와 AI B컷·A컷 셀렉 후 내보냅니다.",
                        highlighted: true
                    ) {
                        importer.openPhotoAlbumPicker()
                    }

                    importSourceCard(
                        icon: "photo.badge.plus",
                        title: "사진 앱에서 직접 고르기",
                        badge: nil,
                        detail: "전체 접근 권한 없이도 카메라롤에서 원하는 사진만 콕 집어 불러옵니다.",
                        highlighted: false
                    ) {
                        photoPickerPresented = true
                    }

                    importSourceCard(
                        icon: "sdcard.fill",
                        title: "SD 카드 · 파일 앱에서 가져오기",
                        badge: "RAW+JPEG",
                        detail: "USB-C SD 카드 리더, 외장 SSD, 파일 앱의 DCIM 폴더에서 체크섬 검증으로 가져옵니다.",
                        highlighted: false
                    ) {
                        folderPickerPresented = true
                    }
                }

                // Collapsible DCIM selection tip for SD card users
                DisclosureGroup(isExpanded: $showSDGuide) {
                    VStack(alignment: .leading, spacing: 8) {
                        importGuideStep("1", "파일 앱 왼쪽(또는 둘러보기)에서 SD 카드 이름을 선택합니다.")
                        importGuideStep("2", "DCIM 폴더를 누른 뒤 우측 상단 「열기」를 탭합니다.")
                    }
                    .padding(.top, 8)
                } label: {
                    Text("SD 카드(DCIM) 고르는 방법")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.text2)
                }
                .tint(palette.text2)
                .padding(13)
                .background(palette.panel.opacity(0.7), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(palette.separator, lineWidth: 1))

                Text("이미 가져온 사진은 자동으로 건너뛰며, 모든 사진과 AI 분석은 기기 안에서만 처리됩니다.")
                    .font(.caption)
                    .foregroundStyle(palette.text3)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
            }
            .frame(maxWidth: 460)
            .frame(maxWidth: .infinity)
        }
    }

    private func importSourceCard(
        icon: String,
        title: String,
        badge: String?,
        detail: String,
        highlighted: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(highlighted ? .white : palette.accent)
                    .frame(width: 42, height: 42)
                    .background(
                        highlighted ? palette.accent : palette.selected,
                        in: RoundedRectangle(cornerRadius: 12)
                    )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(palette.text)
                            .lineLimit(1)
                        if let badge {
                            Text(badge)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(palette.accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(palette.selected, in: Capsule())
                        }
                    }
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(palette.text2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.text3)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.panel, in: RoundedRectangle(cornerRadius: 16))
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(highlighted ? palette.accent.opacity(0.6) : palette.separator, lineWidth: highlighted ? 1.5 : 1)
            )
        }
        .buttonStyle(.plain)
    }

    private var destinationSummaryText: String {
        if freeCapacityBytes >= 0 {
            return "\(destinationName) (여유 \(LoupeFormat.bytes(freeCapacityBytes)))"
        }
        return destinationName
    }

    private func importGuideStep(_ number: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(number)
                .font(.caption2.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 18, height: 18)
                .background(palette.accent, in: Circle())
            Text(text)
                .font(.caption)
                .foregroundStyle(palette.text2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Photos Library Album Browser

    private func albumPickerContent(albums: [PhotoAlbumSummary], accessStatus: PhotoLibraryAccessStatus) -> some View {
        Group {
            if accessStatus == .denied {
                VStack(spacing: 14) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 44))
                        .foregroundStyle(palette.text3)
                    Text("사진 앱 접근 권한이 꺼져 있습니다")
                        .font(.headline)
                        .foregroundStyle(palette.text)
                    Text("앨범 단위로 불러오려면 설정 → LOUPE → 사진에서 접근을 허용해 주세요. 권한 없이 원하는 사진만 직접 고를 수도 있습니다.")
                        .font(.subheadline)
                        .foregroundStyle(palette.text2)
                        .multilineTextAlignment(.center)
                    VStack(spacing: 10) {
                        Button {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            Text("설정에서 사진 권한 열기")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(palette.accent)

                        Button {
                            photoPickerPresented = true
                        } label: {
                            Text("권한 없이 사진 직접 고르기")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: 320)
                }
                .padding()
                .frame(maxHeight: .infinity)
            } else if albums.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "photo.stack")
                        .font(.system(size: 44))
                        .foregroundStyle(palette.text3)
                    Text("불러올 수 있는 앨범이 없습니다")
                        .font(.headline)
                        .foregroundStyle(palette.text)
                    Text("사진 앱에 사진이 없거나 제한된 접근으로 선택된 사진이 없습니다.")
                        .font(.subheadline)
                        .foregroundStyle(palette.text2)
                        .multilineTextAlignment(.center)
                    if accessStatus == .limited {
                        Button("접근 허용할 사진 고르기") {
                            presentLimitedPicker()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(palette.accent)
                    }
                    Button("사진 직접 고르기") {
                        photoPickerPresented = true
                    }
                    .buttonStyle(.bordered)
                }
                .padding()
                .frame(maxHeight: .infinity)
            } else {
                let userAlbums = albums.filter { $0.kind == .userAlbum }
                let smartAlbums = albums.filter { $0.kind == .smartAlbum }

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if accessStatus == .limited {
                            HStack(spacing: 10) {
                                Image(systemName: "lock.circle")
                                    .foregroundStyle(palette.accent)
                                Text("선택한 사진만 접근 허용됨")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(palette.text)
                                Spacer()
                                Button("사진 더 선택") {
                                    presentLimitedPicker()
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.accent)
                            }
                            .padding(12)
                            .background(palette.selected.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
                        }

                        if !userAlbums.isEmpty {
                            albumSection(title: "내 앨범", albums: userAlbums)
                        }
                        if !smartAlbums.isEmpty {
                            albumSection(title: "카메라롤 · 기본 앨범", albums: smartAlbums)
                        }
                    }
                    .frame(maxWidth: 500)
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func albumSection(title: String, albums: [PhotoAlbumSummary]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.bold))
                .foregroundStyle(palette.text2)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                ForEach(Array(albums.enumerated()), id: \.element.id) { index, album in
                    Button {
                        importer.selectPhotoAlbum(album)
                    } label: {
                        HStack(spacing: 12) {
                            AlbumCoverThumbnailView(assetID: album.coverAssetID)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(album.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(palette.text)
                                    .lineLimit(1)
                                Text(albumCountSubtitle(album))
                                    .font(.caption)
                                    .foregroundStyle(palette.text2)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.text3)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if index < albums.count - 1 {
                        Divider()
                            .overlay(palette.separator)
                            .padding(.leading, 72)
                    }
                }
            }
            .background(palette.panel, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(palette.separator, lineWidth: 1))
        }
    }

    private func albumCountSubtitle(_ album: PhotoAlbumSummary) -> String {
        if album.videoCount > 0 {
            return "사진 \(LoupeFormat.count(album.photoCount))장 · 동영상 \(LoupeFormat.count(album.videoCount))개"
        }
        return "사진 \(LoupeFormat.count(album.photoCount))장"
    }

    private func presentLimitedPicker() {
        guard let topVC = SystemExportPresenter.topMostViewController() else { return }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: topVC) { _ in
            Task { @MainActor in
                importer.reloadPhotoAlbums()
            }
        }
    }

    // MARK: - Photo Album Ready Screen

    private func photoAlbumReadyContent(
        album: PhotoAlbumSummary,
        includeVideos: Bool,
        jpegOnly: Bool,
        limit: PhotoImportLimit,
        freeBytes: Int64
    ) -> some View {
        let availableTotal = album.itemCount(includeVideos: includeVideos)
        let targetCount = limit.effectiveCount(for: availableTotal)

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(album.title, systemImage: "photo.on.rectangle.angled")
                    .font(.headline)
                    .foregroundStyle(palette.text)
                    .lineLimit(1)
                Spacer()
                Button("다른 앨범") { importer.backToAlbumPicker() }
                    .font(.caption)
            }

            VStack(alignment: .leading, spacing: 8) {
                summaryRow("가져올 항목", "\(LoupeFormat.count(targetCount))개 (앨범 전체 \(LoupeFormat.count(availableTotal))개)")
                summaryRow("앨범 구성", albumCountSubtitle(album))
                if freeBytes >= 0 {
                    summaryRow("라이브러리 여유 공간", LoupeFormat.bytes(freeBytes))
                }
                summaryRow("저장 위치", destinationName)
            }
            .padding(14)
            .background(palette.panel, in: RoundedRectangle(cornerRadius: 12))

            if availableTotal > 50 {
                VStack(alignment: .leading, spacing: 6) {
                    Text("가져올 범위 (최신 촬영 순)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.text2)
                    Picker("가져올 범위", selection: Binding(
                        get: { limit },
                        set: { importer.setPhotoAlbumLimit($0) }
                    )) {
                        ForEach(PhotoImportLimit.allCases) { option in
                            if option == .all || (option.count ?? 0) < availableTotal {
                                Text(option.label(total: availableTotal)).tag(option)
                            }
                        }
                    }
                    .pickerStyle(.segmented)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Toggle("JPEG만 가져오기", isOn: Binding(
                    get: { jpegOnly },
                    set: { importer.setPhotoAlbumJpegOnly($0) }
                ))
                .tint(palette.accent)
                Text("RAW 파일은 건너뛰고 JPEG만 빠르게 가져옵니다. 아이폰 HEIC 사진은 EXIF를 유지한 고화질 JPEG로 자동 변환되어 AI 셀렉과 내보내기가 바로 동작합니다.")
                    .font(.caption)
                    .foregroundStyle(palette.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if album.videoCount > 0 {
                Toggle("동영상 함께 가져오기 (\(LoupeFormat.count(album.videoCount))개)", isOn: Binding(
                    get: { includeVideos },
                    set: { importer.setPhotoAlbumIncludeVideos($0) }
                ))
                .tint(palette.accent)
            }

            Text("이미 LOUPE에 가져온 사진은 자동으로 건너뛰며, 셀렉 후 A컷만 사진 앱이나 파일로 다시 내보낼 수 있습니다.")
                .font(.caption)
                .foregroundStyle(palette.text3)
                .fixedSize(horizontal: false, vertical: true)

            Spacer()

            Button {
                importer.startPhotoAlbumImport()
            } label: {
                Text(targetCount > 0 ? "'\(album.title)'에서 \(LoupeFormat.count(targetCount))개 가져오기" : "가져올 사진이 없습니다")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(palette.accent)
            .controlSize(.large)
            .disabled(targetCount == 0)
        }
    }

    // MARK: - SD Card Ready Screen

    private func readyContent(info: LoupeScanInfo, includeVideos: Bool, jpegOnly: Bool, freeBytes: Int64) -> some View {
        let lowSpace = freeBytes >= 0 && info.newBytes > freeBytes
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(info.label, systemImage: "sdcard")
                    .font(.headline)
                    .foregroundStyle(palette.text)
                Spacer()
                Button("다시 고르기") { folderPickerPresented = true }
                    .font(.caption)
            }

            VStack(alignment: .leading, spacing: 8) {
                summaryRow("새로 가져올 사진", "\(LoupeFormat.count(info.newPhotos))장 (전체 \(LoupeFormat.count(info.photos))장)")
                summaryRow("새 파일 용량", LoupeFormat.bytes(info.newBytes))
                if freeBytes >= 0 {
                    summaryRow("라이브러리 여유 공간", LoupeFormat.bytes(freeBytes))
                }
                if info.rawPairs > 0 {
                    summaryRow("RAW + JPEG 묶음", "\(LoupeFormat.count(info.rawPairs))쌍")
                }
                if !info.cameras.isEmpty {
                    summaryRow("카메라", info.cameras.joined(separator: ", "))
                }
            }
            .padding(14)
            .background(palette.panel, in: RoundedRectangle(cornerRadius: 12))

            VStack(alignment: .leading, spacing: 4) {
                Toggle("JPEG만 가져오기", isOn: Binding(
                    get: { jpegOnly },
                    set: { importer.setJpegOnly($0) }
                ))
                .tint(palette.accent)
                Text("RAW 파일은 건너뛰고 JPEG만 빠르게 가져옵니다. 나중에 끄면 RAW만 짝으로 붙일 수 있습니다.")
                    .font(.caption)
                    .foregroundStyle(palette.text3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Toggle("동영상 함께 가져오기", isOn: Binding(
                get: { includeVideos },
                set: { importer.setIncludeVideos($0) }
            ))
            .tint(palette.accent)

            if lowSpace {
                Label("남은 저장 공간이 부족합니다. 휴지통을 비우거나 외장 SSD를 라이브러리로 지정해 주세요.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(palette.danger)
            }

            Spacer()

            Button {
                importer.startImport()
            } label: {
                Text(importButtonTitle(info: info, jpegOnly: jpegOnly))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(palette.accent)
            .disabled(info.newPhotos == 0 || lowSpace)
        }
    }

    private func importButtonTitle(info: LoupeScanInfo, jpegOnly: Bool) -> String {
        if info.newPhotos > 0 {
            return "새 사진 \(LoupeFormat.count(info.newPhotos))장 가져오기"
        }
        if info.photos == 0 {
            return jpegOnly ? "가져올 JPEG 사진이 없습니다" : "가져올 사진이 없습니다"
        }
        return "모두 이미 가져온 사진입니다"
    }

    // MARK: - Progress & Completion

    private func copyingContent(status: LoupeImportStatus, label: String) -> some View {
        VStack(spacing: 14) {
            Text("'\(label)'에서 가져오는 중…")
                .font(.headline)
                .foregroundStyle(palette.text)
            ProgressView(value: status.fraction)
                .tint(palette.accent)
            HStack {
                Text("\(status.filesDone) / \(status.filesTotal) 항목")
                Spacer()
                if status.bytesTotal > 0 {
                    Text("\(LoupeFormat.bytes(status.bytesDone)) / \(LoupeFormat.bytes(status.bytesTotal))")
                } else if status.bytesDone > 0 {
                    Text(LoupeFormat.bytes(status.bytesDone))
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(palette.text2)
            if !status.current.isEmpty {
                Text(status.current)
                    .font(.caption2)
                    .foregroundStyle(palette.text3)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Button("중지", role: .destructive) {
                importer.cancel()
            }
            .buttonStyle(.bordered)
            .padding(.top, 8)
        }
        .frame(maxHeight: .infinity)
    }

    private func doneContent(_ result: LoupeImportResult) -> some View {
        VStack(spacing: 12) {
            Image(systemName: result.cancelled ? "stop.circle.fill" : "checkmark.circle.fill")
                .font(.system(size: 46))
                .foregroundStyle(result.cancelled ? palette.warning : palette.success)
            Text(result.cancelled ? "가져오기를 중지했습니다" : "가져오기를 마쳤습니다")
                .font(.headline)
                .foregroundStyle(palette.text)
            Text("새 사진 \(result.added)장 · 중복 건너뜀 \(result.duplicates)장 · \(LoupeFormat.bytes(result.bytes))")
                .font(.subheadline)
                .foregroundStyle(palette.text2)
            if result.updated > 0 {
                Text("이미 있던 \(result.updated)장에 짝(RAW/JPEG) 파일을 추가했습니다.")
                    .font(.caption)
                    .foregroundStyle(palette.text2)
            }
            if let note = importer.lastImportNote {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(palette.text3)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
            }
            if !result.failures.isEmpty {
                Text("실패 \(result.failures.count)건: \(result.failures.first ?? "")")
                    .font(.caption)
                    .foregroundStyle(palette.danger)
                    .multilineTextAlignment(.center)
            }
            if !result.cancelled && result.added > 0 {
                Text("AI 셀렉 도우미가 기기 안에서 B컷과 A컷을 자동으로 분석합니다.")
                    .font(.caption)
                    .foregroundStyle(palette.text3)
                    .multilineTextAlignment(.center)
            }
            Button(result.added > 0 ? "지금 바로 셀렉 시작하기" : "라이브러리에서 보기") {
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .tint(palette.accent)
            .controlSize(.large)
            .padding(.top, 8)
        }
        .frame(maxHeight: .infinity)
    }

    private func summaryRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).font(.caption).foregroundStyle(palette.text2)
            Spacer()
            Text(value).font(.caption.weight(.semibold)).foregroundStyle(palette.text).multilineTextAlignment(.trailing)
        }
    }
}

// MARK: - Album Cover Thumbnail

private struct AlbumCoverThumbnailView: View {
    let assetID: String?
    @State private var image: UIImage?
    @Environment(\.loupePalette) private var palette

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(palette.placeholder)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "photo")
                    .foregroundStyle(palette.text3)
            }
        }
        .frame(width: 48, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: assetID) {
            guard let assetID else { return }
            image = await SystemPhotoLibrarySource.loadCoverThumbnail(
                assetID: assetID,
                targetSize: CGSize(width: 96, height: 96)
            )
        }
    }
}

// MARK: - System PHPicker Bridge (Direct Multi-Select Without Full Library Permission)

struct SystemPhotoPicker: UIViewControllerRepresentable {
    let onDismiss: @MainActor () -> Void
    let onStartPreparing: @MainActor (Int) -> Void
    let onComplete: @MainActor ([PickedPhotoItem], URL?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onDismiss: onDismiss, onStartPreparing: onStartPreparing, onComplete: onComplete)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.selectionLimit = 0
        config.preferredAssetRepresentationMode = .current
        config.filter = .any(of: [.images, .videos])
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onDismiss: @MainActor () -> Void
        let onStartPreparing: @MainActor (Int) -> Void
        let onComplete: @MainActor ([PickedPhotoItem], URL?) -> Void

        init(
            onDismiss: @escaping @MainActor () -> Void,
            onStartPreparing: @escaping @MainActor (Int) -> Void,
            onComplete: @escaping @MainActor ([PickedPhotoItem], URL?) -> Void
        ) {
            self.onDismiss = onDismiss
            self.onStartPreparing = onStartPreparing
            self.onComplete = onComplete
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            Task { @MainActor in
                onDismiss()
            }
            guard !results.isEmpty else { return }

            let total = results.count
            Task { @MainActor in
                onStartPreparing(total)
            }

            let stagingDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(ImportCoordinator.tempPhotosDirectoryPrefix)picker-\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            } catch {
                Task { @MainActor in
                    onComplete([], nil)
                }
                return
            }

            let group = DispatchGroup()
            let buffer = PickedItemsBuffer()

            for (index, result) in results.enumerated() {
                let provider = result.itemProvider
                let assetID = result.assetIdentifier
                let isVideo = !provider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
                    && provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
                let typeID = isVideo ? UTType.movie.identifier : UTType.image.identifier
                guard provider.hasItemConformingToTypeIdentifier(typeID) else { continue }

                let suggested = provider.suggestedName
                group.enter()
                provider.loadFileRepresentation(forTypeIdentifier: typeID) { tempURL, _ in
                    defer { group.leave() }
                    guard let tempURL else { return }
                    let ext = tempURL.pathExtension
                    let origName: String
                    if let suggested, !suggested.isEmpty {
                        origName = ext.isEmpty ? suggested : "\(suggested).\(ext)"
                    } else {
                        origName = tempURL.lastPathComponent
                    }
                    let safeExt = ext.isEmpty ? (isVideo ? "mov" : "jpg") : ext
                    let destURL = stagingDir.appendingPathComponent("picked_\(index).\(safeExt)")
                    do {
                        try FileManager.default.copyItem(at: tempURL, to: destURL)
                        let item = PickedPhotoItem(
                            fileURL: destURL,
                            originalFilename: origName,
                            assetIdentifier: assetID,
                            isVideo: isVideo
                        )
                        buffer.append(index: index, item: item)
                    } catch {
                        LoupeLog.importer.warning("Failed to copy picked photo \(origName): \(error.localizedDescription)")
                    }
                }
            }

            group.notify(queue: .main) {
                let ordered = buffer.orderedItems()
                Task { @MainActor in
                    self.onComplete(ordered, stagingDir)
                }
            }
        }
    }
}

private final class PickedItemsBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(Int, PickedPhotoItem)] = []

    func append(index: Int, item: PickedPhotoItem) {
        lock.lock()
        entries.append((index, item))
        lock.unlock()
    }

    func orderedItems() -> [PickedPhotoItem] {
        lock.lock()
        let sorted = entries.sorted { $0.0 < $1.0 }.map(\.1)
        lock.unlock()
        return sorted
    }
}

/// SwiftUI bridge around `UIDocumentPickerViewController` for selecting SD cards / folders.
struct FolderDocumentPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let first = urls.first {
                onPick(first)
            }
        }
    }
}
