import AVFoundation
import Foundation
import Security
import Speech
import SwiftUI
import UIKit

// MARK: - AI 服务商预设（统一 OpenAI 兼容协议）

enum AIProviderPreset: String, CaseIterable, Identifiable, Codable {
    case qwen
    case zhipu
    case gemini
    case deepseek
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .qwen:     return "通义千问 · 阿里云百炼"
        case .zhipu:    return "智谱清言 · GLM"
        case .gemini:   return "Google Gemini"
        case .deepseek: return "DeepSeek"
        case .custom:   return "自定义 / 私有化部署"
        }
    }

    var shortTitle: String {
        switch self {
        case .qwen:     return "通义千问"
        case .zhipu:    return "智谱GLM"
        case .gemini:   return "Gemini"
        case .deepseek: return "DeepSeek"
        case .custom:   return "自定义"
        }
    }

    var badgeText: String {
        switch self {
        case .qwen:     return "国内4G直连 · 看图强"
        case .zhipu:    return "免费视觉 · 免梯"
        case .gemini:   return "多模态旗舰 · 可配中转"
        case .deepseek: return "高性价比推理"
        case .custom:   return "OpenAI 兼容接口"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .qwen:     return "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case .zhipu:    return "https://open.bigmodel.cn/api/paas/v4"
        case .gemini:   return "https://generativelanguage.googleapis.com/v1beta/openai"
        case .deepseek: return "https://api.deepseek.com/v1"
        case .custom:   return ""
        }
    }

    var defaultModel: String {
        switch self {
        case .qwen:     return "qwen-vl-plus"
        case .zhipu:    return "glm-4v-flash"
        case .gemini:   return "gemini-2.5-flash"
        case .deepseek: return "deepseek-chat"
        case .custom:   return "gpt-4o-mini"
        }
    }

    var recommendedModels: [String] {
        switch self {
        case .qwen:     return ["qwen-vl-plus", "qwen-vl-max", "qwen-plus", "qwen-max"]
        case .zhipu:    return ["glm-4v-flash", "glm-4v-plus", "glm-4-flash"]
        case .gemini:   return ["gemini-2.5-flash", "gemini-2.5-pro"]
        case .deepseek: return ["deepseek-chat", "deepseek-reasoner"]
        case .custom:   return []
        }
    }

    var supportsVisionDefault: Bool {
        switch self {
        case .qwen, .zhipu, .gemini, .custom: return true
        case .deepseek: return false
        }
    }

    var keyHintURL: String {
        switch self {
        case .qwen:     return "阿里云百炼控制台（bailian.console.aliyun.com）→ API-KEY 管理"
        case .zhipu:    return "智谱开放平台（open.bigmodel.cn）→ API 密钥"
        case .gemini:   return "Google AI Studio（aistudio.google.com/apikey），国内网络可填写中转地址"
        case .deepseek: return "DeepSeek 开放平台（platform.deepseek.com）→ API keys"
        case .custom:   return "填写任意支持 /chat/completions 的网关地址与密钥"
        }
    }

    static func modelSupportsVision(_ model: String, preset: AIProviderPreset) -> Bool {
        let m = model.lowercased()
        if m.contains("vl") || m.contains("vision") || m.contains("4v") || m.contains("gemini")
            || m.contains("gpt-4o") || m.contains("claude-3") || m.contains("claude-sonnet")
            || m.contains("qwen2.5-vl") || m.contains("qvq") {
            return true
        }
        if m.contains("deepseek-chat") || m.contains("deepseek-reasoner") {
            return false
        }
        return preset.supportsVisionDefault
    }
}

enum AIVoiceDialect: String, CaseIterable, Identifiable, Codable {
    case mandarin = "zh-CN"
    case cantonese = "zh-HK"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .mandarin:  return "普通话"
        case .cantonese: return "粤语"
        }
    }
}

// MARK: - Keychain 加密密钥库（兼容重签无 Keychain 权限的回退持久化）

enum AIKeyVault {
    private static let service = "com.patrol.checkin.ai.key"
    private static let fallbackPrefix = "com.patrol.checkin.ai.kf."

