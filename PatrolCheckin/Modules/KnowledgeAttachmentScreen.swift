import QuickLook
import SwiftUI

struct KnowledgeAttachmentScreen: View {
    @Environment(\.dismiss) private var dismiss
    let documentID: String
    let title: String
    @State private var attachments: [Attachment] = []
    @State private var loading = true
    @State private var hasLoaded = false
    @State private var downloadingPath: String?
    @State private var error: String?
    @State private var downloadError: String?
    @State private var loadedDocID = ""
    @State private var loadRequestID = UUID()
    @State private var openTask: Task<Void, Never>?
    @State private var previewDoc: PreviewDoc?
    @State private var gallerySession: AttachmentGallerySession?

    private struct PreviewDoc: Identifiable {
        let id = UUID()
        let url: URL
    }

    private struct Attachment: Identifiable {
        let id: Int
        let name: String
        let path: String
    }

    private func remoteItem(for file: Attachment) -> RemoteAttachmentItem {
        RemoteAttachmentItem(
            source: .knowledge(path: file.path),
            filename: file.name,
            subtitle: title
        )
    }

    var body: some View {
        let imageItems = attachments
            .filter { RemoteAttachmentItem.isImageFile(filename: $0.name, path: $0.path) }
            .map { remoteItem(for: $0) }
        let docAttachments = attachments
            .filter { !RemoteAttachmentItem.isImageFile(filename: $0.name, path: $0.path) }

        VStack(spacing: 0) {
            BlueHeader(title: title, back: { dismiss() })
            Group {
                if loading && !hasLoaded && attachments.isEmpty {
                    ProgressView("正在读取附件…")
                        .font(.footnote)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error, attachments.isEmpty {
                    EmptyHint(
                        text: error,
                        systemImage: "exclamationmark.triangle",
                        isError: true,
                        actionTitle: "重试",
                        action: { Task { await load() } }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !loading && !hasLoaded && attachments.isEmpty {
                    EmptyHint(
                        text: "未能完成附件加载",
                        systemImage: "doc.questionmark",
                        actionTitle: "重新加载",
                        action: { Task { await load() } }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !loading && hasLoaded && error == nil && attachments.isEmpty {
                    EmptyHint(text: "暂无附件", systemImage: "paperclip")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        if let error {
                            Section {
                                HStack(spacing: 8) {
                                    Text(error).font(.footnote).foregroundColor(C.dangerRed)
                                    Spacer()
                                    Button("重试") { Task { await load(quiet: true) } }
                                        .font(.footnote.weight(.medium))
                                        .foregroundColor(C.bar)
                                }
                            }
                            .listRowBackground(C.surface)
                        }
                        if let downloadError = downloadError {
                            Section {
                                HStack(spacing: 8) {
                                    Text(downloadError).font(.footnote).foregroundColor(C.dangerRed)
                                    Spacer()
                                    Button("关闭") { self.downloadError = nil }
                                        .font(.footnote)
                                        .foregroundColor(C.sub)
                                }
                            }
                            .listRowBackground(C.surface)
                        }
                        if !imageItems.isEmpty {
                            Section("图片附件（\(imageItems.count)）") {
                                AttachmentThumbnailGrid(
                                    items: imageItems,
                                    onTap: { tapped in
                                        gallerySession = AttachmentGallerySession.make(items: imageItems, tapped: tapped)
                                            ?? AttachmentGallerySession(items: imageItems, initialIndex: 0)
                                    }
                                )
                                .padding(.vertical, 4)
                            }
                            .listRowBackground(C.surface)
                        }
                        if !docAttachments.isEmpty {
                            Section(imageItems.isEmpty ? "文档附件" : "文档附件（\(docAttachments.count)）") {
                                ForEach(docAttachments) { file in
                                    let item = remoteItem(for: file)
                                    let isCached = AttachmentMediaCache.shared.cachedFileURL(for: item) != nil
                                    let spec = iconSpec(for: file.name, fallbackPath: file.path)
                                    Button {
                                        openTask?.cancel()
                                        openTask = Task { await open(file) }
                                    } label: {
                                        HStack(spacing: 10) {
                                            AdaptiveIconBadge(
                                                content: .symbol(spec.symbol),
                                                accent: spec.color,
                                                size: 32,
                                                cornerRatio: 0.28
                                            )
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(file.name)
                                                    .font(.subheadline.weight(.medium))
                                                    .foregroundStyle(.primary)
                                                    .multilineTextAlignment(.leading)
                                                if isCached {
                                                    Text("已缓存")
                                                        .font(.caption2)
                                                        .foregroundStyle(C.okGreen)
                                                }
                                            }
                                            Spacer(minLength: 8)
                                            if downloadingPath == file.path {
                                                ProgressView()
                                            } else {
                                                Image(systemName: "chevron.right")
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(.tertiary)
                                            }
                                        }
                                        .padding(.vertical, 3)
                                        .contentShape(Rectangle())
                                    }
                                    .disabled(downloadingPath != nil && downloadingPath != file.path)
                                }
                            }
                            .listRowBackground(C.surface)
                        }
                    }
                    .listStyle(.insetGrouped)
                    .hideScrollBackground()
                    .background(C.bg)
                    .softScrollEdges(.vertical)
                    .refreshable { await load(quiet: hasLoaded) }
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .task(id: documentID) {
            if hasLoaded && loadedDocID == documentID && error == nil { return }
            if loadedDocID != documentID {
                loadedDocID = documentID
                hasLoaded = false
                attachments = []
                error = nil
                downloadError = nil
            }
            await load()
        }
        .onDisappear {
            openTask?.cancel()
            openTask = nil
        }
        .background {
            Color.clear.sheet(item: $previewDoc) { doc in
                DarkAdaptedQuickLookSheet(url: doc.url)
            }
        }
        .background {
            Color.clear.fullScreenCover(item: $gallerySession) { session in
                AttachmentGalleryViewer(items: session.items, initialIndex: session.initialIndex)
            }
        }
    }

    private func iconSpec(for filename: String, fallbackPath: String = "") -> (symbol: String, color: Color) {
        let primaryExt = (filename as NSString).pathExtension.lowercased()
        let ext = primaryExt.isEmpty ? (fallbackPath as NSString).pathExtension.lowercased() : primaryExt
        switch ext {
        case "pdf": return ("doc.richtext.fill", PlantReadingIcon.PaletteToken.coral.color)
        case "xls", "xlsx", "csv": return ("tablecells.fill", PlantReadingIcon.PaletteToken.emerald.color)
        case "doc", "docx": return ("doc.text.fill", PlantReadingIcon.PaletteToken.ocean.color)
        case "ppt", "pptx": return ("rectangle.on.rectangle.angled", PlantReadingIcon.PaletteToken.amber.color)
        case "jpg", "jpeg", "png", "heic", "webp": return ("photo.fill", PlantReadingIcon.PaletteToken.violet.color)
        default: return ("doc.fill", C.bar)
        }
    }

    private func load(quiet: Bool = false) async {
        let reqID = UUID()
        loadRequestID = reqID
        if !quiet || !hasLoaded { loading = true }
        error = nil
        defer { if loadRequestID == reqID { loading = false } }
        do {
            let raw = try await Net.shared.getQuery("SIPAIIS_LIBRARY/knowledge/browse", ["id": documentID])
            try Task.checkCancellation()
            guard loadRequestID == reqID else { return }
            let root = Net.dict(raw)
            guard Net.isOK(raw), let result = root["result"] else {
                throw APIError.message("读取文档附件失败")
            }
            var document = Net.dict(result)
            if let encoded = result as? String {
                document = Net.dict(try JSONSerialization.jsonObject(with: Data(encoded.utf8)))
            }
            guard !document.isEmpty else { throw APIError.message("服务未返回文档详情") }
            attachments = Net.array(document, key: "_files").enumerated().compactMap { index, row in
                let path = Net.str(row, "filepath")
                guard !path.isEmpty else { return nil }
                let rawName = Net.str(row, "filename").trimmingCharacters(in: .whitespacesAndNewlines)
                let pathExt = (path as NSString).pathExtension
                let displayName: String
                if rawName.isEmpty {
                    let basename = (path as NSString).lastPathComponent
                    if !basename.isEmpty && basename != "/" {
                        displayName = basename
                    } else {
                        displayName = pathExt.isEmpty ? "附件 \(index + 1)" : "附件 \(index + 1).\(pathExt)"
                    }
                } else if (rawName as NSString).pathExtension.isEmpty && !pathExt.isEmpty {
                    displayName = "\(rawName).\(pathExt)"
                } else {
                    displayName = rawName
                }
                return Attachment(id: index, name: displayName, path: path)
            }
            hasLoaded = true
        } catch {
            if loadRequestID == reqID && !Task.isCancelled && !(error is CancellationError) {
                self.error = error.localizedDescription
            }
        }
    }

    private func open(_ file: Attachment) async {
        let item = remoteItem(for: file)
        if item.isImage {
            let allImages = attachments
                .filter { RemoteAttachmentItem.isImageFile(filename: $0.name, path: $0.path) }
                .map { remoteItem(for: $0) }
            gallerySession = AttachmentGallerySession.make(items: allImages, tapped: item)
                ?? AttachmentGallerySession(items: [item], initialIndex: 0)
            return
        }
        if let cached = AttachmentMediaCache.shared.cachedFileURL(for: item) {
            if QLPreviewController.canPreview(cached as NSURL) {
                downloadError = nil
                previewDoc = PreviewDoc(url: cached)
            } else {
                downloadError = "此附件格式无法在 iPhone 预览"
            }
            return
        }
        guard downloadingPath == nil else { return }
        downloadingPath = file.path
        downloadError = nil
        defer { if downloadingPath == file.path { downloadingPath = nil } }
        do {
            let url = try await AttachmentMediaCache.shared.fetchFile(for: item, priority: URLSessionTask.highPriority)
            guard QLPreviewController.canPreview(url as NSURL) else {
                throw APIError.message("此附件格式无法在 iPhone 预览")
            }
            previewDoc = PreviewDoc(url: url)
        } catch {
            if !Task.isCancelled && !(error is CancellationError) {
                self.downloadError = error.localizedDescription
            }
        }
    }
}

