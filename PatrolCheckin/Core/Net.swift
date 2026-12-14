import Foundation

// MARK: - 通用网络层

enum APIError: LocalizedError {
    case message(String)
    case authenticationRequired
    var errorDescription: String? {
        switch self {
        case .message(let message): return message
        case .authenticationRequired: return "登录会话已失效，请重新登录"
        }
    }
}

/// 绝大多数接口都是 POST + form-urlencoded + header token，
/// 返回 JSON。这里统一封装，各模块只描述路径和参数。
@MainActor
final class Net {
    static let shared = Net()
    nonisolated static let server = "https://omp.gdgyep.com"
    let base: String
    private let session: URLSession
    private let usesCustomSession: Bool
    private var _attachmentEngine: AttachmentDownloadEngine?
    private var attachmentEngine: AttachmentDownloadEngine {
        if let existing = _attachmentEngine { return existing }
        let created = AttachmentDownloadEngine()
        _attachmentEngine = created
        return created
    }
    private var refreshID = UUID()

    private(set) var token = ""
    private(set) var userid = ""
    private(set) var caption = ""
    private(set) var bizid = ""
    private(set) var roleIDs: [String] = []
    private var account: String?
    private var sessionPassword: String?
    private var sessionID = UUID()
    private var tokenRevision = 0
    private var refreshTask: Task<Void, Error>?
    private var lastRefreshAttempt: TimeInterval?
    var onSessionExpired: (() -> Void)?

    init(session: URLSession? = nil, base: String = Net.server) {
        self.base = base
        if let session {
            self.session = session
            self.usesCustomSession = true
            return
        }
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 25
        cfg.timeoutIntervalForResource = 40
        self.session = URLSession(configuration: cfg)
        self.usesCustomSession = false
    }

    deinit {
        _attachmentEngine?.invalidate()
    }

    private func apply(_ session: LoginResp) {
        token = session.token
        userid = session.userid
        caption = session.caption
        bizid = session.bizid
        roleIDs = session.roleIDs
        tokenRevision += 1
        PersistedSession.updateToken(session.token, userid: session.userid)
    }

    func restorePersistedSession(_ persisted: PersistedSession) {
        sessionID = UUID()
        refreshTask?.cancel()
        refreshTask = nil
        lastRefreshAttempt = nil
        token = persisted.token
        userid = persisted.userid
        caption = persisted.caption
        bizid = persisted.bizid
        roleIDs = persisted.roleIDs
        account = persisted.user
        sessionPassword = persisted.password.isEmpty ? RememberedLogin.password(for: persisted.user) : persisted.password
        tokenRevision += 1
    }

    func clear() {
        sessionID = UUID()
        refreshTask?.cancel()
        refreshTask = nil
        lastRefreshAttempt = nil
        account = nil
        sessionPassword = nil
        roleIDs = []
        token = ""; userid = ""; caption = ""; bizid = ""
        AttachmentMediaCache.shared.clearMemoryCache()
        MaintainStore.clearCache()
    }

    func endSession() {
        guard !token.isEmpty else { clear(); return }
        let request = try? formRequest("SIPAIIS_Base/Login/logout.do", [:])
        clear()
        if let request {
            Task { _ = try? await session.data(for: request) }
        }
    }

    func updateSessionPassword(_ password: String, for user: String) {
        guard account == user else { return }
        refreshID = UUID()
        refreshTask?.cancel()
        refreshTask = nil
        sessionPassword = password
        lastRefreshAttempt = nil
    }

    // MARK: 文件上传（multipart，对应 base/updateFile.do）

    struct UploadFile: Sendable {
        let field: String
        let filename: String
        let mime: String
        let data: Data
    }