    private static func query(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    private static func obfuscate(_ plain: String) -> String {
        let bytes = Array(plain.utf8)
        let mask: [UInt8] = [0x5A, 0x3C, 0x71, 0x29, 0x6E, 0x4B, 0x1D, 0x83]
        let out = bytes.enumerated().map { $0.element ^ mask[$0.offset % mask.count] }
        return Data(out).base64EncodedString()
    }

    private static func deobfuscate(_ encoded: String) -> String? {
        guard let data = Data(base64Encoded: encoded) else { return nil }
        let mask: [UInt8] = [0x5A, 0x3C, 0x71, 0x29, 0x6E, 0x4B, 0x1D, 0x83]
        let out = data.enumerated().map { $0.element ^ mask[$0.offset % mask.count] }
        return String(bytes: out, encoding: .utf8)
    }

    static func load(for provider: AIProviderPreset) -> String {
        let account = provider.rawValue
        var req = query(account: account)
        req[kSecReturnData as String] = true
        req[kSecMatchLimit as String] = kSecMatchLimitOne
        var ref: CFTypeRef?
        if SecItemCopyMatching(req as CFDictionary, &ref) == errSecSuccess,
           let data = ref as? Data,
           let key = String(data: data, encoding: .utf8),
           !key.isEmpty {
            return key
        }
        if let raw = UserDefaults.standard.string(forKey: fallbackPrefix + account),
           let decoded = deobfuscate(raw),
           !decoded.isEmpty {
            return decoded
        }
        return ""
    }

    @discardableResult
    static func save(_ key: String, for provider: AIProviderPreset) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = provider.rawValue
        guard !trimmed.isEmpty else {
            clear(for: provider)
            return true
        }
        let data = Data(trimmed.utf8)
        let base = query(account: account)
        let status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        var ok = (status == errSecSuccess)
        if status == errSecItemNotFound {
            var item = base
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ok = (SecItemAdd(item as CFDictionary, nil) == errSecSuccess)
        }
        if ok {
            UserDefaults.standard.removeObject(forKey: fallbackPrefix + account)
            return true
        }
        UserDefaults.standard.set(obfuscate(trimmed), forKey: fallbackPrefix + account)
        return true
    }

    static func clear(for provider: AIProviderPreset) {
        SecItemDelete(query(account: provider.rawValue) as CFDictionary)
        UserDefaults.standard.removeObject(forKey: fallbackPrefix + provider.rawValue)
    }
}

// MARK: - 全局 AI 配置状态

@MainActor
final class AIConfigStore: ObservableObject {
    static let shared = AIConfigStore()

    private enum Keys {
        static let provider = "com.patrol.checkin.ai.provider"
        static let baseURLPrefix = "com.patrol.checkin.ai.baseURL."
        static let modelPrefix = "com.patrol.checkin.ai.model."
        static let dialect = "com.patrol.checkin.ai.dialect"
    }

    @Published var provider: AIProviderPreset {
        didSet {
            UserDefaults.standard.set(provider.rawValue, forKey: Keys.provider)
            syncCurrentProviderFields()
        }
    }
    @Published var apiKey: String = ""
    @Published var baseURL: String = ""
    @Published var model: String = ""
    @Published var dialect: AIVoiceDialect {
        didSet { UserDefaults.standard.set(dialect.rawValue, forKey: Keys.dialect) }
    }

    var effectiveBaseURL: String {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = trimmed.isEmpty ? provider.defaultBaseURL : trimmed
        return raw.hasSuffix("/") ? String(raw.dropLast()) : raw
    }

    var effectiveModel: String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? provider.defaultModel : trimmed
    }

    var isConfigured: Bool {
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !effectiveBaseURL.isEmpty
    }

    var supportsVision: Bool {
        AIProviderPreset.modelSupportsVision(effectiveModel, preset: provider)
    }

    var statusSummary: String {
        isConfigured ? "\(provider.shortTitle) · 已就绪" : "未配置密钥"
    }

    private init() {
        let savedProvider = UserDefaults.standard.string(forKey: Keys.provider)
            .flatMap(AIProviderPreset.init(rawValue:)) ?? .qwen
        let savedDialect = UserDefaults.standard.string(forKey: Keys.dialect)
            .flatMap(AIVoiceDialect.init(rawValue:)) ?? .mandarin
        self.provider = savedProvider
        self.dialect = savedDialect
        syncCurrentProviderFields()
    }

    private func syncCurrentProviderFields() {
        let p = provider
        apiKey = AIKeyVault.load(for: p)
        let savedURL = UserDefaults.standard.string(forKey: Keys.baseURLPrefix + p.rawValue) ?? ""
        baseURL = savedURL.isEmpty ? p.defaultBaseURL : savedURL
        let savedModel = UserDefaults.standard.string(forKey: Keys.modelPrefix + p.rawValue) ?? ""
        model = savedModel.isEmpty ? p.defaultModel : savedModel
    }

    func saveCurrent() {
        let p = provider
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        apiKey = cleanKey
        baseURL = cleanURL.isEmpty ? p.defaultBaseURL : cleanURL
        model = cleanModel.isEmpty ? p.defaultModel : cleanModel
        AIKeyVault.save(cleanKey, for: p)
        UserDefaults.standard.set(baseURL, forKey: Keys.baseURLPrefix + p.rawValue)
        UserDefaults.standard.set(model, forKey: Keys.modelPrefix + p.rawValue)
        objectWillChange.send()
    }

    func resetBaseURLToDefault() {
        baseURL = provider.defaultBaseURL
        UserDefaults.standard.removeObject(forKey: Keys.baseURLPrefix + provider.rawValue)
    }

    func clearKey() {
        apiKey = ""
        AIKeyVault.clear(for: provider)
        objectWillChange.send()
    }

    func testConnection() async -> Result<Int, Error> {
        saveCurrent()
        let start = Date()
        do {
            let reply = try await AIClient.completeOnce(
                systemPrompt: "你是水务系统连通性测试助手。",
                userText: "请只回复：OK",
                images: [],
                maxTokens: 16
            )
            let ms = max(1, Int(Date().timeIntervalSince(start) * 1000))
            if reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .failure(APIError.message("接口已返回，但未解析到文本内容，请检查模型名称是否正确。"))
            }
            return .success(ms)
        } catch {
            return .failure(error)
        }
    }
}

