import PDFKit
import QuickLook
import SwiftUI

struct KnowledgeAttachmentScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    let documentID: String
    let title: String
    @State private var attachments: [Attachment] = []
    @State private var loading = true
    @State private var downloadingPath: String?
    @State private var analyzingPath: String?
    @State private var downloadedCache: [String: URL] = [:]
    @State private var error: String?
    @State private var downloadError: String?
    @State private var loadedDocID = ""
    @State private var preview: URL?
    @State private var aiContext: AICopilotContext? = nil

    private struct Attachment: Identifiable {
        let id: Int
        let name: String
        let path: String
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: title, back: { dismiss() })
            List {
                if loading { ProgressView("正在读取附件") }
                if let error = error {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(error).foregroundColor(.red)
                        Button("重试") { Task { await load() } }
                    }
                }
                if let downloadError = downloadError {
                    HStack(spacing: 8) {
                        Text(downloadError).font(.footnote).foregroundColor(.red)
                        Spacer()
                        Button("关闭") { self.downloadError = nil }
                            .font(.footnote)
                            .foregroundColor(C.sub)
                    }
                }
                if !loading && error == nil && attachments.isEmpty {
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

                        if supportsAIRead(file) {
                            Button {
                                Haptics.selection()
                                Task { await openAIRead(file) }
                            } label: {
                                HStack(spacing: 3) {
                                    if analyzingPath == file.path {
                                        ProgressView().scaleEffect(0.7).tint(.white)
                                    } else {
                                        Image(systemName: "sparkles")
                                            .font(.caption2.weight(.bold))
                                    }
                                    Text("AI精读")
                                        .font(.caption2.weight(.semibold))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(
                                    LinearGradient(colors: [Color(hex: 0x3B82F6), Color(hex: 0x4F46E5)], startPoint: .leading, endPoint: .trailing),
                                    in: Capsule()
                                )
                            }
                            .buttonStyle(.borderless)
                            .disabled(analyzingPath != nil)
                        } else {
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .hideScrollBackground()
            .background(C.bg)
            .softScrollEdges(.vertical)
            .refreshable { await load() }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .task(id: documentID) {
            if !attachments.isEmpty && loadedDocID == documentID { return }
            loadedDocID = documentID
            await load()
        }
        .quickLookPreview($preview)
        .sheet(item: $aiContext) { ctx in
            AICopilotSheet(context: ctx)
        }
    }

    private func supportsAIRead(_ file: Attachment) -> Bool {
        let ext1 = (file.name as NSString).pathExtension.lowercased()
        let ext = ext1.isEmpty ? (file.path as NSString).pathExtension.lowercased() : ext1
        return ["pdf", "txt", "md", "csv"].contains(ext)
    }

    private func openAIRead(_ file: Attachment) async {
        guard analyzingPath == nil else { return }
        analyzingPath = file.path
        downloadError = nil
        defer { if analyzingPath == file.path { analyzingPath = nil } }
        do {
            let url: URL
            if let cached = downloadedCache[file.path], FileManager.default.fileExists(atPath: cached.path) {
                url = cached
            } else {
                url = try await Net.shared.downloadKnowledgeFile(path: file.path, displayName: file.name)
                downloadedCache[file.path] = url
            }
            let extracted = await Task.detached(priority: .userInitiated) {
                Self.extractLocalText(from: url)
            }.value
            guard !extracted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                downloadError = "该文档为纯扫描图片或加密 PDF，无法离线抽字。你可以直接打开截图后用首页 AI 识图问答。"
                return
            }
            let clipped = String(extracted.prefix(11_000))
            aiContext = AICopilotContext(
                unitId: app.unit,
                plantName: app.unitName,
                sceneTitle: "知识库 PDF · AI 精读",
                badgeText: "PDFKit 本地离线抽字",
                structuredData: "文档标题：\(title) / \(file.name)\n离线提取正文（共 \(extracted.count) 字，已截取核心前 \(clipped.count) 字）：\n\(clipped)",
                offlinePreviewText: "已通过 iOS 原生 PDFKit 离线提取 \(extracted.count) 字，可直接让 AI 总结重点、提取参数红线或问答。",
                quickActions: [
                    AIQuickAction(title: "30秒核心重点总结", icon: "text.alignleft", prompt: "请提炼这份手册最核心的 5 条操作要点与工艺控制指标，方便一线员工快速掌握。"),
                    AIQuickAction(title: "提取安全红线与应急步骤", icon: "shield.lefthalf.filled", prompt: "请只提取这份文档里所有安全红线、禁止事项、报警阈值和应急处置步骤。"),
                    AIQuickAction(title: "常见故障速查表", icon: "wrench.and.screwdriver.fill", prompt: "请根据这份文档整理一份「现象 → 原因 → 现场处理」速查清单。")
                ],
                autoRunActionIndex: 0
            )
        } catch {
            downloadError = "AI 精读下载失败：\(error.localizedDescription)"
        }
    }

    nonisolated private static func extractLocalText(from url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" {
            guard let doc = PDFDocument(url: url) else { return "" }
            var chunks: [String] = []
            var totalLen = 0
            for idx in 0..<min(doc.pageCount, 40) {
                guard let page = doc.page(at: idx), let text = page.string else { continue }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    chunks.append("【第\(idx + 1)页】\n\(trimmed)")
                    totalLen += trimmed.count
                    if totalLen >= 12_000 { break }
                }
            }
            return chunks.joined(separator: "\n\n")
        }
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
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

    private func load() async {
        loading = true
        error = nil
        defer { loading = false }
        do {
            let raw = try await Net.shared.getQuery("SIPAIIS_LIBRARY/knowledge/browse", ["id": documentID])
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
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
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

