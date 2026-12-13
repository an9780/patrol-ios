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
    @State private var downloadedCache: [String: URL] = [:]
    @State private var error: String?
    @State private var downloadError: String?
    @State private var loadedDocID = ""
    @State private var preview: URL?

    private struct Attachment: Identifiable {
        let id: Int
        let name: String
        let path: String
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: title, back: { dismiss() })
            List {
                if loading && !hasLoaded && attachments.isEmpty { ProgressView("正在读取附件") }
                if let error = error {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(error).foregroundColor(C.dangerRed)
                        Button("重试") { Task { await load() } }
                            .buttonStyle(.bordered)
                    }
                }
                if let downloadError = downloadError {
                    HStack(spacing: 8) {
                        Text(downloadError).font(.footnote).foregroundColor(C.dangerRed)
                        Spacer()
                        Button("关闭") { self.downloadError = nil }
                            .font(.footnote)
                            .foregroundColor(C.sub)
                    }
                }
                if !loading && hasLoaded && error == nil && attachments.isEmpty {
                    Text("暂无附件").foregroundColor(.secondary)
                }
                ForEach(attachments) { file in
                    HStack(spacing: 8) {
                        Button {
                            Task { await open(file) }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: iconName(for: file.name, fallbackPath: file.path))
                                    .foregroundStyle(C.bar)
                                    .frame(width: 24)
                                Text(file.name)
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.leading)
                                Spacer()
                                if downloadingPath == file.path {
                                    ProgressView()
                                }
                            }
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(downloadingPath != nil && downloadingPath != file.path)

                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .hideScrollBackground()
            .background(C.bg)
            .softScrollEdges(.vertical)
            .refreshable { await load(quiet: hasLoaded) }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .task(id: documentID) {
            if hasLoaded && loadedDocID == documentID && error == nil { return }
            loadedDocID = documentID
            await load()
        }
        .quickLookPreview($preview)
    }

    private func iconName(for filename: String, fallbackPath: String = "") -> String {
        let primaryExt = (filename as NSString).pathExtension.lowercased()
        let ext = primaryExt.isEmpty ? (fallbackPath as NSString).pathExtension.lowercased() : primaryExt
        switch ext {
        case "pdf": return "doc.richtext.fill"
        case "xls", "xlsx", "csv": return "tablecells.fill"
        case "doc", "docx": return "doc.text.fill"
        case "ppt", "pptx": return "rectangle.on.rectangle.angled"
        case "jpg", "jpeg", "png", "heic", "webp": return "photo.fill"
        default: return "doc.fill"
        }
    }

    private func load(quiet: Bool = false) async {
        if !quiet || !hasLoaded { loading = true }
        error = nil
        defer { loading = false }
        do {
            let raw = try await Net.shared.getQuery("SIPAIIS_LIBRARY/knowledge/browse", ["id": documentID])
            try Task.checkCancellation()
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
            if !Task.isCancelled && !(error is CancellationError) { self.error = error.localizedDescription }
        }
    }

    private func open(_ file: Attachment) async {
        if let cached = downloadedCache[file.path], FileManager.default.fileExists(atPath: cached.path) {
            preview = cached
            return
        }
        guard downloadingPath == nil else { return }
        downloadingPath = file.path
        downloadError = nil
        defer { if downloadingPath == file.path { downloadingPath = nil } }
        do {
            let url = try await Net.shared.downloadKnowledgeFile(path: file.path, displayName: file.name)
            guard QLPreviewController.canPreview(url as NSURL) else {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                throw APIError.message("此附件格式无法在 iPhone 预览")
            }
            downloadedCache[file.path] = url
            preview = url
        } catch {
            self.downloadError = error.localizedDescription
        }
    }
}