    func uploadWorkOrderAttachment(_ file: URL, identifier: UUID, taskID: String) async throws {
        let identity = sessionID
        guard !taskID.isEmpty, !token.isEmpty else { throw APIError.authenticationRequired }
        let access = file.startAccessingSecurityScopedResource()
        defer { if access { file.stopAccessingSecurityScopedResource() } }
        let attributes = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard attributes.isRegularFile == true, let size = attributes.fileSize, size > 0 else {
            throw APIError.message("所选附件不是可读取的文件")
        }
        let bucket = "taskmaterial"
        let table = "tb_common_file"
        let task = "SIPAIIS_Base/base/minioTask"
        let id = identifier.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let chunkSize = 5 * 1024 * 1024
        let partCount = (size - 1) / chunkSize + 1
        let initialized = try await postJSON(task, ["bucketName": bucket, "identifier": id,
            "fileName": file.lastPathComponent, "chunkSize": chunkSize, "totalSize": size])
        let record = Self.dict(Self.dict(Self.dict(initialized)["result"])["taskRecord"])
        guard Self.int(record, "chunkNum") == partCount else {
            throw APIError.message(Self.message(initialized, fallback: "无法初始化附件上传，请重试"))
        }
        for part in 1...partCount {
            try Task.checkCancellation()
            guard sessionID == identity else { throw APIError.authenticationRequired }
            let raw = try await getQuery("\(task)/\(bucket)/\(id)/\(part)", [:])
            let result = Self.dict(raw)
            guard Self.str(result, "code") == "1",
                  let address = URLComponents(string: Self.str(result, "result")),
                  let filePath = address.percentEncodedPath.range(of: "/SIPAIIS_File/"),
                  var origin = URLComponents(string: base), origin.scheme == "https" else {
                throw APIError.message(Self.message(raw, fallback: "无法获取附件上传地址，请重试"))
            }
            origin.percentEncodedPath = String(address.percentEncodedPath[filePath.lowerBound...])
            origin.percentEncodedQuery = address.percentEncodedQuery
            guard let target = origin.url, sessionID == identity else { throw APIError.authenticationRequired }
            let offset = UInt64((part - 1) * chunkSize)
            let expectedBytes = min(chunkSize, size - (part - 1) * chunkSize)
            let bytes = try await Task.detached(priority: .userInitiated) { () throws -> Data in
                let chunkHandle = try FileHandle(forReadingFrom: file)
                defer { try? chunkHandle.close() }
                try chunkHandle.seek(toOffset: offset)
                guard let data = try chunkHandle.read(upToCount: expectedBytes), data.count == expectedBytes else {
                    throw APIError.message("读取附件分片失败")
                }
                return data
            }.value
            var request = URLRequest(url: target)
            request.httpMethod = "PUT"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.setValue(token, forHTTPHeaderField: "token")
            let response: URLResponse
            do {
                (_, response) = try await session.upload(for: request, from: bytes, delegate: NoUploadRedirect())
            } catch {
                throw Self.friendlyNetworkError(error)
            }
            guard let code = (response as? HTTPURLResponse)?.statusCode, (200...299).contains(code) else {
                throw APIError.message("附件第 \(part) 片上传失败")
            }
        }
        try Task.checkCancellation()
        guard sessionID == identity else { throw APIError.authenticationRequired }
        let merged = try await postJSON("\(task)/merge", ["bucketName": bucket, "identifier": id,
            "masterId": taskID, "tableName": table])
        let payload = Self.dict(merged)
        guard Self.str(payload, "code") == "1", let result = payload["result"], !(result is NSNull),
              !String(describing: result).isEmpty else {
            throw APIError.message(Self.message(merged, fallback: "附件上传未完成，请重试"))
        }
    }

    private final class NoUploadRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    func upload(_ path: String, fields: [String: String], files: [UploadFile],
                acceptsPlainSuccess: Bool = false) async throws -> Any {
        let identity = sessionID
        let boundary = "----PatrolFormBoundary\(UUID().uuidString)"
        let body = await Task.detached(priority: .userInitiated) {
            Self.multipartBody(boundary: boundary, fields: fields, files: files)
        }.value
        try Task.checkCancellation()
        guard sessionID == identity else { throw APIError.authenticationRequired }
        guard let url = URL(string: base + "/" + path) else { throw APIError.message("服务地址无效") }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if !token.isEmpty { req.setValue(token, forHTTPHeaderField: "token") }
        req.httpBody = body
        return try await send(req, acceptsPlainSuccess: acceptsPlainSuccess)
    }

