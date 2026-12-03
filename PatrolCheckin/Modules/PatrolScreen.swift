import SwiftUI
import UIKit

// MARK: - 巡检任务列表（照 activity_pro_patrol_task_list.xml + item_pro_patrol_task_list.xml）

struct Shift: Identifiable, Codable {
    let id: String
    let name: String
    let start: String
    let end: String
    let resultId: String
    var serverStatus = ""
    var isTemporary = false
    var content = ""
    var patrolType = "P"
    var workResult = ""
    var points: [Point] = []

    var rangeText: String {
        let s = start.count >= 16 ? String(start.dropFirst(5).prefix(11)) : start
        let e = end.count >= 16 ? String(end.dropFirst(5).prefix(11)) : end
        return "\(s) — \(e)"
    }
    var isSubmitted: Bool { serverStatus == "3" || serverStatus == "4" }
    var allPointsDone: Bool { !points.isEmpty && doneCount == points.count }
    var doneCount: Int { points.filter(\.isDone).count }

    enum Phase: String {
        case upcoming = "任务未开始"
        case active = "执行中"
        case expired = "任务已过期"
        case done = "已完成"
        case partial = "部分巡检"
        case unavailable = "无法巡检"
        case unknown = "状态待确认"
    }

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    private static func parseTime(_ value: String) -> Date? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("T"), let instant = ISO8601DateFormatter().date(from: trimmed) {
            return instant
        }
        let time = trimmed
            .replacingOccurrences(of: "T", with: " ")
            .replacingOccurrences(of: "/", with: "-")
        return clock.date(from: time.count == 16 ? time + ":00" : String(time.prefix(19)))
    }

    var startDate: Date? { Self.parseTime(start) }

    func canAutomaticallySubmit(at now: Date) -> Bool {
        guard let beginning = startDate, let ending = Self.parseTime(end) else { return false }
        return allPointsDone && beginning <= now && now < ending && phase(at: now) == .active
    }

    func phase(at now: Date) -> Phase {
        if serverStatus == "3" { return .done }
        if serverStatus == "4" { return .partial }
        if serverStatus == "5" { return .unavailable }
        if let ending = Self.parseTime(end), now >= ending { return .expired }
        if let startDate { return now < startDate ? .upcoming : .active }
        return serverStatus == "2" || doneCount > 0 ? .active : .unknown
    }

    func checkInRestriction(at now: Date) -> String? {
        let phase = phase(at: now)
        switch phase {
        case .active: return nil
        case .done, .partial: return "任务已提交"
        default: return phase.rawValue
        }
    }
}

struct Point: Identifiable, Codable {
    let id: String
    let recordId: String
    let name: String
    let area: String
    var status: String
    var worker: String
    var finish: String
    var kind: String? = nil

    var isDone: Bool { status == "3" }
    var supportsTapCheckIn: Bool {
        kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "point" && !recordId.isEmpty
    }
    var isEquipmentPoint: Bool {
        kind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "equipment"
    }
    var timeText: String {
        finish.count >= 16 ? String(finish.dropFirst(11).prefix(5)) : ""
    }
    /// 已完成显示「时间 姓名」，未完成显示「暂未巡检」
    var dateLine: String {
        if isDone {
            let t = timeText
            return t.isEmpty ? (worker.isEmpty ? "已巡检" : worker) : "\(t)  \(worker)"
        }
        return "暂未巡检"
    }
}

@MainActor
final class PatrolStore: ObservableObject {
    @Published var shifts: [Shift] = []
    @Published var loading = false
    @Published var error: String?
    @Published private(set) var updatedAt: Date?
    @Published private(set) var checkingInRecords = Set<String>()
    @Published private(set) var submittingShiftID: String?
    @Published private(set) var locatingForSubmission = false
    private var pointRefreshes: [String: Task<Void, Never>] = [:]

    let demonstration: Bool
    init(demonstration: Bool) {
        self.demonstration = demonstration
    }