// MARK: - 智能图片压缩（<= 1024px，省 4G 流量且视觉清晰）

enum AIVisionImage {
    nonisolated static func prepareBase64JPEG(_ image: UIImage, maxEdge: CGFloat = 1024, targetBytes: Int = 140_000) -> String? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let longest = max(size.width, size.height)
        let scale = longest > maxEdge ? (maxEdge / longest) : 1.0
        let targetSize = CGSize(width: max(1, floor(size.width * scale)), height: max(1, floor(size.height * scale)))

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }

        var quality: CGFloat = 0.72
        guard var data = rendered.jpegData(compressionQuality: quality) else { return nil }
        while data.count > targetBytes && quality > 0.34 {
            quality -= 0.12
            if let smaller = rendered.jpegData(compressionQuality: quality) {
                data = smaller
            } else {
                break
            }
        }
        return "data:image/jpeg;base64," + data.base64EncodedString()
    }
}

// MARK: - OpenAI 兼容多模态流式客户端

enum AIClient {
    static let safetyDisclaimer = "安全复核提示：以上 AI 建议基于水务工艺经验与实时数据辅助分析，涉及药剂投加调整、设备倒闸或有限空间下井操作前，请务必对照现场安全规程二次复核。"

    static let baseSystemPrompt = """
你是「运营管理」水务 App 内置的资深污水处理厂「AI 随身厂长 & 机电工艺总工」。
请严格遵守以下输出规范：
1. 语言：简洁、专业、接地气的一线中文（可直接照着做或直接复制到微信群汇报），杜绝空话套话。
2. 标准参考：熟悉《城镇污水处理厂污染物排放标准》(GB 18918-2002) 一级A（COD≤50、氨氮≤5、总磷≤0.5、总氮≤15、pH 6~9、SS≤10）与一级B标准，以及 AAO/氧化沟/MBR/纤维转盘/加药/鼓风曝气/污泥脱水/管网巡检/有限空间安全作业规程。
3. 结构清晰：优先用简短分点（【结论】【根因判断】【立即可执行措施】【复核注意】），数据务必精确引用用户给出的实测数值，绝不编造不存在的数值。
4. 安全底线：涉及有限空间下井（O2 19.5%~23.5%、H2S <10ppm、CO <24ppm、LEL <10%）、高压电柜或危化品投加，必须给出明确安全红线警示。
"""

    struct Message: Identifiable, Equatable {
        let id: UUID
        let role: String // "user" | "assistant"
        var text: String
        var imageCount: Int
        var timestamp: Date

        init(id: UUID = UUID(), role: String, text: String, imageCount: Int = 0, timestamp: Date = Date()) {
            self.id = id
            self.role = role
            self.text = text
            self.imageCount = imageCount
            self.timestamp = timestamp
        }
    }

    @MainActor
    private static func makeRequest(
        systemPrompt: String,
        history: [Message],
        userText: String,
        imageDataURIs: [String],
        stream: Bool,
        maxTokens: Int
    ) throws -> URLRequest {
        let cfg = AIConfigStore.shared
        let key = cfg.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw APIError.message("尚未配置 AI 模型 API Key，请点击右上角「模型设置」完成填写。")
        }
        let endpoint = cfg.effectiveBaseURL.hasSuffix("/chat/completions")
            ? cfg.effectiveBaseURL
            : (cfg.effectiveBaseURL + "/chat/completions")
        guard let url = URL(string: endpoint) else {
            throw APIError.message("AI 接口地址格式无效：\(endpoint)")
        }

        var apiMessages: [[String: Any]] = [
            ["role": "system", "content": systemPrompt]
        ]
        for msg in history.suffix(8) {
            apiMessages.append(["role": msg.role, "content": msg.text])
        }

        if !imageDataURIs.isEmpty && cfg.supportsVision {
            var parts: [[String: Any]] = [["type": "text", "text": userText]]
            for uri in imageDataURIs.prefix(3) {
                parts.append([
                    "type": "image_url",
                    "image_url": ["url": uri]
                ])
            }
            apiMessages.append(["role": "user", "content": parts])
        } else {
            let note = (!imageDataURIs.isEmpty && !cfg.supportsVision)
                ? "\n（注：当前所选纯文本模型 \(cfg.effectiveModel) 不支持看图，请基于文字信息给出分析，并在末尾提醒用户可切换 qwen-vl-plus / glm-4v-flash / gemini-2.5-flash 开启识图。）"
                : ""
            apiMessages.append(["role": "user", "content": userText + note])
        }

