import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Telegram-inspired unified attachment bottom sheet (Ref Image 5):
/// Tabs: Gallery (3-column recent media grid), Files (independent file channel), Voice Call, Video (Remote Desktop).
struct ChatAttachmentSheet: View {
    enum Tab: String, CaseIterable, Identifiable {
        case gallery, files, voice, video
        var id: String { rawValue }
        var title: String {
            switch self {
            case .gallery: "相册"
            case .files: "文件"
            case .voice: "电话"
            case .video: "视频"
            }
        }
        var symbol: String {
            switch self {
            case .gallery: "photo.on.rectangle.angled"
            case .files: "doc.fill"
            case .voice: "phone.fill"
            case .video: "video.fill"
            }
        }
    }

    @ObservedObject var model: ClientModel
    @ObservedObject var chat: ProjectChatClient
    @ObservedObject var files: FileTransferClient
    let host: SavedHost
    var startVideo: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State var selectedTab: Tab = .gallery
    @State private var assets: [PHAsset] = []
    @State private var photoAuthStatus: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var selectedAssetIDs: [String] = []
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var caption = ""
    @State private var exportingGallery = false
    @State private var showDocumentImporter = false
    @State private var exportingReceivedURLs: [URL] = []
    @State private var showReceivedExporter = false

    @State private var dialProject = ""
    @State private var dialTarget = "__current__"