    nonisolated private static func multipartBody(boundary: String, fields: [String: String],
                                                  files: [UploadFile]) -> Data {
        var body = Data()
        body.reserveCapacity(files.reduce(0) { $0 + $1.data.count })

        func append(_ s: String) {
            body.append(s.data(using: .utf8) ?? Data())
        }

        for (k, v) in fields {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"\(k)\"\r\n\r\n")
            append("\(v)\r\n")
        }
        for f in files {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"\(f.field)\"; filename=\"\(f.filename)\"\r\n")
            append("Content-Type: \(f.mime)\r\n\r\n")
            body.append(f.data)
            append("\r\n")
        }
        append("--\(boundary)--\r\n")
        return body
    }

    private func encode(_ form: [String: String]) -> Data {
        form.map { k, v in
            let ek = k.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? k
            let ev = String(describing: v)
                .addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? v
            return "\(ek)=\(ev)"
        }
        .joined(separator: "&")
        .data(using: .utf8) ?? Data()
    }

    private func formRequest(_ path: String, _ form: [String: String]) throws -> URLRequest {
        guard let url = URL(string: base + "/" + path) else { throw APIError.message("服务地址无效") }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        if !token.isEmpty { req.setValue(token, forHTTPHeaderField: "token") }
        req.httpBody = encode(form)
        return req
    }

    func post(_ path: String, _ form: [String: String] = [:]) async throws -> Any {
        try await send(try formRequest(path, form))
    }

    // 只有调用方明确标记为查询的请求可以在会话恢复后重试。
    func query(_ path: String, _ form: [String: String] = [:]) async throws -> Any {
        try await sendQuery(try formRequest(path, form))
    }

    private func jsonRequest(_ path: String, _ json: Any, includeToken: Bool) throws -> URLRequest {
        guard let url = URL(string: base + "/" + path) else { throw APIError.message("服务地址无效") }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        if includeToken && !token.isEmpty { req.setValue(token, forHTTPHeaderField: "token") }
        req.httpBody = try JSONSerialization.data(withJSONObject: json)
        return req
    }

    /// JSON 提交（仅登录等少数接口）
    func postJSON(_ path: String, _ json: [String: Any], acceptsPlainSuccess: Bool = false) async throws -> Any {
        try await send(jsonRequest(path, json, includeToken: true), acceptsPlainSuccess: acceptsPlainSuccess)
    }

    func queryJSON(_ path: String, _ json: [String: Any]) async throws -> Any {
        try await sendQuery(jsonRequest(path, json, includeToken: true))
    }

    func postJSONArray(_ path: String, _ rows: [[String: Any]]) async throws -> Any {
        try await send(jsonRequest(path, rows, includeToken: true))
    }

    private func getRequest(_ path: String, _ fields: [String: String]) throws -> URLRequest {
        guard var components = URLComponents(string: base + "/" + path) else {
            throw APIError.message("服务地址无效")
        }
        if !fields.isEmpty {
            components.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components.url else { throw APIError.message("请求参数无效") }
        var request = URLRequest(url: url)
        if !token.isEmpty { request.setValue(token, forHTTPHeaderField: "token") }
        return request
    }

    func get(_ path: String, _ fields: [String: String]) async throws -> Any {
        try await send(try getRequest(path, fields))
    }

    func getQuery(_ path: String, _ fields: [String: String]) async throws -> Any {
        try await sendQuery(try getRequest(path, fields))
    }

    func postWithQueryItems(_ path: String, _ fields: [String: String], readOnly: Bool) async throws -> Any {
        var request = try getRequest(path, fields)
        request.httpMethod = "POST"
        request.httpBody = encode([:])
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        if readOnly { return try await sendQuery(request) }
        return try await send(request)
    }

    func downloadKnowledgeFile(path: String, displayName: String) async throws -> URL {
        let request = try getRequest("SIPAIIS_Base/base/download.do",
            ["fileName": path, "nameSpace": "knowledgefile"])
        return try await downloadAttachment(request, displayName: displayName)
    }

    func downloadWorkOrderFile(path: String, namespace: String, displayName: String) async throws -> URL {
        let request = try getRequest("SIPAIIS_Base/base/download.do",
            ["fileName": path, "nameSpace": namespace, "ng": ""])
        return try await downloadAttachment(request, displayName: displayName)
    }

    func downloadTaskAttachment(path: String, displayName: String) async throws -> URL {
        let request = try attachmentRequest(for: .taskMaterial(path: path))
        let decoded = path.removingPercentEncoding ?? path
        let fallbackName = decoded.split(separator: "/").last.map(String.init) ?? "附件"
        let filename = displayName.isEmpty ? fallbackName : displayName
        return try await downloadAttachment(request, displayName: filename)
    }

    func attachmentRequest(for source: RemoteAttachmentSource) throws -> URLRequest {
        switch source {
        case .knowledge(let path):
            return try getRequest("SIPAIIS_Base/base/download.do",
                                  ["fileName": path, "nameSpace": "knowledgefile"])
        case .workOrder(let path, let namespace):
            return try getRequest("SIPAIIS_Base/base/download.do",
                                  ["fileName": path, "nameSpace": namespace, "ng": ""])
        case .taskMaterial(let path):
            let decoded = path.removingPercentEncoding ?? path
            let segments = decoded.split(separator: "/")
            guard !segments.isEmpty, !decoded.contains("\\"), !decoded.contains(":"),
                  !decoded.contains("%"), !segments.contains("."), !segments.contains(".."),
                  var address = URLComponents(string: base) else {
                throw APIError.message("附件地址无效")
            }
            address.path = "/SIPAIIS_Base/base/taskmaterial/" + segments.joined(separator: "/")
            address.queryItems = [URLQueryItem(name: "ng", value: nil)]
            guard let url = address.url else { throw APIError.message("附件地址无效") }
            var request = URLRequest(url: url)
            if !token.isEmpty { request.setValue(token, forHTTPHeaderField: "token") }
            return request
        }
    }

    /// 并发高速附件下载通道（支持优先级插队、实时下载进度、401/HTML 静默续签与确定性磁盘落盘）
    func downloadAttachmentToFile(
        source: RemoteAttachmentSource,
        destinationURL: URL,
        priority: Float = URLSessionTask.defaultPriority,
        onTaskCreated: (@MainActor (URLSessionDownloadTask) -> Void)? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        let request = try attachmentRequest(for: source)
        let identity = sessionID
        let revision = tokenRevision

        func performDownload(_ req: URLRequest) async throws -> (URL, URLResponse) {
            if usesCustomSession {
                do {
                    return try await session.download(for: req, delegate: AttachmentDownloadDelegate())
                } catch {
                    throw Self.friendlyNetworkError(error)
                }
            }
            do {
                return try await attachmentEngine.download(
                    req,
                    priority: priority,
                    onTaskCreated: onTaskCreated,
                    onProgress: onProgress
                )
            } catch {
                throw Self.friendlyNetworkError(error)
            }
        }

        func commitStagedFile(_ stagedURL: URL) async throws -> URL {
            let dest = destinationURL
            do {
                try await Task.detached(priority: .userInitiated) {
                    let fm = FileManager.default
                    let parent = dest.deletingLastPathComponent()
                    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                    if fm.fileExists(atPath: dest.path) {
                        try? fm.removeItem(at: dest)
                    }
                    try fm.moveItem(at: stagedURL, to: dest)
                }.value
                onProgress?(1.0)
                return dest
            } catch {
                try? FileManager.default.removeItem(at: stagedURL)
                throw error
            }
        }

        func inspectJSONError(at fileURL: URL) async -> (isAuthExpired: Bool, message: String?) {
            await Task.detached(priority: .utility) {
                guard let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
                      size > 0, size <= 64 * 1024,
                      let data = try? Data(contentsOf: fileURL),
                      let obj = try? JSONSerialization.jsonObject(with: data) else {
                    return (true, nil)
                }
                if Self.explicitlyExpired(obj) || Self.isUnexplained10001(Self.dict(obj)) {
                    return (true, nil)
                }
                let msg = Self.message(obj, fallback: "")
                return (false, msg.isEmpty ? nil : msg)
            }.value
        }

        let (staged, response) = try await performDownload(request)
        if let http = response as? HTTPURLResponse, http.statusCode == 200,
           http.mimeType != "application/json", http.mimeType != "text/html" {
            return try await commitStagedFile(staged)
        }
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        let mimeType = (response as? HTTPURLResponse)?.mimeType ?? ""
        var maybeExpired = statusCode == 401 || statusCode == 302 || statusCode == 303
            || (statusCode == 200 && mimeType == "text/html")
        var businessErrorMessage: String? = nil
        if statusCode == 200 && mimeType == "application/json" {
            let inspected = await inspectJSONError(at: staged)
            maybeExpired = inspected.isAuthExpired
            businessErrorMessage = inspected.message
        }
        try? FileManager.default.removeItem(at: staged)
        if let businessErrorMessage, !maybeExpired {
            throw APIError.message(businessErrorMessage)
        }
        if maybeExpired {
            try Task.checkCancellation()
            let recovered: Bool
            do {
                recovered = try await restoreSession(identity: identity, revision: revision)
            } catch where error is CancellationError {
                throw error
            } catch where Self.isUnconfirmedNetworkError(error) {
                throw Self.friendlyNetworkError(error)
            } catch {
                recovered = false
            }
            try Task.checkCancellation()
            guard identity == sessionID else { throw CancellationError() }
            if recovered {
                var retry = request
                retry.setValue(token, forHTTPHeaderField: "token")
                let (retryStaged, retryResp) = try await performDownload(retry)
                if let retryHTTP = retryResp as? HTTPURLResponse, retryHTTP.statusCode == 200,
                   retryHTTP.mimeType != "application/json", retryHTTP.mimeType != "text/html" {
                    return try await commitStagedFile(retryStaged)
                }
                try? FileManager.default.removeItem(at: retryStaged)
                if (retryResp as? HTTPURLResponse)?.statusCode == 401 {
                    notifySessionExpiredIfNeeded(identity: identity)
                    throw APIError.authenticationRequired
                }
            } else if statusCode == 401 {
                notifySessionExpiredIfNeeded(identity: identity)
                throw APIError.authenticationRequired
            }
        }
        throw APIError.message("服务器未返回可下载的附件")
    }

    private func downloadAttachment(_ request: URLRequest, displayName: String) async throws -> URL {
        let identity = sessionID
        let revision = tokenRevision
        let temporary: URL
        let response: URLResponse
        do {
            (temporary, response) = try await session.download(for: request, delegate: AttachmentDownloadDelegate())
        } catch {
            throw Self.friendlyNetworkError(error)
        }
        if let http = response as? HTTPURLResponse, http.statusCode == 200,
           http.mimeType != "application/json", http.mimeType != "text/html" {
            return try Self.moveDownloadedAttachment(temporary, displayName: displayName)
        }
        try? FileManager.default.removeItem(at: temporary)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        let mimeType = (response as? HTTPURLResponse)?.mimeType ?? ""
        let maybeExpired = statusCode == 401 || statusCode == 302 || statusCode == 303
            || (statusCode == 200 && (mimeType == "application/json" || mimeType == "text/html"))
        if maybeExpired {
            try Task.checkCancellation()
            let recovered: Bool
            do {
                recovered = try await restoreSession(identity: identity, revision: revision)
            } catch where error is CancellationError {
                throw error
            } catch where Self.isUnconfirmedNetworkError(error) {
                throw Self.friendlyNetworkError(error)
            } catch {
                recovered = false
            }
            try Task.checkCancellation()
            guard identity == sessionID else { throw CancellationError() }
            if recovered {
                var retry = request
                retry.setValue(token, forHTTPHeaderField: "token")
                let retryTemp: URL
                let retryResp: URLResponse
                do {
                    (retryTemp, retryResp) = try await session.download(for: retry, delegate: AttachmentDownloadDelegate())
                } catch {
                    throw Self.friendlyNetworkError(error)
                }
                if let retryHTTP = retryResp as? HTTPURLResponse, retryHTTP.statusCode == 200,
                   retryHTTP.mimeType != "application/json", retryHTTP.mimeType != "text/html" {
                    return try Self.moveDownloadedAttachment(retryTemp, displayName: displayName)
                }
                try? FileManager.default.removeItem(at: retryTemp)
                if (retryResp as? HTTPURLResponse)?.statusCode == 401 {
                    notifySessionExpiredIfNeeded(identity: identity)
                    throw APIError.authenticationRequired
                }
            } else if statusCode == 401 {
                notifySessionExpiredIfNeeded(identity: identity)
                throw APIError.authenticationRequired
            }
        }
        throw APIError.message("服务器未返回可下载的附件")
    }

    private static func moveDownloadedAttachment(_ temporary: URL, displayName: String) throws -> URL {
        let name = displayName.split(whereSeparator: { $0 == "/" || $0.asciiValue == 92 }).last.map(String.init)
        let safeName = name.flatMap { $0.isEmpty || $0 == "." || $0 == ".." ? nil : $0 } ?? "附件"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(safeName)
        try FileManager.default.moveItem(at: temporary, to: url)
        return url
    }

    private func notifySessionExpiredIfNeeded(identity: UUID) {
        guard identity == sessionID else { return }
        onSessionExpired?()
    }

    nonisolated static func isUnconfirmedNetworkError(_ error: Error) -> Bool {
        if error is URLError { return true }
        if case let APIError.message(msg) = error {
            return msg.contains("超时") || msg.contains("网络连接中断") || msg.contains("无法连接服务器")
                || msg.contains("无网络连接") || msg.contains("网络请求失败")
                || msg.contains("服务器暂时繁忙") || msg.contains("服务器内部异常")
                || msg.contains("服务器无响应") || msg.contains("服务器响应异常")
        }
        return false
    }

    nonisolated static func friendlyNetworkError(_ error: Error) -> Error {
        if error is CancellationError { return error }
        guard let urlError = error as? URLError else { return error }
        switch urlError.code {
        case .cancelled:
            return CancellationError()
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
            return APIError.message("当前无网络连接，请检查手机网络或 Wi-Fi 后重试")
        case .timedOut:
            return APIError.message("服务器响应超时，请稍后重试")
        case .networkConnectionLost:
            return APIError.message("网络连接中断，请下拉或点击重试")
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
            return APIError.message("暂时无法连接服务器，请检查网络后重试")
        case .secureConnectionFailed, .serverCertificateUntrusted:
            return APIError.message("安全连接失败，请检查手机系统时间或网络环境")
        default:
            return APIError.message("网络请求失败，请检查网络后重试")
        }
    }

    private static func friendlyHTTPStatus(_ statusCode: Int) -> String {
        switch statusCode {
        case 403: return "当前账号无访问权限（403）"
        case 404: return "服务接口不存在（404）"
        case 408: return "服务器响应超时，请稍后重试"
        case 500: return "服务器内部异常，请稍后重试"
        case 502, 503, 504: return "服务器暂时繁忙，请稍后重试"
        default: return "服务请求失败（HTTP \(statusCode)）"
        }
    }

    private func send(_ req: URLRequest, acceptsPlainSuccess: Bool = false,
                      notifyOnAuthFailure: Bool = true) async throws -> Any {
        let identity = sessionID
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await session.data(for: req)
        } catch {
            throw Self.friendlyNetworkError(error)
        }
        guard let http = resp as? HTTPURLResponse else {
            throw APIError.message("服务器无响应，请稍后重试")
        }
        if http.statusCode == 401 {
            if notifyOnAuthFailure { notifySessionExpiredIfNeeded(identity: identity) }
            throw APIError.authenticationRequired
        }
        guard http.statusCode == 200 else {
            if let decoded = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
                let serverMsg = Self.message(decoded, fallback: "")
                if !serverMsg.isEmpty {
                    throw APIError.message(serverMsg)
                }
            }
            throw APIError.message(Self.friendlyHTTPStatus(http.statusCode))
        }
        let decoded = try await Task.detached(priority: .userInitiated) {
            try Self.decodeResponse(data, acceptsPlainSuccess: acceptsPlainSuccess)
        }.value
        if notifyOnAuthFailure && Self.explicitlyExpired(decoded) {
            notifySessionExpiredIfNeeded(identity: identity)
            throw APIError.authenticationRequired
        }
        return decoded
    }

    nonisolated private static func decodeResponse(_ data: Data, acceptsPlainSuccess: Bool) throws -> Any {
        // 有些接口返回 GBK，先试 UTF-8 再退 GB18030
        var text = String(data: data, encoding: .utf8)
        if text == nil {
            let gbk = CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
            text = String(data: data, encoding: String.Encoding(rawValue: gbk))
        }
        guard let s = text else { throw APIError.message("服务器返回数据无法识别") }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if let obj = try? JSONSerialization.jsonObject(with: Data(s.utf8), options: [.fragmentsAllowed]) {
            return obj
        }
        if acceptsPlainSuccess && trimmed == "suc" { return "suc" }
        let low = trimmed.lowercased()
        if trimmed.isEmpty || low.hasPrefix("<") || low.contains("<html") || low.contains("<!doctype") || low.contains("<body") {
            throw APIError.message("服务器响应异常，请稍后重试")
        }
        throw APIError.message(String(trimmed.prefix(100)))
    }

    private func sendQueryWithTransientRetry(_ request: URLRequest, identity: UUID) async throws -> Any {
        do {
            return try await send(request, notifyOnAuthFailure: false)
        } catch let error as APIError {
            if case .message(let msg) = error,
               msg == "网络连接中断，请下拉或点击重试" || msg == "服务器响应超时，请稍后重试" {
                try? await Task.sleep(nanoseconds: 400_000_000)
                try Task.checkCancellation()
                guard identity == sessionID else { throw CancellationError() }
                var freshReq = request
                if !token.isEmpty {
                    freshReq.setValue(token, forHTTPHeaderField: "token")
                }
                return try await send(freshReq, notifyOnAuthFailure: false)
            }
            throw error
        }
    }

    /// Quietly validates/refreshes the session token when returning after a long background idle (>= 10m),
    /// preventing write-first screens (check-in/submit) from failing on stale tokens.
    func ensureSessionFreshAfterIdle() async {
        guard !token.isEmpty, account != nil else { return }
        _ = try? await getQuery("SIPAIIS_Base/user/getUnitForTree_Workshop.do", [:])
    }

    private func sendQuery(_ request: URLRequest) async throws -> Any {
        let identity = sessionID
        let revision = tokenRevision
        var originalResponse: Any?
        var originalError: Error?
        var definitelyExpired = false
        do {
            let response = try await sendQueryWithTransientRetry(request, identity: identity)
            try Task.checkCancellation()
            guard identity == sessionID else { throw CancellationError() }
            if Self.explicitlyExpired(response) {
                definitelyExpired = true
            } else {
                let body = Self.dict(response)
                // 未说明原因的 10001 回包，允许一次会话恢复尝试。
                guard Self.isUnexplained10001(body) else { return response }
                originalResponse = response
            }
        } catch APIError.authenticationRequired {
            // HTTP 401 同样进入会话恢复。
            definitelyExpired = true
        } catch let err as APIError {
            // Spring Security 302 跳转登录页 HTML 或空 200 回包：尝试静默恢复一次会话，避免一直报「服务器响应异常」直到手工重登
            if case .message(let msg) = err, msg == "服务器响应异常，请稍后重试" {
                originalError = err
            } else {
                throw err
            }
        }

        try Task.checkCancellation()
        let recovered: Bool
        do {
            recovered = try await restoreSession(identity: identity, revision: revision)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // 若静默重登期间只是手机短暂切网/超时/502，绝不踢退登录，直接提示网络重试
            if Self.isUnconfirmedNetworkError(error) {
                throw originalError ?? error
            }
            recovered = false
        }
        try Task.checkCancellation()
        guard identity == sessionID else { throw CancellationError() }
        guard recovered else {
            if let originalError, !definitelyExpired {
                throw originalError
            }
            if let originalResponse, !definitelyExpired {
                throw APIError.message(Self.message(originalResponse, fallback: "数据加载失败"))
            }
            notifySessionExpiredIfNeeded(identity: identity)
            throw APIError.authenticationRequired
        }

        var retry = request
        retry.setValue(token, forHTTPHeaderField: "token")
        let response = try await send(retry, notifyOnAuthFailure: true)
        try Task.checkCancellation()
        guard identity == sessionID else { throw CancellationError() }
        let body = Self.dict(response)
        if Self.isUnexplained10001(body) {
            throw APIError.message(Self.message(response, fallback: "数据加载失败"))
        }
        return response
    }

    private static func isUnexplained10001(_ body: [String: Any]) -> Bool {
        guard int(body, "code") == 10001 else { return false }
        guard message(body, fallback: "").isEmpty else { return false }
        for dataKey in ["result", "data", "rows"] {
            if let val = body[dataKey], !(val is NSNull) {
                if let str = val as? String, str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                if let arr = val as? [Any], arr.isEmpty { continue }
                if let dict = val as? [String: Any], dict.isEmpty { continue }
                return false
            }
        }
        return true
    }

    private static func explicitlyExpired(_ response: Any) -> Bool {
        let body = dict(response)
        guard !isOK(response) else { return false }
        let code = int(body, "code")
        // SIPAIIS 服务端 10002 / 401 / 40301 均为 Token 过期或会话失效状态码
        if code == 10002 || code == 401 || code == 40301 {
            return true
        }
        let expires = ["登录过期", "登录已过期", "登录超时", "登录失效", "登录状态已失效", "未登录", "请先登录",
                       "会话已过期", "会话失效", "session过期", "session expired",
                       "请重新登录", "重新登录", "token过期", "token已过期", "token失效", "token无效",
                       "token为空", "token不存在", "token expired", "invalid token", "unauthorized",
                       "认证失败", "身份验证失败", "鉴权失败", "在其他设备登录", "异地登录"]
        return ["msg", "message", "error"].contains { key in
            let description = str(body, key).lowercased()
            return expires.contains { description.contains($0) }
        }
    }

    private func restoreSession(identity: UUID, revision: Int) async throws -> Bool {
        guard sessionID == identity else { throw CancellationError() }
        guard let account else { return false }
        let password = (sessionPassword?.isEmpty == false ? sessionPassword : nil)
            ?? RememberedLogin.password(for: account)
        guard let password, !password.isEmpty else { return false }
        if sessionPassword != password {
            sessionPassword = password
        }
        if tokenRevision != revision { return true }
        if let refreshTask {
            try await refreshTask.value
            return true
        }

        let now = ProcessInfo.processInfo.systemUptime
        if let lastRefreshAttempt, now - lastRefreshAttempt < 30 { return false }
        lastRefreshAttempt = now
        let currentRefreshID = UUID()
        refreshID = currentRefreshID
        let task = Task {
            defer { if sessionID == identity && refreshID == currentRefreshID { refreshTask = nil } }
            do {
                let session = try await authenticate(user: account, password: password)
                try Task.checkCancellation()
                guard sessionID == identity, session.userid == userid else { throw CancellationError() }
                apply(session)
            } catch {
                // 若因弱网/超时导致刷新失败，立即解除 30 秒冷却，让用户点重试时立刻重登恢复
                if Self.isUnconfirmedNetworkError(error) || error is CancellationError {
                    if sessionID == identity && refreshID == currentRefreshID { lastRefreshAttempt = nil }
                }
                throw error
            }
        }
        refreshTask = task
        try await task.value
        return true
    }

    // MARK: 便捷取值

    nonisolated static func dict(_ any: Any?) -> [String: Any] {
        (any as? [String: Any]) ?? [:]
    }

    nonisolated static func array(_ any: Any?, key: String? = nil) -> [[String: Any]] {
        let value: Any?
        if let key = key {
            value = (any as? [String: Any])?[key]
        } else {
            value = any
        }
        return objectRows(value) ?? []
    }

    nonisolated static func objectRows(_ value: Any?) -> [[String: Any]]? {
        if let rows = value as? [[String: Any]] { return rows }
        if let string = value as? String,
           let decoded = try? JSONSerialization.jsonObject(with: Data(string.utf8)) {
            return decoded as? [[String: Any]]
        }
        return nil
    }
    nonisolated static func str(_ d: [String: Any], _ k: String) -> String {
        if d[k] is NSNull { return "" }
        if let v = d[k] as? String { return v }
        if let v = d[k] { return String(describing: v) }
        return ""
    }
    nonisolated static func int(_ d: [String: Any], _ k: String) -> Int {
        if let v = d[k] as? Int { return v }
        if let s = d[k] as? String, let v = Int(s) { return v }
        return 0
    }

    /// 统一成功判定：服务端不同接口返回 {"code":1} / {"status":true} / {"suc":true} / {"success":true}
    nonisolated static func isOK(_ any: Any) -> Bool {
        let d = dict(any)
        if int(d, "code") == 1 { return true }
        for k in ["status", "suc", "success", "result"] {
            if let b = d[k] as? Bool, b { return true }
        }
        return false
    }

    nonisolated static func message(_ any: Any, fallback: String? = nil) -> String {
        let d = dict(any)
        for k in ["msg", "message", "error"] {
            let s = fallback == nil ? str(d, k) : (d[k] as? String ?? "")
            if !s.isEmpty && s != "null" { return s }
        }
        let defaultText = fallback ?? "操作失败，请稍后重试"
        let code = str(d, "code")
        return Int(code) == nil || isOK(any) || defaultText.isEmpty ? defaultText : "\(defaultText)（错误码 \(code)）"
    }
}