        let payload: [String: Any] = [
            "model": cfg.effectiveModel,
            "messages": apiMessages,
            "stream": stream,
            "temperature": 0.35,
            "max_tokens": maxTokens
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return request
    }

    static func completeOnce(
        systemPrompt: String = baseSystemPrompt,
        userText: String,
        images: [UIImage] = [],
        maxTokens: Int = 1024
    ) async throws -> String {
        let uris: [String]
        if images.isEmpty {
            uris = []
        } else {
            uris = await Task.detached(priority: .userInitiated) {
                images.compactMap { AIVisionImage.prepareBase64JPEG($0) }
            }.value
        }
        let req = try await MainActor.run {
            try makeRequest(systemPrompt: systemPrompt, history: [], userText: userText,
                            imageDataURIs: uris, stream: false, maxTokens: maxTokens)
        }
        let (data, response) = try await performData(req)
        try validateHTTP(response: response, body: data)
        return extractNonStreamText(from: data)
    }

    static func streamChat(
        systemPrompt: String = baseSystemPrompt,
        history: [Message] = [],
        userText: String,
        images: [UIImage] = [],
        maxTokens: Int = 1800,
        onDelta: @escaping @MainActor (String) -> Void
    ) async throws -> String {
        let uris: [String]
        if images.isEmpty {
            uris = []
        } else {
            uris = await Task.detached(priority: .userInitiated) {
                images.compactMap { AIVisionImage.prepareBase64JPEG($0) }
            }.value
        }
        let req = try await MainActor.run {
            try makeRequest(systemPrompt: systemPrompt, history: history, userText: userText,
                            imageDataURIs: uris, stream: true, maxTokens: maxTokens)
        }

        let session = URLSession.shared
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: req)
        } catch {
            throw friendlyAIError(error)
        }

        guard let http = response as? HTTPURLResponse else {
            throw APIError.message("AI 服务未返回有效 HTTP 响应")
        }
        if !(200...299).contains(http.statusCode) {
            var errData = Data()
            for try await b in bytes {
                errData.append(b)
                if errData.count > 8192 { break }
            }
            throw makeHTTPError(statusCode: http.statusCode, body: errData)
        }

        let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        if contentType.contains("application/json") && !contentType.contains("event-stream") {
            var fullData = Data()
            for try await b in bytes { fullData.append(b) }
            let text = extractNonStreamText(from: fullData)
            if !text.isEmpty {
                await onDelta(text)
            }
            return text
        }

        var accumulated = ""
        var rawLinesFallback = ""
        for try await line in bytes.lines {
            try Task.checkCancellation()
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if trimmed.hasPrefix("data:") {
                let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" { break }
                if let chunk = extractStreamDelta(from: payload), !chunk.isEmpty {
                    accumulated += chunk
                    await onDelta(chunk)
                }
            } else {
                rawLinesFallback += trimmed
            }
        }

        if accumulated.isEmpty, !rawLinesFallback.isEmpty, let data = rawLinesFallback.data(using: .utf8) {
            let text = extractNonStreamText(from: data)
            if !text.isEmpty {
                accumulated = text
                await onDelta(text)
            }
        }
        return accumulated
    }

    private static func performData(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await URLSession.shared.data(for: request)
        } catch {
            throw friendlyAIError(error)
        }
    }

    private static func validateHTTP(response: URLResponse, body: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw APIError.message("AI 服务未返回有效响应")
        }
        guard (200...299).contains(http.statusCode) else {
            throw makeHTTPError(statusCode: http.statusCode, body: body)
        }
    }

    private static func makeHTTPError(statusCode: Int, body: Data) -> Error {
        var detail = ""
        if let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            if let errObj = json["error"] as? [String: Any], let msg = errObj["message"] as? String {
                detail = msg
            } else if let msg = json["message"] as? String {
                detail = msg
            }
        }
        switch statusCode {
        case 401:
            return APIError.message("API Key 无效或已过期（401），请核对模型设置中的密钥。" + (detail.isEmpty ? "" : "\n\(detail)"))
        case 403:
            return APIError.message("无权访问当前模型或地域受限（403），请检查模型名称或中转地址。" + (detail.isEmpty ? "" : "\n\(detail)"))
        case 404:
            return APIError.message("接口路径或模型不存在（404），请确认模型名称与 Base URL。" + (detail.isEmpty ? "" : "\n\(detail)"))
        case 429:
            return APIError.message("请求过于频繁或额度已用完（429），请稍后重试或检查账户余额。" + (detail.isEmpty ? "" : "\n\(detail)"))
        default:
            return APIError.message("AI 服务报错（HTTP \(statusCode)）" + (detail.isEmpty ? "" : "：\(detail)"))
        }
    }

    private static func friendlyAIError(_ error: Error) -> Error {
        if error is CancellationError { return error }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorCancelled: return CancellationError()
            case NSURLErrorTimedOut: return APIError.message("AI 响应超时，请检查当前网络信号（若使用 Gemini 官方直连请确认代理网络或改用国内中转/通义千问）。")
            case NSURLErrorNotConnectedToInternet: return APIError.message("当前无网络连接，请检查 4G/5G 或 Wi-Fi。")
            case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorSecureConnectionFailed:
                return APIError.message("无法连接 AI 服务器，请检查接口地址或切换至国内直连模型（如通义千问 / 智谱）。")
            default: break
            }
        }
        return error
    }

    nonisolated static func extractStreamDelta(from jsonText: String) -> String? {
        guard let data = jsonText.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let first = choices.first else { return nil }
        if let delta = first["delta"] as? [String: Any] {
            if let content = delta["content"] as? String { return content }
            if let parts = delta["content"] as? [[String: Any]] {
                return parts.compactMap { $0["text"] as? String }.joined()
            }
        }
        if let message = first["message"] as? [String: Any], let content = message["content"] as? String {
            return content
        }
        return nil
    }

    nonisolated static func extractNonStreamText(from data: Data) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let first = choices.first else { return "" }
        if let message = first["message"] as? [String: Any] {
            if let content = message["content"] as? String { return content }
            if let parts = message["content"] as? [[String: Any]] {
                return parts.compactMap { $0["text"] as? String }.joined()
            }
        }
        if let text = first["text"] as? String { return text }
        return ""
    }
}