    var body: some View {
        VStack(spacing: 0) {
            sheetHeader
            Group {
                switch selectedTab {
                case .gallery: galleryContent.onAppear { prepareGalleryIfNeeded() }
                case .files: filesContent
                case .voice: voiceContent.onAppear {
                    if dialProject.isEmpty { dialProject = chat.project ?? chat.projects.first?.id ?? "" }
                }
                case .video: videoContent
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if selectedTab == .gallery && !selectedAssetIDs.isEmpty {
                galleryCaptionBar
            }
            bottomTabSwitcher
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .fileImporter(isPresented: $showDocumentImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls) where !urls.isEmpty:
                let text = caption.trimmingCharacters(in: .whitespacesAndNewlines)
                model.sendChatAttachments(urls, kind: "file", caption: text, to: host)
                dismiss()
            case .failure(let error):
                model.notice = error.localizedDescription
            default:
                break
            }
        }
        .sheet(isPresented: $showReceivedExporter) {
            AttachmentDocumentExporter(urls: exportingReceivedURLs)
        }
        .onChange(of: pickerItems) { _, items in
            guard !items.isEmpty else { return }
            sendPickedItems(items)
        }
    }

    private var sheetHeader: some View {
        HStack {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 34, height: 34)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭附件面板")

            Spacer()

            if selectedTab == .gallery {
                PhotosPicker(selection: $pickerItems, maxSelectionCount: 12, matching: .any(of: [.images, .videos])) {
                    HStack(spacing: 4) {
                        Text("最近")
                            .font(.system(size: 17, weight: .semibold))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
            } else {
                Text(selectedTab.title)
                    .font(.system(size: 17, weight: .semibold))
            }

            Spacer()

            if selectedTab == .gallery && !selectedAssetIDs.isEmpty {
                Button {
                    selectedAssetIDs.removeAll()
                } label: {
                    Text("取消(\(selectedAssetIDs.count))")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(ChatTheme.accent)
                }
                .buttonStyle(.plain)
            } else {
                Color.clear.frame(width: 34, height: 34)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: Gallery Tab (Ref Image 5)

    @ViewBuilder
    private var galleryContent: some View {
        if assets.isEmpty {
            VStack(spacing: 14) {
                Spacer()
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 42))
                    .foregroundStyle(.secondary)
                Text(photoAuthStatus == .denied || photoAuthStatus == .restricted
                     ? "未授予完整相册读取权限，仍可通过系统选择器发送照片与视频。"
                     : "选择要发送给 Mac 或当前 Codex 会话的照片与视频")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                PhotosPicker(selection: $pickerItems, maxSelectionCount: 12, matching: .any(of: [.images, .videos])) {
                    Label("打开系统相册选择", systemImage: "photo.badge.plus")
                        .font(.system(size: 15, weight: .semibold))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .foregroundStyle(.white)
                        .background(ChatTheme.accent, in: Capsule())
                }
                Spacer()
            }
        } else {
            let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)
            ScrollView {
                LazyVGrid(columns: columns, spacing: 2) {
                    ForEach(assets, id: \.localIdentifier) { asset in
                        let order = selectedAssetIDs.firstIndex(of: asset.localIdentifier).map { $0 + 1 }
                        PhotoGridTile(asset: asset, selectionNumber: order) {
                            toggleAsset(asset.localIdentifier)
                        }
                    }
                }
            }
        }
    }

    private var galleryCaptionBar: some View {
        HStack(spacing: 8) {
            TextField("添加附言（图片将交给 Codex 或保存到 Mac）…", text: $caption)
                .font(.system(size: 15))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())

            Button {
                sendSelectedGalleryAssets()
            } label: {
                if exportingGallery {
                    ProgressView()
                        .frame(width: 34, height: 34)
                } else {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(ChatTheme.accent, in: Circle())
                }
            }
            .buttonStyle(.plain)
            .disabled(exportingGallery)
            .accessibilityLabel("发送已选照片")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: Files Tab (Independent File Channel)

    private var filesContent: some View {
        List {
            Section {
                TextField("给 Codex 的附言（可选）", text: $caption, axis: .vertical)
                Button {
                    showDocumentImporter = true
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.up.doc.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(ChatTheme.accent, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("从「文件」选择并发送")
                                .foregroundStyle(.primary)
                                .fontWeight(.medium)
                            Text("保存到 Mac 并附到当前聊天，普通文件以路径交给 Codex")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Button {
                    model.pullRemoteFiles(from: host)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.down.doc.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(ChatTheme.callGreen, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("取回 Mac 选中或已复制文件")
                                .foregroundStyle(.primary)
                                .fontWeight(.medium)
                            Text("无需开启远程桌面，直接拉取 Mac Finder/剪贴板文件")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if !files.transfers.isEmpty {
                Section("传输队列") {
                    ForEach(files.transfers.prefix(10)) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Image(systemName: item.direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                                    .foregroundStyle(item.direction == .upload ? ChatTheme.accent : ChatTheme.callGreen)
                                Text(item.names.joined(separator: "、"))
                                    .font(.system(size: 14, weight: .medium))
                                    .lineLimit(1)
                                Spacer()
                                if item.isActive {
                                    Button("取消") { files.cancel(item.id) }
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                }
                            }
                            switch item.phase {
                            case .connecting:
                                ProgressView().progressViewStyle(.linear)
                                Text("正在建立独立文件通道…").font(.caption2).foregroundStyle(.secondary)
                            case .transferring:
                                ProgressView(value: item.progressFraction).progressViewStyle(.linear)
                                Text("\(ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: item.total, countStyle: .file))")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            case .completed:
                                Text(item.direction == .upload ? "已送达 Mac 下载目录" : "已保存到本机")
                                    .font(.caption2)
                                    .foregroundStyle(ChatTheme.callGreen)
                            case .failed(let reason):
                                Text(reason)
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            Section("已接收文件 (\(files.receivedFiles.count))") {
                if files.receivedFiles.isEmpty {
                    Text("从 Mac 取回或发送过来的文件会保存在这里。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(files.receivedFiles, id: \.path) { url in
                        HStack {
                            Image(systemName: "doc.text.fill")
                                .foregroundStyle(ChatTheme.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(url.lastPathComponent)
                                    .font(.system(size: 14, weight: .medium))
                                    .lineLimit(1)
                                if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            ShareLink(item: url) {
                                Image(systemName: "square.and.arrow.up")
                                    .font(.system(size: 15))
                            }
                            .buttonStyle(.plain)
                            Button {
                                exportingReceivedURLs = [url]
                                showReceivedExporter = true
                            } label: {
                                Image(systemName: "folder.badge.plus")
                                    .font(.system(size: 15))
                                    .padding(.leading, 8)
                            }
                            .buttonStyle(.plain)
                        }
                        .swipeActions {
                            Button("删除", role: .destructive) {
                                model.deleteReceivedFile(url)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: Voice Call Tab

    private var voiceContent: some View {
        Form {
            Section("语音通道") {
                LabeledContent("当前模式", value: chat.voiceConfig.statusTitle)
                if chat.voiceConfig.needsHostSetup {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("Mac 端尚未完成第三方语音 API 配置，请先前往 Mac 端完成配置。")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    Button("查看 Mac 配置方法") {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                            chat.showVoiceSetupGuide = true
                        }
                    }
                }
            }
            Section("通话上下文") {
                Picker("项目", selection: $dialProject) {
                    ForEach(chat.projects) { Text($0.name).tag($0.id) }
                }
                .onChange(of: dialProject, initial: true) { _, next in
                    dialTarget = (chat.room != nil && chat.project == next) ? "__current__" : "__new__"
                    if !next.isEmpty { chat.loadDialThreads(next) }
                }

                Picker("会话", selection: $dialTarget) {
                    if chat.room != nil, chat.project == dialProject {
                        Text("继续当前聊天会话").tag("__current__")
                    }
                    Text("新建 Codex 会话").tag("__new__")
                    ForEach(chat.dialThreads) { Text($0.name).tag($0.id) }
                }
            }
            Section {
                Button {
                    let chosenProject = dialProject
                    let chosenTarget = dialTarget
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        if chosenTarget == "__current__", let room = chat.room, chat.project == chosenProject {
                            chat.dial(chosenProject, room: room)
                        } else if chosenTarget == "__new__" {
                            chat.dial(chosenProject)
                        } else {
                            chat.dial(chosenProject, thread: chosenTarget)
                        }
                    }
                } label: {
                    HStack {
                        Spacer()
                        Label("发起语音通话", systemImage: "phone.fill")
                            .font(.system(size: 16, weight: .semibold))
                        Spacer()
                    }
                }
                .disabled(dialProject.isEmpty || !chat.ready || chat.callID != nil || model.presentsDesktop || chat.voiceConfig.needsHostSetup)
            } footer: {
                Text("拨通后将在聊天室呈现双工响度动态悬浮球，可边看代码回复边语音交流。")
            }
        }
    }

    // MARK: Video (Remote Desktop) Tab

    private var videoContent: some View {
        Form {
            Section {
                Button {
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        startVideo()
                    }
                } label: {
                    HStack {
                        Spacer()
                        Label("接通远程桌面", systemImage: "video.fill")
                            .font(.system(size: 16, weight: .semibold))
                        Spacer()
                    }
                }
                .disabled(chat.callID != nil || model.presentsDesktop)
            } footer: {
                Text("连接后可以一边操作远程桌面，一边在聊天室发送消息。")
            }
        }
    }

    // MARK: Bottom Switcher Pill (Ref Image 5)

    private var bottomTabSwitcher: some View {
        HStack(spacing: 4) {
            ForEach(Tab.allCases) { tab in
                let active = selectedTab == tab
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        selectedTab = tab
                    }
                } label: {
                    VStack(spacing: 3) {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: tab.symbol)
                                .font(.system(size: 18, weight: .semibold))
                            if tab == .files && files.activeTransferCount > 0 {
                                Circle()
                                    .fill(ChatTheme.accent)
                                    .frame(width: 7, height: 7)
                                    .offset(x: 4, y: -2)
                            }
                        }
                        Text(tab.title)
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(active ? ChatTheme.accent : .secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(
                        active ? ChatTheme.accent.opacity(0.14) : Color.clear,
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(5)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
        .overlay(Capsule().stroke(Color.primary.opacity(0.06), lineWidth: 0.6))
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    // MARK: PhotoKit Helpers

    private func prepareGalleryIfNeeded() {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        photoAuthStatus = status
        if status == .authorized || status == .limited {
            fetchRecentAssets()
        } else if status == .notDetermined {
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { granted in
                Task { @MainActor in
                    self.photoAuthStatus = granted
                    if granted == .authorized || granted == .limited {
                        self.fetchRecentAssets()
                    }
                }
            }
        }
    }

    private func fetchRecentAssets() {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = 60
        let fetched = PHAsset.fetchAssets(with: options)
        var list: [PHAsset] = []
        fetched.enumerateObjects { asset, _, _ in
            if asset.mediaType == .image || asset.mediaType == .video {
                list.append(asset)
            }
        }
        assets = list
    }

    private func toggleAsset(_ id: String) {
        if let idx = selectedAssetIDs.firstIndex(of: id) {
            selectedAssetIDs.remove(at: idx)
        } else if selectedAssetIDs.count < 12 {
            selectedAssetIDs.append(id)
        }
    }

    private func sendSelectedGalleryAssets() {
        let chosen = selectedAssetIDs.compactMap { id in assets.first(where: { $0.localIdentifier == id }) }
        guard !chosen.isEmpty else { return }
        exportingGallery = true
        let note = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor in
            defer { exportingGallery = false }
            let exported = await Self.exportPHAssets(chosen)
            guard !exported.isEmpty else {
                model.notice = "无法读取所选照片文件。"
                return
            }
            let hasVideo = chosen.contains { $0.mediaType == .video }
            model.sendChatAttachments(exported, kind: hasVideo ? "video" : "photo", caption: note, to: host)
            dismiss()
        }
    }

    private func sendPickedItems(_ items: [PhotosPickerItem]) {
        exportingGallery = true
        let note = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor in
            defer {
                exportingGallery = false
                pickerItems = []
            }
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ForConnectPicked-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            var urls: [URL] = []
            var hasVideo = false
            for (idx, item) in items.enumerated() {
                let isMovie = item.supportedContentTypes.contains { $0.conforms(to: .movie) }
                if isMovie { hasVideo = true }
                if let data = try? await item.loadTransferable(type: Data.self) {
                    let ext = isMovie ? "mp4" : "jpg"
                    let outURL = tempDir.appendingPathComponent("media-\(idx + 1).\(ext)")
                    if !isMovie, let uiImage = UIImage(data: data), let jpeg = uiImage.jpegData(compressionQuality: 0.88) {
                        try? jpeg.write(to: outURL)
                    } else {
                        try? data.write(to: outURL)
                    }
                    if FileManager.default.fileExists(atPath: outURL.path) {
                        urls.append(outURL)
                    }
                }
            }
            guard !urls.isEmpty else { return }
            model.sendChatAttachments(urls, kind: hasVideo ? "video" : "photo", caption: note, to: host)
            dismiss()
        }
    }

    private static func exportPHAssets(_ assets: [PHAsset]) async -> [URL] {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ForConnectGallery-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        var results: [URL] = []
        for (index, asset) in assets.enumerated() {
            if asset.mediaType == .image {
                if let url = await exportImageAsset(asset, index: index, directory: tempDir) {
                    results.append(url)
                }
            } else if asset.mediaType == .video {
                if let url = await exportVideoAsset(asset, index: index, directory: tempDir) {
                    results.append(url)
                }
            }
        }
        return results
    }

    private static func exportImageAsset(_ asset: PHAsset, index: Int, directory: URL) async -> URL? {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .highQualityFormat
            options.isSynchronous = false
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                guard let data else { continuation.resume(returning: nil); return }
                let outURL = directory.appendingPathComponent("photo-\(index + 1).jpg")
                if let image = UIImage(data: data), let jpeg = image.jpegData(compressionQuality: 0.88),
                   (try? jpeg.write(to: outURL)) != nil {
                    continuation.resume(returning: outURL)
                } else if (try? data.write(to: outURL)) != nil {
                    continuation.resume(returning: outURL)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private static func exportVideoAsset(_ asset: PHAsset, index: Int, directory: URL) async -> URL? {
        await withCheckedContinuation { continuation in
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .mediumQualityFormat
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { avAsset, _, _ in
                guard let urlAsset = avAsset as? AVURLAsset else {
                    continuation.resume(returning: nil)
                    return
                }
                let ext = urlAsset.url.pathExtension.isEmpty ? "mov" : urlAsset.url.pathExtension
                let dest = directory.appendingPathComponent("video-\(index + 1).\(ext)")
                if (try? FileManager.default.copyItem(at: urlAsset.url, to: dest)) != nil {
                    continuation.resume(returning: dest)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

private struct PhotoGridTile: View {
    let asset: PHAsset
    let selectionNumber: Int?
    var onTap: () -> Void

    @State private var thumbnail: UIImage?

    var body: some View {
        Button(action: onTap) {
            GeometryReader { geo in
                ZStack {
                    if let thumbnail {
                        Image(uiImage: thumbnail)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.width)
                            .clipped()
                    } else {
                        Color(uiColor: .tertiarySystemFill)
                    }

                    if asset.mediaType == .video {
                        VStack {
                            Spacer()
                            HStack {
                                Text(Self.durationLabel(asset.duration))
                                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
                                Spacer()
                            }
                            .padding(5)
                        }
                    }

                    VStack {
                        HStack {
                            Spacer()
                            ZStack {
                                Circle()
                                    .fill(selectionNumber != nil ? ChatTheme.accent : Color.black.opacity(0.22))
                                    .frame(width: 24, height: 24)
                                Circle()
                                    .stroke(Color.white, lineWidth: 1.8)
                                    .frame(width: 24, height: 24)
                                if let n = selectionNumber {
                                    Text("\(n)")
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundStyle(.white)
                                }
                            }
                            .padding(6)
                        }
                        Spacer()
                    }
                }
            }
            .aspectRatio(1, contentMode: .fit)
        }
        .buttonStyle(.plain)
        .task(id: asset.localIdentifier) {
            loadThumbnail()
        }
    }

    private func loadThumbnail() {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        PHImageManager.default().requestImage(
            for: asset,
            targetSize: CGSize(width: 260, height: 260),
            contentMode: .aspectFill,
            options: options
        ) { image, _ in
            if let image {
                Task { @MainActor in self.thumbnail = image }
            }
        }
    }

    private static func durationLabel(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

struct AttachmentDocumentExporter: UIViewControllerRepresentable {
    let urls: [URL]
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: urls, asCopy: true)
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}