// MARK: - 登录

struct LoginResp {
    let token: String
    let userid: String
    let caption: String
    let bizid: String
    let roleIDs: [String]
    let totalLoginHours: String
    let lastLogin: String
}

extension Net {
    func login(user: String, password: String) async throws -> LoginResp {
        let loginAttempt = sessionID
        let session = try await authenticate(user: user, password: password)
        try Task.checkCancellation()
        guard sessionID == loginAttempt else { throw CancellationError() }
        clear()
        account = user
        sessionPassword = password
        apply(session)
        return session
    }

    private func authenticate(user: String, password: String) async throws -> LoginResp {
        let request = try jsonRequest("SIPAIIS_Base/j_spring_security_check", [
            "j_username": user, "j_password": password, "verCode": "64368180"
        ], includeToken: false)
        let any: Any
        do {
            any = try await send(request, notifyOnAuthFailure: false)
        } catch APIError.authenticationRequired {
            throw APIError.message("账号验证失败，请检查账号或密码")
        }
        let d = Net.dict(any)
        guard let t = d["Access_Token"] as? String, !t.isEmpty else {
            let reason = Net.message(d, fallback: "")
            throw APIError.message(reason.isEmpty ? "账号或密码错误" : reason)
        }
        let res = Net.dict(d["res"])
        let rolesArr = Net.array(res["roles"])
        let roleIDs = rolesArr.map { Net.str($0, "id") }.filter { !$0.isEmpty }
        let biz = rolesArr.map { Net.str($0, "bizid") }.first { !$0.isEmpty } ?? Net.str(res, "bizid")
        let hours = Double(Net.str(res, "totaltime")).flatMap { value in
            value.isFinite && value >= 0 ? String(format: "%.0f", value.rounded()) : nil
        } ?? ""
        return LoginResp(token: t, userid: Net.str(res, "id"),
                         caption: Net.str(res, "caption"), bizid: biz, roleIDs: roleIDs,
                         totalLoginHours: hours, lastLogin: Net.str(res, "lastlogintime"))
    }
}