// MARK: - 本厂 AI 故障记忆库（自动沉淀历史维修与异常案例，检索注入 AI 上下文）

struct AIFaultMemoryRecord: Identifiable, Codable, Equatable {
    let id: String
    let unitId: String
    let plantName: String
    let sectionName: String
    let equipmentName: String
    let symptom: String
    let resolution: String
    let recordedAt: String
}

@MainActor
final class AIFaultMemoryStore: ObservableObject {
    static let shared = AIFaultMemoryStore()

    @Published private(set) var records: [AIFaultMemoryRecord] = []
    private let storageURL: URL

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        storageURL = dir.appendingPathComponent("ai_fault_memory_v1.json")
        load()
    }

    private func load() {
        guard let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode([AIFaultMemoryRecord].self, from: data) else {
            records = []
            return
        }
        records = decoded
    }

    private func persist() {
        let snapshot = Array(records.prefix(300))
        let url = storageURL
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    func recordCase(
        id: String = UUID().uuidString,
        unitId: String,
        plantName: String,
        sectionName: String,
        equipmentName: String,
        symptom: String,
        resolution: String,
        recordedAt: String
    ) {
        let cleanSymptom = symptom.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanResolution = resolution.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSymptom.isEmpty else { return }
        let dedupKey = id.isEmpty ? "\(unitId)|\(equipmentName)|\(cleanSymptom.prefix(40))" : id
        if let idx = records.firstIndex(where: { $0.id == dedupKey }) {
            let existing = records[idx]
            if existing.resolution.isEmpty && !cleanResolution.isEmpty {
                records[idx] = AIFaultMemoryRecord(
                    id: dedupKey, unitId: unitId, plantName: plantName, sectionName: sectionName,
                    equipmentName: equipmentName, symptom: cleanSymptom, resolution: cleanResolution,
                    recordedAt: recordedAt.isEmpty ? existing.recordedAt : recordedAt
                )
                persist()
            }
            return
        }
        let item = AIFaultMemoryRecord(
            id: dedupKey, unitId: unitId, plantName: plantName, sectionName: sectionName,
            equipmentName: equipmentName, symptom: cleanSymptom, resolution: cleanResolution,
            recordedAt: recordedAt
        )
        records.insert(item, at: 0)
        if records.count > 300 { records = Array(records.prefix(300)) }
        persist()
    }

    func clearAll() {
        records = []
        try? FileManager.default.removeItem(at: storageURL)
    }

    func count(for unitId: String) -> Int {
        guard !unitId.isEmpty else { return records.count }
        return records.filter { $0.unitId == unitId || $0.unitId.isEmpty }.count
    }

    func relevantCases(unitId: String, query: String, limit: Int = 3) -> [AIFaultMemoryRecord] {
        Self.matchCases(in: records, unitId: unitId, query: query, limit: limit)
    }

    nonisolated static func matchCases(
        in pool: [AIFaultMemoryRecord],
        unitId: String,
        query: String,
        limit: Int = 3
    ) -> [AIFaultMemoryRecord] {
        let scoped = unitId.isEmpty ? pool : pool.filter { $0.unitId == unitId || $0.unitId.isEmpty }
        guard !scoped.isEmpty else { return [] }
        let qTokens = bigrams(query)
        guard !qTokens.isEmpty else { return Array(scoped.prefix(limit)) }

        let scored: [(record: AIFaultMemoryRecord, score: Int)] = scoped.compactMap { item in
            let corpus = [item.equipmentName, item.sectionName, item.symptom, item.resolution].joined(separator: " ")
            let cTokens = bigrams(corpus)
            let overlap = qTokens.intersection(cTokens).count
            guard overlap > 0 else { return nil }
            let bonus = !item.resolution.isEmpty ? 2 : 0
            return (item, overlap + bonus)
        }
        return scored.sorted { $0.score > $1.score }.prefix(limit).map(\.record)
    }

    nonisolated private static func bigrams(_ text: String) -> Set<String> {
        let filtered = text.lowercased().filter { $0.isLetter || $0.isNumber }
        let chars = Array(filtered)
        guard chars.count >= 2 else { return chars.isEmpty ? [] : [String(chars)] }
        var set: Set<String> = []
        for i in 0..<(chars.count - 1) {
            set.insert(String([chars[i], chars[i + 1]]))
        }
        return set
    }
}

