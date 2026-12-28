import SwiftUI
import UIKit
import QuickLook

// MARK: - 调度单（上方下发 → 拍照 → 上传 → 完成）
//
// 接口链路（实测）：
//   getlist.do             拉本单位的调度单（服务端不认 targetuser 过滤，需客户端筛）
//   showView.do            拉详情：contents + businessUnitRecords（含 files 附件）
//   base/updateFile.do     multipart 上传照片
//                            masterId  = 当前待办步骤的 taskid
//                            tbName    = tb_common_file
//                            nameSpace = taskmaterial
//                            filelist  = 图片
//   processAdjustment/doAuditDetail.do   JSON 提交
//                            taskid / taskdefinitionkey / processid /
//                            businessid / passstatus=true / auditopinion

struct DispatchOrder: Identifiable {
    let id: String
    let businessId: String
    let taskId: String
    let contents: String
    let statusText: String
    let company: String
    let insdt: String
    let previewOrder: [String: Any]
    let rawRow: [String: Any]

    init?(_ row: [String: Any]) {
        let task = Net.dict(row["task"])
        let business = Net.dict(row["businessEntity"])
        let company = Net.dict(business["targetCompany"])
        previewOrder = business
        rawRow = row
        let businessId = Net.str(row, "businessId")
        let entityId = Net.str(business, "id")
        self.businessId = businessId.isEmpty ? entityId : businessId
        guard !self.businessId.isEmpty else { return nil }
        taskId = Net.str(task, "id")
        id = taskId.isEmpty ? self.businessId : taskId
        contents = Net.str(business, "contents")
        let taskName = Net.str(task, "name")
        statusText = taskName.isEmpty ? Net.str(row, "name") : taskName
        let companyName = Net.str(company, "name")
        self.company = companyName.isEmpty ? Net.str(company, "sname") : companyName
        let entityTime = Net.str(business, "insdt")
        insdt = entityTime.isEmpty ? Net.str(task, "createTime") : entityTime
    }

    func issuerInfo(userDirectory: [String: String]) -> WorkOrderIssuerInfo {
        let task = Net.dict(rawRow["task"])
        let resolved = WorkOrderIssuerInfo.resolve(
            dicts: [previewOrder, rawRow, task],
            userDirectory: userDirectory
        )
        let fallbackTime = WorkOrderIssuerInfo.cleanTimestamp(insdt)
        return WorkOrderIssuerInfo(
            person: resolved.person,
            time: resolved.time.isEmpty ? fallbackTime : resolved.time
        )
    }
}

struct FlowFileItem: Identifiable {
    let id: String
    let filename: String
    let filepath: String
}

struct FlowStep: Identifiable {
    let id: String
    let taskName: String
    let record: String
    let userName: String
    let time: String
    let processid: String
    let taskid: String
    let taskdefinitionkey: String
    let type: String
    var files: [FlowFileItem] = []

    var isActionable: Bool {
        !taskid.isEmpty && taskid != "null" && taskid != "<null>"
    }
}

@MainActor
final class DispatchStore: ObservableObject {
    @Published var orders: [DispatchOrder] = []
    @Published var loading = false
    @Published private(set) var loadingMore = false
    @Published var listError: String?
    @Published private(set) var lastFailedWasNextPage = false
    @Published private(set) var hasMore = false
    @Published private(set) var updatedAt: Date?
    private var listPage = 0
    private let pageSize = 20

    private var listGeneration = 0
    private var deletedBusinessIDs: Set<String> = []

    func resetForUnitChange() {
        listGeneration &+= 1
        orders = []
        listPage = 0
        hasMore = false
        loading = false
        loadingMore = false
        updatedAt = nil
        listError = nil
        lastFailedWasNextPage = false
        deletedBusinessIDs.removeAll()
    }

    @Published var contents = ""
    @Published var status = ""
    @Published var detailTasks: [[String: Any]]? = nil
    @Published var detailIsEnded = false
    @Published var loadedEntity: [String: Any] = [:]
    @Published var detailRows: [(String, String)] = []
    @Published var steps: [FlowStep] = []
    @Published var detailError: String?
    @Published private(set) var cachedAllImageItems: [RemoteAttachmentItem] = []
    @Published private(set) var cachedStepImagesByStepID: [String: [RemoteAttachmentItem]] = [:]

    private struct CachedDetailSnapshot {
        let contents: String
        let status: String
        let tasks: [[String: Any]]?
        let isEnded: Bool
        let entity: [String: Any]
        let steps: [FlowStep]
        let allImages: [RemoteAttachmentItem]
        let stepImages: [String: [RemoteAttachmentItem]]
        let savedAt: Date
    }

    private struct CachedResolvedStatus {
        let status: String
        let savedAt: Date
    }

    private static var detailCache: [String: CachedDetailSnapshot] = [:]
    private static var resolvedStatusCache: [String: CachedResolvedStatus] = [:]
    private static var terminalStatusMap: [String: String] = [:]
    private static var terminalMapLoadedNamespace = ""
    private static var terminalMapSaveTask: Task<Void, Never>?
    private static var statusCacheEpoch: UInt64 = 0
    private var detailRequestID = UUID()
    private var prefetchDetailsTask: Task<Void, Never>?

    private struct RawBox: @unchecked Sendable { let value: Any }

    private static let terminalStatusDiskKey = "dispatch_terminal_statuses_v1"

    private static func detailCacheKey(for orderId: String) -> String {
        "\(Net.server)|\(Net.shared.userid)|\(orderId)"
    }

    private static func isTerminalStatus(_ status: String) -> Bool {
        status == "已完成" || status == "已驳回"
    }

    /// 0ms 同步将内存已加载的终态字典并入查询；未加载时从 L1 内存零阻塞读取，绝不触发主线程磁盘 I/O。
    private static func hydrateTerminalMapFromMemoryIfNeeded() {
        let ns = DiskSWRCache.currentNamespace()
        guard terminalMapLoadedNamespace != ns else { return }
        if let hit = DiskSWRCache.shared.peekMemory([String: String].self, namespace: ns, key: terminalStatusDiskKey, freshTTL: 30 * 86400, maxStaleTTL: 30 * 86400) {
            terminalStatusMap = hit.value
            terminalMapLoadedNamespace = ns
        }
    }

    /// 首次打开调度单列表时单次异步加载持久化终态映射表（已完成/已驳回单据 30 天内 0ms 瞬显，彻底免去重复 showView.do 探测）。
    static func hydrateTerminalStatusMapIfNeeded() async {
        let ns = DiskSWRCache.currentNamespace()
        if terminalMapLoadedNamespace == ns { return }
        hydrateTerminalMapFromMemoryIfNeeded()
        if terminalMapLoadedNamespace == ns { return }
        let startEpoch = statusCacheEpoch
        if let hit = await DiskSWRCache.shared.load([String: String].self, namespace: ns, key: terminalStatusDiskKey, freshTTL: 30 * 86400, maxStaleTTL: 30 * 86400) {
            guard statusCacheEpoch == startEpoch, DiskSWRCache.currentNamespace() == ns else { return }
            var merged = hit.value
            for (k, v) in terminalStatusMap where isTerminalStatus(v) {
                merged[k] = v
            }
            terminalStatusMap = merged
            terminalMapLoadedNamespace = ns
        } else if statusCacheEpoch == startEpoch, DiskSWRCache.currentNamespace() == ns {
            terminalMapLoadedNamespace = ns
        }
    }

    private static func recordTerminalStatusIfApplicable(_ status: String, for orderId: String) {
        guard !orderId.isEmpty, isTerminalStatus(status) else { return }
        let ns = DiskSWRCache.currentNamespace()
        if terminalMapLoadedNamespace != ns {
            terminalStatusMap = [:]
            terminalMapLoadedNamespace = ns
        }
        guard terminalStatusMap[orderId] != status else { return }
        terminalStatusMap[orderId] = status
        if terminalStatusMap.count > 600 {
            let overflow = terminalStatusMap.count - 500
            for dropKey in terminalStatusMap.keys.prefix(overflow) where dropKey != orderId {
                terminalStatusMap.removeValue(forKey: dropKey)
            }
        }
        let snapshot = terminalStatusMap
        terminalMapSaveTask?.cancel()
        terminalMapSaveTask = Task(priority: .utility) {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            DiskSWRCache.shared.save(snapshot, namespace: ns, key: terminalStatusDiskKey)
        }
    }

