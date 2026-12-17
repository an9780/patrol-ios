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
    @State private var loadedFromCache = false
    @State private var showingOfflineCache = false
    @State private var downloadingPath: String?
    @State private var cachingAll = false
    @State private var cachedAllCount = 0
    @State private var isFavorite = false
    @State private var offlineToast: String?
    @State private var toastTask: Task<Void, Never>?
    @State private var error: String?
    @State private var downloadError: String?
    @State private var loadedDocID = ""
    @State private var loadRequestID = UUID()
    @State private var openTask: Task<Void, Never>?
    @State private var batchCacheTask: Task<Void, Never>?
    @State private var previewDoc: PreviewDoc?
    @State private var shareDoc: PreviewDoc?
    @State private var gallerySession: AttachmentGallerySession?
    @State private var cachedSummaryBlocks: [RichHTMLBlock] = []
    @State private var lastParsedSummary: String = ""

    private typealias Attachment = KnowledgeOfflineCache.CachedAttachment

    private struct PreviewDoc: Identifiable {
        let id = UUID()
        let url: URL
        var pinnedCacheKey: String? = nil
        var cleanupOnDismiss: Bool = false
    }

    private func refreshSummaryBlocksIfNeeded() {
        let effective = summary.isEmpty ? initialSummary : summary
        guard effective != lastParsedSummary || (cachedSummaryBlocks.isEmpty && !effective.isEmpty) else { return }
        lastParsedSummary = effective
        cachedSummaryBlocks = RichHTMLFormatter.parseBlocks(effective)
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
        let summaryBlocks = cachedSummaryBlocks
        let hasSummaryContent = !summaryBlocks.isEmpty || !effectiveSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
                        if !attachments.isEmpty && KnowledgeOfflineCache.loadDetail(forDocId: documentID) == nil {
                            KnowledgeOfflineCache.saveDetail(
                                .init(summary: effectiveSummary, version: effectiveVersion, updatedAt: effectiveUpdated, attachments: attachments),
                                forDocId: documentID
                            )
                        }
                        isFavorite = KnowledgeOfflineCache.toggleFavorite(doc)
                        showOfflineToast(isFavorite ? "已收藏此操作规程并开启防淘汰保护" : "已取消离线收藏")
                    } label: {
                        Image(systemName: isFavorite ? "star.fill" : "star")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(isFavorite ? Color(hex: 0xFBBF24) : .white)
                            .frame(width: 36, height: 36)
                            .liquidGlassVividHeader(in: Circle(), interactive: true, fillOpacity: 0.16)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                    .accessibilityLabel(isFavorite ? "取消离线收藏" : "离线收藏此规程")
                ) : nil,
                back: { dismiss() }
            )
            if let downloadError = downloadError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundColor(C.dangerRed)
                    Text(downloadError)
                        .font(.footnote)
                        .foregroundColor(C.dangerRed)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("关闭") { self.downloadError = nil }
                        .font(.footnote.weight(.medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundColor(C.sub)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 2)
                .background(C.dangerRed.opacity(0.09))
            }
            Group {
                if loading && !hasLoaded && attachments.isEmpty {
                    ProgressView("正在读取文档详情…")
                        .font(.footnote)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error, attachments.isEmpty && !hasSummaryContent {
                    EmptyHint(
                        text: error,
                        systemImage: "exclamationmark.triangle",
                        isError: true,
                        actionTitle: "重试",
                        action: { Task { await load() } }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !loading && !hasLoaded && attachments.isEmpty && !hasSummaryContent {
                    EmptyHint(
                        text: "未能完成文档加载",
                        systemImage: "doc.text.magnifyingglass",
                        actionTitle: "重新加载",
                        action: { Task { await load() } }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !loading && hasLoaded && error == nil && attachments.isEmpty && !hasSummaryContent {
                    EmptyHint(text: "暂无附件", systemImage: "paperclip")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    PullRefreshScrollView(softEdges: .vertical, refresh: {
                        let task = Task { await load(quiet: hasLoaded) }
                        await task.value
                    }) {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            if let error {
                                HStack(spacing: 8) {
                                    Text(showingOfflineCache ? "离线模式：已缓存附件可直接打开" : error)
                                        .font(.footnote)
                                        .foregroundColor(showingOfflineCache ? C.warnOrange : C.dangerRed)
                                    Spacer()
                                    Button("重试") { Task { await load(quiet: true) } }
                                        .font(.footnote.weight(.medium))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundColor(C.barAccent)
                                        .frame(minWidth: 44, minHeight: 44)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                            }
                            if !effectiveVersion.isEmpty || !effectiveUpdated.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("文档信息")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(C.sub)
                                        .padding(.horizontal, 4)
                                    VStack(spacing: 0) {
                                        if !effectiveVersion.isEmpty {
                                            workOrderValue("版本号", effectiveVersion.lowercased().hasPrefix("v") ? effectiveVersion : "v\(effectiveVersion)")
                                                .padding(.horizontal, 14)
                                                .padding(.vertical, 11)
                                        }
                                        if !effectiveVersion.isEmpty && !effectiveUpdated.isEmpty {
                                            Divider().padding(.leading, 14)
                                        }
                                        if !effectiveUpdated.isEmpty {
                                            workOrderValue("更新日期", effectiveUpdated)
                                                .padding(.horizontal, 14)
                                                .padding(.vertical, 11)
                                        }
                                    }
                                    .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                                }
                            }
                            if !summaryBlocks.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text("文档正文")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(C.sub)
                                        Spacer()
                                        Button {
                                            Haptics.selection()
                                            UIPasteboard.general.string = RichHTMLFormatter.plainDocumentText(effectiveSummary)
                                            showOfflineToast("已复制文档正文")
                                        } label: {
                                            Label("复制正文", systemImage: "doc.on.doc")
                                                .font(.caption.weight(.medium))
                                                .lineLimit(1)
                                                .fixedSize(horizontal: true, vertical: false)
                                                .foregroundColor(C.barAccent)
                                                .frame(minHeight: 32)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .padding(.horizontal, 4)
                                    VStack(alignment: .leading, spacing: 8) {
                                        ForEach(summaryBlocks) { block in
                                            RichHTMLBlockRow(block: block)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 12)
                                    .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                                }
                            }
                            if !imageItems.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("图片附件（\(imageItems.count)）")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(C.sub)
                                        .padding(.horizontal, 4)
                                    AttachmentThumbnailGrid(
                                        items: imageItems,
                                        onTap: { tapped in
                                            AttachmentMediaCache.shared.prewarmFullImage(for: tapped)
                                            let fallbackIdx = imageItems.firstIndex(where: { $0.id == tapped.id }) ?? 0
                                            gallerySession = AttachmentGallerySession.make(items: imageItems, tapped: tapped)
                                                ?? AttachmentGallerySession(items: imageItems, initialIndex: fallbackIdx)
                                        }
                                    )
                                    .padding(12)
                                    .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                                }
                            }
                            if !attachments.isEmpty {
                                Button {
                                    guard !cachingAll else { return }
                                    batchCacheTask?.cancel()
                                    batchCacheTask = Task { await cacheAllAttachmentsOffline() }
                                } label: {
                                    HStack(spacing: 10) {
                                        Group {
                                            if cachingAll {
                                                ProgressView()
                                                    .scaleEffect(0.85)
                                            } else {
                                                AdaptiveIconBadge(
                                                    content: .symbol("tray.and.arrow.down"),
                                                    accent: C.barAccent,
                                                    size: 32,
                                                    cornerRatio: 0.28
                                                )
                                            }
                                        }
                                        .frame(width: 32, height: 32)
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
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 12)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                                .disabled(cachingAll)
                                .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                            }
                            if !docAttachments.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(imageItems.isEmpty ? "文档附件" : "文档附件（\(docAttachments.count)）")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(C.sub)
                                        .padding(.horizontal, 4)
                                    VStack(spacing: 0) {
                                        ForEach(Array(docAttachments.enumerated()), id: \.element.id) { idx, file in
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
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 10)
                                            if idx + 1 < docAttachments.count {
                                                Divider().padding(.leading, 56)
                                            }
                                        }
                                    }
                                    .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                                }
                            } else if attachments.isEmpty && !loading {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("附件")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(C.sub)
                                        .padding(.horizontal, 4)
                                    Text("该文档暂无附件")
                                        .font(.subheadline)
                                        .foregroundStyle(C.sub)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(14)
                                        .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                                }
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 10)
                        .padding(.bottom, 22)
                    }
                    .background(C.bg)
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .bottom) {
            if let offlineToast {
                Button {
                    toastTask?.cancel()
                    withAnimation(.easeOut(duration: 0.18)) { self.offlineToast = nil }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(hex: 0x34D399))
                        Text(offlineToast)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.leading)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .liquidGlassMedia(
                        in: Capsule(),
                        tint: Color.black.opacity(0.54),
                        interactive: false,
                        fallbackFill: Color.black.opacity(0.80)
                    )
                    .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .hideSystemNavBar()
        .onAppear {
            isFavorite = KnowledgeOfflineCache.isFavorite(docId: documentID)
            if attachments.isEmpty, let cached = KnowledgeOfflineCache.loadDetail(forDocId: documentID) {
                summary = cached.summary
                version = cached.version
                updatedAt = cached.updatedAt
                attachments = cached.attachments
                loadedFromCache = true
            }
            refreshSummaryBlocksIfNeeded()
        }
        .onChange(of: summary) { _ in
            refreshSummaryBlocksIfNeeded()
        }
        .onDisappear {
            openTask?.cancel()
            openTask = nil
            batchCacheTask?.cancel()
            batchCacheTask = nil
            toastTask?.cancel()
            toastTask = nil
        }
        .task(id: documentID) {
            if hasLoaded && loadedDocID == documentID && error == nil { return }
            if loadedDocID != documentID {
                loadedDocID = documentID
                hasLoaded = false
                if attachments.isEmpty {
                    if let cached = KnowledgeOfflineCache.loadDetail(forDocId: documentID) {
                        summary = cached.summary
                        version = cached.version
                        updatedAt = cached.updatedAt
                        attachments = cached.attachments
                        loadedFromCache = true
                    } else {
                        summary = initialSummary
                        version = initialVersion
                        updatedAt = initialUpdatedAt
                        attachments = []
                        loadedFromCache = false
                    }
                }
                refreshSummaryBlocksIfNeeded()
                error = nil
                downloadError = nil
            }
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--ui-visual-audit"),
               (loadedFromCache || !cachedSummaryBlocks.isEmpty) {
                hasLoaded = true
                loading = false
                return
            }
            #endif
            await load(quiet: !attachments.isEmpty)
        }
        .background {
            Color.clear.sheet(item: $previewDoc) { doc in
                DarkAdaptedQuickLookSheet(url: doc.url)
                    .ignoresSafeArea()
                    .onDisappear {
                        if let key = doc.pinnedCacheKey {
                            AttachmentMediaCache.shared.unpinKey(key)
                        }
                    }
            }
        }
        .background {
            Color.clear.sheet(item: $shareDoc) { doc in
                ActivityShareSheet(items: [doc.url])
                    .onDisappear {
                        if doc.cleanupOnDismiss {
                            try? FileManager.default.removeItem(at: doc.url)
                        }
                    }
            }
        }
        .background {
            Color.clear.transparentFullScreenCover(item: $gallerySession) { session in
                AttachmentGalleryViewer(items: session.items, initialIndex: session.initialIndex)
            }
        }
    }

    private func showOfflineToast(_ text: String) {
        toastTask?.cancel()
        withAnimation(.easeOut(duration: 0.18)) {
            offlineToast = text
        }
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.2)) {
                offlineToast = nil
            }
        }
    }

    private func iconSpec(for filename: String, fallbackPath: String = "") -> (symbol: String, color: Color) {
        let primaryExt = (filename as NSString).pathExtension.lowercased()
        let ext = primaryExt.isEmpty ? (fallbackPath as NSString).pathExtension.lowercased() : primaryExt
        switch ext {
        case "pdf": return ("doc.richtext.fill", C.dangerRed)
        case "xls", "xlsx", "csv": return ("tablecells.fill", PlantReadingIcon.PaletteToken.emerald.color)
        case "doc", "docx": return ("doc.text.fill", PlantReadingIcon.PaletteToken.ocean.color)
        case "ppt", "pptx": return ("play.rectangle.fill", PlantReadingIcon.PaletteToken.amber.color)
        case "jpg", "jpeg", "png", "heic", "webp": return ("photo.fill", PlantReadingIcon.PaletteToken.violet.color)
        default: return ("doc.fill", PlantReadingIcon.PaletteToken.slate.color)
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
            let prefetchedImgs = parsedFiles
                .filter { RemoteAttachmentItem.isImageFile(filename: $0.name, path: $0.path) }
                .map { remoteItem(for: $0) }
            if !prefetchedImgs.isEmpty {
                AttachmentMediaCache.shared.prefetchImages(prefetchedImgs, limit: 6)
            }
            KnowledgeOfflineCache.saveDetail(
                .init(summary: parsedSummary, version: parsedVersion, updatedAt: parsedUpdated, attachments: parsedFiles),
                forDocId: documentID
            )
            loadedFromCache = false
            hasLoaded = true
        } catch {
            if loadRequestID == reqID && !Task.isCancelled && !(error is CancellationError) {
                if attachments.isEmpty, let cached = KnowledgeOfflineCache.loadDetail(forDocId: documentID) {
                    summary = cached.summary
                    version = cached.version
                    updatedAt = cached.updatedAt
                    attachments = cached.attachments
                    loadedFromCache = true
                }
                showingOfflineCache = loadedFromCache && (!attachments.isEmpty || !summary.isEmpty)
                self.error = error.localizedDescription
            }
        }
    }

    private func presentOrShare(url: URL, item: RemoteAttachmentItem) async {
        if QLPreviewController.canPreview(url as NSURL) {
            AttachmentMediaCache.shared.pinKey(item.cacheKey)
            downloadError = nil
            previewDoc = PreviewDoc(url: url, pinnedCacheKey: item.cacheKey)
        } else {
            downloadError = nil
            if let staged = try? await AttachmentMediaCache.shared.stageTemporaryShareCopy(for: item) {
                shareDoc = PreviewDoc(url: staged, cleanupOnDismiss: true)
            } else {
                shareDoc = PreviewDoc(url: url)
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
            await presentOrShare(url: cached, item: item)
            return
        }
        guard downloadingPath == nil else { return }
        downloadingPath = file.path
        downloadError = nil
        defer { if downloadingPath == file.path { downloadingPath = nil } }
        do {
            let url = try await AttachmentMediaCache.shared.fetchFile(for: item, priority: URLSessionTask.highPriority)
            if Task.isCancelled { return }
            guard gallerySession == nil && previewDoc == nil && shareDoc == nil else { return }
            await presentOrShare(url: url, item: item)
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
        let items = attachments.map { remoteItem(for: $0) }
        let cache = AttachmentMediaCache.shared
        var ok = 0
        var fail = 0
        var nextIndex = 0
        let concurrency = min(4, items.count)
        await withTaskGroup(of: (String, Bool).self) { group in
            func enqueueNext() {
                guard nextIndex < items.count else { return }
                let item = items[nextIndex]
                nextIndex += 1
                group.addTask {
                    if Task.isCancelled { return (item.cacheKey, false) }
                    do {
                        _ = try await cache.fetchFile(for: item, priority: URLSessionTask.defaultPriority)
                        return (item.cacheKey, true)
                    } catch {
                        return (item.cacheKey, false)
                    }
                }
            }
            for _ in 0..<concurrency { enqueueNext() }
            for await (_, success) in group {
                if Task.isCancelled { break }
                if success {
                    ok += 1
                } else {
                    fail += 1
                }
                cachedAllCount = ok + fail
                enqueueNext()
            }
        }
        if Task.isCancelled { return }
        if !documentID.isEmpty && !isFavorite && ok > 0 {
            let effSummary = summary.isEmpty ? initialSummary : summary
            let effVersion = version.isEmpty ? initialVersion : version
            let effUpdated = updatedAt.isEmpty ? initialUpdatedAt : updatedAt
            if KnowledgeOfflineCache.loadDetail(forDocId: documentID) == nil {
                KnowledgeOfflineCache.saveDetail(
                    .init(summary: effSummary, version: effVersion, updatedAt: effUpdated, attachments: attachments),
                    forDocId: documentID
                )
            }
            let doc = KnowledgeOfflineCache.CachedDoc(
                id: documentID,
                title: title,
                subtitle: effSummary,
                status: "1",
                version: effVersion,
                updatedAt: effUpdated,
                categoryName: "",
                fileCount: attachments.count
            )
            isFavorite = KnowledgeOfflineCache.toggleFavorite(doc)
        }
        if fail == 0 {
            Haptics.success()
            showOfflineToast("全部 \(ok) 份附件已离线缓存并开启防淘汰保护")
        } else if ok > 0 {
            Haptics.warning()
            showOfflineToast("已缓存 \(ok)/\(attachments.count) 份附件，\(fail) 份失败")
        } else {
            Haptics.error()
            downloadError = "离线缓存失败，请检查网络连接后重试"
        }
    }
}

/// 叶子行隔离：按单文件 key 精准订阅进度流 + 缓存文件字节数，彻底消除全局刷新与主线程重复 stat()
private struct KnowledgeDocAttachmentRow: View {
    let item: RemoteAttachmentItem
    let title: String
    let fallbackSizeBytes: Int64
    let iconSymbol: String
    let iconColor: Color
    let isDownloadingThis: Bool
    let isDisabled: Bool
    let onTap: () -> Void

    @State private var cachedDiskBytes: Int64?
    @State private var progress: Double?

    private func formatSize(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func refreshCacheState() {
        cachedDiskBytes = AttachmentMediaCache.shared.cachedFileByteSize(for: item)
        progress = AttachmentMediaCache.shared.progressByKey[item.cacheKey]
    }

    var body: some View {
        let isCached = (cachedDiskBytes ?? 0) > 0
        let sizeText = formatSize((cachedDiskBytes ?? 0) > 0 ? (cachedDiskBytes ?? 0) : fallbackSizeBytes)
        let isActiveDownload = isDownloadingThis || progress != nil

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
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        if !sizeText.isEmpty {
                            Text(sizeText)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(C.sub)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        if isActiveDownload, let progress, progress > 0 {
                            Text("\(Int((progress * 100).rounded()))%")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(C.barAccent)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }
                Spacer(minLength: 8)
                Group {
                    if isActiveDownload {
                        ProgressView()
                            .scaleEffect(0.85)
                    } else {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(width: 22, alignment: .trailing)
            }
            .padding(.vertical, 3)
            .opacity(isDisabled ? 0.45 : 1.0)
            .contentShape(Rectangle())
        }
        .disabled(isDisabled)
        .onAppear { refreshCacheState() }
        .onReceive(AttachmentMediaCache.shared.progressDidChange) { update in
            guard update.key == item.cacheKey else { return }
            progress = update.ratio
            if update.ratio == nil {
                cachedDiskBytes = AttachmentMediaCache.shared.cachedFileByteSize(for: item)
            }
        }
    }
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