// MARK: - 本地 AI 对话归档（一键搜索、复制、分享微信）

struct AIHistoryEntry: Identifiable, Codable, Equatable {
    let id: UUID
    let createdAt: Date
    let plantName: String
    let sceneTitle: String
    let promptTitle: String
    let answer: String
    let modelUsed: String
}

@MainActor
final class AIHistoryStore: ObservableObject {
    static let shared = AIHistoryStore()

    @Published private(set) var entries: [AIHistoryEntry] = []
    private let storageURL: URL

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        storageURL = dir.appendingPathComponent("ai_history_v1.json")
        load()
    }

    private func load() {
        guard let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode([AIHistoryEntry].self, from: data) else {
            entries = []
            return
        }
        entries = decoded
    }

    private func persist() {
        let snapshot = Array(entries.prefix(120))
        let url = storageURL
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    func save(plantName: String, sceneTitle: String, promptTitle: String, answer: String, modelUsed: String) {
        let clean = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let item = AIHistoryEntry(
            id: UUID(),
            createdAt: Date(),
            plantName: plantName,
            sceneTitle: sceneTitle,
            promptTitle: promptTitle,
            answer: clean,
            modelUsed: modelUsed
        )
        entries.insert(item, at: 0)
        if entries.count > 120 { entries = Array(entries.prefix(120)) }
        persist()
    }

    func remove(id: UUID) {
        entries.removeAll { $0.id == id }
        persist()
    }

    func clearAll() {
        entries = []
        try? FileManager.default.removeItem(at: storageURL)
    }
}

// MARK: - 原生离线语音输入（普通话/粤语）+ 60秒语音早报播报