    func load(unit: String, date: String) async {
        if demonstration {
            if shifts.isEmpty { shifts = Self.sampleShifts(date: date) }
            updatedAt = Date()
            return
        }
        guard !loading else { return }
        loading = true
        error = nil
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_Patrol/timeEfficiency/patrolRecord/getPatrolRecord4APP.do",
                ["unitId": unit, "userid": Net.shared.userid, "type": "P",
                 "patrolDate": date, "page": "1", "rows": "100"])
            try Task.checkCancellation()
            guard Net.dict(raw)["content1"] != nil else { throw APIError.message("服务未返回任务列表") }
            var out: [Shift] = []
            for t in Net.array(raw, key: "content1") {
                let rid = Net.str(t, "id")
                guard !rid.isEmpty else { continue }
                var s = Shift(id: rid,
                              name: Net.str(t, "name"),
                              start: Net.str(t, "startTime"),
                              end: Net.str(t, "endTime"),
                              resultId: Net.str(t, "resultId"))
                s.serverStatus = Net.str(t, "status")
                s.isTemporary = Net.str(t, "patrolModelId") == "temp"
                s.content = Net.str(t, "content")
                let type = Net.str(t, "type")
                if !type.isEmpty { s.patrolType = type }
                let result = Net.str(t, "workResult").trimmingCharacters(in: .whitespacesAndNewlines)
                s.workResult = result.lowercased() == "null" ? "" : result
                s.points = shifts.first { $0.id == rid }?.points ?? []
                out.append(s)
            }
            shifts = out
            updatedAt = Date()
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
        loading = false
    }

    func loadPoints(recordId: String) async throws -> [Point] {
        let raw = try await Net.shared.query(
            "SIPAIIS_Patrol/timeEfficiency/patrolPoint/getPatrolPointForRecord4APP.do",
            ["patrolRecordId": recordId, "type": "P"])
        guard let records = Net.objectRows(Net.dict(raw)["result"]) else {
            throw APIError.message("服务未返回点位列表")
        }
        return records.map { d in
            let section = Net.str(d, "processSectionName")
            let record = Net.str(d, "recordId").trimmingCharacters(in: .whitespacesAndNewlines)
            return Point(id: Net.str(d, "id"),
                         recordId: ["null", "<null>"].contains(record.lowercased()) ? "" : record,
                         name: Net.str(d, "name"),
                         area: section.isEmpty ? Net.str(Net.dict(d["processSection"]), "name") : section,
                         status: Net.str(d, "status"),
                         worker: Net.str(d, "workerId"),
                         finish: Net.str(d, "finishDt"), kind: Net.str(d, "type"))
        }
    }

    func loadDetail(_ id: String) async throws {
        guard !demonstration else { return }
        let points = try await loadPoints(recordId: id)
        try Task.checkCancellation()
        if let index = shifts.firstIndex(where: { $0.id == id }) {
            shifts[index].points = points
        }
    }

    func checkIn(_ point: Point, shiftID: String) async throws {
        guard !demonstration, !Net.shared.token.isEmpty else {
            throw APIError.message("请先登录正式巡检账号")
        }
        guard submittingShiftID == nil else { throw APIError.message("任务正在提交") }
        guard let shift = shifts.first(where: { $0.id == shiftID }),
              var current = shift.points.first(where: { $0.recordId == point.recordId && $0.id == point.id }) else {
            throw APIError.message("未找到该点位，请刷新后重试")
        }
        if let restriction = shift.checkInRestriction(at: Date()) { throw APIError.message(restriction) }
        guard current.supportsTapCheckIn else { throw APIError.message("此点位无法直接打卡，请按点位要求核验") }
        guard !current.isDone else { throw APIError.message("此点位已打卡") }
        guard checkingInRecords.insert(current.recordId).inserted else { throw APIError.message("该点位正在打卡") }
        defer { checkingInRecords.remove(current.recordId) }

        do {
            let raw = try await Net.shared.post(
                "SIPAIIS_Patrol/timeEfficiency/patrolRecord/updatePatrolPointByAPP.do",
                ["id": current.recordId])
            guard Net.str(Net.dict(raw), "code") == "1" else {
                throw APIError.message(Net.message(raw, fallback: "后台未确认打卡"))
            }
            current.status = "3"
        } catch is URLError {
            // 连接中断时只查询服务端记录，避免自动重复提交。
            guard let points = try? await loadPoints(recordId: shiftID),
                  let confirmed = points.first(where: { $0.id == point.id && $0.recordId == point.recordId && $0.isDone })
            else { throw APIError.message("打卡结果未确认，请刷新点位后再试") }
            current = confirmed
        }
        if let i = shifts.firstIndex(where: { $0.id == shiftID }),
           let j = shifts[i].points.firstIndex(where: { $0.recordId == current.recordId && $0.id == point.id }) {
            shifts[i].points[j] = current
        }
        if current.finish.isEmpty || current.worker.isEmpty {
            refreshPointDetails(afterCheckInFor: shiftID)
        }
    }

    private func refreshPointDetails(afterCheckInFor shiftID: String) {
        pointRefreshes[shiftID]?.cancel()
        pointRefreshes[shiftID] = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 350_000_000)
                guard let self else { return }
                let records = try await self.loadPoints(recordId: shiftID)
                try Task.checkCancellation()
                self.mergeConfirmedPointDetails(records, shiftID: shiftID)
            } catch { }
            if !Task.isCancelled { self?.pointRefreshes[shiftID] = nil }
        }
    }

    private func mergeConfirmedPointDetails(_ records: [Point], shiftID: String) {
        guard let index = shifts.firstIndex(where: { $0.id == shiftID }) else { return }
        var points = shifts[index].points
        for position in points.indices where points[position].isDone {
            let point = points[position]
            guard let record = records.first(where: { $0.isDone && $0.id == point.id && $0.recordId == point.recordId })
            else { continue }
            if !record.worker.isEmpty { points[position].worker = record.worker }
            if !record.finish.isEmpty { points[position].finish = record.finish }
        }
        shifts[index].points = points
    }

    func refreshEquipmentPoint(_ point: Point, shiftID: String) async {
        for delay in [0, 400_000_000, 800_000_000] {
            if delay > 0 {
                do { try await Task.sleep(nanoseconds: UInt64(delay)) }
                catch { return }
            }
            guard let records = try? await loadPoints(recordId: shiftID),
                  let confirmed = records.first(where: { $0.id == point.id && $0.isDone }),
                  let i = shifts.firstIndex(where: { $0.id == shiftID }),
                  let j = shifts[i].points.firstIndex(where: { $0.id == point.id && $0.isEquipmentPoint })
            else { continue }
            shifts[i].points[j] = confirmed
            return
        }
    }

    func submit(shiftID: String, remarks: String, location: PatrolSubmissionLocation,
                automatic: Bool = false) async throws {
        guard !demonstration, !Net.shared.token.isEmpty, !Net.shared.userid.isEmpty else {
            throw APIError.authenticationRequired
        }
        guard submittingShiftID == nil, checkingInRecords.isEmpty else {
            throw APIError.message("请等当前打卡结束后再提交")
        }
        guard let shift = shifts.first(where: { $0.id == shiftID }), !shift.points.isEmpty else {
            throw APIError.message("点位未加载，请先刷新")
        }
        if let restriction = shift.checkInRestriction(at: Date()) { throw APIError.message(restriction) }
        try checkAutomaticSubmission(shiftID, enabled: automatic)
        guard shift.allPointsDone || !remarks.isEmpty else {
            throw APIError.message("请填写未巡检点位的原因")
        }

        submittingShiftID = shiftID
        locatingForSubmission = true
        defer {
            locatingForSubmission = false
            submittingShiftID = nil
        }
        let workerID = Net.shared.userid
        let fix = try await location.read()
        locatingForSubmission = false
        guard Net.shared.userid == workerID else { throw APIError.authenticationRequired }
        if let restriction = shift.checkInRestriction(at: Date()) { throw APIError.message(restriction) }
        try checkAutomaticSubmission(shiftID, enabled: automatic)
        let result = try await Net.shared.postJSONArray(
            "SIPAIIS_Patrol/timeEfficiency/workerPosition/saveBatch.do",
            [fix.payload(for: shiftID, workerID: workerID)])
        guard Net.str(Net.dict(result), "code") == "1" else {
            throw APIError.message(Net.message(result, fallback: "现场位置上传失败"))
        }
        guard Net.shared.userid == workerID else { throw APIError.authenticationRequired }
        try checkAutomaticSubmission(shiftID, enabled: automatic)
        let response: Any
        do {
            response = try await Net.shared.post(
                "SIPAIIS_Patrol/timeEfficiency/patrolRecord/updatePatrolRecordByAPP.do",
                ["id": shiftID, "workResult": remarks, "workerId": workerID])
        } catch is URLError {
            throw APIError.message("提交结果未确认，请返回任务列表刷新查看")
        }
        guard Net.str(Net.dict(response), "code") == "1" else {
            throw APIError.message(Net.message(response, fallback: "后台未确认任务提交"))
        }
        if let index = shifts.firstIndex(where: { $0.id == shiftID }) {
            shifts[index].serverStatus = shift.allPointsDone ? "3" : "4"
            shifts[index].workResult = remarks
        }
    }

    private func checkAutomaticSubmission(_ shiftID: String, enabled: Bool) throws {
        guard enabled else { return }
        try Task.checkCancellation()
        guard UIApplication.shared.applicationState != .background else {
            throw APIError.message("请返回巡检页面后提交")
        }
        guard shifts.first(where: { $0.id == shiftID })?.canAutomaticallySubmit(at: Date()) == true else {
            throw APIError.message("自动提交条件已变化，请刷新任务后重试")
        }
    }

    func markSample(_ point: Point, shiftID: String) {
        guard demonstration, let i = shifts.firstIndex(where: { $0.id == shiftID }),
              let j = shifts[i].points.firstIndex(where: { $0.id == point.id }),
              !shifts[i].points[j].isDone else { return }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        shifts[i].points[j].status = "3"
        shifts[i].points[j].worker = "演示员"
        shifts[i].points[j].finish = formatter.string(from: Date())
    }

    private static func sampleShifts(date: String) -> [Shift] {
        func make(_ id: String, _ name: String, _ temporary: Bool, _ names: [String]) -> Shift {
            var shift = Shift(id: id, name: name, start: date + " 08:00",
                              end: date + " 17:00", resultId: "")
            shift.isTemporary = temporary
            shift.content = "巡检流程演示"
            shift.points = names.enumerated().map { index, name in
                Point(id: "\(id)-\(index)", recordId: id, name: name,
                      area: "示例区域", status: "1", worker: "", finish: "")
            }
            return shift
        }
        return [make("daily", "日常巡检（演示）", false, ["进水泵房", "配电间"]),
                make("daily-next", "第二班巡检（演示）", false, ["出水池"]),
                make("temp", "临时巡检（演示）", true, ["仪表间"])]
    }
}

