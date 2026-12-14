import QuickLook
import SwiftUI
import UIKit

struct KnowledgeAttachmentScreen: View {
    @Environment(\.dismiss) private var dismiss
    let documentID: String
    let title: String
    var initialSummary: String = ""
    var initialVersion: String = ""
    var initialUpdatedAt: String = ""

    @State private var attachments: [KnowledgeOfflineCache.CachedAttachment] = []
    @State private var summary = ""
    @State private var version = ""
    @State private var updatedAt = ""
    @State private var loading = true
    @State private var hasLoaded = false
    @State private var showingOfflineCache = false
    @State private var downloadingPath: String?
    @State private var cachingAll = false
    @State private var cachedAllCount = 0
    @State private var isFavorite = false
    @State private var offlineToast: String?
    @State private var error: String?
    @State private var downloadError: String?
    @State private var loadedDocID = ""
    @State private var loadRequestID = UUID()
    @State private var openTask: Task<Void, Never>?
    @State private var batchCacheTask: Task<Void, Never>?
    @State private var previewDoc: PreviewDoc?
    @State private var shareDoc: PreviewDoc?
    @State private var gallerySession: AttachmentGallerySession?

    private typealias Attachment = KnowledgeOfflineCache.CachedAttachment

    private struct PreviewDoc: Identifiable {
        let id = UUID()
        let url: URL
    }

    private func remoteItem(for file: Attachment) -> RemoteAttachmentItem {
        RemoteAttachmentItem(
            source: .knowledge(path: file.path),
            filename: file.name,
            subtitle: title
        )
    }

    private func formatSize(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func resolvedSizeText(for file: Attachment, cachedURL: URL?) -> String {
        if let cachedURL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: cachedURL.path),
           let diskBytes = (attrs[.size] as? NSNumber)?.int64Value, diskBytes > 0 {
            return formatSize(diskBytes)
        }
        return formatSize(file.sizeBytes)
    }