@MainActor
final class AIVoiceEngine: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published var isListening = false
    @Published var isSpeaking = false
    @Published var transcript = ""
    @Published var voiceError: String?

    private let audioEngine = AVAudioEngine()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let synthesizer = AVSpeechSynthesizer()

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func startListening(dialect: AIVoiceDialect, onUpdate: @escaping (String) -> Void) {
        voiceError = nil
        stopSpeaking()
        if isListening {
            stopListening()
            return
        }

        SFSpeechRecognizer.requestAuthorization { [weak self] authStatus in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard authStatus == .authorized else {
                    self.voiceError = "请在系统设置中允许「运营管理」使用语音识别权限"
                    return
                }
                AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        guard granted else {
                            self.voiceError = "请在系统设置中允许「运营管理」使用麦克风权限"
                            return
                        }
                        self.beginRecording(dialect: dialect, onUpdate: onUpdate)
                    }
                }
            }
        }
    }

    private func beginRecording(dialect: AIVoiceDialect, onUpdate: @escaping (String) -> Void) {
        stopListening()
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: dialect.rawValue)),
              recognizer.isAvailable else {
            voiceError = "当前设备暂不支持\(dialect.title)语音识别"
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker])
            try session.setActive(true, options: .notifyOthersOnDeactivation)

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            self.recognitionRequest = request

            let inputNode = audioEngine.inputNode
            let format = inputNode.outputFormat(forBus: 0)
            inputNode.removeTap(onBus: 0)
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                request.append(buffer)
            }
            audioEngine.prepare()
            try audioEngine.start()
            isListening = true
            transcript = ""

            recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let result {
                        let text = result.bestTranscription.formattedString
                        self.transcript = text
                        onUpdate(text)
                        if result.isFinal {
                            self.stopListening()
                        }
                    } else if error != nil {
                        self.stopListening()
                    }
                }
            }
        } catch {
            voiceError = "启动语音采集失败：\(error.localizedDescription)"
            stopListening()
        }
    }

    func stopListening() {
        let wasRunning = audioEngine.isRunning || isListening
        if audioEngine.isRunning {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        isListening = false
        if wasRunning {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    func speak(_ rawText: String, dialect: AIVoiceDialect) {
        stopListening()
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        let cleaned = Self.stripMarkdownForSpeech(rawText)
        guard !cleaned.isEmpty else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch { }
        let utterance = AVSpeechUtterance(string: cleaned)
        utterance.voice = AVSpeechSynthesisVoice(language: dialect.rawValue)
            ?? AVSpeechSynthesisVoice(language: "zh-CN")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.03
        utterance.pitchMultiplier = 1.0
        isSpeaking = true
        synthesizer.speak(utterance)
    }

    func stopSpeaking() {
        let wasSpeaking = synthesizer.isSpeaking || isSpeaking
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        isSpeaking = false
        if wasSpeaking {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.isSpeaking = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.isSpeaking = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    nonisolated static func stripMarkdownForSpeech(_ raw: String) -> String {
        var text = raw
        for token in ["###", "##", "#", "**", "__", "```", "`", "---", "•", "【", "】"] {
            text = text.replacingOccurrences(of: token, with: token == "【" ? "，" : (token == "】" ? "：" : ""))
        }
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.joined(separator: "。")
    }
}

// MARK: - 离线本地水务规则分析器（GB 18918 达标体检 + 死数/漂移猎手）

enum AIOfflineRuleAnalyzer {
    struct CurveAnomalyReport {
        let summaryLines: [String]
        let hasDeadFlatline: Bool
        let hasSharpSpike: Bool
        let exceedanceCount: Int
    }

    struct PlantHealthSnapshot {
        let exceeded: [String]
        let nearLimit: [String]
        let normalCount: Int
        let structuredSummary: String
    }

    nonisolated static func numericValue(from text: String) -> Double? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        var numStr = ""
        for ch in cleaned {
            if ch.isNumber || ch == "." || (numStr.isEmpty && (ch == "-" || ch == "+")) {
                numStr.append(ch)
            } else if !numStr.isEmpty {
                break
            }
        }
        return Double(numStr)
    }

    nonisolated static func analyzePlantReadings(
        plantName: String,
        readings: [HomePlantReadings.Category: [HomePlantReadings.Reading]]
    ) -> PlantHealthSnapshot {
        var exceeded: [String] = []
        var nearLimit: [String] = []
        var normalCount = 0
        var sections: [String] = ["厂区：\(plantName)"]

        for cat in HomePlantReadings.Category.allCases {
            guard let rows = readings[cat], !rows.isEmpty else { continue }
            var lineItems: [String] = []
            for row in rows {
                guard !row.value.isEmpty else { continue }
                lineItems.append("\(row.name)=\(row.value)")
                if !row.digital, row.name.contains("出水"),
                   let val = numericValue(from: row.value),
                   let preset = SCADALimitPresets.presets(for: row.name).first {
                    if preset.isExceeded(by: val) {
                        exceeded.append("\(row.name) \(row.value)（超 \(preset.badgeText)）")
                    } else if let upper = preset.upper, val >= upper * 0.80 {
                        nearLimit.append("\(row.name) \(row.value)（接近 \(preset.badgeText) 80% 警戒线）")
                    } else {
                        normalCount += 1
                    }
                }
            }
            if !lineItems.isEmpty {
                sections.append("[\(cat.title)] " + lineItems.prefix(18).joined(separator: "；"))
            }
        }
        if !exceeded.isEmpty {
            sections.append("[本地国标初筛超标] " + exceeded.joined(separator: "；"))
        }
        if !nearLimit.isEmpty {
            sections.append("[本地国标余量偏紧] " + nearLimit.joined(separator: "；"))
        }
        return PlantHealthSnapshot(
            exceeded: exceeded,
            nearLimit: nearLimit,
            normalCount: normalCount,
            structuredSummary: sections.joined(separator: "\n")
        )
    }

    nonisolated static func detectCurveAnomalies(
        seriesName: String,
        samples: [(time: Date, value: Double)],
        limit: SCADALimitRange?
    ) -> CurveAnomalyReport {
        guard !samples.isEmpty else {
            return CurveAnomalyReport(summaryLines: ["\(seriesName)：暂无有效采样点"], hasDeadFlatline: false, hasSharpSpike: false, exceedanceCount: 0)
        }
        let values = samples.map(\.value)
        let minV = values.min() ?? 0
        let maxV = values.max() ?? 0
        let avgV = values.reduce(0, +) / Double(values.count)
        let latestV = values.last ?? 0
        let firstV = values.first ?? 0
        let variance = values.reduce(0.0) { $0 + ($1 - avgV) * ($1 - avgV) } / Double(values.count)
        let stdDev = sqrt(max(0, variance))

        // Detect flatline (dead sensor / communication freeze): >= 6 consecutive identical samples spanning >= 90 minutes
        var maxFlatCount = 1
        var curFlatCount = 1
        var maxFlatMinutes: Double = 0
        var flatStart = samples[0].time
        for i in 1..<samples.count {
            if abs(samples[i].value - samples[i - 1].value) <= 1e-6 {
                curFlatCount += 1
                let mins = samples[i].time.timeIntervalSince(flatStart) / 60.0
                if curFlatCount > maxFlatCount { maxFlatCount = curFlatCount }
                if mins > maxFlatMinutes { maxFlatMinutes = mins }
            } else {
                curFlatCount = 1
                flatStart = samples[i].time
            }
        }
        let hasDeadFlatline = maxFlatCount >= 6 && maxFlatMinutes >= 90

        // Detect sharp spike / step jump (> 4 * stdDev or > 65% instant jump when avg > 1)
        var maxStep: Double = 0
        var spikeTime: Date?
        for i in 1..<samples.count {
            let delta = abs(samples[i].value - samples[i - 1].value)
            if delta > maxStep {
                maxStep = delta
                spikeTime = samples[i].time
            }
        }
        let hasSharpSpike = (stdDev > 0.05 && maxStep > max(stdDev * 3.8, abs(avgV) * 0.55))

        let exceedCount = limit.map { lim in values.reduce(0) { $0 + (lim.isExceeded(by: $1) ? 1 : 0) } } ?? 0

        var lines: [String] = [
            String(format: "%@：样本 %d 个，最新 %.3f，均值 %.3f，范围 %.3f ~ %.3f，标准差 %.3f，首尾变化 %+.3f",
                   seriesName, samples.count, latestV, avgV, minV, maxV, stdDev, latestV - firstV)
        ]
        if let limit {
            lines.append("国标/警戒线（\(limit.badgeText)）：超标点数 \(exceedCount) / \(samples.count)")
        }
        if hasDeadFlatline {
            lines.append(String(format: "⚠️ 疑似死数/通讯卡死：连续 %d 个点数值完全不动（持续约 %.1f 小时），请核查仪表采样或数采仪通讯",
                                maxFlatCount, maxFlatMinutes / 60.0))
        }
        if hasSharpSpike, let t = spikeTime {
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.timeZone = TimeZone(identifier: "Asia/Shanghai")
            fmt.dateFormat = "MM-dd HH:mm"
            lines.append(String(format: "⚠️ 突变阶跃点：约在 %@ 出现 %.3f 幅度跳变", fmt.string(from: t), maxStep))
        }
        return CurveAnomalyReport(
            summaryLines: lines,
            hasDeadFlatline: hasDeadFlatline,
            hasSharpSpike: hasSharpSpike,
            exceedanceCount: exceedCount
        )
    }
}

// MARK: - 跨模块统一 AI 调用上下文

struct AIQuickAction: Identifiable, Hashable {
    let id: String
    let title: String
    let icon: String
    let prompt: String
    var prefersCameraPhoto: Bool = false
    var autoSpeak: Bool = false

    init(id: String = UUID().uuidString, title: String, icon: String, prompt: String,
         prefersCameraPhoto: Bool = false, autoSpeak: Bool = false) {
        self.id = id
        self.title = title
        self.icon = icon
        self.prompt = prompt
        self.prefersCameraPhoto = prefersCameraPhoto
        self.autoSpeak = autoSpeak
    }
}

struct AICopilotContext: Identifiable {
    let id = UUID()
    let unitId: String
    let plantName: String
    let sceneTitle: String
    let badgeText: String
    let structuredData: String
    let offlinePreviewText: String
    let initialImages: [UIImage]
    let quickActions: [AIQuickAction]
    let autoRunActionIndex: Int?
    let applyButtonTitle: String?
    let onApplyResult: ((String) -> Void)?
    let onCreateFaultReport: ((String, UIImage?) -> Void)?

    init(
        unitId: String,
        plantName: String,
        sceneTitle: String,
        badgeText: String = "AI 随身厂长",
        structuredData: String,
        offlinePreviewText: String = "",
        initialImages: [UIImage] = [],
        quickActions: [AIQuickAction] = [],
        autoRunActionIndex: Int? = nil,
        applyButtonTitle: String? = nil,
        onApplyResult: ((String) -> Void)? = nil,
        onCreateFaultReport: ((String, UIImage?) -> Void)? = nil
    ) {
        self.unitId = unitId
        self.plantName = plantName
        self.sceneTitle = sceneTitle
        self.badgeText = badgeText
        self.structuredData = structuredData
        self.offlinePreviewText = offlinePreviewText
        self.initialImages = initialImages
        self.quickActions = quickActions
        self.autoRunActionIndex = autoRunActionIndex
        self.applyButtonTitle = applyButtonTitle
        self.onApplyResult = onApplyResult
        self.onCreateFaultReport = onCreateFaultReport
    }
}
