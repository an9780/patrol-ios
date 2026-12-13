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
    var issuer: String? = nil
    var issuerID: String? = nil
    var issuedAt: String? = nil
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

    private static let isoClock = ISO8601DateFormatter()

    private static func parseTime(_ value: String) -> Date? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("T"), let instant = isoClock.date(from: trimmed) {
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
    private var loadedUnit = ""
    private var loadedDate = ""
    private var loadRequestID = UUID()
    init(demonstration: Bool) {
        self.demonstration = demonstration
    }

    func load(unit: String, date: String, isAggregate: Bool = false) async {
        if demonstration {
            if shifts.isEmpty { shifts = Self.sampleShifts(date: date) }
            updatedAt = Date()
            return
        }
        guard !unit.isEmpty else { return }
        let reqID = UUID()
        loadRequestID = reqID
        if loadedUnit != unit || loadedDate != date {
            shifts = []
            updatedAt = nil
            loadedUnit = unit
            loadedDate = date
        }
        loading = true
        error = nil
        defer { if loadRequestID == reqID { loading = false } }
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_Patrol/timeEfficiency/patrolRecord/getPatrolRecord4APP.do",
                ["unitId": unit, "userid": Net.shared.userid, "type": "P",
                 "patrolDate": date, "page": "1", "rows": "100"])
            try Task.checkCancellation()
            guard loadRequestID == reqID else { return }
            let rawTasks = Net.dict(raw)["content1"]
            let taskRows: [[String: Any]]
            if let rawTasks, !(rawTasks is NSNull) {
                taskRows = Net.array(rawTasks)
            } else if isAggregate {
                taskRows = []
            } else {
                throw APIError.message("服务未返回任务列表")
            }
            UserDirectoryCache.shared.learn(from: taskRows)
            let userMap = UserDirectoryCache.shared.namesByID
            var out: [Shift] = []
            for t in taskRows {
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
                let resolvedIssuer = WorkOrderIssuerInfo.resolve(dicts: [t], userDirectory: userMap)
                if !resolvedIssuer.person.isEmpty { s.issuer = resolvedIssuer.person }
                let rawIssuerID = ["insuser", "insUser", "createUserId", "createBy", "submitUser", "startUserId"]
                    .lazy
                    .map { PlantReadingValue.clean(Net.str(t, $0)) }
                    .first { !$0.isEmpty }
                if let rawIssuerID { s.issuerID = rawIssuerID }
                if !resolvedIssuer.time.isEmpty { s.issuedAt = resolvedIssuer.time }
                s.points = shifts.first { $0.id == rid }?.points ?? []
                out.append(s)
            }
            shifts = out
            updatedAt = Date()
            Task { await UserDirectoryCache.shared.ensureLoaded() }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && loadRequestID == reqID {
                self.error = error.localizedDescription
            }
        }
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
        } catch where Net.isUnconfirmedNetworkError(error) {
            // 连接中断或超时时只查询服务端记录，避免自动重复提交。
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
        } catch where Net.isUnconfirmedNetworkError(error) {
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

    private static let sampleFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    func markSample(_ point: Point, shiftID: String) {
        guard demonstration, let i = shifts.firstIndex(where: { $0.id == shiftID }),
              let j = shifts[i].points.firstIndex(where: { $0.id == point.id }),
              !shifts[i].points[j].isDone else { return }
        shifts[i].points[j].status = "3"
        shifts[i].points[j].worker = "演示员"
        shifts[i].points[j].finish = Self.sampleFormatter.string(from: Date())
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
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
    @GestureState private var tabDragOffset: CGFloat = 0
    @State private var listVisible = false
    @State private var didPullToRefresh = false
    @State private var selectedShiftID: String?
    @State private var lastLoadedKey = ""

    var body: some View {
        Group {
            if store.demonstration {
                StackNavigation { taskList }
            } else {
                taskList
            }
        }
        .task(id: "\(app.unit)|\(app.date)") {
            let key = "\(app.unit)|\(app.date)"
            if store.updatedAt != nil && store.error == nil && lastLoadedKey == key { return }
            lastLoadedKey = key
            await store.load(unit: app.unit, date: app.date, isAggregate: app.isAggregateUnit)
        }
        .onChange(of: app.foregroundRefresh) { _ in
            guard listVisible else { return }
            Task { await store.load(unit: app.unit, date: app.date, isAggregate: app.isAggregateUnit) }
        }
    }

    private var taskList: some View {
        content
            .hideSystemNavBar()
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
                                       HeaderGlassPill(subtlePillOnLegacy: true) {
                                           HStack(spacing: 2) {
                                               Text(app.unitName)
                                                   .font(.caption.weight(.medium))
                                                   .lineLimit(1)
                                               Image(systemName: "chevron.down")
                                                   .font(.system(size: 9, weight: .semibold))
                                           }
                                           .foregroundColor(.white)
                                           .padding(.horizontal, 9)
                                           .padding(.vertical, 6)
                                       }
                                       .frame(maxWidth: 70, minHeight: 44)
                                   }
                               }
                               HeaderGlassCircleButton(systemName: "arrow.clockwise", accessibilityLabel: "刷新任务", fontSize: 14, hitWidth: 36) {
                                   Task { await store.load(unit: app.unit, date: app.date, isAggregate: app.isAggregateUnit) }
                               }
                           }
                       ))
                .overlay(alignment: .leading) {
                    if !store.demonstration {
                        HeaderGlassCircleButton(systemName: "chevron.left", accessibilityLabel: "返回主页", fontSize: 16) {
                            dismiss()
                        }
                        .padding(.leading, 6)
                    }
                }

            // 日常 / 临时 分代分段器（iOS 26/27 液态玻璃胶囊；iOS 15–25 经典灰槽白滑块）
            patrolSegmentedBar
                .padding(.horizontal, 28)
                .padding(.vertical, 8)
                .background(C.bg)

            // 列表
            TimelineView(.everyMinute) { clock in
                List {
                    if store.loading && store.updatedAt == nil && store.shifts.isEmpty {
                        WorkOrderSkeletonList(horizontalPadding: 0, topPadding: 4)
                            .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                            .listRowSeparator(.hidden)
                            .listRowBackground(shiftListRowBackground)
                    } else if visibleShifts.isEmpty {
                        VStack(spacing: 10) {
                            EmptyHint(text: store.error ?? "暂无任务")
                            if store.error != nil {
                                Button("重试") {
                                    Task { await store.load(unit: app.unit, date: app.date, isAggregate: app.isAggregateUnit) }
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .listRowSeparator(.hidden)
                        .listRowBackground(shiftListRowBackground)
                    } else if let error = store.error {
                        Text(error).font(.footnote).foregroundColor(C.sub)
                            .listRowSeparator(.hidden)
                            .listRowBackground(shiftListRowBackground)
                    } else if didPullToRefresh, let updatedAt = store.updatedAt {
                        Text("上次更新 " + updatedAt.formatted(.dateTime.hour().minute()))
                            .font(.footnote).foregroundColor(C.sub)
                            .accessibilityIdentifier("patrol-last-refresh")
                            .listRowSeparator(.hidden)
                            .listRowBackground(shiftListRowBackground)
                    }
                    ForEach(visibleShifts) { shift in
                        Button { selectedShiftID = shift.id } label: {
                            shiftCard(shift, phase: shift.phase(at: clock.date))
                                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                        .accessibilityIdentifier("shift-" + shift.id)
                        .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                        .listRowSeparator(.hidden)
                        .listRowBackground(shiftListRowBackground)
                    }
                }
                .listStyle(.plain)
                .hideScrollBackground()
                .softScrollEdges(.vertical)
                .transaction { $0.animation = nil }
                .refreshable { await refreshTasks() }
                .accessibilityIdentifier("patrol-task-list")
                .background(C.bg)
            }
        }
        .background(C.bg, ignoresSafeAreaEdges: .bottom)
    }

    private var shiftListRowBackground: Color {
        if #available(iOS 16.0, *) {
            return .clear
        } else {
            return C.bg
        }
    }

    @ViewBuilder
    private var patrolSegmentedBar: some View {
        GeometryReader { geo in
            let inset: CGFloat = 3
            let halfWidth = max(1, (geo.size.width - inset * 2) / 2)
            let baseOffset: CGFloat = tabIndex == 0 ? 0 : halfWidth
            let clampedOffset = min(max(baseOffset + tabDragOffset, 0), halfWidth)
            let dragSwitch = DragGesture(minimumDistance: 6)
                .updating($tabDragOffset) { value, state, _ in
                    state = value.translation.width
                }
                .onEnded { value in
                    let projected = baseOffset + value.predictedEndTranslation.width * 0.45
                    let next = projected >= halfWidth * 0.5 ? 1 : 0
                    withAnimation(.interactiveSpring(response: 0.24, dampingFraction: 0.86)) {
                        if tabIndex != next {
                            Haptics.selection()
                            tabIndex = next
                        }
                    }
                }

            ZStack(alignment: .leading) {
                if #available(iOS 26.0, *) {
                    Capsule().fill(Color(uiColor: .secondarySystemFill))
                } else {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(uiColor: .secondarySystemFill))
                }

                // Single persistent sliding Liquid Glass thumb (zero view teardown -> locked 120Hz)
                Group {
                    if #available(iOS 26.0, *) {
                        AdaptiveGlassContainer(spacing: 0) {
                            Color.clear
                                .frame(width: halfWidth, height: 32)
                                .liquidGlassChrome(in: Capsule(), tint: C.bar.opacity(0.68), interactive: true)
                        }
                    } else {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(C.surface)
                            .frame(width: halfWidth, height: 32)
                    }
                }
                .padding(.leading, inset)
                .offset(x: clampedOffset)
                .allowsHitTesting(false)

                HStack(spacing: 0) {
                    patrolTabButton(title: "日   常", index: 0, id: "dailyTab")
                    patrolTabButton(title: "临   时", index: 1, id: "temporaryTab")
                }
                .padding(inset)
            }
            .simultaneousGesture(dragSwitch)
            .animation(.interactiveSpring(response: 0.24, dampingFraction: 0.86), value: tabIndex)
        }
        .frame(height: 38)
    }

    private func patrolTabButton(title: String, index: Int, id: String) -> some View {
        let selected = tabIndex == index
        let useLightText: Bool = {
            if #available(iOS 26.0, *) { return selected }
            return false
        }()
        return Button {
            guard tabIndex != index else { return }
            Haptics.selection()
            tabIndex = index
        } label: {
            Text(title)
                .font(.system(size: 14, weight: selected ? .semibold : .medium))
                .foregroundColor(useLightText ? .white : (selected ? C.bar : C.tabUnsel))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private func refreshTasks() async {
        let previous = store.updatedAt
        await store.load(unit: app.unit, date: app.date, isAggregate: app.isAggregateUnit)
        if store.updatedAt != previous { didPullToRefresh = true }
    }

    /// 照 item_pro_patrol_task_list.xml（圆角卡片升级版）
    private func shiftCard(_ s: Shift, phase: Shift.Phase) -> some View {
        let accent = statusColor(phase)
        return VStack(spacing: 0) {
            // 顶部 6pt 状态色带
            HStack(spacing: 0) {
                Rectangle().fill(statusBand(phase, trailing: false))
                    .frame(height: 6)
                Rectangle().fill(statusBand(phase, trailing: true))
                    .frame(height: 6)
            }

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Text(s.name)
                        .font(.system(size: 16.5, weight: .semibold))
                        .foregroundColor(C.text)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Text(phase.rawValue)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(accent)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(height: 24)
                        .padding(.horizontal, 11)
                        .background(accent.opacity(0.13), in: Capsule())
                }

                Text("任务时限：" + s.rangeText)
                    .font(.system(size: 13).monospacedDigit())
                    .foregroundColor(C.sub)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(s.content.isEmpty ? "生产巡检" : s.content)
                    .font(.system(size: 14.5))
                    .foregroundColor(C.bodyText)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                let resolvedPerson = (s.issuer?.isEmpty == false ? s.issuer : nil)
                    ?? s.issuerID.flatMap { userDirectory.namesByID[$0] }
                    ?? ""
                let shiftIssuer = WorkOrderIssuerInfo(person: resolvedPerson, time: s.issuedAt ?? "")
                if !shiftIssuer.isEmpty {
                    WorkOrderIssuerLine(label: "下发", info: shiftIssuer)
                        .padding(.top, 2)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 15)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .elevatedCard(cornerRadius: 14, borderColor: C.cardHairline, shadowOpacity: 0.04, shadowRadius: 6)
    }

    private func statusBand(_ phase: Shift.Phase, trailing: Bool) -> Color {
        switch phase {
        case .done: return C.doneBand
        case .partial: return trailing ? C.expiredBand : C.bar
        case .active: return C.bar
        case .expired: return C.expiredBand
        default: return Color(uiColor: .systemGray3)
        }
    }

    private func statusColor(_ phase: Shift.Phase) -> Color {
        switch phase {
        case .done: return C.doneText
        case .partial: return C.partialText
        case .expired: return C.expiredText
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
    @State private var loadingDetails = false
    private enum QuickPhotoSource: String, Identifiable {
        case camera, library
        var id: String { rawValue }
    }

    private struct PhotoReviewBatch: Identifiable {
        let id = UUID()
        let drafts: [UploadPhotoDraft]
    }

    @State private var showRemarks = false
    @State private var quickPhotoSource: QuickPhotoSource?
    @State private var photoSheetDismissed = true
    @State private var pendingPhotoReview: [UploadPhotoDraft]?
    @State private var activePhotoReview: PhotoReviewBatch?
    @State private var uploadedPhotoHistory: [UploadPhotoDraft] = []
    @State private var uploadingPhotos = false
    @State private var uploadingPhotoStep = 0
    @State private var uploadingPhotoCount = 0
    @State private var uploadedPhotoCount = 0
    @State private var failedUploadPhotos: [UploadPhotoDraft] = []
    @State private var photoUploadError: String?
    @State private var confirmSubmission = false
    @State private var pendingRemarks = ""
    @State private var submissionMessage: String?
    @State private var pointErrors: [String: String] = [:]
    @State private var equipmentPoint: Point?
    @State private var isVisible = false
    @State private var draftRemarksPreview = ""
    @State private var showUncheckedOnly = false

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
                    HeaderGlassCircleButton(systemName: "chevron.left", accessibilityLabel: "返回任务列表", fontSize: 16) {
                        dismiss()
                    }
                    .padding(.leading, 6)
                    .disabled(submittingShift)
                    Spacer()
                    Text("任务详情")
                        .font(.system(size: 17.5, weight: .semibold)).foregroundColor(.white)
                        .frame(height: 46)
                    Spacer()
                    Color.clear.frame(width: 50, height: 44)
                }

                Text(s?.name ?? "")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 24)
                    .frame(height: 30, alignment: .leading)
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
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .liquidGlassVividHeader(in: Capsule(), interactive: false, fillOpacity: 0.18)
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
            .background(
                C.headerGradient,
                ignoresSafeAreaEdges: .top
            )

            // 点位区（顶部圆角 14，深色/浅色自适应）
            PullRefreshScrollView(refresh: { await loadDetails(quiet: !(s?.points.isEmpty ?? true)) }) {
                if let s, !s.points.isEmpty {
                    let remaining = max(0, s.points.count - s.doneCount)
                    let ratio = Double(s.doneCount) / Double(max(1, s.points.count))
                    VStack(spacing: 6) {
                        HStack(spacing: 8) {
                            Text(remaining == 0 ? "全部 \(s.points.count) 个点位已巡检完成" : "已完成 \(s.doneCount)/\(s.points.count) · 待检 \(remaining) 个")
                                .font(.caption.weight(.medium))
                                .monospacedDigit()
                                .foregroundStyle(remaining == 0 ? C.okGreen : C.sub)
                            Spacer()
                            if (remaining > 0 && s.doneCount > 0) || showUncheckedOnly {
                                Button {
                                    Haptics.selection()
                                    showUncheckedOnly.toggle()
                                } label: {
                                    Text(showUncheckedOnly ? "显示全部" : "仅看未检")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(showUncheckedOnly ? .white : C.bar)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 4)
                                        .liquidGlassChip(selected: showUncheckedOnly)
                                }
                                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                            }
                        }
                        GeometryReader { barGeo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color(uiColor: .systemGray5))
                                Capsule()
                                    .fill(remaining == 0 ? C.okGreen : C.bar)
                                    .frame(width: max(ratio > 0 ? 6 : 0, barGeo.size.width * CGFloat(ratio)))
                            }
                        }
                        .frame(height: 4)
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    .padding(.bottom, 2)
                }
                if loadingDetails && (s?.points.isEmpty != false) {
                    ProgressView().padding(.vertical, 28)
                } else if let error = detailsError {
                    VStack(spacing: 8) {
                        Text("点位加载失败：\(error)")
                            .font(.footnote)
                            .foregroundStyle(C.errorText)
                            .multilineTextAlignment(.center)
                        Button("重试") { Task { await loadDetails() } }
                            .buttonStyle(.bordered)
                    }
                    .padding()
                } else if s?.points.isEmpty != false {
                    EmptyHint(text: "暂无巡检点")
                }
                let allPoints = s?.points ?? []
                let filteredPoints = showUncheckedOnly ? allPoints.filter { !$0.isDone } : allPoints
                let displayedPoints = filteredPoints.isEmpty ? allPoints : filteredPoints
                LazyVGrid(columns: cols, spacing: 0) {
                    ForEach(displayedPoints) { p in
                        pointCard(p)
                            .padding(.leading, 5).padding(.trailing, 5)
                            .padding(.top, 7).padding(.bottom, 3)
                    }
                }
                .padding(.horizontal, 5)
                .padding(.top, 6)
            }
            .softScrollEdges(.bottom)
            .background(
                RoundCorners(corners: [.topLeft, .topRight], radius: 14)
                    .fill(C.bg)
            )
            .padding(.top, -15)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                patrolBottomBar(shift: s)
            }
        }
        .background(C.bg, ignoresSafeAreaEdges: .bottom)
        .hideSystemNavBar()
        .onAppear {
            isVisible = true
            draftRemarksPreview = currentRemarks
        }
        .onDisappear { isVisible = false }
        .task(id: shiftId) {
            draftRemarksPreview = currentRemarks
            if shift?.points.isEmpty != false {
                await loadDetails()
            } else {
                loadingDetails = false
            }
        }
        .onChange(of: shift?.allPointsDone ?? false) { allDone in
            if allDone && showUncheckedOnly { showUncheckedOnly = false }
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
        .sheet(item: $quickPhotoSource, onDismiss: {
            photoSheetDismissed = true
            presentPendingPhotoReviewIfReady()
        }) { source in
            if source == .camera {
                SingleCameraDraftPicker(quality: 0.72) { draft in
                    if let draft { handlePickedSupplementPhotos([draft]) }
                }
            } else {
                OrderedPhotoLibraryPicker(selectionLimit: 0, quality: 0.72) { picked in
                    handlePickedSupplementPhotos(picked)
                }
            }
        }
        .fullScreenCover(item: $activePhotoReview) { batch in
            WeChatPhotoReviewSheet(
                mode: .confirmBatch,
                drafts: batch.drafts,
                initialIndex: 0,
                confirmTitle: "上传",
                onConfirm: { confirmed in
                    activePhotoReview = nil
                    guard !confirmed.isEmpty else { return }
                    Task { await uploadSupplementPhotos(confirmed) }
                },
                onCancel: {
                    activePhotoReview = nil
                }
            )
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

    private func loadDetails(quiet: Bool = false) async {
        if !quiet || shift?.points.isEmpty != false {
            loadingDetails = true
        }
        detailsError = nil
        defer { loadingDetails = false }
        do { try await store.loadDetail(shiftId) }
        catch {
            if !Task.isCancelled && !(error is CancellationError) {
                detailsError = error.localizedDescription
            }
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
            Haptics.success()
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
                Haptics.success()
                store.markSample(p, shiftID: shiftId)
            } else if p.isEquipmentPoint {
                if let restriction = shift?.checkInRestriction(at: Date()) { pointErrors[p.id] = restriction }
                else { pointErrors[p.id] = nil; equipmentPoint = p }
            } else {
                pointErrors[p.id] = nil
                Task {
                    do {
                        try await store.checkIn(p, shiftID: shiftId)
                        Haptics.success()
                        if isVisible { await submitWhenComplete() }
                    } catch {
                        pointErrors[p.id] = error.localizedDescription
                    }
                }
            }
        } label: {
            VStack(spacing: 4) {
                HStack(spacing: 4) {
                    if p.isDone {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(C.bar)
                    }
                    Text(p.name)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(C.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .padding(.top, 6)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity)

                HStack(spacing: 4) {
                    Text(p.area)
                        .font(.system(size: 12)).foregroundColor(C.pointArea)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                    Text(p.isDone && !p.worker.isEmpty ? p.worker : "暂无")
                        .font(.system(size: 12)).foregroundColor(C.pointArea)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                }
                .frame(height: 18)
                .padding(.horizontal, 4)

                HStack(spacing: 5) {
                    if submitting { ProgressView().scaleEffect(0.65) }
                    let doneFooter = p.timeText.isEmpty ? "已巡检" : p.timeText
                    Text(submitting ? "正在打卡…" : (p.isDone ? doneFooter : (canCheckIn ? "待巡检" : pointStatus)))
                        .font(.system(size: 12, weight: p.isDone ? .medium : .regular))
                        .monospacedDigit()
                        .foregroundColor(p.isDone ? C.bar : C.pointArea)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: 22)
                .padding(.bottom, 4)

                if let reason = pointErrors[p.id] {
                    Text(reason)
                        .font(.system(size: 12))
                        .foregroundColor(C.errorText)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 4)
                        .padding(.bottom, 4)
                }
            }
            .padding(6)
            .elevatedCard(
                fill: p.isDone ? C.pointCom : submitting ? C.doingBg : C.surface,
                cornerRadius: 13,
                borderColor: p.isDone ? C.bar.opacity(0.32) : C.cardHairline,
                borderWidth: 0.75,
                shadowOpacity: 0.04,
                shadowRadius: 5
            )
            .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(PatrolPointCardStyle())
        .disabled(loadingDetails || p.isDone || submitting || submittingShift || shift?.isSubmitted == true)
        .accessibilityIdentifier("point-" + p.id)
        .accessibilityValue(submitting ? "正在打卡" : pointStatus)
    }

    @ViewBuilder
    private var photoUploadStatusBanner: some View {
        if uploadingPhotos {
            HStack(spacing: 8) {
                ProgressView().scaleEffect(0.8)
                Text("正在上传第 \(max(1, uploadingPhotoStep))/\(max(1, uploadingPhotoCount)) 张现场照片…")
                    .font(.footnote.weight(.medium))
                    .foregroundColor(C.text)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(C.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(C.cardHairline, lineWidth: 0.6))
            .padding(.horizontal, 12)
        } else if !failedUploadPhotos.isEmpty {
            HStack(spacing: 10) {
                if let thumb = failedUploadPhotos.first {
                    Image(uiImage: thumb.image)
                        .resizable().scaledToFill()
                        .frame(width: 34, height: 34)
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(failedUploadPhotos.count) 张照片上传失败")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(C.errorText)
                    if let photoUploadError {
                        Text(photoUploadError)
                            .font(.caption2)
                            .foregroundColor(C.sub)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                Button("重试") {
                    let retryBatch = failedUploadPhotos
                    Task { await uploadSupplementPhotos(retryBatch) }
                }
                .font(.footnote.weight(.semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(C.bar, in: Capsule())
                Button {
                    failedUploadPhotos = []
                    photoUploadError = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(C.sub)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除待传照片")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(C.surface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(C.dangerRed.opacity(0.35), lineWidth: 0.7))
            .padding(.horizontal, 12)
        }
    }

    private func handlePickedSupplementPhotos(_ incoming: [UploadPhotoDraft]) {
        guard !incoming.isEmpty else { return }
        let deduped = UploadPhotoDraft.deduplicate(incoming: incoming, existing: uploadedPhotoHistory + failedUploadPhotos)
        if deduped.skipped > 0 {
            app.show("已自动跳过 \(deduped.skipped) 张重复照片")
        }
        guard !deduped.accepted.isEmpty else { return }
        pendingPhotoReview = deduped.accepted
        if quickPhotoSource == nil && photoSheetDismissed {
            presentPendingPhotoReviewIfReady()
        }
    }

    private func presentPendingPhotoReviewIfReady() {
        guard quickPhotoSource == nil, photoSheetDismissed, activePhotoReview == nil,
              let batch = pendingPhotoReview, !batch.isEmpty else { return }
        pendingPhotoReview = nil
        activePhotoReview = PhotoReviewBatch(drafts: batch)
    }

    private func uploadSupplementPhotos(_ batch: [UploadPhotoDraft]) async {
        guard !uploadingPhotos, !batch.isEmpty, !shiftId.isEmpty else { return }
        uploadingPhotos = true
        uploadingPhotoStep = 1
        uploadingPhotoCount = batch.count
        photoUploadError = nil
        defer { uploadingPhotos = false }

        let result = await PatrolPhotoUploader.uploadDrafts(batch, recordId: shiftId) { step, total in
            uploadingPhotoStep = step
            uploadingPhotoCount = total
        }
        if !result.uploadedDrafts.isEmpty {
            uploadedPhotoHistory.append(contentsOf: result.uploadedDrafts)
            uploadedPhotoCount += result.uploadedDrafts.count
        }
        let uploadedIDs = Set(result.uploadedDrafts.map(\.id))
        var mergedFailed = failedUploadPhotos.filter { !uploadedIDs.contains($0.id) }
        var existingFailedIDs = Set(mergedFailed.map(\.id))
        for item in result.remaining where existingFailedIDs.insert(item.id).inserted {
            mergedFailed.append(item)
        }
        failedUploadPhotos = mergedFailed

        if let error = result.error {
            photoUploadError = error.localizedDescription
            let doneCount = result.uploadedDrafts.count
            if doneCount > 0 {
                app.show("已上传 \(doneCount) 张，剩余 \(mergedFailed.count) 张可一键续传")
            } else {
                app.show("照片上传失败，可一键重试")
            }
        } else {
            photoUploadError = mergedFailed.isEmpty ? nil : photoUploadError
            Haptics.success()
            app.show("已补充 \(result.uploadedDrafts.count) 张现场照片 ✓")
        }
    }

    @ViewBuilder
    private func patrolBottomBar(shift s: Shift?) -> some View {
        if #available(iOS 26.0, *) {
            // iOS 26 / 27: 分体式悬浮双胶囊液态玻璃工具栏
            VStack(spacing: 6) {
                photoUploadStatusBanner
                if let submissionMessage {
                    Text(submissionMessage)
                        .font(.footnote)
                        .foregroundColor(s?.isSubmitted == true ? C.text : C.errorText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .liquidGlassChrome(in: RoundedRectangle(cornerRadius: 14, style: .continuous), shadowOpacity: 0.06)
                        .padding(.horizontal, 12)
                }
                AdaptiveGlassContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        HStack(spacing: 2) {
                            patrolActionTools
                        }
                        .padding(.horizontal, 6)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .liquidGlassChrome(in: Capsule(), shadowOpacity: 0.12)

                        Button { prepareSubmission() } label: {
                            HStack(spacing: 5) {
                                if submittingShift { ProgressView().tint(.white).scaleEffect(0.85) }
                                Text(submittingShift ? (store.locatingForSubmission ? "定位中…" : "提交中…")
                                     : s?.isSubmitted == true ? "已提交" : "完成")
                                    .font(.system(size: 14.5, weight: .semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.82)
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .frame(minWidth: 88, minHeight: 46)
                            .frame(height: 46)
                            .liquidGlassChrome(
                                in: Capsule(),
                                tint: (s?.isSubmitted == true ? C.sub : C.bar).opacity(0.72),
                                interactive: true,
                                shadowOpacity: 0.12
                            )
                        }
                        .buttonStyle(AdaptivePressButtonStyle())
                        .disabled(submittingShift || s?.isSubmitted == true)
                        .accessibilityIdentifier("submit-patrol")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .padding(.bottom, 6)
            }
        } else {
            // iOS 15–25: 经典全宽贴底磨砂工具栏（顶部 0.5pt 细分隔线 + 右侧圆角主按钮）
            VStack(spacing: 0) {
                photoUploadStatusBanner
                    .padding(.bottom, (uploadingPhotos || !failedUploadPhotos.isEmpty) ? 6 : 0)
                if let submissionMessage {
                    Text(submissionMessage)
                        .font(.footnote)
                        .foregroundColor(s?.isSubmitted == true ? C.text : C.errorText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(C.surface)
                }
                Rectangle()
                    .fill(C.line)
                    .frame(height: 0.5)
                HStack(spacing: 8) {
                    HStack(spacing: 2) {
                        patrolActionTools
                    }
                    .frame(maxWidth: .infinity)

                    Button { prepareSubmission() } label: {
                        HStack(spacing: 6) {
                            if submittingShift { ProgressView().tint(.white) }
                            Text(submittingShift ? (store.locatingForSubmission ? "定位中…" : "提交中…")
                                 : s?.isSubmitted == true ? "已提交" : "完成")
                                .font(.system(size: 15, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .frame(width: 108, height: 42)
                        .background(
                            s?.isSubmitted == true ? C.sub : C.bar,
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                        )
                    }
                    .buttonStyle(TactilePressButtonStyle())
                    .disabled(submittingShift || s?.isSubmitted == true)
                    .accessibilityIdentifier("submit-patrol")
                }
                .padding(.horizontal, 12)
                .frame(height: 58)
            }
            .background {
                ZStack {
                    Rectangle().fill(.regularMaterial)
                    Rectangle().fill(Color(uiColor: .systemBackground).opacity(0.42))
                }
                .ignoresSafeArea(edges: .bottom)
            }
        }
    }

    @ViewBuilder
    private var patrolActionTools: some View {
        Button { showReport = true } label: {
            bottomItem("异常上报", "moudle_patrol_task_sub_fault")
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
        .disabled(store.demonstration)
        Menu {
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button {
                    photoSheetDismissed = false
                    quickPhotoSource = .camera
                } label: {
                    Label("拍照并预览编辑", systemImage: "camera")
                }
            }
            Button {
                photoSheetDismissed = false
                quickPhotoSource = .library
            } label: {
                Label("从相册选择并编辑", systemImage: "photo.on.rectangle.angled")
            }
            if !failedUploadPhotos.isEmpty {
                Divider()
                Button {
                    let retryBatch = failedUploadPhotos
                    Task { await uploadSupplementPhotos(retryBatch) }
                } label: {
                    Label("重试失败的 \(failedUploadPhotos.count) 张照片", systemImage: "arrow.clockwise")
                }
            }
        } label: {
            if uploadingPhotos {
                VStack(spacing: 2) {
                    ProgressView().scaleEffect(0.75).frame(height: 20)
                    Text("上传中…")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(C.bar)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Capsule())
            } else {
                bottomItem(
                    uploadedPhotoCount > 0 ? "已传\(uploadedPhotoCount)张" : "图片补充",
                    "add_iv",
                    highlight: uploadedPhotoCount > 0
                )
            }
        }
        .disabled(store.demonstration || uploadingPhotos)
        Button { showRemarks = true } label: {
            bottomItem("填写备注", "moudle_patrol_task_remark")
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
        .disabled(store.demonstration)
    }

    private func bottomItem(_ title: String, _ image: String, highlight: Bool = false) -> some View {
        VStack(spacing: 2) {
            Image(image)
                .renderingMode(.original)
                .resizable().scaledToFit()
                .frame(height: 20)
            Text(title)
                .font(.system(size: 11, weight: highlight ? .semibold : .medium))
                .foregroundColor(highlight ? C.bar : C.sub)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Capsule())
    }
}

private struct PatrolPointCardStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.86 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}