    var body: some View {
        let imageItems = attachments
            .filter { RemoteAttachmentItem.isImageFile(filename: $0.name, path: $0.path) }
            .map { remoteItem(for: $0) }
        let docAttachments = attachments
            .filter { !RemoteAttachmentItem.isImageFile(filename: $0.name, path: $0.path) }
        let effectiveSummary = summary.isEmpty ? initialSummary : summary
        let effectiveVersion = version.isEmpty ? initialVersion : version
        let effectiveUpdated = updatedAt.isEmpty ? initialUpdatedAt : updatedAt

        VStack(spacing: 0) {
            BlueHeader(
                title: title,
                trailing: !documentID.isEmpty ? AnyView(
                    Button {
                        Haptics.selection()
                        let doc = KnowledgeOfflineCache.CachedDoc(
                            id: documentID,
                            title: title,
                            subtitle: effectiveSummary,
                            status: "1",
                            version: effectiveVersion,
                            updatedAt: effectiveUpdated,
                            categoryName: "",
                            fileCount: attachments.count
                        )
                        isFavorite = KnowledgeOfflineCache.toggleFavorite(doc)
                        offlineToast = isFavorite ? "已收藏此操作规程并开启防淘汰保护" : "已取消离线收藏"
                    } label: {
                        HeaderGlassPill {
                            Image(systemName: isFavorite ? "star.fill" : "star")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(isFavorite ? Color(hex: 0xFBBF24) : .white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                        }
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                    .accessibilityLabel(isFavorite ? "取消离线收藏" : "离线收藏此规程")
                ) : nil,
                back: { dismiss() }
            )
            Group {
                if loading && !hasLoaded && attachments.isEmpty {
                    ProgressView("正在读取文档详情…")
                        .font(.footnote)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error, attachments.isEmpty && effectiveSummary.isEmpty {
                    EmptyHint(
                        text: error,
                        systemImage: "exclamationmark.triangle",
                        isError: true,
                        actionTitle: "重试",
                        action: { Task { await load() } }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !loading && !hasLoaded && attachments.isEmpty && effectiveSummary.isEmpty {
                    EmptyHint(
                        text: "未能完成文档加载",
                        systemImage: "doc.questionmark",
                        actionTitle: "重新加载",
                        action: { Task { await load() } }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !loading && hasLoaded && error == nil && attachments.isEmpty && effectiveSummary.isEmpty {
                    EmptyHint(text: "暂无附件", systemImage: "paperclip")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        if let error {
                            Section {
                                HStack(spacing: 8) {
                                    Text(showingOfflineCache ? "离线模式：已缓存附件可直接打开" : error)
                                        .font(.footnote)
                                        .foregroundColor(showingOfflineCache ? C.warnOrange : C.dangerRed)
                                    Spacer()
                                    Button("重试") { Task { await load(quiet: true) } }
                                        .font(.footnote.weight(.medium))
                                        .foregroundColor(C.barAccent)
                                }
                            }
                            .listRowBackground(C.surface)
                        }
                        if !effectiveSummary.isEmpty || !effectiveVersion.isEmpty || !effectiveUpdated.isEmpty {
                            Section("文档信息") {
                                if !effectiveVersion.isEmpty {
                                    workOrderValue("版本号", effectiveVersion.lowercased().hasPrefix("v") ? effectiveVersion : "v\(effectiveVersion)")
                                }
                                if !effectiveUpdated.isEmpty {
                                    workOrderValue("更新日期", effectiveUpdated)
                                }
                                if !effectiveSummary.isEmpty {
                                    Text(effectiveSummary)
                                        .font(.subheadline)
                                        .foregroundColor(C.bodyText)
                                        .textSelection(.enabled)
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
                        if let offlineToast {
                            Section {
                                HStack(spacing: 8) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.footnote)
                                        .foregroundColor(C.okGreen)
                                    Text(offlineToast)
                                        .font(.footnote)
                                        .foregroundColor(C.text)
                                    Spacer()
                                    Button("关闭") { self.offlineToast = nil }
                                        .font(.caption)
                                        .foregroundColor(C.sub)
                                }
                            }
                            .listRowBackground(C.surface)
                        }
                        if !attachments.isEmpty {
                            Section {
                                Button {
                                    guard !cachingAll else { return }
                                    batchCacheTask?.cancel()
                                    batchCacheTask = Task { await cacheAllAttachmentsOffline() }
                                } label: {
                                    HStack(spacing: 10) {
                                        if cachingAll {
                                            ProgressView()
                                        } else {
                                            Image(systemName: "tray.and.arrow.down")
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundColor(C.barAccent)
                                        }
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(cachingAll ? "正在离线缓存 (\(cachedAllCount)/\(attachments.count))…" : "一键离线缓存全部附件（共 \(attachments.count) 份）")
                                                .font(.subheadline.weight(.medium))
                                                .foregroundColor(C.text)
                                            Text("缓存后在无网/弱网现场也可秒开，收藏文档受 LRU 防淘汰保护")
                                                .font(.caption2)
                                                .foregroundColor(C.sub)
                                        }
                                        Spacer()
                                    }
                                    .padding(.vertical, 2)
                                }
                                .disabled(cachingAll)
                            }
                            .listRowBackground(C.surface)
                        }
                        if !docAttachments.isEmpty {
                            Section(imageItems.isEmpty ? "文档附件" : "文档附件（\(docAttachments.count)）") {
                                ForEach(docAttachments) { file in
                                    let item = remoteItem(for: file)
                                    let spec = iconSpec(for: file.name, fallbackPath: file.path)
                                    KnowledgeDocAttachmentRow(
                                        item: item,
                                        title: file.name,
                                        fallbackSizeBytes: file.sizeBytes,
                                        iconSymbol: spec.symbol,
                                        iconColor: spec.color,
                                        isDownloadingThis: downloadingPath == file.path,
                                        isDisabled: downloadingPath != nil && downloadingPath != file.path,
                                        onTap: {
                                            guard downloadingPath != file.path else { return }
                                            openTask?.cancel()
                                            openTask = Task { await open(file) }
                                        }
                                    )
                                }
                            }
                            .listRowBackground(C.surface)
                        } else if attachments.isEmpty && !loading {
                            Section("附件") {
                                Text("该文档暂无附件").foregroundStyle(.secondary)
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
        .onAppear {
            isFavorite = KnowledgeOfflineCache.isFavorite(docId: documentID)
            if attachments.isEmpty, let cached = KnowledgeOfflineCache.loadDetail(forDocId: documentID) {
                summary = cached.summary
                version = cached.version
                updatedAt = cached.updatedAt
                attachments = cached.attachments
            }
        }
        .onDisappear {
            openTask?.cancel()
            batchCacheTask?.cancel()
        }
        .task(id: documentID) {
            if hasLoaded && loadedDocID == documentID && error == nil { return }
            if loadedDocID != documentID {
                loadedDocID = documentID
                hasLoaded = false
                if let cached = KnowledgeOfflineCache.loadDetail(forDocId: documentID) {
                    summary = cached.summary
                    version = cached.version
                    updatedAt = cached.updatedAt
                    attachments = cached.attachments
                } else {
                    summary = initialSummary
                    version = initialVersion
                    updatedAt = initialUpdatedAt
                    attachments = []
                }
                error = nil
                downloadError = nil
            }
            await load(quiet: !attachments.isEmpty)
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
            Color.clear.sheet(item: $shareDoc) { doc in
                ActivityShareSheet(items: [doc.url])
            }
        }
        .background {
            Color.clear.transparentFullScreenCover(item: $gallerySession) { session in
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
        if !quiet || (!hasLoaded && attachments.isEmpty) { loading = true }
        error = nil
        showingOfflineCache = false
        defer { if loadRequestID == reqID { loading = false } }
        do {
            let raw = try await Net.shared.getQuery("SIPAIIS_LIBRARY/knowledge/browse", ["id": documentID])
            try Task.checkCancellation()
            guard loadRequestID == reqID else { return }
            let root = Net.dict(raw)
            guard Net.isOK(raw), let result = root["result"] else {
                throw APIError.message(Net.message(raw, fallback: "读取文档附件失败"))
            }
            var document = Net.dict(result)
            if let encoded = result as? String {
                document = Net.dict(try JSONSerialization.jsonObject(with: Data(encoded.utf8)))
            }
            guard !document.isEmpty else { throw APIError.message("服务未返回文档详情") }
            let parsedSummary = [Net.str(document, "comment"), Net.str(document, "content"), Net.str(document, "summary"), Net.str(document, "remark")]
                .map { PlantReadingValue.clean($0) }
                .first { !$0.isEmpty } ?? initialSummary
            let parsedVersion = [Net.str(document, "version"), Net.str(document, "versionNum")]
                .map { PlantReadingValue.clean($0) }
                .first { !$0.isEmpty } ?? initialVersion
            let parsedUpdated = [Net.str(document, "updt"), Net.str(document, "updateTime"), Net.str(document, "insdt")]
                .map { WorkOrderIssuerInfo.cleanTimestamp($0) }
                .first { !$0.isEmpty }
                .map { String($0.prefix(10)) } ?? initialUpdatedAt

            let parsedFiles: [Attachment] = Net.array(document, key: "_files").enumerated().compactMap { index, row in
                let rawPath = Net.str(row, "filepath")
                let path = rawPath.isEmpty ? Net.str(row, "filePath") : rawPath
                guard !path.isEmpty else { return nil }
                let rawNameCandidate = Net.str(row, "filename").isEmpty ? Net.str(row, "fileName") : Net.str(row, "filename")
                let rawName = rawNameCandidate.trimmingCharacters(in: .whitespacesAndNewlines)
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
                let sizeBytes: Int64 = {
                    for k in ["filesize", "fileSize", "size", "length"] {
                        if let n = Net.optionalInt(row, k), n > 0 { return Int64(n) }
                    }
                    return 0
                }()
                return Attachment(id: index, name: displayName, path: path, sizeBytes: sizeBytes)
            }
            summary = parsedSummary
            version = parsedVersion
            updatedAt = parsedUpdated
            attachments = parsedFiles
            KnowledgeOfflineCache.saveDetail(
                .init(summary: parsedSummary, version: parsedVersion, updatedAt: parsedUpdated, attachments: parsedFiles),
                forDocId: documentID
            )
            hasLoaded = true
        } catch {
            if loadRequestID == reqID && !Task.isCancelled && !(error is CancellationError) {
                if attachments.isEmpty, let cached = KnowledgeOfflineCache.loadDetail(forDocId: documentID) {
                    summary = cached.summary
                    version = cached.version
                    updatedAt = cached.updatedAt
                    attachments = cached.attachments
                }
                showingOfflineCache = !attachments.isEmpty || !summary.isEmpty
                self.error = error.localizedDescription
            }
        }
    }

    private func presentOrShare(url: URL) {
        if QLPreviewController.canPreview(url as NSURL) {
            downloadError = nil
            previewDoc = PreviewDoc(url: url)
        } else {
            downloadError = nil
            shareDoc = PreviewDoc(url: url)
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
            presentOrShare(url: cached)
            return
        }
        guard downloadingPath == nil else { return }
        downloadingPath = file.path
        downloadError = nil
        defer { if downloadingPath == file.path { downloadingPath = nil } }
        do {
            let url = try await AttachmentMediaCache.shared.fetchFile(for: item, priority: URLSessionTask.highPriority)
            if Task.isCancelled { return }
            if isFavorite {
                AttachmentMediaCache.shared.pinKey(item.cacheKey)
            }
            presentOrShare(url: url)
        } catch {
            if !Task.isCancelled && !(error is CancellationError) {
                self.downloadError = error.localizedDescription
            }
        }
    }

    private func cacheAllAttachmentsOffline() async {
        guard !cachingAll, !attachments.isEmpty else { return }
        cachingAll = true
        cachedAllCount = 0
        defer { cachingAll = false }
        var ok = 0
        var fail = 0
        for file in attachments {
            if Task.isCancelled { return }
            let item = remoteItem(for: file)
            do {
                _ = try await AttachmentMediaCache.shared.fetchFile(for: item, priority: URLSessionTask.defaultPriority)
                AttachmentMediaCache.shared.pinKey(item.cacheKey)
                ok += 1
            } catch {
                if Task.isCancelled { return }
                fail += 1
            }
            cachedAllCount = ok + fail
        }
        if !documentID.isEmpty && !isFavorite && ok > 0 {
            let doc = KnowledgeOfflineCache.CachedDoc(
                id: documentID,
                title: title,
                subtitle: summary.isEmpty ? initialSummary : summary,
                status: "1",
                version: version.isEmpty ? initialVersion : version,
                updatedAt: updatedAt.isEmpty ? initialUpdatedAt : updatedAt,
                categoryName: "",
                fileCount: attachments.count
            )
            isFavorite = KnowledgeOfflineCache.toggleFavorite(doc)
        }
        if fail == 0 {
            Haptics.success()
            offlineToast = "全部 \(ok) 份附件已离线缓存并开启防淘汰保护"
        } else if ok > 0 {
            Haptics.warning()
            offlineToast = "已缓存 \(ok)/\(attachments.count) 份附件，\(fail) 份失败"
        } else {
            Haptics.error()
            downloadError = "离线缓存失败，请检查网络连接后重试"
        }
    }
}

/// 叶子行隔离：仅观察当前附件的下载进度与缓存态，避免全局 progressByKey 刷新导致整页 List 重建
private struct KnowledgeDocAttachmentRow: View {
    @ObservedObject private var mediaCache = AttachmentMediaCache.shared
    let item: RemoteAttachmentItem
    let title: String
    let fallbackSizeBytes: Int64
    let iconSymbol: String
    let iconColor: Color
    let isDownloadingThis: Bool
    let isDisabled: Bool
    let onTap: () -> Void

    private func formatSize(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var body: some View {
        let cachedURL = mediaCache.cachedFileURL(for: item)
        let isCached = cachedURL != nil
        let diskBytes: Int64 = {
            guard let cachedURL,
                  let attrs = try? FileManager.default.attributesOfItem(atPath: cachedURL.path),
                  let n = attrs[.size] as? NSNumber else { return 0 }
            return n.int64Value
        }()
        let sizeText = formatSize(diskBytes > 0 ? diskBytes : fallbackSizeBytes)
        let progress = mediaCache.progressByKey[item.cacheKey]

        Button(action: onTap) {
            HStack(spacing: 10) {
                AdaptiveIconBadge(
                    content: .symbol(iconSymbol),
                    accent: iconColor,
                    size: 32,
                    cornerRatio: 0.28
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: 6) {
                        if isCached {
                            Text("已缓存 · 离线可看")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(C.okGreen)
                        }
                        if !sizeText.isEmpty {
                            Text(sizeText)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(C.sub)
                        }
                        if isDownloadingThis, let progress, progress > 0 {
                            Text("\(Int((progress * 100).rounded()))%")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(C.barAccent)
                        }
                    }
                }
                Spacer(minLength: 8)
                if isDownloadingThis {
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
        .disabled(isDisabled)
    }
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

