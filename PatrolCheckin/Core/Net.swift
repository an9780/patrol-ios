import Foundation
import Network

// MARK: - 通用网络层

enum NetworkDiagnostic: Equatable, Sendable {
    case offline
    case dnsFailed
    case hostUnreachable
    case timedOut
    case connectionLost
    case tlsError(Int)
    case captivePortalOrMalformedHTML
    case serverError(statusCode: Int)
    case unknown(Int)

    var message: String {
        switch self {
        case .offline:
            return "当前无网络连接，请检查手机网络或 Wi-Fi 后重试"
        case .dnsFailed, .hostUnreachable:
            return "暂时无法连接服务器，请检查网络后重试"
        case .timedOut:
            return "服务器响应超时，请稍后重试"
        case .connectionLost:
            return "网络连接中断，请下拉或点击重试"
        case .tlsError:
            return "安全连接失败，请检查手机系统时间或网络环境"
        case .captivePortalOrMalformedHTML:
            return "服务器响应异常，请稍后重试"
        case .serverError(let code):
            switch code {
            case 408: return "服务器响应超时，请稍后重试"
            case 429: return "请求过于频繁，请稍后重试"
            case 500: return "服务器内部异常，请稍后重试"
            case 502, 503, 504: return "服务器暂时繁忙，请稍后重试"
            default: return "服务请求失败（HTTP \(code)）"
            }
        case .unknown:
            return "网络请求失败，请检查网络后重试"
        }
    }
}

enum APIError: LocalizedError {
    case message(String)
    case authenticationRequired
    case network(NetworkDiagnostic)

    var isUnconfirmedNetwork: Bool {
        if case .network = self { return true }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .message(let message): return message
        case .authenticationRequired: return "登录会话已失效，请重新登录"
        case .network(let diagnostic): return diagnostic.message
        }
    }
}

private func isBlockedSessionRedirect(_ target: URL?) -> Bool {
    guard let target else { return true }
    let low = target.path.lowercased()
    return low.contains("login") || low.contains("j_spring_security_check")
        || low.hasSuffix(".jsp") || low.hasSuffix(".html")
}

private final class SameOriginHTTPSRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let original = task.originalRequest?.url,
              let target = request.url,
              target.scheme?.lowercased() == "https",
              target.host == original.host,
              target.port == original.port,
              !(original.path.contains("j_spring_security_check")),
              !isBlockedSessionRedirect(target) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

private func isDisallowedAttachmentMIME(_ mimeType: String?) -> Bool {
    guard let raw = mimeType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
          !raw.isEmpty else {
        return false
    }
    return raw.hasPrefix("text/") || raw.contains("json") || raw.contains("html") || raw.contains("xml")
}

private final class NetPathMonitorBridge: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.patrol.checkin.netPathMonitor", qos: .utility)
    private let lock = NSLock()
    private var lastSignature: String?
    private var _isSatisfied = true
    private var started = false

    var isSatisfied: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isSatisfied
    }

    func start(onPathChanged: @escaping @Sendable () -> Void) {
        lock.lock()
        guard !started else {
            lock.unlock()
            return
        }
        started = true
        lock.unlock()

        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let satisfied = (path.status == .satisfied)
            let iface: String
            if path.usesInterfaceType(.wifi) { iface = "wifi" }
            else if path.usesInterfaceType(.cellular) { iface = "cell" }
            else if path.usesInterfaceType(.wiredEthernet) { iface = "wired" }
            else { iface = "other" }
            let sig = "\(satisfied ? "1" : "0")|\(iface)"
            self.lock.lock()
            let prev = self.lastSignature
            self.lastSignature = sig
            self._isSatisfied = satisfied
            self.lock.unlock()
            // 仅在网络接口切换（Wi-Fi ↔ 5G）或由断网恢复在线时重置空闲死连接池
            if let prev, prev != sig, satisfied {
                onPathChanged()
            }
        }
        monitor.start(queue: queue)
    }

    func stop() {
        monitor.cancel()
    }
}