private final class AttachmentDownloadDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        let original = task.originalRequest?.url
        let target = request.url
        completionHandler(target?.scheme == "https" && target?.host == original?.host
                          && target?.port == original?.port ? request : nil)
    }
}

/// 独立高并发附件下载引擎（6 路同源连接池 + 串行代理队列 + 节流下载进度 + 任务优先级动态调整 + 同源 HTTPS 重定向校验）
private final class AttachmentDownloadEngine: NSObject, URLSessionDownloadDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private final class Entry {
        let onProgress: (@Sendable (Double) -> Void)?
        var continuation: CheckedContinuation<(URL, URLResponse), Error>?
        var cancelledBeforeStart = false
        var lastReportedRatio: Double = -1.0
        var stagedURL: URL?
        var stageError: Error?

        init(onProgress: (@Sendable (Double) -> Void)?) {
            self.onProgress = onProgress
        }
    }

    private let lock = NSLock()
    private var entries: [Int: Entry] = [:]
    private let delegateQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.patrol.checkin.attachmentDownload"
        // URLSession 严格要求串行代理队列，确保 didFinishDownloadingTo 始终先于 didCompleteWithError 执行
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return q
    }()
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 25
        cfg.timeoutIntervalForResource = 60
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.urlCache = nil
        return URLSession(configuration: cfg, delegate: self, delegateQueue: delegateQueue)
    }()

    func invalidate() {
        session.invalidateAndCancel()
    }

    func download(
        _ request: URLRequest,
        priority: Float,
        onTaskCreated: (@MainActor (URLSessionDownloadTask) -> Void)?,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> (URL, URLResponse) {
        try Task.checkCancellation()
        let task = session.downloadTask(with: request)
        task.priority = priority
        let taskID = task.taskIdentifier
        let entry = Entry(onProgress: onProgress)
        lock.lock()
        entries[taskID] = entry
        lock.unlock()

        if let onTaskCreated {
            await onTaskCreated(task)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if entry.cancelledBeforeStart || Task.isCancelled {
                    entries.removeValue(forKey: taskID)
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                entry.continuation = continuation
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            lock.lock()
            entry.cancelledBeforeStart = true
            let shouldCancelTask = entry.continuation != nil
            lock.unlock()
            if shouldCancelTask {
                task.cancel()
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        let original = task.originalRequest?.url
        let target = request.url
        completionHandler(target?.scheme == "https" && target?.host == original?.host
                          && target?.port == original?.port ? request : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let ratio = min(0.99, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        lock.lock()
        guard let entry = entries[downloadTask.taskIdentifier] else {
            lock.unlock()
            return
        }
        let shouldEmit = entry.lastReportedRatio < 0 || (ratio - entry.lastReportedRatio) >= 0.04
        if shouldEmit { entry.lastReportedRatio = ratio }
        let cb = shouldEmit ? entry.onProgress : nil
        lock.unlock()
        cb?(ratio)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("att-stage-\(UUID().uuidString)")
        var movedURL: URL?
        var moveErr: Error?
        do {
            try FileManager.default.moveItem(at: location, to: staged)
            movedURL = staged
        } catch {
            moveErr = error
        }
        lock.lock()
        if let entry = entries[downloadTask.taskIdentifier] {
            entry.stagedURL = movedURL
            entry.stageError = moveErr
        } else if let movedURL {
            try? FileManager.default.removeItem(at: movedURL)
        }
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let entry = entries.removeValue(forKey: task.taskIdentifier)
        let continuation = entry?.continuation
        entry?.continuation = nil
        lock.unlock()
        guard let entry, let continuation else {
            if let staged = entry?.stagedURL { try? FileManager.default.removeItem(at: staged) }
            return
        }
        if let error {
            if let staged = entry.stagedURL { try? FileManager.default.removeItem(at: staged) }
            continuation.resume(throwing: error)
            return
        }
        if let stageError = entry.stageError {
            continuation.resume(throwing: stageError)
            return
        }
        if let staged = entry.stagedURL, let response = task.response {
            continuation.resume(returning: (staged, response))
        } else {
            continuation.resume(throwing: APIError.message("附件下载未完成"))
        }
    }
}
