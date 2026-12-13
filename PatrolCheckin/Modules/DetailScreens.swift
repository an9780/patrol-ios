import QuickLook
import SwiftUI
import UIKit

// MARK: - 全局人员通讯录缓存与统一工单下发人/时间解析

/// 全局人员通讯录缓存（userid -> 真实姓名）：首次进入工单模块时静默拉取并本地缓存，
/// 结合流程记录持续补充，确保任意工单在后台仅返回 userID 时也能精确展示到具体下发人。
@MainActor
final class UserDirectoryCache: ObservableObject {
    static let shared = UserDirectoryCache()

    @Published private(set) var namesByID: [String: String] = [:]

    private var loadedServer = ""
    private var loading = false
    private let defaults: UserDefaults
    private let storagePrefix: String

    init(defaults: UserDefaults = .standard, storagePrefix: String = "com.patrol.checkin.userDirectory.v1.") {
        self.defaults = defaults
        self.storagePrefix = storagePrefix
        loadCachedIfAvailable()
    }

    func ensureLoaded() async {
        seedCurrentUser()
        let server = Net.server
        guard !Net.shared.token.isEmpty else { return }
        if loadedServer == server && !namesByID.isEmpty { return }
        guard !loading else { return }
        loading = true
        defer { loading = false }
        loadCachedIfAvailable()
        do {
            let raw = try await Net.shared.query("SIPAIIS_Base/user/getUnitForTree_User.do")
            try Task.checkCancellation()
            let options = FormOption.treeOptions(from: raw, users: true)
            var merged = namesByID
            for opt in options {
                let id = PlantReadingValue.clean(opt.id)
                let name = PlantReadingValue.clean(opt.name)
                if !id.isEmpty && WorkOrderIssuerInfo.isReadableHumanName(name) {
                    merged[id] = name
                }
            }
            let uid = PlantReadingValue.clean(Net.shared.userid)
            let cap = PlantReadingValue.clean(Net.shared.caption)
            if !uid.isEmpty && WorkOrderIssuerInfo.isReadableHumanName(cap) {
                merged[uid] = cap
            }
            if merged != namesByID {
                namesByID = merged
                saveToDisk(merged, server: server)
            }
            loadedServer = server
        } catch {
            // Silently ignore network errors; cached names and payload fields remain usable.
        }
    }

    func learn(id: String, name: String) {
        let cleanID = PlantReadingValue.clean(id)
        let cleanName = PlantReadingValue.clean(name)
        guard !cleanID.isEmpty, WorkOrderIssuerInfo.isReadableHumanName(cleanName) else { return }
        if namesByID[cleanID] != cleanName {
            namesByID[cleanID] = cleanName
            saveToDisk(namesByID, server: Net.server)
        }
    }

    func resetForNewSession() {
        loadedServer = ""
        loading = false
    }

    func learn(from dicts: [[String: Any]]) {
        var updated = namesByID
        var changed = false
        let nestedKeys = [
            "user", "insertUser", "createUser", "submitUser", "sumitMan", "submitMan", "startUser",
            "applyUser", "sendUser", "issueUser", "initiator", "creatorUser"
        ]
        for dict in dicts {
            for key in nestedKeys {
                let sub = Net.dict(dict[key])
                guard !sub.isEmpty else { continue }
                let id = PlantReadingValue.clean(Net.str(sub, "id"))
                let name = WorkOrderIssuerInfo.firstReadableName(in: sub)
                if !id.isEmpty, !name.isEmpty, updated[id] != name {
                    updated[id] = name
                    changed = true
                }
            }
            for cand in Net.array(dict, key: "candidates") {
                let id = PlantReadingValue.clean(Net.str(cand, "id"))
                let name = WorkOrderIssuerInfo.firstReadableName(in: cand)
                if !id.isEmpty, !name.isEmpty, updated[id] != name {
                    updated[id] = name
                    changed = true
                }
            }
        }
        if changed {
            namesByID = updated
            saveToDisk(updated, server: Net.server)
        }
    }