private final class DataTaskCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false
    private var resumed = false

    func bind(_ newTask: URLSessionDataTask) -> Bool {
        lock.lock()
        if cancelled {
            lock.unlock()
            newTask.cancel()
            return false
        }
        task = newTask
        lock.unlock()
        return true
    }

    func claimResume() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed else { return false }
        resumed = true
        return true
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let active = task
        task = nil
        lock.unlock()
        active?.cancel()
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
    private let backgroundSession: URLSession
    private let bulkTransferSession: URLSession
    private let authSession: URLSession
    private let uploadSession: URLSession
    private let usesCustomSession: Bool
    private let attachmentEngine = AttachmentDownloadEngine()
    private let pathMonitor = NetPathMonitorBridge()
    private var refreshID = UUID()
    private(set) var activeForegroundRequestCount: Int = 0

    /// 供后台低优巡检/预取感知当前是否有前台用户请求正在执行，避免抢占慢服务器与下行带宽
    var hasActiveForegroundTraffic: Bool {
        activeForegroundRequestCount > 0
    }

    private final class SingleFlightEntry {
        let task: Task<Any, Error>
        var waiters: [UUID: CheckedContinuation<Any, Error>] = [:]
        var isFinished = false

        init(task: Task<Any, Error>) {
            self.task = task
        }
    }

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
    private var refreshWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var inFlightQueries: [String: SingleFlightEntry] = [:]
    private var lastSpeculativeRefreshAttempt: TimeInterval?
    private var lastAuthRefreshAttempt: TimeInterval?
    private var lastSuccessfulActivityUptime: TimeInterval = 0
    private var directTaskMaterialUnsupportedBases: Set<String> = []
    var onSessionExpired: (() -> Void)?

    init(session: URLSession? = nil, base: String = Net.server) {
        self.base = base.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if let session {
            self.session = session
            self.backgroundSession = session
            self.bulkTransferSession = session
            self.authSession = session
            self.uploadSession = session
            self.usesCustomSession = true
            return
        }
        let redirectDelegate = SameOriginHTTPSRedirectDelegate()
        // 前台交互专用热连接池（8 连接独占，绝不被后台巡检、监控批量探活或大附件下载堵死）
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 35
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: cfg, delegate: redirectDelegate, delegateQueue: nil)

        // 独立后台会话（6 连接，供监控在线探活快速并发且与前台 8 连接 API 池完全物理隔离；后台曲线巡检已限单路并避让探活）
        let bgCfg = URLSessionConfiguration.default
        bgCfg.timeoutIntervalForRequest = 15
        bgCfg.timeoutIntervalForResource = 35
        bgCfg.httpMaximumConnectionsPerHost = 6
        bgCfg.urlCache = nil
        bgCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.backgroundSession = URLSession(configuration: bgCfg, delegate: redirectDelegate, delegateQueue: nil)

        // 独立大包/附件传输会话（ArcGIS GeoJSON / 办公附件下载与 API 池物理隔离）
        let bulkCfg = URLSessionConfiguration.default
        bulkCfg.timeoutIntervalForRequest = 30
        bulkCfg.timeoutIntervalForResource = 120
        bulkCfg.httpMaximumConnectionsPerHost = 4
        bulkCfg.urlCache = nil
        bulkCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.bulkTransferSession = URLSession(configuration: bulkCfg, delegate: redirectDelegate, delegateQueue: nil)

        // 独立短超时认证会话：确保 401 静默续签绝不被慢查询排队阻塞
        let authCfg = URLSessionConfiguration.default
        authCfg.timeoutIntervalForRequest = 10
        authCfg.timeoutIntervalForResource = 15
        authCfg.httpMaximumConnectionsPerHost = 2
        authCfg.urlCache = nil
        authCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.authSession = URLSession(configuration: authCfg, delegate: redirectDelegate, delegateQueue: nil)

        let uploadCfg = URLSessionConfiguration.default
        uploadCfg.timeoutIntervalForRequest = 45
        uploadCfg.timeoutIntervalForResource = 180
        uploadCfg.httpMaximumConnectionsPerHost = 6
        uploadCfg.urlCache = nil
        uploadCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.uploadSession = URLSession(configuration: uploadCfg, delegate: redirectDelegate, delegateQueue: nil)
        self.usesCustomSession = false

        let apiPool = self.session
        let bgPool = self.backgroundSession
        let bulkPool = self.bulkTransferSession
        let authPool = self.authSession
        let upPool = self.uploadSession
        let engine = self.attachmentEngine
        // 使用 flush 而非 reset：仅回收失效空闲连接，绝不清空 HTTPCookieStorage.shared 引发无谓冷握手或 401 重登
        pathMonitor.start {
            apiPool.flush {}
            bgPool.flush {}
            bulkPool.flush {}
            authPool.flush {}
            upPool.flush {}
            engine.resetConnections()
        }
        engine.prewarm()
    }

    deinit {
        pathMonitor.stop()
        attachmentEngine.invalidate()
        if !usesCustomSession {
            session.finishTasksAndInvalidate()
            backgroundSession.finishTasksAndInvalidate()
            bulkTransferSession.finishTasksAndInvalidate()
            authSession.finishTasksAndInvalidate()
            uploadSession.finishTasksAndInvalidate()
        }
    }

    /// 回到前台且经过后台驻留时异步冲刷可能已失效的空闲 keep-alive 连接，防止首批请求撞 -1005 或半开死连（保留 Cookie）
    func handleForegroundResume(elapsed: TimeInterval) {
        guard !usesCustomSession, elapsed >= 15 else { return }
        session.flush {}
        backgroundSession.flush {}
        bulkTransferSession.flush {}
        authSession.flush {}
        uploadSession.flush {}
        attachmentEngine.resetConnections()
    }

    /// 供同源外部只读数据（如管网 ArcGIS GeoJSON）走独立大包会话，避免与前台页面 API 争抢连接
    func fetchRawData(
        _ request: URLRequest,
        priority: Float = URLSessionTask.defaultPriority
    ) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        let tracksForeground = priority >= URLSessionTask.defaultPriority
        if tracksForeground { activeForegroundRequestCount += 1 }
        defer {
            if tracksForeground { activeForegroundRequestCount = max(0, activeForegroundRequestCount - 1) }
        }
        return try await Self.performDataRequest(request, on: bulkTransferSession, priority: priority)
    }

    private func apply(_ session: LoginResp) {
        token = session.token
        userid = session.userid
        caption = session.caption
        bizid = session.bizid
        roleIDs = session.roleIDs
        tokenRevision += 1
        lastSuccessfulActivityUptime = ProcessInfo.processInfo.systemUptime
        if self === Net.shared {
            PersistedSession.updateFromLogin(session)
        }
    }

    private func failAllRefreshWaiters(with error: Error) {
        let waiters = refreshWaiters
        refreshWaiters.removeAll()
        for (_, cont) in waiters {
            cont.resume(throwing: error)
        }
    }

    private func succeedAllRefreshWaiters() {
        let waiters = refreshWaiters
        refreshWaiters.removeAll()
        for (_, cont) in waiters {
            cont.resume(returning: ())
        }
    }

    private func cancelAllInFlightQueries() {
        let entries = inFlightQueries
        inFlightQueries.removeAll()
        for (_, entry) in entries {
            entry.isFinished = true
            entry.task.cancel()
            let waiters = entry.waiters
            entry.waiters.removeAll()
            for (_, cont) in waiters {
                cont.resume(throwing: CancellationError())
            }
        }
    }

    func restorePersistedSession(_ persisted: PersistedSession) {
        sessionID = UUID()
        refreshTask?.cancel()
        refreshTask = nil
        failAllRefreshWaiters(with: CancellationError())
        cancelAllInFlightQueries()
        lastSpeculativeRefreshAttempt = nil
        lastAuthRefreshAttempt = nil
        lastSuccessfulActivityUptime = 0
        token = persisted.token
        userid = persisted.userid
        caption = persisted.caption
        bizid = persisted.bizid
        roleIDs = persisted.roleIDs
        account = persisted.user
        let allowRemembered = UserDefaults.standard.bool(forKey: "rememberPassword")
        if !persisted.password.isEmpty && allowRemembered {
            sessionPassword = persisted.password
        } else {
            // 延迟至真正遇到 401/会话续签时再异步读取钥匙串，避免冷启动首帧前在主线程同步阻塞 Keychain XPC
            sessionPassword = nil
        }
        tokenRevision += 1
    }

    func clear(preserveCookies: Bool = false) {
        sessionID = UUID()
        refreshTask?.cancel()
        refreshTask = nil
        failAllRefreshWaiters(with: CancellationError())
        cancelAllInFlightQueries()
        lastSpeculativeRefreshAttempt = nil
        lastAuthRefreshAttempt = nil
        lastSuccessfulActivityUptime = 0
        account = nil
        sessionPassword = nil
        roleIDs = []
        token = ""; userid = ""; caption = ""; bizid = ""
        if !preserveCookies, let storage = session.configuration.httpCookieStorage, let url = URL(string: base) {
            storage.cookies(for: url)?.forEach { storage.deleteCookie($0) }
        }
        if !usesCustomSession && !preserveCookies {
            session.flush {}
            backgroundSession.flush {}
            bulkTransferSession.flush {}
            authSession.flush {}
            uploadSession.flush {}
            attachmentEngine.resetConnections()
        }
        if self === Net.shared {
            directTaskMaterialUnsupportedBases.removeAll()
            AttachmentMediaCache.shared.clearMemoryCache()
            MaintainStore.clearCache()
            VideoCatalogScreen.clearSessionCaches(clearDisk: false)
            DiskSWRCache.shared.clearMemory()
            DispatchQueue.global(qos: .utility).async {
                URLCache.shared.removeAllCachedResponses()
            }
        }
    }

    func endSession() {
        guard !token.isEmpty else { clear(); return }
        var request = try? formRequest("SIPAIIS_Base/Login/logout.do", [:])
        request?.httpShouldHandleCookies = false
        clear()
        if let request {
            let ephemeral = URLSession(configuration: .ephemeral)
            let logoutTask = ephemeral.dataTask(with: request) { _, _, _ in
                ephemeral.finishTasksAndInvalidate()
            }
            logoutTask.resume()
        }
    }

    func updateSessionPassword(_ password: String, for user: String) {
        let trimmed = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard account == trimmed else { return }
        refreshID = UUID()
        refreshTask?.cancel()
        refreshTask = nil
        failAllRefreshWaiters(with: CancellationError())
        sessionPassword = password
        lastSpeculativeRefreshAttempt = nil
        lastAuthRefreshAttempt = nil
    }

    /// 密码修改成功后主动续签一次 token，避免紧随其后的巡检/上报写请求遇到 401 失效
    func refreshSessionAfterPasswordChange() async {
        let identity = sessionID
        let revision = tokenRevision
        _ = try? await restoreSession(identity: identity, revision: revision, speculative: false)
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
        guard !token.isEmpty else { throw APIError.authenticationRequired }
        guard !taskID.isEmpty else { throw APIError.message("缺少工单任务编号，无法上传附件") }
        let access = file.startAccessingSecurityScopedResource()
        defer { if access { file.stopAccessingSecurityScopedResource() } }
        let attributes: URLResourceValues
        do {
            attributes = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        } catch {
            throw APIError.message("无法读取所选附件，请重新选择")
        }
        guard attributes.isRegularFile == true, let size = attributes.fileSize, size > 0 else {
            throw APIError.message("所选附件不是可读取的文件")
        }
        let bucket = "taskmaterial"
        let table = "tb_common_file"
        let task = "SIPAIIS_Base/base/minioTask"
        let id = identifier.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let chunkSize = 5 * 1024 * 1024
        let partCount = (size - 1) / chunkSize + 1
        let initReq = try jsonRequest(task, ["bucketName": bucket, "identifier": id,
            "fileName": file.lastPathComponent, "chunkSize": chunkSize, "totalSize": size], includeToken: true)
        let initialized = try await sendUploadWithAuthRecovery(initReq)
        let record = Self.dict(Self.dict(Self.dict(initialized)["result"])["taskRecord"])
        guard Self.int(record, "chunkNum") == partCount else {
            throw APIError.message(Self.message(initialized, fallback: "无法初始化附件上传，请重试"))
        }
        for part in 1...partCount {
            try Task.checkCancellation()
            guard sessionID == identity else { throw APIError.authenticationRequired }
            let offset = UInt64((part - 1) * chunkSize)
            let expectedBytes = min(chunkSize, size - (part - 1) * chunkSize)
            let bytes = try await Task.detached(priority: .userInitiated) { () throws -> Data in
                do {
                    let chunkHandle = try FileHandle(forReadingFrom: file)
                    defer { try? chunkHandle.close() }
                    try chunkHandle.seek(toOffset: offset)
                    guard let data = try chunkHandle.read(upToCount: expectedBytes), data.count == expectedBytes else {
                        throw APIError.message("读取附件分片失败")
                    }
                    return data
                } catch let api as APIError {
                    throw api
                } catch {
                    throw APIError.message("读取附件分片失败，请重试")
                }
            }.value

            func resolvePartTarget() async throws -> URL {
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
                return target
            }

            func uploadPart(to target: URL) async throws -> Int {
                var request = URLRequest(url: target)
                request.httpMethod = "PUT"
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                request.setValue(token, forHTTPHeaderField: "token")
                activeForegroundRequestCount += 1
                defer { activeForegroundRequestCount = max(0, activeForegroundRequestCount - 1) }
                do {
                    let (_, response) = try await uploadSession.upload(for: request, from: bytes, delegate: NoUploadRedirect())
                    return (response as? HTTPURLResponse)?.statusCode ?? 0
                } catch {
                    throw Self.friendlyNetworkError(error)
                }
            }

            let target = try await resolvePartTarget()
            let preUploadRev = tokenRevision
            var code = try await uploadPart(to: target)
            if code == 401 || code == 403 || code == 302 {
                let recovered: Bool
                do {
                    recovered = try await restoreSession(identity: identity, revision: preUploadRev, speculative: code != 401)
                } catch is CancellationError {
                    throw CancellationError()
                } catch where Self.isUnconfirmedNetworkError(error) {
                    throw Self.friendlyNetworkError(error)
                } catch {
                    recovered = false
                }
                try Task.checkCancellation()
                guard sessionID == identity else { throw CancellationError() }
                if recovered {
                    let freshTarget = try await resolvePartTarget()
                    code = try await uploadPart(to: freshTarget)
                } else if code == 401 {
                    notifySessionExpiredIfNeeded(identity: identity)
                    throw APIError.authenticationRequired
                }
            }
            guard (200...299).contains(code) else {
                if code == 401 {
                    notifySessionExpiredIfNeeded(identity: identity)
                    throw APIError.authenticationRequired
                }
                throw APIError.message("附件第 \(part) 片上传失败")
            }
        }
        try Task.checkCancellation()
        guard sessionID == identity else { throw APIError.authenticationRequired }
        let mergeReq = try jsonRequest("\(task)/merge", ["bucketName": bucket, "identifier": id,
            "masterId": taskID, "tableName": table], includeToken: true)
        let merged = try await sendUploadWithAuthRecovery(mergeReq)
        let payload = Self.dict(merged)
        guard Self.str(payload, "code") == "1", let result = payload["result"], !(result is NSNull),
              !String(describing: result).isEmpty else {
            throw APIError.message(Self.message(merged, fallback: "附件上传未完成，请重试"))
        }
    }

    /// 直接上传内存中的图片数据至工单 MinIO，免去写临时文件再读回再删除的磁盘往返
    func uploadWorkOrderAttachmentData(_ data: Data, filename: String, identifier: UUID, taskID: String) async throws {
        let identity = sessionID
        guard !token.isEmpty else { throw APIError.authenticationRequired }
        guard !taskID.isEmpty else { throw APIError.message("缺少工单任务编号，无法上传附件") }
        let size = data.count
        guard size > 0 else { throw APIError.message("所选附件为空，无法上传") }
        let bucket = "taskmaterial"
        let table = "tb_common_file"
        let task = "SIPAIIS_Base/base/minioTask"
        let id = identifier.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let chunkSize = 5 * 1024 * 1024
        let partCount = (size - 1) / chunkSize + 1
        let initReq = try jsonRequest(task, ["bucketName": bucket, "identifier": id,
            "fileName": filename, "chunkSize": chunkSize, "totalSize": size], includeToken: true)
        let initialized = try await sendUploadWithAuthRecovery(initReq)
        let record = Self.dict(Self.dict(Self.dict(initialized)["result"])["taskRecord"])
        guard Self.int(record, "chunkNum") == partCount else {
            throw APIError.message(Self.message(initialized, fallback: "无法初始化附件上传，请重试"))
        }
        for part in 1...partCount {
            try Task.checkCancellation()
            guard sessionID == identity else { throw APIError.authenticationRequired }
            let start = (part - 1) * chunkSize
            let end = min(size, start + chunkSize)
            let bytes = data.subdata(in: start..<end)

            func resolvePartTarget() async throws -> URL {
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
                return target
            }

            func uploadPart(to target: URL) async throws -> Int {
                var request = URLRequest(url: target)
                request.httpMethod = "PUT"
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                request.setValue(token, forHTTPHeaderField: "token")
                activeForegroundRequestCount += 1
                defer { activeForegroundRequestCount = max(0, activeForegroundRequestCount - 1) }
                do {
                    let (_, response) = try await uploadSession.upload(for: request, from: bytes, delegate: NoUploadRedirect())
                    return (response as? HTTPURLResponse)?.statusCode ?? 0
                } catch {
                    throw Self.friendlyNetworkError(error)
                }
            }

            let target = try await resolvePartTarget()
            let preUploadRev = tokenRevision
            var code = try await uploadPart(to: target)
            if code == 401 || code == 403 || code == 302 {
                let recovered: Bool
                do {
                    recovered = try await restoreSession(identity: identity, revision: preUploadRev, speculative: code != 401)
                } catch is CancellationError {
                    throw CancellationError()
                } catch where Self.isUnconfirmedNetworkError(error) {
                    throw Self.friendlyNetworkError(error)
                } catch {
                    recovered = false
                }
                try Task.checkCancellation()
                guard sessionID == identity else { throw CancellationError() }
                if recovered {
                    let freshTarget = try await resolvePartTarget()
                    code = try await uploadPart(to: freshTarget)
                } else if code == 401 {
                    notifySessionExpiredIfNeeded(identity: identity)
                    throw APIError.authenticationRequired
                }
            }
            guard (200...299).contains(code) else {
                if code == 401 {
                    notifySessionExpiredIfNeeded(identity: identity)
                    throw APIError.authenticationRequired
                }
                throw APIError.message("附件第 \(part) 片上传失败")
            }
        }
        try Task.checkCancellation()
        guard sessionID == identity else { throw APIError.authenticationRequired }
        let mergeReq = try jsonRequest("\(task)/merge", ["bucketName": bucket, "identifier": id,
            "masterId": taskID, "tableName": table], includeToken: true)
        let merged = try await sendUploadWithAuthRecovery(mergeReq)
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
        guard let url = URL(string: base + "/" + path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) else {
            throw APIError.message("服务地址无效")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if !token.isEmpty { req.setValue(token, forHTTPHeaderField: "token") }
        req.httpBody = body
        return try await sendUploadWithAuthRecovery(req, acceptsPlainSuccess: acceptsPlainSuccess)
    }

    /// 附件/照片上传在进入业务控制器前的鉴权闸门被拒绝（401 / 10002 / 未说明原因的 10001 / 登录页 HTML）时，
    /// 静默续签并重试一次，避免用户在弱网/长时间编辑后丢失尚未上传的照片与表单。
    private func sendUploadWithAuthRecovery(_ req: URLRequest, acceptsPlainSuccess: Bool = false) async throws -> Any {
        let identity = sessionID
        let revision = tokenRevision
        var definitelyExpired = false
        var originalResponse: Any?
        var originalError: Error?
        do {
            let resp = try await send(req, acceptsPlainSuccess: acceptsPlainSuccess,
                                      notifyOnAuthFailure: false, using: uploadSession)
            try Task.checkCancellation()
            guard identity == sessionID else { throw CancellationError() }
            if Self.explicitlyExpired(resp) {
                definitelyExpired = true
            } else if Self.isUnexplained10001(Self.dict(resp)) {
                originalResponse = resp
            } else {
                return resp
            }
        } catch APIError.authenticationRequired {
            definitelyExpired = true
        } catch let err as APIError {
            if case .network(.captivePortalOrMalformedHTML) = err {
                originalError = err
            } else {
                throw err
            }
        }

        try Task.checkCancellation()
        let recovered: Bool
        do {
            recovered = try await restoreSession(identity: identity, revision: revision, speculative: !definitelyExpired)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Self.isUnconfirmedNetworkError(error) {
                throw originalError ?? error
            }
            recovered = false
        }
        try Task.checkCancellation()
        guard identity == sessionID else { throw CancellationError() }
        guard recovered else {
            if let originalError, !definitelyExpired { throw originalError }
            if let originalResponse, !definitelyExpired {
                throw APIError.message(Self.message(originalResponse, fallback: "上传失败，请重试"))
            }
            notifySessionExpiredIfNeeded(identity: identity)
            throw APIError.authenticationRequired
        }
        var retry = req
        if !token.isEmpty { retry.setValue(token, forHTTPHeaderField: "token") }
        return try await send(retry, acceptsPlainSuccess: acceptsPlainSuccess,
                              notifyOnAuthFailure: true, using: uploadSession)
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
        form.keys.sorted().map { k in
            let v = form[k] ?? ""
            let ek = k.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? k
            let ev = String(describing: v)
                .addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? v
            return "\(ek)=\(ev)"
        }
        .joined(separator: "&")
        .data(using: .utf8) ?? Data()
    }

    private func formRequest(_ path: String, _ form: [String: String], timeoutInterval: TimeInterval? = nil) throws -> URLRequest {
        guard let url = URL(string: base + "/" + path) else { throw APIError.message("服务地址无效") }
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if let timeoutInterval { req.timeoutInterval = timeoutInterval }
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
    func query(
        _ path: String,
        _ form: [String: String] = [:],
        background: Bool = false,
        timeoutInterval: TimeInterval? = nil,
        allowSpeculativeRelogin: Bool = true,
        retryOnConnectionLost: Bool = true
    ) async throws -> Any {
        try await sendQuery(
            try formRequest(path, form, timeoutInterval: timeoutInterval),
            background: background,
            allowSpeculativeRelogin: allowSpeculativeRelogin,
            retryOnConnectionLost: retryOnConnectionLost
        )
    }

    private func jsonRequest(_ path: String, _ json: Any, includeToken: Bool, timeoutInterval: TimeInterval? = nil) throws -> URLRequest {
        guard let url = URL(string: base + "/" + path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) else {
            throw APIError.message("服务地址无效")
        }
        guard JSONSerialization.isValidJSONObject(json) else {
            throw APIError.message("请求数据格式异常")
        }
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if let timeoutInterval { req.timeoutInterval = timeoutInterval }
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        if includeToken && !token.isEmpty { req.setValue(token, forHTTPHeaderField: "token") }
        do {
            var options: JSONSerialization.WritingOptions = []
            if #available(iOS 11.0, *) { options.insert(.sortedKeys) }
            req.httpBody = try JSONSerialization.data(withJSONObject: json, options: options)
        } catch {
            throw APIError.message("请求数据序列化失败")
        }
        return req
    }

    /// JSON 提交（仅登录等少数接口）
    func postJSON(_ path: String, _ json: [String: Any], acceptsPlainSuccess: Bool = false) async throws -> Any {
        try await send(jsonRequest(path, json, includeToken: true), acceptsPlainSuccess: acceptsPlainSuccess)
    }

    func queryJSON(
        _ path: String,
        _ json: [String: Any],
        background: Bool = false,
        timeoutInterval: TimeInterval? = nil,
        allowSpeculativeRelogin: Bool = true,
        retryOnConnectionLost: Bool = true
    ) async throws -> Any {
        try await sendQuery(
            jsonRequest(path, json, includeToken: true, timeoutInterval: timeoutInterval),
            background: background,
            allowSpeculativeRelogin: allowSpeculativeRelogin,
            retryOnConnectionLost: retryOnConnectionLost
        )
    }

    func postJSONArray(_ path: String, _ rows: [[String: Any]]) async throws -> Any {
        try await send(jsonRequest(path, rows, includeToken: true))
    }

    private func getRequest(_ path: String, _ fields: [String: String], timeoutInterval: TimeInterval? = nil) throws -> URLRequest {
        guard var components = URLComponents(string: base + "/" + path) else {
            throw APIError.message("服务地址无效")
        }
        if !fields.isEmpty {
            components.queryItems = fields.keys.sorted().map { URLQueryItem(name: $0, value: fields[$0]) }
        }
        guard let url = components.url else { throw APIError.message("请求参数无效") }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let timeoutInterval { request.timeoutInterval = timeoutInterval }
        if !token.isEmpty { request.setValue(token, forHTTPHeaderField: "token") }
        return request
    }

    func get(_ path: String, _ fields: [String: String]) async throws -> Any {
        try await send(try getRequest(path, fields))
    }

    func getQuery(
        _ path: String,
        _ fields: [String: String],
        background: Bool = false,
        timeoutInterval: TimeInterval? = nil,
        allowSpeculativeRelogin: Bool = true,
        retryOnConnectionLost: Bool = true
    ) async throws -> Any {
        try await sendQuery(
            try getRequest(path, fields, timeoutInterval: timeoutInterval),
            background: background,
            allowSpeculativeRelogin: allowSpeculativeRelogin,
            retryOnConnectionLost: retryOnConnectionLost
        )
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

    func attachmentRequest(for source: RemoteAttachmentSource, preferDirectTaskMaterial: Bool = true) throws -> URLRequest {
        switch source {
        case .knowledge(let path):
            var req = try getRequest("SIPAIIS_Base/base/download.do",
                                     ["fileName": path, "nameSpace": "knowledgefile"])
            req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            return req
        case .workOrder(let path, let namespace):
            if preferDirectTaskMaterial
                && namespace.lowercased() == "taskmaterial"
                && !directTaskMaterialUnsupportedBases.contains(base),
               let direct = try? attachmentRequest(for: .taskMaterial(path: path), preferDirectTaskMaterial: false) {
                return direct
            }
            var req = try getRequest("SIPAIIS_Base/base/download.do",
                                     ["fileName": path, "nameSpace": namespace, "ng": ""])
            req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            return req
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
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            if !token.isEmpty { request.setValue(token, forHTTPHeaderField: "token") }
            return request
        }
    }

    /// 并发高速附件下载通道（支持优先级插队、流式渐进图预览、瞬断重试、401/HTML 静默续签与单次原子落盘）
    func downloadAttachmentToFile(
        source: RemoteAttachmentSource,
        destinationURL: URL,
        priority: Float = URLSessionTask.defaultPriority,
        timeoutInterval: TimeInterval? = nil,
        streamingPreview: Bool = false,
        onTaskCreated: (@Sendable (URLSessionTask) -> Void)? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        onProgressiveData: (@Sendable (Data) -> Void)? = nil
    ) async throws -> URL {
        var request = try attachmentRequest(for: source)
        if let timeoutInterval {
            request.timeoutInterval = timeoutInterval
        } else if priority < URLSessionTask.highPriority {
            request.timeoutInterval = 15
        }
        let identity = sessionID
        let revision = tokenRevision
        let tracksForeground = priority >= 0.45
        if tracksForeground { activeForegroundRequestCount += 1 }
        defer {
            if tracksForeground { activeForegroundRequestCount = max(0, activeForegroundRequestCount - 1) }
        }

        func performOnce(_ req: URLRequest) async throws -> (URL?, URLResponse, Bool) {
            if usesCustomSession {
                do {
                    let (url, resp) = try await session.download(for: req, delegate: AttachmentDownloadDelegate())
                    return (url, resp, false)
                } catch {
                    throw Self.friendlyNetworkError(error)
                }
            }
            do {
                if streamingPreview && onProgressiveData != nil {
                    return try await attachmentEngine.downloadImageStreaming(
                        req,
                        destinationURL: destinationURL,
                        priority: priority,
                        onTaskCreated: onTaskCreated,
                        onProgress: onProgress,
                        onProgressiveData: onProgressiveData
                    )
                }
                return try await attachmentEngine.download(
                    req,
                    destinationURL: destinationURL,
                    priority: priority,
                    onTaskCreated: onTaskCreated,
                    onProgress: onProgress
                )
            } catch {
                throw Self.friendlyNetworkError(error)
            }
        }

        func performDownload(_ req: URLRequest) async throws -> (URL?, URLResponse, Bool) {
            var activeReq = req
            do {
                let first = try await performOnce(activeReq)
                // 对直连 /taskmaterial/ 偶发 404 的工单附件，自动兼容回退至 download.do；
                // 若回退成功返回 200 合法附件，记忆当前服务不支持直连路径，避免后续照片重复浪费一次 404 往返
                if case .workOrder(_, let ns) = source,
                   ns.lowercased() == "taskmaterial",
                   !directTaskMaterialUnsupportedBases.contains(base),
                   let http = first.1 as? HTTPURLResponse, http.statusCode == 404,
                   var fallbackReq = try? attachmentRequest(for: source, preferDirectTaskMaterial: false) {
                    if let staged = first.0, !first.2 {
                        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: staged) }
                    }
                    fallbackReq.timeoutInterval = req.timeoutInterval
                    activeReq = fallbackReq
                    let fallbackResult = try await performOnce(activeReq)
                    if let fbHTTP = fallbackResult.1 as? HTTPURLResponse,
                       fbHTTP.statusCode == 200,
                       !isDisallowedAttachmentMIME(fbHTTP.mimeType) {
                        directTaskMaterialUnsupportedBases.insert(base)
                    }
                    return fallbackResult
                }
                // 对 502/503/504 网关短暂抖动自动快速重试一次
                if let http = first.1 as? HTTPURLResponse,
                   (http.statusCode == 502 || http.statusCode == 503 || http.statusCode == 504) {
                    if let staged = first.0, !first.2 {
                        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: staged) }
                    }
                    try await Task.sleep(nanoseconds: 180_000_000)
                    try Task.checkCancellation()
                    guard identity == sessionID else { throw CancellationError() }
                    var retryReq = activeReq
                    if !token.isEmpty { retryReq.setValue(token, forHTTPHeaderField: "token") }
                    return try await performOnce(retryReq)
                }
                return first
            } catch let api as APIError {
                let retryable: Bool
                switch api {
                case .network(.connectionLost), .network(.timedOut):
                    retryable = true
                default:
                    retryable = false
                }
                if retryable {
                    try await Task.sleep(nanoseconds: 160_000_000)
                    try Task.checkCancellation()
                    guard identity == sessionID else { throw CancellationError() }
                    var freshReq = activeReq
                    if !token.isEmpty { freshReq.setValue(token, forHTTPHeaderField: "token") }
                    return try await performOnce(freshReq)
                }
                throw api
            }
        }

        func commitStagedFile(_ stagedURL: URL) async throws -> URL {
            let dest = destinationURL
            do {
                try await Task.detached(priority: .userInitiated) {
                    let fm = FileManager.default
                    let parent = dest.deletingLastPathComponent()
                    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                    let size = (try? stagedURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                    guard size > 0 else {
                        try? fm.removeItem(at: stagedURL)
                        throw APIError.message("服务器返回空附件")
                    }
                    if fm.fileExists(atPath: dest.path) {
                        _ = try fm.replaceItemAt(dest, withItemAt: stagedURL)
                    } else {
                        try fm.moveItem(at: stagedURL, to: dest)
                    }
                }.value
                onProgress?(1.0)
                return dest
            } catch let api as APIError {
                throw api
            } catch {
                Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: stagedURL) }
                throw APIError.message("保存附件缓存失败，请检查存储空间后重试")
            }
        }

        func inspectJSONError(at fileURL: URL?) async -> (isAuthExpired: Bool, isExplicit: Bool, message: String?) {
            guard let fileURL else { return (true, false, nil) }
            return await Task.detached(priority: .utility) {
                guard let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
                      size > 0, size <= 64 * 1024,
                      let data = try? Data(contentsOf: fileURL),
                      let obj = try? JSONSerialization.jsonObject(with: data) else {
                    return (true, false, nil)
                }
                if Self.explicitlyExpired(obj) {
                    return (true, true, nil)
                }
                if Self.isUnexplained10001(Self.dict(obj)) {
                    return (true, false, nil)
                }
                let msg = Self.message(obj, fallback: "")
                return (false, false, msg.isEmpty ? nil : msg)
            }.value
        }

        let (staged, response, committedDirectly) = try await performDownload(request)
        if committedDirectly, let staged {
            onProgress?(1.0)
            return staged
        }
        if let staged, let http = response as? HTTPURLResponse, http.statusCode == 200,
           !isDisallowedAttachmentMIME(http.mimeType) {
            return try await commitStagedFile(staged)
        }
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        let mimeType = ((response as? HTTPURLResponse)?.mimeType ?? "").lowercased()
        let locationHeader = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location")
        let blockedRedirect = (statusCode == 302 || statusCode == 303)
            && isBlockedSessionRedirect(locationHeader.flatMap { URL(string: $0, relativeTo: request.url) })
        var definitelyExpired = (statusCode == 401) || blockedRedirect
        var maybeExpired = statusCode == 401 || statusCode == 403 || statusCode == 302 || statusCode == 303
            || (statusCode == 200 && (mimeType.contains("html") || mimeType.hasPrefix("text/")))
        var businessErrorMessage: String? = nil
        if statusCode == 200 && (mimeType.contains("json") || mimeType.hasPrefix("text/")) {
            let inspected = await inspectJSONError(at: staged)
            maybeExpired = inspected.isAuthExpired
            definitelyExpired = definitelyExpired || inspected.isExplicit
            businessErrorMessage = inspected.message
        }
        if let staged {
            Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: staged) }
        }
        if let businessErrorMessage, !maybeExpired {
            throw APIError.message(businessErrorMessage)
        }
        if maybeExpired {
            try Task.checkCancellation()
            let recovered: Bool
            do {
                recovered = try await restoreSession(identity: identity, revision: revision, speculative: !definitelyExpired)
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
                let (retryStaged, retryResp, retryCommitted) = try await performDownload(retry)
                if retryCommitted, let retryStaged {
                    onProgress?(1.0)
                    return retryStaged
                }
                if let retryStaged, let retryHTTP = retryResp as? HTTPURLResponse, retryHTTP.statusCode == 200,
                   !isDisallowedAttachmentMIME(retryHTTP.mimeType) {
                    return try await commitStagedFile(retryStaged)
                }
                let retryCode = (retryResp as? HTTPURLResponse)?.statusCode ?? 0
                let retryMime = ((retryResp as? HTTPURLResponse)?.mimeType ?? "").lowercased()
                var retryExplicitExpired = (retryCode == 401)
                var retryBizMsg: String? = nil
                if retryCode == 200 && (retryMime.contains("json") || retryMime.hasPrefix("text/")) {
                    let inspected = await inspectJSONError(at: retryStaged)
                    retryExplicitExpired = retryExplicitExpired || inspected.isExplicit
                    retryBizMsg = inspected.message
                }
                if let retryStaged {
                    Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: retryStaged) }
                }
                if retryExplicitExpired {
                    notifySessionExpiredIfNeeded(identity: identity)
                    throw APIError.authenticationRequired
                }
                if let retryBizMsg, !retryBizMsg.isEmpty {
                    throw APIError.message(retryBizMsg)
                }
            } else if definitelyExpired {
                notifySessionExpiredIfNeeded(identity: identity)
                throw APIError.authenticationRequired
            }
        }
        if statusCode >= 400 {
            throw Self.friendlyHTTPStatus(statusCode)
        }
        throw APIError.message("服务器未返回可下载的附件")
    }

    private func downloadAttachment(_ request: URLRequest, displayName: String) async throws -> URL {
        let identity = sessionID
        let revision = tokenRevision
        activeForegroundRequestCount += 1
        defer { activeForegroundRequestCount = max(0, activeForegroundRequestCount - 1) }

        func inspectDownloadedJSONError(at fileURL: URL) async -> (isAuthExpired: Bool, isExplicit: Bool, message: String?) {
            await Task.detached(priority: .userInitiated) {
                let fileSize = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                guard fileSize > 0, fileSize <= 64 * 1024 else {
                    return (false, false, nil)
                }
                guard let data = try? Data(contentsOf: fileURL),
                      let obj = try? JSONSerialization.jsonObject(with: data) else {
                    return (true, false, nil)
                }
                if Self.explicitlyExpired(obj) {
                    return (true, true, nil)
                }
                if Self.isUnexplained10001(Self.dict(obj)) {
                    return (true, false, nil)
                }
                let msg = Self.message(obj, fallback: "")
                return (false, false, msg.isEmpty ? nil : msg)
            }.value
        }

        func moveOffMain(_ tempURL: URL) async throws -> URL {
            try await Task.detached(priority: .userInitiated) {
                try Self.moveDownloadedAttachment(tempURL, displayName: displayName)
            }.value
        }

        let temporary: URL
        let response: URLResponse
        do {
            (temporary, response) = try await bulkTransferSession.download(for: request, delegate: AttachmentDownloadDelegate())
        } catch {
            throw Self.friendlyNetworkError(error)
        }
        if let http = response as? HTTPURLResponse, http.statusCode == 200,
           !isDisallowedAttachmentMIME(http.mimeType) {
            return try await moveOffMain(temporary)
        }
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        let mimeType = ((response as? HTTPURLResponse)?.mimeType ?? "").lowercased()
        var definitelyExpired = (statusCode == 401)
        var maybeExpired = statusCode == 401 || statusCode == 403 || statusCode == 302 || statusCode == 303
            || (statusCode == 200 && (mimeType.contains("html") || mimeType.hasPrefix("text/")))
        var businessErrorMessage: String? = nil
        if statusCode == 200 && (mimeType.contains("json") || mimeType.hasPrefix("text/")) {
            let inspected = await inspectDownloadedJSONError(at: temporary)
            maybeExpired = inspected.isAuthExpired
            definitelyExpired = definitelyExpired || inspected.isExplicit
            businessErrorMessage = inspected.message
        }
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: temporary) }
        if let businessErrorMessage, !maybeExpired {
            throw APIError.message(businessErrorMessage)
        }
        if maybeExpired {
            try Task.checkCancellation()
            let recovered: Bool
            do {
                recovered = try await restoreSession(identity: identity, revision: revision, speculative: !definitelyExpired)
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
                    (retryTemp, retryResp) = try await bulkTransferSession.download(for: retry, delegate: AttachmentDownloadDelegate())
                } catch {
                    throw Self.friendlyNetworkError(error)
                }
                if let retryHTTP = retryResp as? HTTPURLResponse, retryHTTP.statusCode == 200,
                   !isDisallowedAttachmentMIME(retryHTTP.mimeType) {
                    return try await moveOffMain(retryTemp)
                }
                let retryCode = (retryResp as? HTTPURLResponse)?.statusCode ?? 0
                let retryMime = ((retryResp as? HTTPURLResponse)?.mimeType ?? "").lowercased()
                var retryExplicit = (retryCode == 401)
                var retryBizMsg: String? = nil
                if retryCode == 200 && (retryMime.contains("json") || retryMime.hasPrefix("text/")) {
                    let inspected = await inspectDownloadedJSONError(at: retryTemp)
                    retryExplicit = retryExplicit || inspected.isExplicit
                    retryBizMsg = inspected.message
                }
                Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: retryTemp) }
                if retryExplicit {
                    notifySessionExpiredIfNeeded(identity: identity)
                    throw APIError.authenticationRequired
                }
                if let retryBizMsg, !retryBizMsg.isEmpty {
                    throw APIError.message(retryBizMsg)
                }
            } else if definitelyExpired {
                notifySessionExpiredIfNeeded(identity: identity)
                throw APIError.authenticationRequired
            }
        }
        if statusCode >= 400 {
            throw Self.friendlyHTTPStatus(statusCode)
        }
        throw APIError.message("服务器未返回可下载的附件")
    }

    nonisolated private static func moveDownloadedAttachment(_ temporary: URL, displayName: String) throws -> URL {
        let name = displayName.split(whereSeparator: { $0 == "/" || $0.asciiValue == 92 }).last.map(String.init)
        let safeName = name.flatMap { $0.isEmpty || $0 == "." || $0 == ".." ? nil : $0 } ?? "附件"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PatrolQuickLookTemp", isDirectory: true)
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(safeName)
            try FileManager.default.moveItem(at: temporary, to: url)
            return url
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw APIError.message("保存下载附件失败，请检查存储空间")
        }
    }

    private func notifySessionExpiredIfNeeded(identity: UUID) {
        guard identity == sessionID else { return }
        onSessionExpired?()
    }

    nonisolated static func isUnconfirmedNetworkError(_ error: Error) -> Bool {
        if error is URLError { return true }
        if case APIError.network = error { return true }
        if case let APIError.message(msg) = error {
            return msg.contains("超时") || msg.contains("网络连接中断") || msg.contains("无法连接服务器")
                || msg.contains("无网络连接") || msg.contains("网络请求失败")
                || msg.contains("安全连接失败") || msg.contains("请求过于频繁")
                || msg.contains("服务器暂时繁忙") || msg.contains("服务器内部异常")
                || msg.contains("服务器无响应") || msg.contains("服务器响应异常")
        }
        return false
    }

    nonisolated static func friendlyNetworkError(_ error: Error) -> Error {
        if error is CancellationError { return error }
        if case APIError.network = error { return error }
        guard let urlError = error as? URLError else { return error }
        switch urlError.code {
        case .cancelled:
            return CancellationError()
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
            return APIError.network(.offline)
        case .timedOut:
            return APIError.network(.timedOut)
        case .networkConnectionLost:
            return APIError.network(.connectionLost)
        case .cannotFindHost, .dnsLookupFailed:
            return APIError.network(.dnsFailed)
        case .cannotConnectToHost:
            return APIError.network(.hostUnreachable)
        case .secureConnectionFailed, .serverCertificateUntrusted,
             .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot, .clientCertificateRejected,
             .appTransportSecurityRequiresSecureConnection:
            return APIError.network(.tlsError(urlError.errorCode))
        default:
            return APIError.network(.unknown(urlError.errorCode))
        }
    }

    private static func friendlyHTTPStatus(_ statusCode: Int) -> APIError {
        switch statusCode {
        case 403: return .message("当前账号无访问权限（403）")
        case 404: return .message("服务接口不存在（404）")
        case 408, 429, 500...599:
            return .network(.serverError(statusCode: statusCode))
        default:
            return .message("服务请求失败（HTTP \(statusCode)）")
        }
    }

    private enum DetachedFetchOutcome: @unchecked Sendable {
        case ok(Any, explicitlyExpired: Bool, unexplained10001: Bool)
        case authExpired
        case redirected
        case httpError(statusCode: Int, serverMsg: String?)
        case malformed
    }

    /// 结构化可取消底层网络请求：父 Task 取消在 <1ms 内中止 URLSessionDataTask，并支持设置 HTTP/2 流与连接池优先级
    nonisolated private static func performDataRequest(
        _ req: URLRequest,
        on activeSession: URLSession,
        priority: Float
    ) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        let box = DataTaskCancelBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = activeSession.dataTask(with: req) { data, response, error in
                    guard box.claimResume() else { return }
                    if let error {
                        continuation.resume(throwing: Self.friendlyNetworkError(error))
                        return
                    }
                    guard let response else {
                        continuation.resume(throwing: APIError.network(.captivePortalOrMalformedHTML))
                        return
                    }
                    continuation.resume(returning: (data ?? Data(), response))
                }
                task.priority = priority
                if box.bind(task) {
                    task.resume()
                } else if box.claimResume() {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    /// 脱离 @MainActor 在协作线程池完成 HTTP 收发、JSON 解码与过期判定，彻底消除主线程解析阻塞与取消断链
    nonisolated private static func executeAndDecode(
        _ req: URLRequest,
        on activeSession: URLSession,
        priority: Float,
        acceptsPlainSuccess: Bool
    ) async throws -> DetachedFetchOutcome {
        let (data, resp) = try await performDataRequest(req, on: activeSession, priority: priority)
        try Task.checkCancellation()
        guard let http = resp as? HTTPURLResponse else {
            return .malformed
        }
        if http.statusCode == 401 {
            return .authExpired
        }
        if http.statusCode == 302 || http.statusCode == 303 {
            let loc = http.value(forHTTPHeaderField: "Location")
            if let loc, isBlockedSessionRedirect(URL(string: loc, relativeTo: req.url)) {
                return .authExpired
            }
            return .redirected
        }
        guard http.statusCode == 200 else {
            if let decoded = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
                if Self.explicitlyExpired(decoded) {
                    return .authExpired
                }
                let serverMsg = Self.message(decoded, fallback: "")
                if !serverMsg.isEmpty && !Self.isGenericEnglishHTTPPhrase(serverMsg) {
                    return .httpError(statusCode: http.statusCode, serverMsg: serverMsg)
                }
            }
            return .httpError(statusCode: http.statusCode, serverMsg: nil)
        }
        let decoded = try Self.decodeResponse(data, acceptsPlainSuccess: acceptsPlainSuccess)
        let expired = Self.explicitlyExpired(decoded)
        let unexplained = expired ? false : Self.isUnexplained10001(Self.dict(decoded))
        return .ok(decoded, explicitlyExpired: expired, unexplained10001: unexplained)
    }

    private func send(_ req: URLRequest, acceptsPlainSuccess: Bool = false,
                      notifyOnAuthFailure: Bool = true,
                      using customSession: URLSession? = nil,
                      background: Bool = false) async throws -> Any {
        let identity = sessionID
        let activeSession = customSession ?? (background ? backgroundSession : session)
        let taskPriority: Float = background ? 0.20 : 0.85
        let tracksForeground = !background && (customSession == nil || customSession === uploadSession)
        if tracksForeground { activeForegroundRequestCount += 1 }
        defer {
            if tracksForeground { activeForegroundRequestCount = max(0, activeForegroundRequestCount - 1) }
        }
        let outcome = try await Self.executeAndDecode(
            req,
            on: activeSession,
            priority: taskPriority,
            acceptsPlainSuccess: acceptsPlainSuccess
        )

        switch outcome {
        case .malformed:
            throw APIError.network(.captivePortalOrMalformedHTML)
        case .authExpired:
            if notifyOnAuthFailure { notifySessionExpiredIfNeeded(identity: identity) }
            throw APIError.authenticationRequired
        case .redirected:
            throw APIError.network(.captivePortalOrMalformedHTML)
        case .httpError(let code, let serverMsg):
            if let serverMsg, !serverMsg.isEmpty {
                throw APIError.message(serverMsg)
            }
            throw Self.friendlyHTTPStatus(code)
        case .ok(let decoded, let expired, _):
            if notifyOnAuthFailure && expired {
                notifySessionExpiredIfNeeded(identity: identity)
                throw APIError.authenticationRequired
            }
            lastSuccessfulActivityUptime = ProcessInfo.processInfo.systemUptime
            return decoded
        }
    }

    nonisolated static func decodeResponse(_ data: Data, acceptsPlainSuccess: Bool) throws -> Any {
        // 极速零拷贝路径：99%+ 接口返回标准 UTF-8 JSON，直接交由 JSONSerialization 原地解析（免去 Data -> String -> trimmed -> Data 三重拷贝）
        if !data.isEmpty {
            let jsonData: Data
            if data.count >= 3 && data[data.startIndex] == 0xEF
                && data[data.index(data.startIndex, offsetBy: 1)] == 0xBB
                && data[data.index(data.startIndex, offsetBy: 2)] == 0xBF {
                jsonData = data.dropFirst(3)
            } else {
                jsonData = data
            }
            if !jsonData.isEmpty,
               let fastObj = try? JSONSerialization.jsonObject(with: jsonData, options: [.fragmentsAllowed]) {
                return fastObj
            }
        }
        // 回退路径：处理 GB18030 编码、纯文本 "suc"、HTML 重定向页或错误信息
        var text = String(data: data, encoding: .utf8)
        if text == nil {
            let gbk = CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
            text = String(data: data, encoding: String.Encoding(rawValue: gbk))
        }
        guard let s = text else { throw APIError.message("服务器返回数据无法识别") }
        let withoutBOM = s.hasPrefix("\u{FEFF}") ? String(s.dropFirst()) : s
        let trimmed = withoutBOM.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty,
           let obj = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8), options: [.fragmentsAllowed]) {
            return obj
        }
        if acceptsPlainSuccess && trimmed == "suc" { return "suc" }
        let low = trimmed.lowercased()
        if trimmed.isEmpty || low.hasPrefix("<") || low.contains("<html") || low.contains("<!doctype") || low.contains("<body") {
            throw APIError.network(.captivePortalOrMalformedHTML)
        }
        // 过滤原始 Java 堆栈 / 英文 HTTP 网关短语 / 畸形 JSON 文本，避免把代码/堆栈直接弹给现场人员
        let hasCJK = trimmed.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        if !hasCJK && (low.contains("exception") || low.contains("stacktrace") || Self.isGenericEnglishHTTPPhrase(trimmed)
                       || trimmed.hasPrefix("{") || trimmed.hasPrefix("[")) {
            throw APIError.network(.captivePortalOrMalformedHTML)
        }
        throw APIError.message(String(trimmed.prefix(100)))
    }

    nonisolated private static func isGenericEnglishHTTPPhrase(_ text: String) -> Bool {
        let low = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasCJK = text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
        guard !hasCJK else { return false }
        let phrases = [
            "bad gateway", "service unavailable", "gateway timeout", "gateway time-out",
            "internal server error", "bad request", "unauthorized", "forbidden",
            "not found", "method not allowed", "too many requests", "nginx", "tomcat"
        ]
        return phrases.contains { low == $0 || low.contains($0) }
    }

    private func sendQueryWithTransientRetry(
        _ request: URLRequest,
        identity: UUID,
        background: Bool = false,
        retryOnConnectionLost: Bool = true
    ) async throws -> (Any, Int) {
        let initialRev = tokenRevision
        do {
            let resp = try await send(request, notifyOnAuthFailure: false, background: background)
            return (resp, initialRev)
        } catch let error as APIError {
            guard retryOnConnectionLost else { throw error }
            let shouldRetry: Bool
            let delayNs: UInt64
            switch error {
            case .network(.connectionLost):
                shouldRetry = true
                delayNs = usesCustomSession ? 10_000_000 : 120_000_000
            case .network(.serverError(let code)) where code == 502 || code == 503 || code == 504:
                shouldRetry = !usesCustomSession
                delayNs = 200_000_000
            default:
                shouldRetry = false
                delayNs = 0
            }
            if shouldRetry {
                try await Task.sleep(nanoseconds: delayNs)
                try Task.checkCancellation()
                guard identity == sessionID else { throw CancellationError() }
                let retryRev = tokenRevision
                var freshReq = request
                if !token.isEmpty {
                    freshReq.setValue(token, forHTTPHeaderField: "token")
                }
                let resp = try await send(freshReq, notifyOnAuthFailure: false, background: background)
                return (resp, retryRev)
            }
            throw error
        }
    }

    private func singleFlightKey(
        for request: URLRequest,
        background: Bool,
        allowSpeculativeRelogin: Bool,
        retryOnConnectionLost: Bool
    ) -> String? {
        guard let urlString = request.url?.absoluteString else { return nil }
        // 海康取流接口返回一次性签名令牌，不可合并复用
        if urlString.contains("getCameraPreview.do") || urlString.contains("getCameraBack.do") {
            return nil
        }
        let method = request.httpMethod ?? "GET"
        let bodyHash: String
        if let body = request.httpBody, !body.isEmpty {
            bodyHash = body.base64EncodedString()
        } else {
            bodyHash = ""
        }
        let tier = background ? "bg" : "fg"
        let timeoutMs = Int((request.timeoutInterval * 1000).rounded())
        return "\(sessionID.uuidString)|\(tier)|r\(allowSpeculativeRelogin ? 1 : 0)|c\(retryOnConnectionLost ? 1 : 0)|t\(timeoutMs)|\(method)|\(urlString)|\(bodyHash)"
    }

    private func sendQuery(
        _ request: URLRequest,
        background: Bool = false,
        allowSpeculativeRelogin: Bool = true,
        retryOnConnectionLost: Bool = true
    ) async throws -> Any {
        try Task.checkCancellation()
        // 对完全相同的只读并发查询执行 Single-Flight 合并（区分前后台池、重试/续签/超时策略防止优先级反转，支持单调用方 0ms 独立取消）
        if let sfKey = singleFlightKey(
            for: request,
            background: background,
            allowSpeculativeRelogin: allowSpeculativeRelogin,
            retryOnConnectionLost: retryOnConnectionLost
        ) {
            if let existing = inFlightQueries[sfKey], !existing.isFinished {
                return try await waitOnSingleFlight(entry: existing, key: sfKey)
            }
            let entryRef = SingleFlightEntry(task: Task { () throws -> Any in
                return try await self.executeSingleQuery(
                    request,
                    background: background,
                    allowSpeculativeRelogin: allowSpeculativeRelogin,
                    retryOnConnectionLost: retryOnConnectionLost
                )
            })
            inFlightQueries[sfKey] = entryRef
            Task { @MainActor [weak self] in
                do {
                    let value = try await entryRef.task.value
                    self?.completeSingleFlight(key: sfKey, entry: entryRef, result: .success(value))
                } catch {
                    self?.completeSingleFlight(key: sfKey, entry: entryRef, result: .failure(error))
                }
            }
            return try await waitOnSingleFlight(entry: entryRef, key: sfKey)
        }
        return try await executeSingleQuery(
            request,
            background: background,
            allowSpeculativeRelogin: allowSpeculativeRelogin,
            retryOnConnectionLost: retryOnConnectionLost
        )
    }

    private func completeSingleFlight(key: String, entry: SingleFlightEntry, result: Result<Any, Error>) {
        guard !entry.isFinished else { return }
        entry.isFinished = true
        if inFlightQueries[key] === entry {
            inFlightQueries.removeValue(forKey: key)
        }
        let waiters = entry.waiters
        entry.waiters.removeAll()
        for (_, cont) in waiters {
            cont.resume(with: result)
        }
    }

    private func waitOnSingleFlight(entry: SingleFlightEntry, key: String) async throws -> Any {
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled || entry.isFinished {
                    continuation.resume(throwing: CancellationError())
                    if entry.waiters.isEmpty && !entry.isFinished {
                        entry.isFinished = true
                        if inFlightQueries[key] === entry {
                            inFlightQueries.removeValue(forKey: key)
                        }
                        entry.task.cancel()
                    }
                    return
                }
                entry.waiters[waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let cont = entry.waiters.removeValue(forKey: waiterID) else { return }
                cont.resume(throwing: CancellationError())
                if entry.waiters.isEmpty && !entry.isFinished {
                    entry.isFinished = true
                    if self?.inFlightQueries[key] === entry {
                        self?.inFlightQueries.removeValue(forKey: key)
                    }
                    entry.task.cancel()
                }
            }
        }
    }

    private func executeSingleQuery(
        _ request: URLRequest,
        background: Bool,
        allowSpeculativeRelogin: Bool,
        retryOnConnectionLost: Bool
    ) async throws -> Any {
        let identity = sessionID
        var revision = tokenRevision
        var originalResponse: Any?
        var originalError: Error?
        var definitelyExpired = false
        do {
            let (response, usedRevision) = try await sendQueryWithTransientRetry(
                request,
                identity: identity,
                background: background,
                retryOnConnectionLost: retryOnConnectionLost
            )
            revision = usedRevision
            try Task.checkCancellation()
            guard identity == sessionID else { throw CancellationError() }
            if Self.explicitlyExpired(response) {
                definitelyExpired = true
            } else {
                let body = Self.dict(response)
                // 未说明原因的 10001 回包，仅在允许推测续签时允许一次会话恢复尝试（监控探测等禁止误触全局重登）。
                guard Self.isUnexplained10001(body) else { return response }
                if !allowSpeculativeRelogin {
                    throw APIError.message(Self.message(response, fallback: "数据加载失败"))
                }
                originalResponse = response
            }
        } catch APIError.authenticationRequired {
            // HTTP 401 同样进入会话恢复。
            definitelyExpired = true
        } catch let err as APIError {
            // Spring Security 302 跳转登录页 HTML 或空 200 回包：尝试静默恢复一次会话
            if case .network(.captivePortalOrMalformedHTML) = err, allowSpeculativeRelogin {
                originalError = err
            } else {
                throw err
            }
        }

        try Task.checkCancellation()
        let recovered: Bool
        do {
            recovered = try await restoreSession(identity: identity, revision: revision, speculative: !definitelyExpired)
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
        let response = try await send(retry, notifyOnAuthFailure: true, background: background)
        try Task.checkCancellation()
        guard identity == sessionID else { throw CancellationError() }
        let body = Self.dict(response)
        if Self.isUnexplained10001(body) {
            throw APIError.message(Self.message(response, fallback: "数据加载失败"))
        }
        return response
    }

    nonisolated private static func isUnexplained10001(_ body: [String: Any]) -> Bool {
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

    nonisolated private static func explicitlyExpired(_ response: Any) -> Bool {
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

    private func waitOnActiveRefresh(identity: UUID) async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled || sessionID != identity {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard refreshTask != nil else {
                    continuation.resume(returning: ())
                    return
                }
                refreshWaiters[waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let cont = self.refreshWaiters.removeValue(forKey: waiterID) else { return }
                cont.resume(throwing: CancellationError())
            }
        }
    }

    private func restoreSession(identity: UUID, revision: Int, speculative: Bool) async throws -> Bool {
        guard sessionID == identity else { throw CancellationError() }
        guard let account else { return false }
        let allowRemembered = UserDefaults.standard.bool(forKey: "rememberPassword")
        let password: String?
        if let existing = sessionPassword, !existing.isEmpty {
            password = existing
        } else if allowRemembered {
            password = await Task.detached(priority: .userInitiated) {
                RememberedLogin.password(for: account)
            }.value
            guard sessionID == identity else { throw CancellationError() }
        } else {
            password = nil
        }
        guard let password, !password.isEmpty else { return false }
        if sessionPassword != password {
            sessionPassword = password
        }
        if tokenRevision != revision { return true }
        if refreshTask != nil {
            try await waitOnActiveRefresh(identity: identity)
            guard sessionID == identity else { throw CancellationError() }
            return true
        }

        let now = ProcessInfo.processInfo.systemUptime
        if speculative {
            if let last = lastSpeculativeRefreshAttempt, now - last < 30 { return false }
            lastSpeculativeRefreshAttempt = now
        } else {
            if let last = lastAuthRefreshAttempt, now - last < 5 { return false }
            lastAuthRefreshAttempt = now
        }
        let currentRefreshID = UUID()
        refreshID = currentRefreshID
        let task = Task { @MainActor [weak self] in
            guard let self else { throw CancellationError() }
            defer {
                if self.sessionID == identity && self.refreshID == currentRefreshID {
                    self.refreshTask = nil
                }
            }
            do {
                let session = try await self.authenticate(user: account, password: password)
                try Task.checkCancellation()
                guard self.sessionID == identity else { throw CancellationError() }
                guard session.userid == self.userid || self.userid.isEmpty else { throw APIError.authenticationRequired }
                self.apply(session)
                if self.refreshID == currentRefreshID {
                    self.succeedAllRefreshWaiters()
                }
            } catch {
                // 若因弱网/超时导致刷新失败，立即解除冷却，让用户点重试时立刻重登恢复
                if Self.isUnconfirmedNetworkError(error) || error is CancellationError {
                    if self.sessionID == identity && self.refreshID == currentRefreshID {
                        if speculative { self.lastSpeculativeRefreshAttempt = nil }
                        else { self.lastAuthRefreshAttempt = nil }
                    }
                }
                if self.refreshID == currentRefreshID {
                    self.failAllRefreshWaiters(with: error)
                }
                throw error
            }
        }
        refreshTask = task
        try await waitOnActiveRefresh(identity: identity)
        guard sessionID == identity else { throw CancellationError() }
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
        func coerceArray(_ raw: Any?) -> [[String: Any]]? {
            if let rows = raw as? [[String: Any]] { return rows }
            if let anyArray = raw as? [Any] {
                let dicts = anyArray.compactMap { $0 as? [String: Any] }
                if !dicts.isEmpty || anyArray.isEmpty || anyArray.allSatisfy({ $0 is NSNull }) {
                    return dicts
                }
            }
            return nil
        }
        if let rows = coerceArray(value) { return rows }
        if let string = value as? String {
            let trimmed = string.hasPrefix("\u{FEFF}") ? String(string.dropFirst()) : string
            if let decoded = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) {
                return coerceArray(decoded)
            }
        }
        return nil
    }

    nonisolated static func str(_ d: [String: Any], _ k: String) -> String {
        guard let raw = d[k], !(raw is NSNull) else { return "" }
        if raw is [String: Any] || raw is [Any] { return "" }
        if let v = raw as? String {
            let low = v.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if low == "null" || low == "<null>" || low == "undefined" { return "" }
            return v
        }
        if let num = raw as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue ? "true" : "false"
            }
            return num.stringValue
        }
        return String(describing: raw)
    }

    nonisolated static func optionalInt(_ d: [String: Any], _ k: String) -> Int? {
        guard let raw = d[k], !(raw is NSNull) else { return nil }
        if let num = raw as? NSNumber {
            guard CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
            let dbl = num.doubleValue
            guard dbl.isFinite, dbl >= Double(Int.min), dbl < Double(Int.max) else { return nil }
            return num.intValue
        }
        if let s = raw as? String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if let v = Int(t) { return v }
            if let d = Double(t), d.isFinite, d.rounded() == d,
               d >= Double(Int.min), d < Double(Int.max) {
                return Int(d)
            }
        }
        return nil
    }

    nonisolated static func int(_ d: [String: Any], _ k: String) -> Int {
        optionalInt(d, k) ?? 0
    }

    /// 统一成功判定：服务端不同接口返回 {"code":1} / {"status":true} / {"suc":true} / {"success":true}
    nonisolated static func isOK(_ any: Any) -> Bool {
        let d = dict(any)
        if int(d, "code") == 1 { return true }
        for k in ["status", "suc", "success"] {
            if let b = d[k] as? Bool, b { return true }
            if let s = d[k] as? String {
                let low = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if low == "true" || low == "1" { return true }
            }
            if let n = optionalInt(d, k), n == 1 { return true }
        }
        if let b = d["result"] as? Bool, b { return true }
        return false
    }

    nonisolated static func message(_ any: Any, fallback: String? = nil) -> String {
        let d = dict(any)
        for k in ["msg", "message", "error"] {
            guard let raw = d[k] as? String else { continue }
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let low = s.lowercased()
            if !s.isEmpty && low != "null" && low != "<null>" && low != "undefined" { return s }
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
        clear(preserveCookies: true)
        account = user
        sessionPassword = password
        apply(session)
        return session
    }

    private func authenticate(user: String, password: String) async throws -> LoginResp {
        let request = try jsonRequest("SIPAIIS_Base/j_spring_security_check", [
            "j_username": user, "j_password": password, "verCode": "64368180"
        ], includeToken: false, timeoutInterval: 10)
        let any: Any
        do {
            any = try await send(request, notifyOnAuthFailure: false, using: authSession)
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


private final class AttachmentDownloadDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        let original = task.originalRequest?.url
        let target = request.url
        completionHandler(target?.scheme?.lowercased() == "https" && target?.host == original?.host
                          && target?.port == original?.port && !isBlockedSessionRedirect(target) ? request : nil)
    }
}

/// 独立高速附件下载引擎（6 路同源媒体池 + 流式图片渐进解码通道 + 单次原子落盘 + chunked 进度估算 + 同源 HTTPS 重定向校验）
private final class AttachmentDownloadEngine: NSObject, URLSessionDownloadDelegate, URLSessionDataDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private static let maxInMemoryImageBytes = 16 * 1024 * 1024

    private final class Entry {
        let destinationURL: URL?
        let isStreaming: Bool
        let onProgress: (@Sendable (Double) -> Void)?
        let onProgressiveData: (@Sendable (Data) -> Void)?
        var continuation: CheckedContinuation<(URL?, URLResponse, Bool), Error>?
        var cancelledBeforeStart = false
        var isCompleted = false
        var completionError: Error?
        var lastReportedRatio: Double = -1.0
        var lastReportedBytes: Int64 = 0
        var stagedURL: URL?
        var committedDirectly = false
        var stageError: Error?

        // Streaming dataTask state (only accessed on serial delegateQueue or under lock)
        var buffer = Data()
        var spillFileURL: URL?
        var spillHandle: FileHandle?
        var totalReceivedBytes: Int64 = 0
        var expectedLength: Int64 = -1
        var responseAllowedForDirectCommit = false
        var progressiveEmitCount = 0
        var lastProgressiveBytes: Int64 = 0
        var lastProgressiveUptime: TimeInterval = 0

        init(
            destinationURL: URL?,
            isStreaming: Bool,
            onProgress: (@Sendable (Double) -> Void)?,
            onProgressiveData: (@Sendable (Data) -> Void)?
        ) {
            self.destinationURL = destinationURL
            self.isStreaming = isStreaming
            self.onProgress = onProgress
            self.onProgressiveData = onProgressiveData
        }

        deinit {
            if let handle = spillHandle {
                try? handle.close()
            }
            if let spill = spillFileURL {
                try? FileManager.default.removeItem(at: spill)
            }
            if let staged = stagedURL, !committedDirectly {
                try? FileManager.default.removeItem(at: staged)
            }
        }
    }

    private let lock = NSLock()
    private var entries: [Int: Entry] = [:]
    private var _session: URLSession?
    private let delegateQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.patrol.checkin.attachmentDownload"
        // URLSession 严格要求串行代理队列，确保 didReceive/didFinishDownloadingTo 始终先于 didCompleteWithError 执行
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return q
    }()
    /// 并发磁盘落盘队列：将流式图片下载的原子落盘移出串行 delegateQueue，避免单张大图写盘阻塞其余并发连接的数据包回调
    private let ioCommitQueue = DispatchQueue(
        label: "com.patrol.checkin.attachmentCommit",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private func sessionLocked(createIfNeeded: Bool) -> URLSession? {
        if let existing = _session { return existing }
        guard createIfNeeded else { return nil }
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 90
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let created = URLSession(configuration: cfg, delegate: self, delegateQueue: delegateQueue)
        _session = created
        return created
    }

    func prewarm() {
        delegateQueue.addOperation { [weak self] in
            guard let self else { return }
            _ = self.withLock { self.sessionLocked(createIfNeeded: true) }
        }
    }

    func resetConnections() {
        let existing = withLock { _session }
        existing?.flush {}
    }

    func invalidate() {
        lock.lock()
        let existing = _session
        _session = nil
        let orphanEntries = entries
        entries.removeAll()
        lock.unlock()
        existing?.invalidateAndCancel()
        for (_, entry) in orphanEntries {
            lock.lock()
            entry.isCompleted = true
            entry.completionError = CancellationError()
            let cont = entry.continuation
            entry.continuation = nil
            lock.unlock()
            cont?.resume(throwing: CancellationError())
        }
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func download(
        _ request: URLRequest,
        destinationURL: URL? = nil,
        priority: Float,
        onTaskCreated: (@Sendable (URLSessionTask) -> Void)?,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> (URL?, URLResponse, Bool) {
        try Task.checkCancellation()
        let entry = Entry(
            destinationURL: destinationURL,
            isStreaming: false,
            onProgress: onProgress,
            onProgressiveData: nil
        )
        let task: URLSessionDownloadTask = withLock {
            let activeSession = sessionLocked(createIfNeeded: true)!
            let created = activeSession.downloadTask(with: request)
            created.priority = priority
            entries[created.taskIdentifier] = entry
            return created
        }
        return try await runTask(task, entry: entry, onTaskCreated: onTaskCreated)
    }

    func downloadImageStreaming(
        _ request: URLRequest,
        destinationURL: URL,
        priority: Float,
        onTaskCreated: (@Sendable (URLSessionTask) -> Void)?,
        onProgress: (@Sendable (Double) -> Void)?,
        onProgressiveData: (@Sendable (Data) -> Void)?
    ) async throws -> (URL?, URLResponse, Bool) {
        try Task.checkCancellation()
        let entry = Entry(
            destinationURL: destinationURL,
            isStreaming: true,
            onProgress: onProgress,
            onProgressiveData: onProgressiveData
        )
        let task: URLSessionDataTask = withLock {
            let activeSession = sessionLocked(createIfNeeded: true)!
            let created = activeSession.dataTask(with: request)
            created.priority = priority
            entries[created.taskIdentifier] = entry
            return created
        }
        return try await runTask(task, entry: entry, onTaskCreated: onTaskCreated)
    }

    private func runTask(
        _ task: URLSessionTask,
        entry: Entry,
        onTaskCreated: (@Sendable (URLSessionTask) -> Void)?
    ) async throws -> (URL?, URLResponse, Bool) {
        let taskID = task.taskIdentifier

        onTaskCreated?(task)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enum StartAction {
                    case resumeTask
                    case failCancelled(URL?, Bool)
                    case failCompleted(Error, URL?, Bool)
                }
                let action: StartAction = withLock {
                    if entry.cancelledBeforeStart || Task.isCancelled {
                        entries.removeValue(forKey: taskID)
                        let staged = entry.stagedURL
                        let committed = entry.committedDirectly
                        entry.stagedURL = nil
                        return .failCancelled(staged, committed)
                    }
                    if entry.isCompleted || entries[taskID] == nil {
                        let err = entry.completionError ?? CancellationError()
                        let staged = entry.stagedURL
                        let committed = entry.committedDirectly
                        entry.stagedURL = nil
                        return .failCompleted(err, staged, committed)
                    }
                    entry.continuation = continuation
                    return .resumeTask
                }
                switch action {
                case .resumeTask:
                    task.resume()
                case .failCancelled(let staged, let committed):
                    if let staged, !committed { try? FileManager.default.removeItem(at: staged) }
                    task.cancel()
                    continuation.resume(throwing: CancellationError())
                case .failCompleted(let err, let staged, let committed):
                    if let staged, !committed { try? FileManager.default.removeItem(at: staged) }
                    continuation.resume(throwing: err)
                }
            }
        } onCancel: {
            let shouldCancelTask = withLock { () -> Bool in
                entry.cancelledBeforeStart = true
                return entry.continuation != nil
            }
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
        completionHandler(target?.scheme?.lowercased() == "https" && target?.host == original?.host
                          && target?.port == original?.port && !isBlockedSessionRedirect(target) ? request : nil)
    }

    private func emitProgressIfNeeded(entry: Entry, written: Int64, expected: Int64) {
        let ratio: Double
        if expected > 0 {
            ratio = min(0.99, max(0.0, Double(written) / Double(expected)))
        } else {
            // chunked 响应无 Content-Length 时使用平滑渐近进度，避免永久卡在 2% 引发误取消重下
            ratio = min(0.92, Double(written) / (Double(written) + 1_200_000.0))
        }
        let shouldEmit: Bool
        if expected > 0 {
            shouldEmit = entry.lastReportedRatio < 0 || (ratio - entry.lastReportedRatio) >= 0.04
        } else {
            shouldEmit = entry.lastReportedRatio < 0 || (written - entry.lastReportedBytes) >= 131_072
        }
        if shouldEmit {
            entry.lastReportedRatio = ratio
            entry.lastReportedBytes = written
            entry.onProgress?(ratio)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let entry = withLock { entries[dataTask.taskIdentifier] }
        if let entry, entry.isStreaming, let http = response as? HTTPURLResponse {
            entry.expectedLength = http.expectedContentLength
            entry.responseAllowedForDirectCommit = (http.statusCode == 200 && !isDisallowedAttachmentMIME(http.mimeType))
            if entry.expectedLength > 0, entry.expectedLength <= Int64(Self.maxInMemoryImageBytes) {
                entry.buffer.reserveCapacity(Int(min(entry.expectedLength, 4 * 1024 * 1024)))
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let entry = withLock({ entries[dataTask.taskIdentifier] }), entry.isStreaming else { return }
        entry.totalReceivedBytes += Int64(data.count)
        if !entry.responseAllowedForDirectCommit {
            // 非 200 或 JSON/HTML 错误体仅保留前 64KB 供鉴权检查
            if entry.buffer.count < 64 * 1024 {
                entry.buffer.append(data.prefix(64 * 1024 - entry.buffer.count))
            }
            return
        }
        if entry.spillHandle == nil && entry.buffer.count + data.count <= Self.maxInMemoryImageBytes {
            entry.buffer.append(data)
        } else {
            if entry.spillHandle == nil {
                let spill = FileManager.default.temporaryDirectory
                    .appendingPathComponent("att-spill-\(UUID().uuidString)")
                if FileManager.default.createFile(atPath: spill.path, contents: nil) {
                    do {
                        let handle = try FileHandle(forWritingTo: spill)
                        if !entry.buffer.isEmpty {
                            try handle.write(contentsOf: entry.buffer)
                            entry.buffer.removeAll(keepingCapacity: false)
                        }
                        entry.spillFileURL = spill
                        entry.spillHandle = handle
                    } catch {
                        try? FileManager.default.removeItem(at: spill)
                        entry.stageError = error
                        dataTask.cancel()
                        return
                    }
                } else {
                    entry.stageError = APIError.message("临时存储空间不足，无法保存附件")
                    dataTask.cancel()
                    return
                }
            }
            if let handle = entry.spillHandle {
                do {
                    try handle.write(contentsOf: data)
                } catch {
                    entry.stageError = error
                    dataTask.cancel()
                    return
                }
            }
        }

        emitProgressIfNeeded(entry: entry, written: entry.totalReceivedBytes, expected: entry.expectedLength)

        // 节流触发渐进解码：首次 >= 32KB 极速抽取 EXIF 缩略图，后续每 >= 256KB 且间隔 >= 280ms，单图最多 4 次
        if let onProgressive = entry.onProgressiveData,
           entry.spillHandle == nil,
           entry.progressiveEmitCount < 4 {
            let now = ProcessInfo.processInfo.systemUptime
            let bytes = entry.totalReceivedBytes
            let shouldEmitPreview: Bool
            if entry.progressiveEmitCount == 0 {
                shouldEmitPreview = bytes >= 32 * 1024
            } else {
                shouldEmitPreview = (bytes - entry.lastProgressiveBytes) >= 262_144
                    && (now - entry.lastProgressiveUptime) >= 0.28
            }
            if shouldEmitPreview {
                entry.progressiveEmitCount += 1
                entry.lastProgressiveBytes = bytes
                entry.lastProgressiveUptime = now
                let snapshot = entry.buffer
                onProgressive(snapshot)
            }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let entry = withLock { entries[downloadTask.taskIdentifier] }
        guard let entry else { return }
        emitProgressIfNeeded(entry: entry, written: totalBytesWritten, expected: totalBytesExpectedToWrite)
    }

    private func commitTempFile(_ location: URL, to dest: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: dest.path) {
            _ = try fm.replaceItemAt(dest, withItemAt: location)
        } else {
            try fm.moveItem(at: location, to: dest)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let dest = withLock { entries[downloadTask.taskIdentifier]?.destinationURL }
        let http = downloadTask.response as? HTTPURLResponse
        let actualSize = (try? location.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        let expectedLen = http?.expectedContentLength ?? -1
        let encoding = http?.value(forHTTPHeaderField: "Content-Encoding")?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let checkExactLen = expectedLen > 0 && (encoding.isEmpty || encoding == "identity")
        let sizeValid = actualSize > 0 && (!checkExactLen || Int64(actualSize) == expectedLen)
        let canCommitDirectly: Bool
        let isTruncatedValidAttachment: Bool
        if let http, http.statusCode == 200, !isDisallowedAttachmentMIME(http.mimeType) {
            if sizeValid, dest != nil {
                canCommitDirectly = true
                isTruncatedValidAttachment = false
            } else {
                canCommitDirectly = false
                isTruncatedValidAttachment = !sizeValid
            }
        } else {
            canCommitDirectly = false
            isTruncatedValidAttachment = false
        }

        var movedURL: URL?
        var committed = false
        var moveErr: Error?
        if canCommitDirectly, let dest {
            do {
                try commitTempFile(location, to: dest)
                movedURL = dest
                committed = true
            } catch {
                moveErr = error
            }
        } else if isTruncatedValidAttachment {
            // 严禁将长度残缺的 HTTP 200 附件落盘写入缓存；上抛断连错误触发上层自动重下
            try? FileManager.default.removeItem(at: location)
            moveErr = URLError(.networkConnectionLost)
        } else if actualSize > 0 {
            let staged = FileManager.default.temporaryDirectory
                .appendingPathComponent("att-stage-\(UUID().uuidString)")
            do {
                try FileManager.default.moveItem(at: location, to: staged)
                movedURL = staged
            } catch {
                moveErr = error
            }
        }

        var orphanURL: URL?
        lock.lock()
        if let entry = entries[downloadTask.taskIdentifier] {
            entry.stagedURL = movedURL
            entry.committedDirectly = committed
            entry.stageError = moveErr
        } else if let movedURL, !committed {
            orphanURL = movedURL
        }
        lock.unlock()
        if let orphanURL {
            try? FileManager.default.removeItem(at: orphanURL)
        }
    }

    private func finalizeStreamingEntry(_ entry: Entry, task: URLSessionTask) {
        if let handle = entry.spillHandle {
            try? handle.close()
            entry.spillHandle = nil
        }
        let http = task.response as? HTTPURLResponse
        let expectedLen = http?.expectedContentLength ?? -1
        let total = entry.totalReceivedBytes
        let encoding = http?.value(forHTTPHeaderField: "Content-Encoding")?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let checkExactLen = expectedLen > 0 && (encoding.isEmpty || encoding == "identity")
        let sizeValid = total > 0 && (!checkExactLen || total == expectedLen)

        if entry.responseAllowedForDirectCommit, sizeValid, let dest = entry.destinationURL {
            do {
                if let spill = entry.spillFileURL {
                    try commitTempFile(spill, to: dest)
                    entry.spillFileURL = nil
                } else {
                    let fm = FileManager.default
                    try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try entry.buffer.write(to: dest, options: .atomic)
                }
                entry.stagedURL = dest
                entry.committedDirectly = true
            } catch {
                if let spill = entry.spillFileURL {
                    try? FileManager.default.removeItem(at: spill)
                    entry.spillFileURL = nil
                }
                entry.stageError = error
            }
            entry.buffer.removeAll(keepingCapacity: false)
            return
        }

        if entry.responseAllowedForDirectCommit, !sizeValid {
            // 严禁把残缺的 HTTP 200 流式附件提交到磁盘缓存，交由上层触发瞬断重试
            if let spill = entry.spillFileURL {
                try? FileManager.default.removeItem(at: spill)
                entry.spillFileURL = nil
            }
            entry.buffer.removeAll(keepingCapacity: false)
            entry.stageError = URLError(.networkConnectionLost)
            return
        }

        if let spill = entry.spillFileURL {
            try? FileManager.default.removeItem(at: spill)
            entry.spillFileURL = nil
        }
        if !entry.buffer.isEmpty {
            let staged = FileManager.default.temporaryDirectory
                .appendingPathComponent("att-stage-\(UUID().uuidString)")
            if (try? entry.buffer.write(to: staged, options: .atomic)) != nil {
                entry.stagedURL = staged
            }
            entry.buffer.removeAll(keepingCapacity: false)
        }
    }

    private func resumeEntry(
        _ entry: Entry,
        continuation: CheckedContinuation<(URL?, URLResponse, Bool), Error>,
        taskResponse: URLResponse?,
        error: Error?
    ) {
        if let stageError = entry.stageError {
            if let staged = entry.stagedURL, !entry.committedDirectly {
                try? FileManager.default.removeItem(at: staged)
            }
            if error == nil || (error as? URLError)?.code == .cancelled {
                continuation.resume(throwing: stageError)
                return
            }
        }
        if let error {
            if let staged = entry.stagedURL, !entry.committedDirectly {
                try? FileManager.default.removeItem(at: staged)
            }
            continuation.resume(throwing: error)
            return
        }
        if let response = taskResponse {
            if let staged = entry.stagedURL {
                continuation.resume(returning: (staged, response, entry.committedDirectly))
            } else if let http = response as? HTTPURLResponse, (http.statusCode != 200 || isDisallowedAttachmentMIME(http.mimeType)) {
                // 空体 401/302/303/403/404/5xx 或空体 HTML/JSON 鉴权网关：透传 HTTPURLResponse 给上层触发鉴权恢复或回退
                continuation.resume(returning: (nil, response, false))
            } else {
                continuation.resume(throwing: APIError.message("附件下载未完成"))
            }
        } else {
            continuation.resume(throwing: APIError.message("附件下载未完成"))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let entry = withLock { entries.removeValue(forKey: task.taskIdentifier) }
        let response = task.response
        lock.lock()
        entry?.isCompleted = true
        entry?.completionError = error
        let continuation = entry?.continuation
        entry?.continuation = nil
        lock.unlock()

        guard let entry else { return }

        if entry.isStreaming {
            // 将流式落盘/清理全部移出串行 delegateQueue，避免大图写入拖慢并发照片下载包接收
            ioCommitQueue.async { [weak self] in
                guard let self else {
                    if let continuation {
                        continuation.resume(throwing: error ?? CancellationError())
                    }
                    return
                }
                if error == nil {
                    self.finalizeStreamingEntry(entry, task: task)
                } else {
                    if let handle = entry.spillHandle {
                        try? handle.close()
                        entry.spillHandle = nil
                    }
                    if let spill = entry.spillFileURL {
                        try? FileManager.default.removeItem(at: spill)
                        entry.spillFileURL = nil
                    }
                    entry.buffer.removeAll(keepingCapacity: false)
                }
                guard let continuation else {
                    if let staged = entry.stagedURL, !entry.committedDirectly {
                        try? FileManager.default.removeItem(at: staged)
                    }
                    return
                }
                self.resumeEntry(entry, continuation: continuation, taskResponse: response, error: error)
            }
            return
        }

        guard let continuation else {
            if let staged = entry.stagedURL, !entry.committedDirectly {
                ioCommitQueue.async {
                    try? FileManager.default.removeItem(at: staged)
                }
            }
            return
        }
        resumeEntry(entry, continuation: continuation, taskResponse: response, error: error)
    }
}