    static func cachedResolvedStatus(for orderId: String) -> String? {
        guard !orderId.isEmpty else { return nil }
        let key = detailCacheKey(for: orderId)
        if let entry = resolvedStatusCache[key] {
            let isTerminal = isTerminalStatus(entry.status)
            if !isTerminal && Date().timeIntervalSince(entry.savedAt) > 120 {
                resolvedStatusCache.removeValue(forKey: key)
            } else {
                return entry.status
            }
        }
        hydrateTerminalMapFromMemoryIfNeeded()
        if terminalMapLoadedNamespace == DiskSWRCache.currentNamespace(),
           let terminal = terminalStatusMap[orderId], isTerminalStatus(terminal) {
            return terminal
        }
        return nil
    }

    static func clearDetailCache(orderId: String? = nil) {
        statusCacheEpoch &+= 1
        let ns = DiskSWRCache.currentNamespace()
        if let orderId, !orderId.isEmpty {
            let key = detailCacheKey(for: orderId)
            detailCache.removeValue(forKey: key)
            resolvedStatusCache.removeValue(forKey: key)
            if terminalStatusMap.removeValue(forKey: orderId) != nil {
                let snapshot = terminalStatusMap
                DiskSWRCache.shared.save(snapshot, namespace: ns, key: terminalStatusDiskKey)
            }
            DiskSWRCache.shared.remove(namespace: ns, key: "dispatch_detail|\(orderId)")
        } else {
            detailCache.removeAll()
            resolvedStatusCache.removeAll()
            terminalStatusMap.removeAll()
            terminalMapLoadedNamespace = ""
            terminalMapSaveTask?.cancel()
            terminalMapSaveTask = nil
        }
    }