    private func seedCurrentUser() {
        let uid = PlantReadingValue.clean(Net.shared.userid)
        let cap = PlantReadingValue.clean(Net.shared.caption)
        if !uid.isEmpty && WorkOrderIssuerInfo.isReadableHumanName(cap) && namesByID[uid] != cap {
            namesByID[uid] = cap
        }
    }

    private func cacheKey(for server: String) -> String {
        storagePrefix + server
    }

    private func loadCachedIfAvailable() {
        let key = cacheKey(for: Net.server)
        if let saved = defaults.dictionary(forKey: key) as? [String: String], !saved.isEmpty {
            var merged = saved
            let uid = PlantReadingValue.clean(Net.shared.userid)
            let cap = PlantReadingValue.clean(Net.shared.caption)
            if !uid.isEmpty && WorkOrderIssuerInfo.isReadableHumanName(cap) {
                merged[uid] = cap
            }
            namesByID = merged
        } else {
            seedCurrentUser()
        }
    }

    private func saveToDisk(_ map: [String: String], server: String) {
        guard !map.isEmpty else { return }
        defaults.set(map, forKey: cacheKey(for: server))
    }
}

/// 统一工单「下发人/发起人/上报人」与「精确时间」解析器
struct WorkOrderIssuerInfo: Equatable {
    let person: String
    let time: String

    var isEmpty: Bool { person.isEmpty && time.isEmpty }