struct PatrolScreen: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store: PatrolStore
    init(demonstration: Bool = false) {
        _store = StateObject(wrappedValue: PatrolStore(demonstration: demonstration))
    }
    private var visibleShifts: [Shift] {
        store.shifts.filter { $0.isTemporary == (tabIndex == 1) }
    }
    @State private var tabIndex = 0        // 0=日常 1=临时
    @State private var listVisible = false
    @State private var didPullToRefresh = false
    @State private var selectedShiftID: String?

    var body: some View {
        Group {
            if store.demonstration {
                StackNavigation { taskList }
            } else {
                taskList
            }
        }
        .task(id: app.unit) { await store.load(unit: app.unit, date: app.date) }
        .onChange(of: app.foregroundRefresh) { _ in
            guard listVisible else { return }
            Task { await store.load(unit: app.unit, date: app.date) }
        }
    }

    private var taskList: some View {
        content
            .navigationBarHidden(true)
            .push(item: $selectedShiftID) { id in
                PatrolDetailScreen(store: store, shiftId: id)
                    .id(id)
            }
            .onAppear { listVisible = true }
            .onDisappear { listVisible = false }
    }

    private var content: some View {
        VStack(spacing: 0) {
            // 标题栏
            BlueHeader(title: store.demonstration ? "本地演示 · 今日巡检任务" : "今日巡检任务",
                       trailing: AnyView(
                           HStack(spacing: 4) {
                               if !store.demonstration && app.orgUnits.count > 1 {
                                   Menu {
                                       ForEach(app.orgUnits) { node in
                                           Button {
                                               if app.unit != node.id {
                                                   Haptics.selection()
                                                   app.unit = node.id
                                               }
                                           } label: {
                                               let indent = String(repeating: "　", count: min(node.depth, 3))
                                               let prefix = node.isAggregate ? "[\(node.levelBadge)] " : ""
                                               let label = "\(indent)\(prefix)\(node.name)"
                                               if app.unit == node.id { Label(label, systemImage: "checkmark") }
                                               else { Text(label) }
                                           }
                                       }
                                   } label: {
                                       HStack(spacing: 2) {
                                           Text(app.unitName)
                                               .font(.caption)
                                               .lineLimit(1)
                                           Image(systemName: "chevron.down")
                                               .font(.system(size: 9, weight: .semibold))
                                       }
                                       .foregroundColor(.white)
                                       .padding(.horizontal, 8)
                                       .frame(maxWidth: 96, minHeight: 44)
                                   }
                               }
                               Button {
                                   Task { await store.load(unit: app.unit, date: app.date) }
                               } label: {
                                   Image(systemName: "arrow.clockwise")
                                       .font(.system(size: 15))
                                       .foregroundColor(.white)
                                       .frame(width: 40, height: 44)
                                       .contentShape(Rectangle())
                               }
                               .buttonStyle(.plain)
                               .accessibilityLabel("刷新任务")
                           }
                       ))
                .overlay(alignment: .leading) {
                    if !store.demonstration {
                        Button { dismiss() } label: {
                            Image(systemName: "arrow.left")
                                .foregroundColor(.white)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("返回主页")
                    }
                }

            // 日常 / 临时 页签 + 3dp 指示条
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Button { tabIndex = 0 } label: {
                        Text("日   常").font(.system(size: 15))
                            .foregroundColor(tabIndex == 0 ? C.tabSel : C.tabUnsel)
                            .frame(maxWidth: .infinity).frame(height: 35)
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityIdentifier("dailyTab")
                    Button { tabIndex = 1 } label: {
                        Text("临   时").font(.system(size: 15))
                            .foregroundColor(tabIndex == 1 ? C.tabSel : C.tabUnsel)
                            .frame(maxWidth: .infinity).frame(height: 35)
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityIdentifier("temporaryTab")
                }
                .padding(.leading, 50).padding(.trailing, 50)

                HStack(spacing: 0) {
                    ForEach(0..<2) { index in
                        Capsule().fill(tabIndex == index ? C.tabSel : Color.clear)
                            .frame(height: 3)
                    }
                }
                .padding(.horizontal, 83)
            }
            .background(Color.white)

            // 列表
            TimelineView(.everyMinute) { clock in
                List {
                    if store.loading && store.shifts.isEmpty {
                        ProgressView().frame(maxWidth: .infinity).listRowSeparator(.hidden)
                    } else if visibleShifts.isEmpty {
                        EmptyHint(text: store.error ?? "暂无任务").listRowSeparator(.hidden)
                    } else if let error = store.error {
                        Text(error).font(.footnote).foregroundColor(C.sub).listRowSeparator(.hidden)
                    } else if didPullToRefresh, let updatedAt = store.updatedAt {
                        Text("上次更新 " + updatedAt.formatted(.dateTime.hour().minute()))
                            .font(.footnote).foregroundColor(C.sub)
                            .accessibilityIdentifier("patrol-last-refresh")
                            .listRowSeparator(.hidden)
                    }
                    ForEach(visibleShifts) { shift in
                        Button { selectedShiftID = shift.id } label: {
                            shiftCard(shift, phase: shift.phase(at: clock.date))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("shift-" + shift.id)
                        .listRowInsets(EdgeInsets(top: 2, leading: 8, bottom: 0, trailing: 8))
                        .listRowSeparator(.hidden)
                    }
                }
                .listStyle(.plain)
                .refreshable { await refreshTasks() }
                .accessibilityIdentifier("patrol-task-list")
                .background(Color.white)
            }
        }
        .background(Color.white, ignoresSafeAreaEdges: .bottom)
    }

    private func refreshTasks() async {
        let previous = store.updatedAt
        await store.load(unit: app.unit, date: app.date)
        if store.updatedAt != previous { didPullToRefresh = true }
    }

    /// 照 item_pro_patrol_task_list.xml
    private func shiftCard(_ s: Shift, phase: Shift.Phase) -> some View {
        let accent = statusColor(phase)
        return VStack(spacing: 0) {
            // 顶部 10dp 色带
            HStack(spacing: 0) {
                Rectangle().fill(statusBand(phase, trailing: false))
                    .frame(height: 10)
                Rectangle().fill(statusBand(phase, trailing: true))
                    .frame(height: 10)
            }

            HStack(spacing: 0) {
                Text(s.name)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.black)
                    .padding(.leading, 10)
                    .frame(height: 30, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(phase.rawValue)
                    .font(.system(size: 12))
                    .foregroundColor(accent)
                    .frame(height: 22)
                    .padding(.horizontal, 10)
                    .background(accent.opacity(0.11))
                    .cornerRadius(11)
                    .padding(.trailing, 5)
            }
            .frame(height: 30)

            Text("任务时限：" + s.rangeText)
                .font(.system(size: 13))
                .foregroundColor(.black)
                .padding(.leading, 10)
                .frame(height: 20, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(s.content.isEmpty ? "生产巡检" : s.content)
                .font(.system(size: 14))
                .foregroundColor(.black)
                .padding(.leading, 10)
                .padding(.vertical, 3)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.bottom, 10)
        .background(
            RoundCorners(corners: [.bottomLeft, .bottomRight], radius: 8)
                .fill(C.pointUncom)
        )
        .padding(.horizontal, 0)
        .padding(.top, 2)
        .padding(.bottom, 10)
    }

    private func statusBand(_ phase: Shift.Phase, trailing: Bool) -> Color {
        switch phase {
        case .done: return Color(hex: 0x70D9EF)
        case .partial: return trailing ? Color(hex: 0xFF666B) : C.bar
        case .active: return C.bar
        case .expired: return Color(hex: 0xE95660)
        default: return Color(hex: 0xBDBDBD)
        }
    }

    private func statusColor(_ phase: Shift.Phase) -> Color {
        switch phase {
        case .done: return Color(hex: 0x338DA0)
        case .partial: return Color(hex: 0x9A4B09)
        case .expired: return Color(hex: 0xBB3947)
        case .active: return C.bar
        default: return C.sub
        }
    }
}

// MARK: - 任务详情（照 activity_patrol_detail.xml + item_pro_point.xml）

struct PatrolDetailScreen: View {
    @EnvironmentObject var app: AppState
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var store: PatrolStore
    let shiftId: String
    @Environment(\.dismiss) private var dismiss
    @State private var showReport = false
    @State private var detailsError: String?
    @State private var loadingDetails = true
    @State private var showRemarks = false
    @State private var showImages = false
    @State private var confirmSubmission = false
    @State private var pendingRemarks = ""
    @State private var submissionMessage: String?
    @State private var pointErrors: [String: String] = [:]
    @State private var equipmentPoint: Point?
    @State private var isVisible = false
    @State private var draftRemarksPreview = ""

    private var shift: Shift? { store.shifts.first { $0.id == shiftId } }
    private var submittingShift: Bool { store.submittingShiftID == shiftId }
    private let cols = [GridItem(.flexible(), spacing: 0), GridItem(.flexible(), spacing: 0)]

    var body: some View {
        let s = shift
        let displayedRemarks = (s?.workResult.isEmpty == false ? s?.workResult : nil) ?? draftRemarksPreview
        VStack(spacing: 0) {
            // 蓝色渐变头部
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 0) {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundColor(.white)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("返回任务列表")
                    .disabled(submittingShift)
                    Spacer()
                    Text("任务详情")
                        .font(.system(size: 16, weight: .medium)).foregroundColor(.white)
                        .frame(height: 50)
                    Spacer()
                    Color.clear.frame(width: 44, height: 44)
                }

                Text(s?.name ?? "")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 24)
                    .frame(height: 28, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text("任务时间：" + (s?.rangeText ?? ""))
                    .font(.system(size: 13))
                    .foregroundColor(.white.opacity(0.82))
                    .padding(.horizontal, 24)
                    .frame(height: 24, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)

                Text("内容：" + (s?.content ?? ""))
                    .font(.system(size: 14))
                    .foregroundColor(.white)
                    .padding(.horizontal, 24)
                    .padding(.top, 2)
                    .padding(.bottom, s == nil ? 20 : 6)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if let s {
                    HStack(spacing: 10) {
                        TimelineView(.everyMinute) { clock in
                            Text(s.phase(at: clock.date).rawValue)
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.white.opacity(0.20), in: Capsule())
                        }
                        if !s.points.isEmpty {
                            Text("已完成 \(s.doneCount) / \(s.points.count) 点位")
                                .font(.caption.weight(.medium))
                                .monospacedDigit()
                                .foregroundColor(.white.opacity(0.92))
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 6)

                    if !displayedRemarks.isEmpty {
                        Text("备注：" + displayedRemarks)
                            .font(.footnote)
                            .foregroundColor(.white.opacity(0.92))
                            .lineLimit(2)
                            .padding(.horizontal, 24)
                    }
                    Spacer(minLength: 0).frame(height: 22)
                }
            }
            .background(C.bar, ignoresSafeAreaEdges: .top)

            // 白色点位区（顶部圆角 10，支持下拉刷新协同点位）
            ScrollView {
                if loadingDetails {
                    ProgressView().padding()
                } else if let error = detailsError {
                    Button("点位加载失败：\(error) · 重试") { Task { await loadDetails() } }.padding()
                } else if s?.points.isEmpty != false {
                    EmptyHint(text: "暂无巡检点")
                }
                LazyVGrid(columns: cols, spacing: 0) {
                    ForEach(s?.points ?? []) { p in
                        pointCard(p)
                            .padding(.leading, 5).padding(.trailing, 5)
                            .padding(.top, 8).padding(.bottom, 4)
                    }
                }
                .padding(.horizontal, 5)
                .padding(.top, 15)
            }
            .refreshable { await loadDetails() }
            .background(
                RoundCorners(corners: [.topLeft, .topRight], radius: 10)
                    .fill(Color.white)
            )
            .padding(.top, -15)

            if let submissionMessage {
                Text(submissionMessage)
                    .font(.footnote)
                    .foregroundColor(s?.isSubmitted == true ? C.text : Color(hex: 0xA82D3A))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 8)
                    .background(Color.white)
            }

            // 底部操作栏（62dp）
            HStack(spacing: 0) {
                Button { showReport = true } label: {
                    bottomItem("异常上报", "moudle_patrol_task_sub_fault")
                }.disabled(store.demonstration)
                Button { showImages = true } label: {
                    bottomItem("图片补充", "add_iv")
                }
                .buttonStyle(.plain)
                .disabled(store.demonstration)
                Button { showRemarks = true } label: {
                    bottomItem("填写备注", "moudle_patrol_task_remark")
                }
                .buttonStyle(.plain)
                .disabled(store.demonstration)
                Spacer()
                Button { prepareSubmission() } label: {
                    HStack(spacing: 6) {
                        if submittingShift { ProgressView().tint(.white) }
                        Text(submittingShift ? (store.locatingForSubmission ? "定位中…" : "提交中…")
                             : s?.isSubmitted == true ? "已提交" : "完成")
                            .font(.system(size: 15))
                    }
                    .foregroundColor(.white)
                    .frame(width: 108, height: 44)
                    .background(s?.isSubmitted == true ? C.sub : C.blue)
                    .cornerRadius(5)
                }
                .buttonStyle(.plain)
                .disabled(submittingShift || s?.isSubmitted == true)
                .accessibilityIdentifier("submit-patrol")
                .padding(.trailing, 15)
            }
            .frame(height: 62)
            .background(Color.white, ignoresSafeAreaEdges: .bottom)
        }
        .background(Color.white, ignoresSafeAreaEdges: .bottom)
        .navigationBarHidden(true)
        .onAppear {
            isVisible = true
            draftRemarksPreview = currentRemarks
        }
        .onDisappear { isVisible = false }
        .task(id: shiftId) {
            draftRemarksPreview = currentRemarks
            await loadDetails()
        }
        .alert("确认提交巡检任务", isPresented: $confirmSubmission) {
            Button("取消", role: .cancel) { }
            Button("提交") { Task { await submit(remarks: pendingRemarks) } }
        } message: {
            Text(shift?.allPointsDone == true
                 ? "提交时将上传本次现场定位。"
                 : "还有点位未检查。提交时会一并上传备注和本次现场定位。")
        }
        .push(isPresented: $showReport) {
            FaultReportScreen(patrolRecordID: shiftId).environmentObject(app)
        }
        .push(isPresented: $showImages) {
            RemarkImageScreen(recordId: shiftId).environmentObject(app)
        }
        .push(item: $equipmentPoint) { point in
            if let shift {
                PatrolEquDetailScreen(point: point, shift: shift, unit: app.unit) {
                    await store.refreshEquipmentPoint(point, shiftID: shiftId)
                    if equipmentPoint?.id == point.id { await submitWhenComplete() }
                }
            }
        }
        .overlay {
            if showRemarks {
                TaskRemarksDialog(recordId: shiftId, isPresented: $showRemarks) {
                    draftRemarksPreview = currentRemarks
                }
                .environmentObject(app)
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .animation(.easeInOut(duration: 0.18), value: showRemarks)
    }

    private func loadDetails() async {
        loadingDetails = true
        detailsError = nil
        defer { loadingDetails = false }
        do { try await store.loadDetail(shiftId) }
        catch {
            if !Task.isCancelled { detailsError = error.localizedDescription }
        }
    }

    private func prepareSubmission() {
        submissionMessage = nil
        guard let shift else {
            submissionMessage = "任务未加载，请返回任务列表刷新"
            return
        }
        if store.demonstration {
            app.show(shift.allPointsDone ? "本地演示已完成" : "请先点选所有示例点位")
            return
        }
        if let restriction = shift.checkInRestriction(at: Date()) {
            submissionMessage = restriction
            return
        }
        guard !loadingDetails, detailsError == nil, !shift.points.isEmpty else {
            submissionMessage = "点位未加载完成，请稍后重试"
            return
        }
        guard store.checkingInRecords.isEmpty else {
            submissionMessage = "请等当前点位打卡结束后再提交"
            return
        }
        pendingRemarks = currentRemarks
        guard shift.allPointsDone || !pendingRemarks.isEmpty else {
            submissionMessage = "还有 \(shift.points.count - shift.doneCount) 个未巡检点位。请完成打卡，或填写备注说明原因后提交。"
            return
        }
        confirmSubmission = true
    }

    private var currentRemarks: String {
        TaskRemarksScreen.draft(userID: Net.shared.userid, unit: app.unit, recordID: shiftId)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func submitWhenComplete() async {
        guard scenePhase == .active, !store.demonstration, !loadingDetails, detailsError == nil,
              store.checkingInRecords.isEmpty, store.submittingShiftID == nil, !confirmSubmission,
              shift?.canAutomaticallySubmit(at: Date()) == true else { return }
        await submit(remarks: currentRemarks, automatic: true)
    }

    private func submit(remarks: String, automatic: Bool = false) async {
        submissionMessage = nil
        do {
            try await store.submit(shiftID: shiftId, remarks: remarks, location: PatrolSubmissionLocation(),
                                   automatic: automatic)
            submissionMessage = "巡检任务提交成功"
        } catch {
            submissionMessage = automatic ? "自动提交未完成：\(error.localizedDescription)" : error.localizedDescription
        }
    }

    /// 照 item_pro_point.xml
    private func pointCard(_ p: Point) -> some View {
        let canCheckIn = store.demonstration || p.supportsTapCheckIn
        let submitting = store.checkingInRecords.contains(p.recordId)
        let pointStatus = p.isDone ? "已完成" : canCheckIn ? "待巡检" : p.isEquipmentPoint ? "设备检查" : "不可直接打卡"
        return Button {
            if store.demonstration {
                store.markSample(p, shiftID: shiftId)
            } else if p.isEquipmentPoint {
                if let restriction = shift?.checkInRestriction(at: Date()) { pointErrors[p.id] = restriction }
                else { pointErrors[p.id] = nil; equipmentPoint = p }
            } else {
                pointErrors[p.id] = nil
                Task {
                    do {
                        try await store.checkIn(p, shiftID: shiftId)
                        if isVisible { await submitWhenComplete() }
                    } catch {
                        pointErrors[p.id] = error.localizedDescription
                    }
                }
            }
        } label: {
            VStack(spacing: 0) {
                Text(p.name)
                    .font(.system(size: 16))
                    .foregroundColor(.black)
                    .padding(.vertical, 8)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)

                HStack(spacing: 0) {
                    Text(p.area)
                        .font(.system(size: 12)).foregroundColor(C.pointArea)
                        .frame(maxWidth: .infinity).frame(height: 20)
                    Text(p.isDone && !p.worker.isEmpty ? p.worker : "暂无")
                        .font(.system(size: 12)).foregroundColor(C.pointArea)
                        .frame(maxWidth: .infinity).frame(height: 20)
                }

                HStack(spacing: 5) {
                    if submitting { ProgressView().scaleEffect(0.65) }
                    Text(submitting ? "正在打卡…" : (p.isDone || canCheckIn ? p.dateLine : pointStatus))
                        .font(.system(size: 12))
                        .foregroundColor(C.pointArea)
                }
                .frame(maxWidth: .infinity, minHeight: 25)
                if let reason = pointErrors[p.id] {
                    Text(reason)
                        .font(.system(size: 11))
                        .foregroundColor(Color(hex: 0xA82D3A))
                        .multilineTextAlignment(.center)
                        .padding(.bottom, 4)
                }
            }
            .padding(5)
            .background(p.isDone ? C.pointCom : submitting ? C.doingBg : C.pointUncom)
            .cornerRadius(5)
            .shadow(color: .black.opacity(0.12), radius: 2, y: 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(PatrolPointCardStyle())
        .disabled(loadingDetails || p.isDone || submitting || submittingShift || shift?.isSubmitted == true)
        .accessibilityIdentifier("point-" + p.id)
        .accessibilityValue(submitting ? "正在打卡" : pointStatus)
    }

    private func bottomItem(_ title: String, _ image: String) -> some View {
        VStack(spacing: 0) {
            Image(image)
                .resizable().scaledToFit()
                .frame(height: 22)
                .padding(1)
                .frame(maxHeight: .infinity)
            Text(title)
                .font(.system(size: 12))
                .foregroundColor(Color(hex: 0x868686))
                .frame(height: 18)
        }
        .frame(width: 50)
        .padding(.top, 11).padding(.bottom, 8)
        .padding(.leading, 15)
    }
}

private struct PatrolPointCardStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.82 : 1)
    }
}