    nonisolated static func isTerminalRecordText(_ record: String, taskName: String) -> Bool {
        let rec = PlantReadingValue.clean(record)
        let tName = PlantReadingValue.clean(taskName)
        if rec.contains("提交至：结束") || rec.contains("提交至:结束")
            || rec.contains("流程结束") || tName.hasPrefix("结束") {
            return true
        }
        // 若明确写明「提交至：某下一审批人」（非结束），属于多级审批流转中，绝非已办结！
        for marker in ["提交至：", "提交至:"] {
            if let r = rec.range(of: marker) {
                let target = rec[r.upperBound...]
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "。.;；,，")))
                if !target.isEmpty && !target.hasPrefix("结束") {
                    return false
                }
            }
        }
        return rec.contains("审核结果为：通过") || rec.contains("审核结果：通过")
            || rec.contains("审核结果为:通过") || rec.contains("审核结果:通过")
            || rec.contains("审核结果为：不通过") || rec.contains("审核结果：不通过")
            || rec.contains("审核结果为:不通过") || rec.contains("审核结果:不通过")
    }

    nonisolated private static func mergedStepRecord(from row: [String: Any]) -> String {
        let primary = Net.str(row, "record").trimmingCharacters(in: .whitespacesAndNewlines)
        let extraKeys = ["auditopinion", "auditOpinion", "opinion", "remark", "comment"]
        var extras: [String] = []
        for key in extraKeys {
            let val = Net.str(row, key).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !val.isEmpty else { continue }
            if !primary.isEmpty && primary.contains(val) { continue }
            if extras.contains(where: { $0.contains(val) }) { continue }
            extras.append(val)
        }
        return ([primary] + extras).filter { !$0.isEmpty }.joined(separator: " · ")
    }

    nonisolated static func resolveDetailStatus(from raw: Any) -> String? {
        let root = Net.dict(raw)
        let res = Net.dict(root["result"])
        let be = Net.dict(res["businessEntity"])
        guard !be.isEmpty else { return nil }
        let rawStatus = Net.str(be, "status")
        let parsedTasks: [[String: Any]]?
        if let rows = Net.objectRows(res["tasks"]) ?? Net.objectRows(be["tasks"]) ?? Net.objectRows(root["tasks"]) {
            parsedTasks = rows
        } else if res["tasks"] is NSNull || be["tasks"] is NSNull || root["tasks"] is NSNull {
            parsedTasks = []
        } else {
            parsedTasks = nil
        }
        let recordRows = Net.array(res["businessUnitRecords"])
        let steps: [FlowStep] = recordRows.map { r in
            let u = Net.dict(r["user"])
            return FlowStep(
                id: Net.str(r, "id"),
                taskName: Net.str(r, "taskName"),
                record: mergedStepRecord(from: r),
                userName: Net.str(u, "caption"),
                time: Net.str(r, "insdt"),
                processid: Net.str(r, "processid"),
                taskid: Net.str(r, "taskid"),
                taskdefinitionkey: Net.str(r, "taskdefinitionkey"),
                type: Net.str(r, "type")
            )
        }
        var ended = detectEnded(in: [be, res, root])
        if !ended && (parsedTasks == nil || parsedTasks?.isEmpty == true),
           let last = steps.last,
           steps.allSatisfy({ !$0.isActionable }),
           isTerminalRecordText(last.record, taskName: last.taskName) {
            ended = true
        }
        let resolved = resolveStatus(
            rawStatus: rawStatus,
            tasks: ended ? [] : parsedTasks,
            steps: steps,
            isEnded: ended,
            fallback: Net.str(be, "statusName")
        )
        return resolved.isEmpty ? nil : resolved
    }

    static func fetchAndCacheResolvedStatus(
        for orderId: String,
        forceRefresh: Bool = false,
        background: Bool = true
    ) async -> String? {
        guard !orderId.isEmpty else { return nil }
        let key = detailCacheKey(for: orderId)
        let startEpoch = statusCacheEpoch
        if !forceRefresh, let cached = cachedResolvedStatus(for: orderId) {
            return cached
        }
        let ns = DiskSWRCache.currentNamespace()
        if !forceRefresh,
           let hit = await DiskSWRCache.shared.loadRawData(namespace: ns, key: "dispatch_detail|\(orderId)", freshTTL: 120, maxStaleTTL: 7 * 24 * 3600) {
            let rawData = hit.value
            let statusFromDisk: String? = await Task.detached(priority: background ? .utility : .userInitiated) {
                guard let obj = try? JSONSerialization.jsonObject(with: rawData) else { return nil }
                return Self.resolveDetailStatus(from: obj)
            }.value
            if let statusFromDisk, (hit.isFresh || isTerminalStatus(statusFromDisk)),
               !Task.isCancelled, statusCacheEpoch == startEpoch, detailCacheKey(for: orderId) == key {
                resolvedStatusCache[key] = CachedResolvedStatus(status: statusFromDisk, savedAt: hit.savedAt)
                recordTerminalStatusIfApplicable(statusFromDisk, for: orderId)
                return statusFromDisk
            }
        }
        do {
            // 首屏可见卡片可走前台高速池，其余走独立后台连接池；统一禁用推测重登
            let raw = try await Net.shared.getQuery(
                "SIPAIIS_DataCenter/work/processAdjustment/showView.do",
                ["id": orderId],
                background: background,
                timeoutInterval: 10,
                allowSpeculativeRelogin: false,
                retryOnConnectionLost: false
            )
            try Task.checkCancellation()
            let box = RawBox(value: raw)
            let statusFromNet: String? = await Task.detached(priority: background ? .utility : .userInitiated) {
                Self.resolveDetailStatus(from: box.value)
            }.value
            guard let statusFromNet, !statusFromNet.isEmpty else { return nil }
            guard !Task.isCancelled, statusCacheEpoch == startEpoch, detailCacheKey(for: orderId) == key else {
                return nil
            }
            resolvedStatusCache[key] = CachedResolvedStatus(status: statusFromNet, savedAt: Date())
            recordTerminalStatusIfApplicable(statusFromNet, for: orderId)
            Task.detached(priority: .utility) {
                if JSONSerialization.isValidJSONObject(box.value),
                   let data = try? JSONSerialization.data(withJSONObject: box.value) {
                    DiskSWRCache.shared.saveRawData(data, namespace: ns, key: "dispatch_detail|\(orderId)")
                }
            }
            return statusFromNet
        } catch {
            return nil
        }
    }

    static func invalidateAllCaches(businessId: String? = nil, unitIDs: [String] = []) {
        clearDetailCache(orderId: businessId)
        let ns = DiskSWRCache.currentNamespace()
        DiskSWRCache.shared.remove(namespace: ns, key: "dispatch_list")
        ScheduleListStore.invalidateDiskCache(units: unitIDs)
    }

    private static func buildAttachmentItems(from steps: [FlowStep]) -> (all: [RemoteAttachmentItem], byStep: [String: [RemoteAttachmentItem]]) {
        var collected: [RemoteAttachmentItem] = []
        var byStep: [String: [RemoteAttachmentItem]] = [:]
        for (idx, step) in steps.enumerated() {
            let stepTitle = step.taskName.isEmpty ? "流程附件" : step.taskName
            let stepKey = "step-\(idx)-\(step.id)"
            let imgs: [RemoteAttachmentItem] = step.files.compactMap { file in
                guard !file.filepath.isEmpty else { return nil }
                // 统一使用 .workOrder(namespace: "taskmaterial")，既优先直连又自动兼容 download.do 404 回退
                let item = RemoteAttachmentItem(
                    source: .workOrder(path: file.filepath, namespace: "taskmaterial"),
                    filename: file.filename,
                    subtitle: stepTitle
                )
                return item.isImage ? item : nil
            }
            if !imgs.isEmpty {
                byStep[stepKey] = imgs
                collected.append(contentsOf: imgs)
            }
        }
        return (RemoteAttachmentItem.deduplicatedImages(from: collected), byStep)
    }

    @discardableResult
    func restoreCachedDetail(_ id: String) -> Bool {
        guard !id.isEmpty, let snap = Self.detailCache[Self.detailCacheKey(for: id)] else { return false }
        contents = snap.contents
        status = snap.status
        detailTasks = snap.tasks
        detailIsEnded = snap.isEnded
        loadedEntity = snap.entity
        steps = snap.steps
        cachedAllImageItems = snap.allImages
        cachedStepImagesByStepID = snap.stepImages
        detailRows = Self.fields(for: snap.entity, steps: snap.steps, userDirectory: UserDirectoryCache.shared.namesByID)
        return true
    }

    func restoreDiskCachedDetailIfNeeded(_ id: String) async -> Bool {
        guard !id.isEmpty, steps.isEmpty else { return false }
        let ns = DiskSWRCache.currentNamespace()
        guard let hit = await DiskSWRCache.shared.loadRawData(namespace: ns, key: "dispatch_detail|\(id)", maxStaleTTL: 24 * 3600) else { return false }
        let parsed: RawBox? = await Task.detached(priority: .userInitiated) {
            guard let obj = try? JSONSerialization.jsonObject(with: hit.data) else { return nil }
            return RawBox(value: obj)
        }.value
        guard let raw = parsed?.value else { return false }
        return applyDetailPayload(raw, id: id, savedAt: hit.savedAt, persistToDisk: false)
    }

    func isDetailCacheFresh(_ id: String, maxAge: TimeInterval = 60) -> Bool {
        guard let snap = Self.detailCache[Self.detailCacheKey(for: id)] else { return false }
        return Date().timeIntervalSince(snap.savedAt) <= maxAge
    }

    // MARK: 列表
    /// 照 j5/a.smali：调度单页签走 processAdjustment/getTaskList.do
    /// 参数 page / rows / sort / order / taskIds
    func loadList(nextPage: Bool = false, forceRefresh: Bool = false) async {
        if nextPage {
            guard !loading, hasMore else { return }
        } else {
            guard !(loading && !loadingMore) else { return }
            listGeneration &+= 1
        }
        let generation = listGeneration
        let page = nextPage ? listPage + 1 : 1
        loading = true
        loadingMore = nextPage
        listError = nil
        lastFailedWasNextPage = false
        defer {
            if listGeneration == generation {
                loading = false
                loadingMore = false
            }
        }
        let ns = DiskSWRCache.currentNamespace()
        if !nextPage && orders.isEmpty {
            if let hit = await DiskSWRCache.shared.loadRawData(namespace: ns, key: "dispatch_list", freshTTL: 45, maxStaleTTL: 24 * 3600),
               listGeneration == generation, orders.isEmpty {
                let decoded: ([DispatchOrder], Int?)? = await Task.detached(priority: .userInitiated) {
                    guard let raw = try? JSONSerialization.jsonObject(with: hit.value) else { return nil }
                    let root = Net.dict(raw)
                    let result = Net.dict(root["result"])
                    guard let records = Net.objectRows(result["rows"]) ?? Net.objectRows(root["rows"]) else { return nil }
                    var seenIDs = Set<String>()
                    let list = records.compactMap(DispatchOrder.init).filter { seenIDs.insert($0.id).inserted }
                    let total = Net.optionalInt(result, "total") ?? Net.optionalInt(root, "total")
                    return (list, total)
                }.value
                if listGeneration == generation, orders.isEmpty, let (parsedList, cachedTotal) = decoded {
                    let cachedOrders = parsedList.filter { !deletedBusinessIDs.contains($0.businessId) }
                    if !cachedOrders.isEmpty {
                        orders = cachedOrders
                        listPage = 1
                        updatedAt = hit.savedAt
                        if let cachedTotal, cachedTotal > 0 {
                            hasMore = pageSize < cachedTotal
                        } else {
                            hasMore = parsedList.count == pageSize
                        }
                        if !forceRefresh && hit.isFresh {
                            prefetchTopDetails(Array(cachedOrders.prefix(2).map(\.businessId)))
                            return
                        }
                    }
                }
            }
        }
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_DataCenter/work/processAdjustment/getTaskList.do",
                ["page": String(page), "rows": String(pageSize), "sort": "insdt",
                 "order": "desc", "taskIds": ""])
            try Task.checkCancellation()
            guard listGeneration == generation else { return }
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            guard let records = Net.objectRows(result["rows"]) ?? Net.objectRows(root["rows"]) else {
                throw APIError.message(Net.message(raw, fallback: "调度单加载失败"))
            }
            let pageOrders = records.compactMap(DispatchOrder.init)
            guard records.isEmpty || !pageOrders.isEmpty else {
                throw APIError.message("无法读取调度单列表，请重试")
            }
            UserDirectoryCache.shared.learn(from: records.flatMap { [$0, Net.dict($0["businessEntity"]), Net.dict($0["task"])] })
            let filteredPage = pageOrders.filter { !deletedBusinessIDs.contains($0.businessId) }
            if !nextPage {
                let serverIDs = Set(pageOrders.map(\.businessId))
                deletedBusinessIDs = deletedBusinessIDs.intersection(serverIDs)
                let box = RawBox(value: raw)
                Task.detached(priority: .utility) {
                    guard JSONSerialization.isValidJSONObject(box.value),
                          let data = try? JSONSerialization.data(withJSONObject: box.value) else { return }
                    DiskSWRCache.shared.saveRawData(data, namespace: ns, key: "dispatch_list")
                }
            }
            var identifiers = Set(nextPage ? orders.map(\.id) : [])
            let newOrders = filteredPage.filter { identifiers.insert($0.id).inserted }
            orders = nextPage ? orders + newOrders : newOrders
            listPage = page
            let count = Net.optionalInt(result, "total") ?? Net.optionalInt(root, "total")
            if let count, count > 0 {
                hasMore = !records.isEmpty && page * pageSize < count
            } else {
                hasMore = records.count == pageSize
            }
            if !nextPage {
                updatedAt = Date()
                prefetchTopDetails(Array(orders.prefix(2).map(\.businessId)))
            }
        } catch {
            if listGeneration == generation && !Task.isCancelled && !(error is CancellationError) {
                listError = error.localizedDescription
                lastFailedWasNextPage = nextPage
            }
        }
    }

    /// 列表首屏加载后静默预热前 2 条未缓存调度单详情，点开即秒显流程与照片缩略图
    func prefetchTopDetails(_ businessIDs: [String]) {
        let targets = businessIDs.filter { !$0.isEmpty && !isDetailCacheFresh($0, maxAge: 180) }
        guard !targets.isEmpty else { return }
        prefetchDetailsTask?.cancel()
        let ns = DiskSWRCache.currentNamespace()
        prefetchDetailsTask = Task(priority: .utility) {
            try? await Task.sleep(nanoseconds: 500_000_000)
            for id in targets {
                guard !Task.isCancelled else { return }
                if await MainActor.run(body: { Net.shared.hasActiveForegroundTraffic || AttachmentMediaCache.shared.hasActiveUserDownload }) {
                    return
                }
                if let diskHit = await DiskSWRCache.shared.loadRawData(namespace: ns, key: "dispatch_detail|\(id)", freshTTL: 180, maxStaleTTL: 24 * 3600),
                   diskHit.isFresh {
                    continue
                }
                if let raw = try? await Net.shared.getQuery(
                    "SIPAIIS_DataCenter/work/processAdjustment/showView.do",
                    ["id": id],
                    background: true,
                    timeoutInterval: 10,
                    allowSpeculativeRelogin: false,
                    retryOnConnectionLost: false
                ) {
                    guard !Task.isCancelled else { return }
                    let box = RawBox(value: raw)
                    let resolved: String? = await Task.detached(priority: .utility) {
                        if JSONSerialization.isValidJSONObject(box.value),
                           let data = try? JSONSerialization.data(withJSONObject: box.value) {
                            DiskSWRCache.shared.saveRawData(data, namespace: ns, key: "dispatch_detail|\(id)")
                        }
                        return Self.resolveDetailStatus(from: box.value)
                    }.value
                    if let resolved, !resolved.isEmpty {
                        await MainActor.run {
                            let ckey = Self.detailCacheKey(for: id)
                            Self.resolvedStatusCache[ckey] = CachedResolvedStatus(status: resolved, savedAt: Date())
                            Self.recordTerminalStatusIfApplicable(resolved, for: id)
                        }
                    }
                }
            }
        }
    }

    nonisolated static func fields(
        for order: [String: Any],
        steps: [FlowStep] = [],
        userDirectory: [String: String] = [:]
    ) -> [(String, String)] {
        let company = Net.dict(order["targetCompany"])
        let companyName = Net.str(company, "name")
        let dates = [Net.str(order, "stdt"), Net.str(order, "eddt")]
            .map { String($0.prefix(10)) }.filter { !$0.isEmpty }
        let range = dates.first == dates.last ? dates.first ?? "" : dates.joined(separator: " 至 ")
        let level = Net.str(order, "adjustmentLevel")
        let issuer = WorkOrderIssuerInfo.resolve(
            dicts: [order],
            flowEntries: steps.map { ($0.taskName, $0.userName, $0.time) },
            userDirectory: userDirectory
        )
        return [
            ("调度厂区", companyName.isEmpty ? Net.str(company, "sname") : companyName),
            ("下发人", issuer.person),
            ("下发时间", issuer.time),
            ("调度类型", Net.str(order, "typeName")),
            ("调度等级", ["1": "一级", "2": "二级", "3": "三级"][level] ?? level),
            ("调度日期", range)
        ]
    }

    /// 识别 Activiti 流程已结束的多种服务端字段（列表与详情共用）。
    nonisolated static func detectEnded(in dicts: [[String: Any]]) -> Bool {
        let endTimeKeys = ["endTime", "finishTime", "actEndTime", "procEndTime"]
        let endFlagKeys = ["isEnd", "processStatus", "procStatus"]
        let endTokens: Set<String> = ["1", "true", "end", "finished", "completed", "已办结", "已完成", "结束"]
        for d in dicts where !d.isEmpty {
            for key in endTimeKeys {
                if !PlantReadingValue.clean(Net.str(d, key)).isEmpty { return true }
            }
            for key in endFlagKeys {
                let v = PlantReadingValue.clean(Net.str(d, key)).lowercased()
                if !v.isEmpty && endTokens.contains(v) { return true }
            }
        }
        return false
    }

    nonisolated private static func isRejectedStep(_ step: FlowStep) -> Bool {
        let record = PlantReadingValue.clean(step.record)
        let taskName = PlantReadingValue.clean(step.taskName)
        if record.contains("不通过") || taskName.contains("驳回") || taskName.contains("退回") {
            return true
        }
        // 避免“审核结果为：通过。审核意见：已按上次驳回意见整改完成”被误判为已驳回
        if record.contains("审核结果为：通过") || record.contains("审核结果：通过")
            || record.contains("审核结果为:通过") || record.contains("审核结果:通过") {
            return false
        }
        return record.contains("驳回") || record.contains("退回")
    }

    /// 统一解析调度单状态：SIPAIIS Activiti 流程办结后 `businessEntity.status` 常保持 `"1"` 而 `tasks` 变为空数组，
    /// 因此优先以明确的终态 / 结束标记 / 活动 `tasks` 判定「已完成」，避免已提交通过的调度单一直误显「办理中」。
    nonisolated static func resolveStatus(
        rawStatus: String,
        tasks: [[String: Any]]?,
        steps: [FlowStep] = [],
        isEnded: Bool = false,
        fallback: String = ""
    ) -> String {
        let st = PlantReadingValue.clean(rawStatus)
        if st == "3" || st == "已驳回" || st == "已退回" { return "已驳回" }
        if st == "0" || st == "草稿" { return "草稿" }
        if st == "2" || st == "已完成" || st == "已办结" { return "已完成" }

        if isEnded {
            if let last = steps.last, isRejectedStep(last) {
                return "已驳回"
            }
            return "已完成"
        }

        if let tasks {
            if let first = tasks.first {
                let taskName = PlantReadingValue.clean(Net.str(first, "name"))
                return taskName.isEmpty ? "办理中" : taskName
            }
            // tasks 明确存在且为空数组 -> Activiti 流程已无待办节点，即已办结
            if let last = steps.last, isRejectedStep(last) {
                return "已驳回"
            }
            return "已完成"
        }

        let cleanFallback = PlantReadingValue.clean(fallback)
        if cleanFallback == "已完成" || cleanFallback == "已办结" {
            return "已完成"
        }
        if cleanFallback == "已驳回" || cleanFallback == "已退回" {
            return "已驳回"
        }
        if cleanFallback == "草稿" {
            return "草稿"
        }
        if !st.isEmpty && !st.allSatisfy(\.isNumber) {
            return st
        }
        if st == "1" {
            return cleanFallback.isEmpty ? "办理中" : cleanFallback
        }
        return cleanFallback
    }

    // MARK: 详情
    @discardableResult
    private func applyDetailPayload(_ raw: Any, id: String, savedAt: Date, persistToDisk: Bool) -> Bool {
        let root = Net.dict(raw)
        let res = Net.dict(root["result"])
        let be = Net.dict(res["businessEntity"])
        guard !be.isEmpty else { return false }
        loadedEntity = be
        contents = Net.str(be, "contents")
        status = Net.str(be, "status")
        let parsedTasks: [[String: Any]]?
        if let rows = Net.objectRows(res["tasks"]) ?? Net.objectRows(be["tasks"]) ?? Net.objectRows(root["tasks"]) {
            parsedTasks = rows
        } else if res["tasks"] is NSNull || be["tasks"] is NSNull || root["tasks"] is NSNull {
            parsedTasks = []
        } else {
            parsedTasks = nil
        }
        detailTasks = parsedTasks
        var ended = Self.detectEnded(in: [be, res, root])

        let recordRows = Net.array(res["businessUnitRecords"])
        UserDirectoryCache.shared.learn(from: [be] + recordRows)
        var out: [FlowStep] = []
        var indexBySignature: [String: Int] = [:]
        for r in recordRows {
            let u = Net.dict(r["user"])
            let stepID = Net.str(r, "id")
            let taskName = Net.str(r, "taskName")
            let record = Self.mergedStepRecord(from: r)
            let userName = Net.str(u, "caption")
            let time = Net.str(r, "insdt")
            let cleanTime = WorkOrderIssuerInfo.cleanTimestamp(time)
            var seenPaths = Set<String>()
            let dedupFiles: [FlowFileItem] = Net.array(r, key: "files").compactMap { rawFile in
                let rawPath = Net.str(rawFile, "filepath")
                let path = rawPath.isEmpty ? Net.str(rawFile, "filePath") : rawPath
                let normPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
                if !normPath.isEmpty, !seenPaths.insert(normPath).inserted { return nil }
                let rawName = Net.str(rawFile, "filename")
                let name = rawName.isEmpty ? Net.str(rawFile, "fileName") : rawName
                return FlowFileItem(id: Net.str(rawFile, "id"), filename: name, filepath: normPath)
            }
            // 后端 businessUnitRecords 偶发因多候选/附件联表返回重复审核节点：按语义内容去重并合并唯一附件
            let signature = [
                taskName.trimmingCharacters(in: .whitespacesAndNewlines),
                record.trimmingCharacters(in: .whitespacesAndNewlines),
                userName.trimmingCharacters(in: .whitespacesAndNewlines),
                cleanTime
            ].joined(separator: "|")
            if !signature.replacingOccurrences(of: "|", with: "").isEmpty,
               let existingIdx = indexBySignature[signature] {
                var existingPaths = Set(out[existingIdx].files.map(\.filepath).filter { !$0.isEmpty })
                for f in dedupFiles {
                    if f.filepath.isEmpty || existingPaths.insert(f.filepath).inserted {
                        out[existingIdx].files.append(f)
                    }
                }
                continue
            }
            var s = FlowStep(
                id: stepID,
                taskName: taskName,
                record: record,
                userName: userName,
                time: time,
                processid: Net.str(r, "processid"),
                taskid: Net.str(r, "taskid"),
                taskdefinitionkey: Net.str(r, "taskdefinitionkey"),
                type: Net.str(r, "type"))
            s.files = dedupFiles
            if !signature.replacingOccurrences(of: "|", with: "").isEmpty {
                indexBySignature[signature] = out.count
            }
            out.append(s)
        }
        steps = out
        if !ended && (parsedTasks == nil || parsedTasks?.isEmpty == true),
           let last = out.last,
           out.allSatisfy({ !$0.isActionable }),
           Self.isTerminalRecordText(last.record, taskName: last.taskName) {
            ended = true
        }
        detailIsEnded = ended
        let built = Self.buildAttachmentItems(from: out)
        cachedAllImageItems = built.all
        cachedStepImagesByStepID = built.byStep
        detailRows = Self.fields(for: be, steps: out, userDirectory: UserDirectoryCache.shared.namesByID)
        let cacheKey = Self.detailCacheKey(for: id)
        let resolvedNow = Self.resolveStatus(
            rawStatus: status,
            tasks: detailIsEnded ? [] : detailTasks,
            steps: out,
            isEnded: detailIsEnded,
            fallback: Net.str(be, "statusName")
        )
        if !resolvedNow.isEmpty {
            Self.resolvedStatusCache[cacheKey] = CachedResolvedStatus(status: resolvedNow, savedAt: savedAt)
            Self.recordTerminalStatusIfApplicable(resolvedNow, for: id)
        }
        Self.detailCache[cacheKey] = CachedDetailSnapshot(
            contents: contents,
            status: status,
            tasks: detailTasks,
            isEnded: detailIsEnded,
            entity: be,
            steps: out,
            allImages: built.all,
            stepImages: built.byStep,
            savedAt: savedAt
        )
        if Self.detailCache.count > 24 {
            if let oldestKey = Self.detailCache.min(by: { $0.value.savedAt < $1.value.savedAt })?.key,
               oldestKey != cacheKey {
                Self.detailCache.removeValue(forKey: oldestKey)
            }
        }
        if persistToDisk {
            let ns = DiskSWRCache.currentNamespace()
            let box = RawBox(value: raw)
            Task.detached(priority: .utility) {
                guard JSONSerialization.isValidJSONObject(box.value),
                      let data = try? JSONSerialization.data(withJSONObject: box.value) else { return }
                DiskSWRCache.shared.saveRawData(data, namespace: ns, key: "dispatch_detail|\(id)")
            }
        }
        return true
    }

    func loadDetail(_ id: String, force: Bool = false) async {
        if !force && loading { return }
        let reqID = UUID()
        detailRequestID = reqID
        loading = true
        detailError = nil
        defer { if detailRequestID == reqID { loading = false } }
        do {
            let raw = try await Net.shared.getQuery(
                "SIPAIIS_DataCenter/work/processAdjustment/showView.do", ["id": id])
            try Task.checkCancellation()
            guard detailRequestID == reqID else { return }
            guard applyDetailPayload(raw, id: id, savedAt: Date(), persistToDisk: true) else {
                throw APIError.message(Net.message(raw))
            }
        } catch {
            if detailRequestID == reqID && !Task.isCancelled && !(error is CancellationError) { detailError = error.localizedDescription }
        }
    }

    // MARK: 删除调度单（与网页端 omp.gdgyep.com 完全同一接口，手机端删除后网站实时同步删除）
    /// POST SIPAIIS_DataCenter/work/processAdjustment/delete.do  form: id=<businessId>
    static func deleteOrder(id: String) async throws {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw APIError.message("缺少调度单编号，无法删除")
        }
        let raw = try await Net.shared.post(
            "SIPAIIS_DataCenter/work/processAdjustment/delete.do",
            ["id": trimmed]
        )
        guard Net.isOK(raw) else {
            throw APIError.message(Net.message(raw, fallback: "删除调度单失败"))
        }
        invalidateAllCaches(businessId: trimmed)
    }

    func removeOrder(businessId: String) {
        if !businessId.isEmpty { deletedBusinessIDs.insert(businessId) }
        orders.removeAll { $0.businessId == businessId }
        DiskSWRCache.shared.remove(namespace: DiskSWRCache.currentNamespace(), key: "dispatch_list")
    }

    func removeTask(taskId: String) {
        guard !taskId.isEmpty else { return }
        orders.removeAll { $0.taskId == taskId }
        DiskSWRCache.shared.remove(namespace: DiskSWRCache.currentNamespace(), key: "dispatch_list")
    }

}