    nonisolated static func isReadableHumanName(_ raw: String) -> Bool {
        let t = PlantReadingValue.clean(raw)
        guard !t.isEmpty else { return false }
        let low = t.lowercased()
        if ["null", "<null>", "undefined", "none", "n/a", "-", "--"].contains(low) { return false }
        if t.allSatisfy(\.isNumber) { return false }
        if t.count >= 16 && t.allSatisfy({ $0.isHexDigit || $0 == "-" || $0 == "_" }) { return false }
        if t.count >= 20 && t.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) {
            return false
        }
        return true
    }

    nonisolated static func firstReadableName(in userDict: [String: Any], userDirectory: [String: String] = [:]) -> String {
        for key in ["caption", "realName", "trueName", "userName", "username", "name", "nickName", "label", "text"] {
            let v = PlantReadingValue.clean(Net.str(userDict, key))
            if !v.isEmpty {
                if let mapped = userDirectory[v], isReadableHumanName(mapped) { return mapped }
                if isReadableHumanName(v) { return v }
            }
        }
        let id = PlantReadingValue.clean(Net.str(userDict, "id"))
        if !id.isEmpty, let mapped = userDirectory[id], isReadableHumanName(mapped) {
            return mapped
        }
        return ""
    }

    nonisolated static func cleanTimestamp(_ raw: String) -> String {
        let t = PlantReadingValue.clean(raw)
            .replacingOccurrences(of: "T", with: " ")
            .replacingOccurrences(of: "/", with: "-")
        guard !t.isEmpty, !t.hasPrefix("1900-01-01"), !t.hasPrefix("0000-") else { return "" }
        if t.count >= 16 { return String(t.prefix(16)) }
        return t
    }

    nonisolated static func resolve(
        dicts: [[String: Any]],
        flowEntries: [(node: String, user: String, time: String)] = [],
        userDirectory: [String: String] = [:],
        fallbackPerson: String = ""
    ) -> WorkOrderIssuerInfo {
        var resolvedPerson = ""

        // 1. Nested user objects across priority-ordered dictionaries
        let nestedUserKeys = [
            "insertUser", "createUser", "submitUser", "sumitMan", "submitMan", "startUser", "applyUser",
            "sendUser", "issueUser", "initiator", "creatorUser", "ownerUser", "user"
        ]
        for dict in dicts where !dict.isEmpty {
            for key in nestedUserKeys {
                let sub = Net.dict(dict[key])
                guard !sub.isEmpty else { continue }
                let candidate = firstReadableName(in: sub, userDirectory: userDirectory)
                if !candidate.isEmpty {
                    resolvedPerson = candidate
                    break
                }
            }
            if !resolvedPerson.isEmpty { break }
        }

        // 2. Direct string name or userID fields across priority-ordered dictionaries
        if resolvedPerson.isEmpty {
            let directKeys = [
                "insuserName", "insUserName", "insertUserName", "createUserName", "createByName",
                "creatorName", "submitUserName", "sumitManName", "submitManName", "startUserName", "applyUserName", "sendUserName",
                "issuerName", "issueUserName", "assignerName", "dispatchUserName", "reportUserName",
                "reporterName", "initiatorName", "operatorName", "userName", "creator", "createBy",
                "applyUser", "insuser", "insUser", "insuserid", "insUserId", "insertUserId",
                "createUserId", "creatorId", "submitUserId", "sumitMan", "submitMan", "startUserId", "applyUserId",
                "sendUserId", "issuerId", "submitUser", "startUser", "sendUser", "issuer", "owner"
            ]
            for dict in dicts where !dict.isEmpty {
                for key in directKeys {
                    if dict[key] is [String: Any] { continue }
                    let rawVal = PlantReadingValue.clean(Net.str(dict, key))
                    guard !rawVal.isEmpty else { continue }
                    if let mapped = userDirectory[rawVal], isReadableHumanName(mapped) {
                        resolvedPerson = mapped
                        break
                    }
                    if isReadableHumanName(rawVal) {
                        resolvedPerson = rawVal
                        break
                    }
                }
                if !resolvedPerson.isEmpty { break }
            }
        }

        // 3. Initiating workflow record (from `businessUnitRecords` / `steps`)
        var flowTime = ""
        if !flowEntries.isEmpty {
            let initKeywords = ["发起", "新增", "申请", "上报", "创建", "起草", "下发", "派发", "提交", "开始"]
            let normalized = flowEntries.map { entry -> (node: String, person: String, time: String) in
                let rawUser = PlantReadingValue.clean(entry.user)
                let person: String
                if let mapped = userDirectory[rawUser], isReadableHumanName(mapped) {
                    person = mapped
                } else if isReadableHumanName(rawUser) {
                    person = rawUser
                } else {
                    person = ""
                }
                return (entry.node, person, cleanTimestamp(entry.time))
            }
            let preferred = normalized.first { entry in
                !entry.person.isEmpty && initKeywords.contains { entry.node.contains($0) }
            }
            let earliestWithPerson: (node: String, person: String, time: String)? = {
                let withPerson = normalized.filter { !$0.person.isEmpty }
                let timed = withPerson.filter { !$0.time.isEmpty }.sorted { $0.time < $1.time }
                return timed.first ?? withPerson.first
            }()
            if let chosen = preferred ?? earliestWithPerson {
                if resolvedPerson.isEmpty { resolvedPerson = chosen.person }
                flowTime = chosen.time
            } else if let firstTimed = normalized.filter({ !$0.time.isEmpty }).sorted(by: { $0.time < $1.time }).first {
                flowTime = firstTimed.time
            }
        }

        if resolvedPerson.isEmpty {
            resolvedPerson = fallbackPerson
        }

        // 4. Timestamp resolution
        var resolvedTime = ""
        let timeKeys = [
            "insdt", "createTime", "createDate", "submitTime", "startTime",
            "sendTime", "issueTime", "reportTime", "applyTime", "createdAt", "startDate"
        ]
        for dict in dicts where !dict.isEmpty {
            for key in timeKeys {
                let stamp = cleanTimestamp(Net.str(dict, key))
                if !stamp.isEmpty {
                    resolvedTime = stamp
                    break
                }
            }
            if !resolvedTime.isEmpty { break }
        }
        if resolvedTime.isEmpty {
            resolvedTime = flowTime
        }

        return WorkOrderIssuerInfo(person: resolvedPerson, time: resolvedTime)
    }
}

/// 统一的工单卡片「下发人 / 精确时间」元信息行
struct WorkOrderIssuerLine: View {
    let label: String
    let info: WorkOrderIssuerInfo
    var trailingText: String = ""
    var trailingColor: Color = C.bar

    var body: some View {
        if !info.isEmpty || !trailingText.isEmpty {
            HStack(spacing: 8) {
                if !info.person.isEmpty {
                    HStack(spacing: 3.5) {
                        Image(systemName: "person.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(C.bar)
                        Text("\(label)：\(info.person)")
                            .font(.caption.weight(.medium))
                            .foregroundColor(C.bodyText)
                            .lineLimit(1)
                    }
                    .layoutPriority(1)
                }
                if !info.person.isEmpty && trailingText.isEmpty && !info.time.isEmpty {
                    Spacer(minLength: 6)
                }
                if !info.time.isEmpty {
                    HStack(spacing: 3) {
                        Image(systemName: "clock")
                            .font(.system(size: 10))
                        Text(info.time)
                            .font(.caption.monospacedDigit())
                            .lineLimit(1)
                    }
                    .foregroundColor(C.sub)
                    .fixedSize(horizontal: true, vertical: false)
                }
                if !trailingText.isEmpty || info.person.isEmpty {
                    Spacer(minLength: 4)
                }
                if !trailingText.isEmpty {
                    Text(trailingText)
                        .font(.caption.weight(.medium))
                        .foregroundColor(trailingColor)
                        .lineLimit(1)
                }
            }
        }
    }
}

/// 轻量工单卡片骨架占位视图：仅在首次冷加载（尚无任何缓存/历史结果）时展示，
/// 顶部对齐并贴合真实工单卡片比例，彻底替代空白页中央孤立的菊花转圈。
struct WorkOrderSkeletonList: View {
    var count: Int = 3
    var horizontalPadding: CGFloat = 12
    var topPadding: CGFloat = 6
    @State private var pulsing = false

    private var barFill: Color {
        Color.primary.opacity(pulsing ? 0.05 : 0.105)
    }

    var body: some View {
        VStack(spacing: 10) {
            ForEach(0..<max(1, count), id: \.self) { index in
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 10) {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(barFill)
                            .frame(width: index % 2 == 0 ? 156 : 132, height: 15)
                        Spacer(minLength: 8)
                        Capsule()
                            .fill(barFill)
                            .frame(width: 54, height: 20)
                    }
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(barFill)
                        .frame(maxWidth: .infinity)
                        .frame(height: 12)
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(barFill)
                        .frame(width: index % 2 == 0 ? 196 : 164, height: 12)
                    Divider().opacity(0.45)
                    HStack {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(barFill)
                            .frame(width: 82, height: 11)
                        Spacer(minLength: 8)
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(barFill)
                            .frame(width: 96, height: 11)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .elevatedCard(cornerRadius: 12)
            }
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.top, topPadding)
        .padding(.bottom, 16)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在加载列表")
        .onAppear {
            withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
                pulsing = true
            }
        }
    }
}

// MARK: - 工单流程与历史详情

struct WorkOrderFlowEntry: Identifiable {
    let id: Int
    let node: String
    let record: String
    let user: String
    let time: String
    let files: [FlowFileItem]

    static func decode(_ response: [String: Any]) -> [Self] {
        Net.array(response, key: "businessUnitRecords").enumerated().map { index, row in
            var paths = Set<String>()
            let files = Net.array(row, key: "files").compactMap { file -> FlowFileItem? in
                let path = Net.str(file, "filepath")
                guard !path.isEmpty, paths.insert(path).inserted else { return nil }
                let name = Net.str(file, "filename")
                return FlowFileItem(id: path, filename: name.isEmpty ? String(path.split(separator: "/").last ?? "附件") : name,
                                    filepath: path)
            }
            return Self(id: index, node: Net.str(row, "taskName"), record: Net.str(row, "record"),
                        user: Net.str(Net.dict(row["user"]), "caption"), time: Net.str(row, "insdt"), files: files)
        }
    }
}

struct WorkOrderFlowSection: View {
    let flow: [WorkOrderFlowEntry]
    @State private var openingFile: String?
    @State private var downloadedCache: [String: URL] = [:]
    @State private var previewFile: URL?
    @State private var attachmentError: String?