struct DispatchScreen: View {
    @EnvironmentObject var app: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var store = DispatchStore()
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
    @State private var lastLoadedKey = ""
    @State private var lastLoadedRefreshKey = ""
    @State private var ignoredDispatchRevision = -1
    @State private var activeAlert: ActiveAlert?
    @State private var deletingOrderID: String?
    let keyword: String
    var refreshTrigger: Int = 0
    var isActive: Bool = true

    private enum ActiveAlert: Identifiable {
        case confirmDelete(DispatchOrder)
        case deleteError(String)
        var id: String {
            switch self {
            case .confirmDelete(let order): return "del-\(order.businessId)"
            case .deleteError(let msg): return "err-\(msg)"
            }
        }
    }

    private var visibleOrders: [DispatchOrder] {
        let query = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty { return store.orders }
        return store.orders.filter { order in
            let issuer = order.issuerInfo(userDirectory: userDirectory.namesByID).person
            return [order.statusText, order.contents, order.company, issuer].contains {
                $0.localizedCaseInsensitiveContains(query)
            }
        }
    }

    var body: some View {
        let items = visibleOrders
        let showInitialLoading = store.updatedAt == nil && store.listError == nil && store.orders.isEmpty
        return PullRefreshScrollView(updatedAt: store.updatedAt,
                                     centerShortContent: !showInitialLoading && items.isEmpty,
                                     refresh: { await store.loadList(forceRefresh: true) }) {
            if showInitialLoading {
                WorkOrderSkeletonList(topPadding: 6)
            } else if let error = store.listError, store.orders.isEmpty {
                EmptyHint(
                    text: error,
                    isError: true,
                    actionTitle: "重新加载",
                    action: { Task { await store.loadList(forceRefresh: true) } }
                )
            } else if items.isEmpty {
                EmptyHint(
                    text: store.orders.isEmpty ? "暂无调度单" : "未找到匹配「\(keyword)」的调度单",
                    systemImage: store.orders.isEmpty ? nil : "magnifyingglass"
                )
            } else {
                LazyVStack(spacing: 10) {
                    if let error = store.listError, !store.lastFailedWasNextPage {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.footnote)
                                .foregroundColor(C.dangerRed)
                            Text(error)
                                .font(.footnote)
                                .foregroundColor(C.dangerRed)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button("重试") {
                                Task { await store.loadList(forceRefresh: true) }
                            }
                            .font(.footnote.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundColor(C.barAccent)
                            .frame(minWidth: 44, minHeight: 44)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .background(C.dangerRed.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    ForEach(items) { order in
                        let isDeleting = deletingOrderID == order.businessId
                        Button {
                            app.pushRootView {
                                if order.taskId.isEmpty {
                                    DispatchDetailScreen(orderId: order.businessId, previewContents: order.contents,
                                                         previewOrder: order.previewOrder,
                                                         previewStatus: order.statusText,
                                                         onDeleted: {
                                        ignoredDispatchRevision = app.dispatchRevision
                                        store.removeOrder(businessId: order.businessId)
                                        DispatchStore.clearDetailCache(orderId: order.businessId)
                                    })
                                } else {
                                    ScheduleAuditScreen(taskId: order.taskId, businessId: order.businessId,
                                                        previewContents: order.contents, previewOrder: order.previewOrder,
                                                        onSubmitted: {
                                        store.removeTask(taskId: order.taskId)
                                        DispatchStore.clearDetailCache(orderId: order.businessId)
                                        // ScheduleAuditScreen 已递增 app.dispatchRevision，无需重复触发第二份 loadList
                                    }, onDeleted: {
                                        ignoredDispatchRevision = app.dispatchRevision
                                        store.removeOrder(businessId: order.businessId)
                                        DispatchStore.clearDetailCache(orderId: order.businessId)
                                    })
                                }
                            }
                        } label: {
                            card(order, isDeleting: isDeleting)
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                        .disabled(isDeleting)
                        .contextMenu {
                            if deletingOrderID == nil {
                                Button(role: .destructive) {
                                    Haptics.selection()
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                        activeAlert = .confirmDelete(order)
                                    }
                                } label: {
                                    Label("删除调度单", systemImage: "trash")
                                }
                            }
                        }
                        .onAppear {
                            if isActive && store.hasMore && !store.loading && store.listError == nil && order.id == items.last?.id {
                                Task { await store.loadList(nextPage: true) }
                            }
                        }
                    }
                    ListPaginationFooter(
                        loadingMore: store.loadingMore,
                        hasMore: store.hasMore,
                        error: store.lastFailedWasNextPage ? store.listError : nil,
                        count: items.count,
                        onLoadMore: {
                            let retryNextPage = store.listError == nil ? true : store.lastFailedWasNextPage
                            Task { await store.loadList(nextPage: retryNextPage, forceRefresh: !retryNextPage) }
                        }
                    )
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 16)
            }
        }
        .background(C.bg)
        // 统一受 isActive 门控且不随 app.unit 盲目清空重拉（getTaskList.do 不依赖 unitId），彻底消除隐藏页惊群与双发
        .task(id: "\(isActive)|\(app.foregroundRefresh)|\(app.dispatchRevision)|\(refreshTrigger)") {
            guard isActive else { return }
            Task { await userDirectory.ensureLoaded() }
            let refreshKey = "\(app.foregroundRefresh)|\(refreshTrigger)"
            let key = "\(refreshKey)|\(app.dispatchRevision)"
            if app.dispatchRevision == ignoredDispatchRevision {
                ignoredDispatchRevision = -1
                if store.updatedAt != nil && store.listError == nil && lastLoadedRefreshKey == refreshKey {
                    lastLoadedKey = key
                    return
                }
            }
            if store.updatedAt != nil && store.listError == nil && lastLoadedKey == key { return }
            let shouldForce = !lastLoadedKey.isEmpty
            await store.loadList(forceRefresh: shouldForce)
            if !Task.isCancelled && store.listError == nil {
                lastLoadedKey = key
                lastLoadedRefreshKey = refreshKey
            }
        }
        .alert(item: $activeAlert) { alert in
            switch alert {
            case .confirmDelete(let order):
                let snippet = order.contents.isEmpty ? "该条调度单" : "「\(order.contents.prefix(36))」"
                return Alert(
                    title: Text("确认删除调度单"),
                    message: Text("确定要删除\(snippet)吗？删除后网页端与手机端将同步删除，不可恢复。"),
                    primaryButton: .destructive(Text("删除")) {
                        Task { await performDelete(order) }
                    },
                    secondaryButton: .cancel(Text("取消"))
                )
            case .deleteError(let msg):
                return Alert(
                    title: Text("删除失败"),
                    message: Text(msg),
                    dismissButton: .cancel(Text("知道了"))
                )
            }
        }
    }

    private func performDelete(_ order: DispatchOrder) async {
        guard deletingOrderID == nil else { return }
        let startedAt = Date()
        deletingOrderID = order.businessId
        defer { deletingOrderID = nil }
        do {
            try await DispatchStore.deleteOrder(id: order.businessId)
            let orderUnitID = Net.str(Net.dict(order.previewOrder["targetCompany"]), "id")
            let affectedUnits = Array(Set([app.unit, orderUnitID].filter { !$0.isEmpty }))
            DispatchStore.invalidateAllCaches(businessId: order.businessId, unitIDs: affectedUnits)
            Haptics.success()
            if reduceMotion {
                store.removeOrder(businessId: order.businessId)
            } else {
                withAnimation(.easeOut(duration: 0.2)) {
                    store.removeOrder(businessId: order.businessId)
                }
            }
            ignoredDispatchRevision = app.dispatchRevision + 1
            app.dispatchRevision += 1
            app.show("调度单已同步删除", style: .success)
        } catch {
            Haptics.error()
            let elapsed = Date().timeIntervalSince(startedAt)
            if elapsed < 0.28 {
                try? await Task.sleep(nanoseconds: UInt64((0.28 - elapsed) * 1_000_000_000))
            }
            guard isActive else { return }
            activeAlert = .deleteError(error.localizedDescription)
        }
    }

    private func levelBadge(_ rawLevel: String) -> (text: String, color: Color)? {
        switch rawLevel {
        case "1": return ("一级", C.dangerRed)
        case "2": return ("二级", C.warnOrange)
        case "3": return ("三级", C.barAccent)
        default: return rawLevel.isEmpty ? nil : ("\(rawLevel)级", C.barAccent)
        }
    }

    private func card(_ order: DispatchOrder, isDeleting: Bool) -> some View {
        let issuer = order.issuerInfo(userDirectory: userDirectory.namesByID)
        let typeName = PlantReadingValue.clean(Net.str(order.previewOrder, "typeName"))
        let levelInfo = levelBadge(PlantReadingValue.clean(Net.str(order.previewOrder, "adjustmentLevel")))
        let accentColor: Color = levelInfo?.color ?? C.barAccent
        let fileCount = Net.optionalInt(order.previewOrder, "fileCount") ?? Net.array(order.previewOrder, key: "files").count

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                AdaptiveIconBadge(content: .symbol("arrow.triangle.branch"), accent: accentColor, size: 24)
                let cleanStatusText = PlantReadingValue.clean(order.statusText)
                Text(cleanStatusText.isEmpty ? (typeName.isEmpty ? "工艺调度" : typeName) : cleanStatusText)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(C.text)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if isDeleting {
                    ProgressView().scaleEffect(0.75)
                } else if let levelInfo {
                    StatusPill(text: levelInfo.text, color: levelInfo.color)
                }
            }
            if !order.company.isEmpty || !typeName.isEmpty || fileCount > 0 {
                HStack(spacing: 6) {
                    if !order.company.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: "building.2.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(C.barAccent)
                            Text(order.company)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(C.barAccent)
                                .lineLimit(1)
                        }
                    }
                    if !typeName.isEmpty {
                        Text(order.company.isEmpty ? typeName : "· \(typeName)")
                            .font(.caption)
                            .foregroundStyle(C.sub)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if fileCount > 0 {
                        Label("\(fileCount)", systemImage: "paperclip")
                            .font(.caption2.weight(.medium).monospacedDigit())
                            .foregroundStyle(C.barAccent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(C.barAccent.opacity(0.10), in: Capsule())
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
            if !order.contents.isEmpty {
                Text(order.contents)
                    .font(.system(size: 14.5))
                    .foregroundStyle(C.bodyText)
                    .lineSpacing(2.5)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
            }
            if !issuer.isEmpty {
                WorkOrderIssuerLine(label: "下发", info: issuer)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(C.cardBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        .opacity(isDeleting ? 0.55 : 1)
        .padding(.top, 12)
        .padding(.bottom, 12)
        .padding(.trailing, 13)
        .padding(.leading, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) {
            Capsule()
                .fill(accentColor.opacity(0.88))
                .frame(width: 3.5)
                .padding(.vertical, 12)
                .padding(.leading, 5)
        }
        .elevatedCard(cornerRadius: 15)
        .accessibilityElement(children: .combine)
    }
}

struct DispatchDetailScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
    let orderId: String
    var previewContents = ""
    var previewOrder: [String: Any] = [:]
    var previewStatus = ""
    var onDeleted: (() -> Void)? = nil
    @StateObject private var store = DispatchStore()
    @State private var downloadingPath: String?
    @State private var previewItem: PreviewDocItem?
    @State private var gallerySession: AttachmentGallerySession?
    @State private var deleting = false
    @State private var activeAlert: DetailAlert?

    private struct PreviewDocItem: Identifiable {
        let id = UUID()
        let url: URL
    }

    private enum DetailAlert: Identifiable {
        case attachmentFailure(file: FlowFileItem, message: String, canRetry: Bool)
        case confirmDelete
        case deleteError(String)
        var id: String {
            switch self {
            case .attachmentFailure(let f, let m, _): return "att-\(f.id)-\(m)"
            case .confirmDelete: return "confirm-del"
            case .deleteError(let m): return "del-err-\(m)"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(
                title: "调度单详情",
                trailing: orderId.isEmpty ? nil : AnyView(
                    Button {
                        Haptics.selection()
                        activeAlert = .confirmDelete
                    } label: {
                        HeaderGlassPill {
                            HStack(spacing: 4) {
                                if deleting {
                                    ProgressView().tint(.white).scaleEffect(0.75)
                                } else {
                                    Image(systemName: "trash")
                                        .font(.caption.weight(.semibold))
                                }
                                Text(deleting ? "删除中" : "删除")
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                        }
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                    .disabled(deleting)
                    .accessibilityLabel("删除调度单")
                ),
                back: { if !deleting { dismiss() } }
            )
            PullRefreshScrollView(refresh: { await store.loadDetail(orderId, force: true) }) {
                VStack(alignment: .leading, spacing: 14) {
                    orderCard
                    if store.loading && store.steps.isEmpty {
                        ProgressView("正在读取流程记录")
                            .frame(maxWidth: .infinity)
                            .padding()
                    } else if let error = store.detailError, store.steps.isEmpty {
                        EmptyHint(
                            text: error,
                            isError: true,
                            actionTitle: "重新加载",
                            action: { Task { await store.loadDetail(orderId) } }
                        )
                        .elevatedCard(cornerRadius: 14)
                    } else {
                        if let error = store.detailError {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.footnote)
                                    .foregroundColor(C.dangerRed)
                                Text(error)
                                    .font(.footnote)
                                    .foregroundColor(C.dangerRed)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button("重试") {
                                    Task { await store.loadDetail(orderId) }
                                }
                                .font(.footnote.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundColor(C.barAccent)
                                .frame(minWidth: 44, minHeight: 44)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                            .background(C.dangerRed.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        timeline
                    }
                }
                .padding(14)
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .navigationPopGuard(disableEdgePop: deleting)
        .task(id: orderId) {
            Task { await userDirectory.ensureLoaded() }
            if store.steps.isEmpty && store.detailRows.isEmpty {
                var hit = store.restoreCachedDetail(orderId)
                if !hit {
                    hit = await store.restoreDiskCachedDetailIfNeeded(orderId)
                }
                if !hit || !store.isDetailCacheFresh(orderId, maxAge: 60) {
                    await store.loadDetail(orderId)
                }
            }
        }
        .onDisappear {
            // 仅在真正离开调度单详情时取消预取；弹出全屏图片浏览器或 QuickLook 期间绝不杀掉后台邻图下载！
            if gallerySession == nil && previewItem == nil && !store.cachedAllImageItems.isEmpty {
                AttachmentMediaCache.shared.cancelGalleryPrefetches(for: store.cachedAllImageItems)
            }
        }
        .background {
            Color.clear
                .sheet(item: $previewItem) { doc in
                    DarkAdaptedQuickLookSheet(url: doc.url)
                        .ignoresSafeArea()
                }
        }
        .background {
            Color.clear
                .transparentFullScreenCover(item: $gallerySession) { session in
                    AttachmentGalleryViewer(items: session.items, initialIndex: session.initialIndex)
                }
        }
        .alert(item: $activeAlert) { alert in
            switch alert {
            case .attachmentFailure(let file, let message, let canRetry):
                if canRetry {
                    return Alert(
                        title: Text("附件无法打开"),
                        message: Text(message),
                        primaryButton: .default(Text("重试")) {
                            Task { await openAttachment(file) }
                        },
                        secondaryButton: .cancel(Text("取消"))
                    )
                }
                return Alert(
                    title: Text("附件无法打开"),
                    message: Text(message),
                    dismissButton: .default(Text("关闭"))
                )
            case .confirmDelete:
                let text = store.contents.isEmpty ? previewContents : store.contents
                let snippet = text.isEmpty ? "该条调度单" : "「\(text.prefix(40))」"
                return Alert(
                    title: Text("确认删除调度单"),
                    message: Text("确定要删除\(snippet)吗？删除后网页端与手机端将同步删除，不可恢复。"),
                    primaryButton: .destructive(Text("确认删除")) {
                        Task { await deleteCurrentOrder() }
                    },
                    secondaryButton: .cancel(Text("取消"))
                )
            case .deleteError(let msg):
                return Alert(
                    title: Text("删除失败"),
                    message: Text(msg),
                    dismissButton: .cancel(Text("知道了"))
                )
            }
        }
    }

    private func deleteCurrentOrder() async {
        guard !deleting, !orderId.isEmpty else { return }
        let startedAt = Date()
        deleting = true
        defer { deleting = false }
        do {
            try await DispatchStore.deleteOrder(id: orderId)
            let loadedUnit = Net.str(Net.dict(store.loadedEntity["targetCompany"]), "id")
            let previewUnit = Net.str(Net.dict(previewOrder["targetCompany"]), "id")
            let affectedUnits = Array(Set([app.unit, loadedUnit, previewUnit].filter { !$0.isEmpty }))
            DispatchStore.invalidateAllCaches(businessId: orderId, unitIDs: affectedUnits)
            Haptics.success()
            app.dispatchRevision += 1
            app.show("调度单已同步删除", style: .success)
            onDeleted?()
            dismiss()
        } catch {
            Haptics.error()
            let elapsed = Date().timeIntervalSince(startedAt)
            if elapsed < 0.28 {
                try? await Task.sleep(nanoseconds: UInt64((0.28 - elapsed) * 1_000_000_000))
            }
            activeAlert = .deleteError(error.localizedDescription)
        }
    }

    private var orderCard: some View {
        let mergedEntity = previewOrder.merging(store.loadedEntity) { preview, loaded in
            if loaded is NSNull || (loaded as? String)?.isEmpty == true { return preview }
            return loaded
        }
        let nonEmptyFields = DispatchStore.fields(
            for: mergedEntity,
            steps: store.steps,
            userDirectory: userDirectory.namesByID
        ).filter { !$0.1.isEmpty }
        let details = store.contents.isEmpty ? previewContents : store.contents
        let effectiveTasks: [[String: Any]]? = (!store.loadedEntity.isEmpty && store.detailIsEnded)
            ? []
            : (store.detailTasks ?? Net.objectRows(previewOrder["tasks"]))
        let resolvedStatus = DispatchStore.resolveStatus(
            rawStatus: store.status.isEmpty ? Net.str(previewOrder, "status") : store.status,
            tasks: effectiveTasks,
            steps: store.steps,
            isEnded: store.detailIsEnded,
            fallback: previewStatus
        )
        let statusPillColor: Color = resolvedStatus == "已完成"
            ? C.doneText
            : (resolvedStatus == "已驳回" ? C.dangerRed : (resolvedStatus == "草稿" ? C.sub : C.barAccent))
        return VStack(alignment: .leading, spacing: 12) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    Label("调度信息", systemImage: "doc.text")
                        .font(.headline)
                        .foregroundColor(C.text)
                    if !resolvedStatus.isEmpty {
                        StatusPill(text: resolvedStatus, color: statusPillColor)
                    }
                }
            } else {
                HStack {
                    Label("调度信息", systemImage: "doc.text")
                        .font(.headline)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundColor(C.text)
                    Spacer(minLength: 6)
                    if !resolvedStatus.isEmpty {
                        StatusPill(text: resolvedStatus, color: statusPillColor)
                    }
                }
            }

            if !nonEmptyFields.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(nonEmptyFields.enumerated()), id: \.element.0) { index, item in
                        let (label, value) = item
                        Group {
                            if dynamicTypeSize.isAccessibilitySize {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(label).font(.caption).foregroundColor(C.sub)
                                    Text(value).font(.subheadline).foregroundColor(C.text)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                HStack(alignment: .firstTextBaseline, spacing: 10) {
                                    Text(label)
                                        .foregroundColor(C.sub)
                                        .frame(minWidth: 74, alignment: .leading)
                                        .fixedSize(horizontal: true, vertical: false)
                                    Text(value)
                                        .foregroundColor(C.text)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .font(.subheadline)
                            }
                        }
                        .padding(.vertical, 9)
                        if index < nonEmptyFields.count - 1 {
                            Divider()
                        }
                    }
                }
            }

            if !details.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("调度内容").font(.footnote).foregroundColor(C.sub)
                    Text(details).font(.body).foregroundColor(C.text).textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(C.cardBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(C.cardHairline, lineWidth: 0.6))
            }
        }
        .padding(14)
        .elevatedCard(cornerRadius: 14)
    }

    private var timeline: some View {
        let allImages = store.cachedAllImageItems
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("流程记录", systemImage: "clock.arrow.circlepath")
                    .font(.headline)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundColor(C.text)
                Spacer(minLength: 6)
                if allImages.count >= 2 {
                    Button {
                        Haptics.selection()
                        if let first = allImages.first {
                            AttachmentMediaCache.shared.prewarmFullImage(for: first)
                        }
                        gallerySession = AttachmentGallerySession(items: allImages, initialIndex: 0)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "photo.on.rectangle.angled")
                                .font(.caption2.weight(.semibold))
                            Text("全部 \(allImages.count) 张图")
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundColor(C.barAccent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(C.barAccent.opacity(0.14), in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
                }
            }

            if store.steps.isEmpty {
                Text("暂无流程记录").font(.subheadline).foregroundColor(C.sub)
            }
            let keyedSteps: [(index: Int, key: String, step: FlowStep)] = store.steps.enumerated().map { idx, s in
                (idx, "step-\(idx)-\(s.id)", s)
            }
            ForEach(keyedSteps, id: \.key) { entry in
                let index = entry.index
                let stepKey = entry.key
                let step = entry.step
                let stepImages = store.cachedStepImagesByStepID[stepKey] ?? []
                let nonImageFiles: [(Int, FlowFileItem)] = step.files.enumerated().compactMap { idx, file in
                    if !file.filepath.isEmpty && RemoteAttachmentItem.isImageFile(filename: file.filename, path: file.filepath) {
                        return nil
                    }
                    return (idx, file)
                }
                let isLatest = index == store.steps.count - 1
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: isLatest ? "circle.inset.filled" : "circle.fill")
                        .font(.system(size: isLatest ? 12 : 9))
                        .foregroundColor(isLatest ? C.barAccent : C.sub.opacity(0.65))
                        .frame(width: 12)
                        .padding(.top, isLatest ? 4 : 6)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(step.taskName.isEmpty ? "流程节点" : step.taskName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(C.text)
                        if !step.record.isEmpty {
                            Text(step.record).font(.subheadline).foregroundColor(C.bodyText)
                        }
                        let time = WorkOrderIssuerInfo.cleanTimestamp(step.time)
                        let metadata = [step.userName, time].filter { !$0.isEmpty }.joined(separator: "  ")
                        if !metadata.isEmpty {
                            Text(metadata).font(.caption).foregroundColor(C.sub)
                        }
                        if !stepImages.isEmpty {
                            AttachmentThumbnailGrid(
                                items: stepImages,
                                onTap: { tapped in
                                    AttachmentMediaCache.shared.prewarmFullImage(for: tapped)
                                    let fallbackIndex = stepImages.firstIndex(where: { $0.id == tapped.id }) ?? 0
                                    gallerySession = AttachmentGallerySession.make(items: allImages, tapped: tapped)
                                        ?? AttachmentGallerySession(items: stepImages, initialIndex: fallbackIndex)
                                }
                            )
                            .padding(.top, 2)
                        }
                        ForEach(nonImageFiles, id: \.0) { fileIndex, file in
                            attachmentRow(file, number: fileIndex + 1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if index < store.steps.count - 1 { Divider().padding(.leading, 22) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .elevatedCard(cornerRadius: 14)
    }

    private func attachmentRow(_ file: FlowFileItem, number: Int) -> some View {
        let hasPath = !file.filepath.isEmpty
        let downloading = downloadingPath == file.filepath
        let title = file.filename.isEmpty ? "附件 \(number)" : file.filename
        return Button {
            guard hasPath, downloadingPath == nil else { return }
            Task { await openAttachment(file) }
        } label: {
            HStack(spacing: 8) {
                Label(title, systemImage: "paperclip")
                Spacer(minLength: 8)
                if downloading {
                    ProgressView().accessibilityLabel("正在下载")
                } else if hasPath {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                } else {
                    Text("缺少文件地址")
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .font(.footnote.weight(.medium))
            .foregroundColor(hasPath ? C.barAccent : C.sub)
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            .background(C.cardBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(C.cardHairline, lineWidth: 0.6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!hasPath)
    }

    private func openAttachment(_ file: FlowFileItem) async {
        let item = RemoteAttachmentItem(source: .workOrder(path: file.filepath, namespace: "taskmaterial"), filename: file.filename)
        if item.isImage {
            let allImages = store.cachedAllImageItems
            gallerySession = AttachmentGallerySession.make(items: allImages, tapped: item)
                ?? AttachmentGallerySession(items: [item], initialIndex: 0)
            return
        }
        if let cached = AttachmentMediaCache.shared.cachedFileURL(for: item) {
            guard QLPreviewController.canPreview(cached as NSURL) else {
                activeAlert = .attachmentFailure(file: file, message: "当前设备暂不支持直接预览该格式文件", canRetry: false)
                return
            }
            previewItem = PreviewDocItem(url: cached)
            return
        }
        guard downloadingPath == nil else { return }
        downloadingPath = file.filepath
        defer { if downloadingPath == file.filepath { downloadingPath = nil } }
        do {
            let url = try await AttachmentMediaCache.shared.fetchFile(for: item, priority: URLSessionTask.highPriority)
            if Task.isCancelled { return }
            guard gallerySession == nil && previewItem == nil && activeAlert == nil else { return }
            guard QLPreviewController.canPreview(url as NSURL) else {
                activeAlert = .attachmentFailure(file: file, message: "当前设备暂不支持直接预览该格式文件", canRetry: false)
                return
            }
            previewItem = PreviewDocItem(url: url)
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && gallerySession == nil && activeAlert == nil {
                activeAlert = .attachmentFailure(file: file, message: error.localizedDescription, canRetry: true)
            }
        }
    }
}

// MARK: - 相机 / 相册

struct CameraPicker: UIViewControllerRepresentable {
    @Binding var images: [UIImage]
    var useCamera: Bool
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let p = UIImagePickerController()
        if useCamera && UIImagePickerController.isSourceTypeAvailable(.camera) {
            p.sourceType = .camera
        } else {
            p.sourceType = .photoLibrary
        }
        p.delegate = context.coordinator
        return p
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {
        context.coordinator.parent = self
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        var parent: CameraPicker
        private var didFinish = false
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            guard !didFinish else { return }
            didFinish = true
            let parent = self.parent
            let img = info[.originalImage] as? UIImage
            // 立即关闭拍摄/相册面板，杜绝连点「使用照片」造成重复追加
            parent.dismiss()
            guard let img else { return }
            Task { @MainActor in
                let resized = await Task.detached(priority: .userInitiated) {
                    autoreleasepool {
                        img.normalizedUpForEditing(maxSide: 1600)
                    }
                }.value
                parent.images.append(resized)
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            guard !didFinish else { return }
            didFinish = true
            parent.dismiss()
        }
    }
}

extension UIImage {
    nonisolated static func uploadJPEGs(_ images: [UIImage], quality: CGFloat) async throws -> [Data] {
        let encoding = Task.detached(priority: .userInitiated) {
            try images.enumerated().map { index, image in
                try Task.checkCancellation()
                return try autoreleasepool {
                    guard let data = image.resized(maxSide: 1600).jpegData(compressionQuality: quality) else {
                        throw APIError.message("第 \(index + 1) 张照片无法读取")
                    }
                    return data
                }
            }
        }
        return try await withTaskCancellationHandler {
            try await encoding.value
        } onCancel: {
            encoding.cancel()
        }
    }

    func resized(maxSide: CGFloat) -> UIImage {
        let pixelW = size.width * scale
        let pixelH = size.height * scale
        let m = max(pixelW, pixelH)
        guard m > 0 else { return self }
        if m <= maxSide && imageOrientation == .up { return self }
        let ratio = min(1.0, maxSide / m)
        let newSize = CGSize(width: max(1, (pixelW * ratio).rounded()), height: max(1, (pixelH * ratio).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: newSize, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: newSize))
        }
    }
}