    var body: some View {
        Section("流程记录") {
            if flow.isEmpty {
                Text("暂无流程记录").foregroundStyle(.secondary)
            }
            ForEach(flow) { entry in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "circle.fill").font(.system(size: 8))
                        .foregroundStyle(C.bar).padding(.top, 6).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(entry.node.isEmpty ? "流程节点" : entry.node).font(.subheadline.weight(.semibold))
                        if !entry.record.isEmpty { Text(entry.record).font(.subheadline).textSelection(.enabled) }
                        let metadata = [entry.user, WorkOrderIssuerInfo.cleanTimestamp(entry.time)].filter { !$0.isEmpty }.joined(separator: "  ")
                        if !metadata.isEmpty { Text(metadata).font(.footnote).foregroundStyle(.secondary) }
                        ForEach(entry.files) { file in
                            Button { Task { await openFlowFile(file) } } label: {
                                HStack(spacing: 6) {
                                    Label(file.filename, systemImage: "paperclip")
                                    if openingFile == file.id { ProgressView().scaleEffect(0.8) }
                                }
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            if let attachmentError { Text(attachmentError).font(.footnote).foregroundStyle(.red) }
        }
        .quickLookPreview($previewFile)
    }

    private func openFlowFile(_ file: FlowFileItem) async {
        if let cached = downloadedCache[file.filepath], FileManager.default.fileExists(atPath: cached.path) {
            guard QLPreviewController.canPreview(cached as NSURL) else {
                attachmentError = "当前设备暂不支持直接预览该格式附件"
                return
            }
            previewFile = cached
            return
        }
        guard openingFile == nil else { return }
        openingFile = file.id
        attachmentError = nil
        defer { openingFile = nil }
        do {
            let url = try await Net.shared.downloadTaskAttachment(path: file.filepath, displayName: file.filename)
            downloadedCache[file.filepath] = url
            guard QLPreviewController.canPreview(url as NSURL) else {
                attachmentError = "当前设备暂不支持直接预览该格式附件"
                return
            }
            previewFile = url
        } catch {
            attachmentError = error.localizedDescription
        }
    }
}

struct HistoryDetailScreen: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var app: AppState
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
    let record: [String: Any]
    let abnormal: Bool
    @State private var detail: [String: Any] = [:]
    @State private var loading = true
    @State private var hasLoaded = false
    @State private var loadedRecordID = ""
    @State private var error: String?
    @State private var flow: [WorkOrderFlowEntry] = []

    private var recordID: String { Net.str(record, "id") }

    private func first(_ values: String...) -> String {
        values.first { !$0.isEmpty && $0 != "null" } ?? ""
    }

    private func stamp(_ value: String) -> String {
        WorkOrderIssuerInfo.cleanTimestamp(value)
    }

    var body: some View {
        let unit = first(Net.str(Net.dict(record["unit"]), "name"),
                         Net.str(Net.dict(record["company"]), "name"), app.unitName)
        let section = Net.dict(record["processSection"])
        let issuerInfo = WorkOrderIssuerInfo.resolve(
            dicts: [record, detail],
            flowEntries: flow.map { ($0.node, $0.user, $0.time) },
            userDirectory: userDirectory.namesByID
        )
        let description = first(Net.str(record, "abnormityDescription"), Net.str(record, "problemcontent"),
                                Net.str(detail, "problemcontent"))
        let result = first(Net.str(detail, "problemresult"), Net.str(record, "problemresult"))
        let detailStatus = Net.str(detail, "status").trimmingCharacters(in: .whitespacesAndNewlines)
        let recordStatus = Net.str(record, "status").trimmingCharacters(in: .whitespacesAndNewlines)
        let status = abnormal ? recordStatus : (detailStatus.isEmpty || detailStatus.lowercased() == "null" ? recordStatus : detailStatus)
        let statusName = ["0": "工单处理中", "1": "已完成", "2": "待处理", "3": "已关闭", "4": "已退回"][status]
        VStack(spacing: 0) {
            BlueHeader(title: abnormal ? "异常记录详情" : "缺陷记录详情", back: { dismiss() })
            Form {
                Section("问题描述") {
                    Text(description.isEmpty ? "暂无描述" : description).textSelection(.enabled)
                    if let statusName { workOrderValue("状态", statusName) }
                }
                Section("上报信息") {
                    workOrderValue("所属厂区", unit)
                    workOrderValue("工艺段", first(Net.str(section, "sname"), Net.str(section, "name"),
                                                  Net.str(record, "processSectionName")))
                    workOrderValue("涉及设备", first(Net.str(record, "equipmentNames"),
                                                    Net.str(record, "equipmentName"), Net.str(detail, "equipmentNames")))
                    workOrderValue(abnormal ? "上报人" : "下发 / 发起人", issuerInfo.person)
                    workOrderValue(abnormal ? "上报时间" : "下发 / 发起时间", issuerInfo.time)
                    let number = first(Net.str(detail, "detailNumber"), Net.str(record, "detailNumber"))
                    if !number.isEmpty { workOrderValue("工单编号", number) }
                }
                Section("处理结果") {
                    if loading { ProgressView("正在读取处理结果") }
                    if let error {
                        Text(error).foregroundStyle(.secondary)
                        Button("重试") { Task { await load() } }
                    }
                    if !result.isEmpty {
                        Text(result).textSelection(.enabled)
                    } else if !loading && error == nil {
                        Text("暂无处理结果").foregroundStyle(.secondary)
                    }
                    let finish = stamp(first(Net.str(detail, "actualFinishDate"), Net.str(detail, "solvetime"),
                                             Net.str(record, "solvetime")))
                    if !finish.isEmpty { workOrderValue("完成时间", finish) }
                    let money = first(Net.str(detail, "actualMoney"), Net.str(record, "actualMoney"))
                    if !money.isEmpty { workOrderValue("实际费用", money + " 元") }
                    let remark = Net.str(record, "remark")
                    if !remark.isEmpty { workOrderValue("备注", remark) }
                    let materials = first(Net.str(detail, "materialOpinion"), Net.str(record, "materialOpinion"))
                    if !materials.isEmpty { workOrderValue("材料使用", materials) }
                }
                if abnormal && !recordID.isEmpty { WorkOrderAttachments(masterID: recordID, abnormal: true) }
                if (!abnormal && !loading && error == nil) || !flow.isEmpty { WorkOrderFlowSection(flow: flow) }
            }
            .hideScrollBackground()
            .background(C.bg)
            .softScrollEdges(.vertical)
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .task(id: recordID) {
            Task { await userDirectory.ensureLoaded() }
            if hasLoaded && loadedRecordID == recordID && error == nil { return }
            await load()
        }
    }

    private func load() async {
        loading = true
        error = nil
        defer { loading = false }
        guard !recordID.isEmpty else {
            hasLoaded = true
            return
        }
        do {
            let path = abnormal ? "getMaintenanceDetailsByAbnormal" : "showMaintenanceDetailView"
            let raw = try await Net.shared.query("SIPAIIS_Equipment/maintenance/\(path).do",
                [abnormal ? "abnormalId" : "id": recordID])
            try Task.checkCancellation()
            let root = Net.dict(raw)
            let code = Net.str(root, "code")
            if !code.isEmpty && code != "1" && !Net.isOK(raw) {
                throw APIError.message(Net.message(raw, fallback: "读取处理结果失败"))
            }
            let resolved = Self.detailResponse(raw)
            let maintenance = Net.dict(resolved["maintenanceDetail"])
            detail = maintenance.isEmpty ? resolved : maintenance
            flow = WorkOrderFlowEntry.decode(resolved)
            hasLoaded = true
            loadedRecordID = recordID
            userDirectory.learn(from: [record, detail] + Net.array(resolved, key: "businessUnitRecords"))
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    nonisolated static func detailResponse(_ raw: Any) -> [String: Any] {
        let root = Net.dict(raw)
        if let rows = Net.objectRows(root["result"]) ?? Net.objectRows(raw) { return rows.first ?? [:] }
        let result = Net.dict(root["result"])
        let data = Net.dict(root["data"])
        return !result.isEmpty ? result : (!data.isEmpty ? data : root)
    }
}
