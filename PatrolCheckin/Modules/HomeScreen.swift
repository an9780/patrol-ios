import SwiftUI
import UIKit

// MARK: - 主页

@MainActor
final class HomeStore: ObservableObject {
    @Published var loadError: String?
    @Published var total = 0
    @Published var unsubmitted = 0
    @Published var submitted = 0
    @Published var currentTask = ""
    @Published var duration = ""
    @Published var flowInstant = "—"
    @Published var flowYesterday = "—"
    @Published var flowMonth = "—"
    @Published var activeAlarmCount: Int? = nil
    @Published var pendingOrderCount: Int? = nil
    @Published private(set) var hasLoaded = false
    private(set) var loadedUnit = ""
    private(set) var loadedDate = ""
    private var loadID = UUID()
    private static var didPruneOldSummaryDays = false

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let alarmQueryFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    private struct Snapshot: Codable {
        let total: Int
        let unsubmitted: Int
        let submitted: Int
        let currentTask: String
        let duration: String
        var flowInstant: String?
        var flowYesterday: String?
        var flowMonth: String?
        var activeAlarmCount: Int?
        var pendingOrderCount: Int?
    }

    private static func diskKey(unit: String, date: String) -> String? {
        guard !unit.isEmpty, !date.isEmpty else { return nil }
        return "home_summary_v1|\(unit)|\(date)"
    }

    private func applySnapshot(_ snap: Snapshot, unit: String, date: String) {
        total = snap.total
        unsubmitted = snap.unsubmitted
        submitted = snap.submitted
        currentTask = snap.currentTask
        duration = snap.duration
        if let fi = snap.flowInstant { flowInstant = fi }
        if let fy = snap.flowYesterday { flowYesterday = fy }
        if let fm = snap.flowMonth { flowMonth = fm }
        activeAlarmCount = snap.activeAlarmCount
        pendingOrderCount = snap.pendingOrderCount
        loadedUnit = unit
        loadedDate = date
        hasLoaded = true
    }

    @discardableResult
    func restoreCached(unit: String, date: String) -> Bool {
        guard let key = Self.diskKey(unit: unit, date: date),
              let hit = DiskSWRCache.shared.peekMemory(
                Snapshot.self,
                namespace: DiskSWRCache.currentNamespace(),
                key: key,
                freshTTL: 300,
                maxStaleTTL: 24 * 3600
              ) else { return false }
        applySnapshot(hit.value, unit: unit, date: date)
        return true
    }

    func load(unit: String, date: String, isAggregate: Bool = false) async {
        guard !unit.isEmpty else { return }
        let reqID = UUID()
        loadID = reqID
        let ns = DiskSWRCache.currentNamespace()
        if loadedUnit != unit || loadedDate != date {
            if !restoreCached(unit: unit, date: date) {
                total = 0
                unsubmitted = 0
                submitted = 0
                currentTask = ""
                duration = ""
                flowInstant = "—"
                flowYesterday = "—"
                flowMonth = "—"
                activeAlarmCount = nil
                pendingOrderCount = nil
                hasLoaded = false
                loadedUnit = unit
                loadedDate = date
                if let key = Self.diskKey(unit: unit, date: date),
                   let hit = await DiskSWRCache.shared.load(Snapshot.self, namespace: ns, key: key, freshTTL: 300, maxStaleTTL: 24 * 3600) {
                    guard !Task.isCancelled, loadID == reqID, loadedUnit == unit, loadedDate == date else { return }
                    applySnapshot(hit.value, unit: unit, date: date)
                }
                guard !Task.isCancelled, loadID == reqID, loadedUnit == unit, loadedDate == date else { return }
            }
            loadError = nil
        }

        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_Patrol/timeEfficiency/patrolRecord/getPatrolRecord4APP.do",
                ["unitId": unit, "userid": Net.shared.userid, "type": "P",
                 "patrolDate": date, "page": "1", "rows": "100"])
            try Task.checkCancellation()
            guard loadID == reqID, loadedUnit == unit, loadedDate == date else { return }
            let arr: [[String: Any]]
            if let tasks = Net.dict(raw)["content1"], !(tasks is NSNull) {
                arr = Net.array(tasks)
            } else if isAggregate {
                arr = []
            } else {
                throw APIError.message(Net.message(raw, fallback: "服务未返回今日任务"))
            }
            total = arr.count
            PatrolStore.seedFromHome(rows: arr, unit: unit, date: date)
            var done = 0
            for t in arr {
                let st = Net.str(t, "status")
                if st == "3" || st == "4" { done += 1 }
            }
            submitted = done
            unsubmitted = max(0, total - done)
            loadError = nil
            hasLoaded = true
            currentTask = ""
            duration = ""
            let nowDate = Date()
            // 优先匹配进行中且尚未提交的班次，支持跨午夜班次（22:00—02:00 / 24:00:00）
            func shiftInterval(_ row: [String: Any]) -> (Date, Date)? {
                guard let s = Shift.parseTime(Net.str(row, "startTime")),
                      let rawE = Shift.parseTime(Net.str(row, "endTime")) else { return nil }
                let e = rawE <= s ? (DateRangeBar.calendar.date(byAdding: .day, value: 1, to: rawE) ?? rawE) : rawE
                return (s, e)
            }
            let activeMatches = arr.filter { row in
                guard let (s, e) = shiftInterval(row) else { return false }
                return s <= nowDate && nowDate < e
            }
            let chosen = activeMatches.first(where: { let st = Net.str($0, "status"); return st != "3" && st != "4" })
                ?? activeMatches.first
            if let cur = chosen {
                currentTask = Net.str(cur, "name")
                let s = Net.str(cur, "startTime")
                let e = Net.str(cur, "endTime")
                if s.count >= 16 && e.count >= 16 {
                    duration = String(s.dropFirst(11).prefix(5)) + " — " + String(e.dropFirst(11).prefix(5))
                }
            }

            if let key = Self.diskKey(unit: unit, date: date) {
                let snap = Snapshot(
                    total: total, unsubmitted: unsubmitted, submitted: submitted,
                    currentTask: currentTask, duration: duration,
                    flowInstant: flowInstant, flowYesterday: flowYesterday, flowMonth: flowMonth,
                    activeAlarmCount: activeAlarmCount, pendingOrderCount: pendingOrderCount
                )
                DiskSWRCache.shared.save(snap, namespace: ns, key: key)
            }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && loadID == reqID {
                loadError = error.localizedDescription
            }
        }
    }

    private static func fetchSinglePlantFlow(unit: String) async -> (instant: String, yesterday: String, month: String)? {
        let now = Date()
        let cal = DateRangeBar.calendar
        let todayStr = dayFormatter.string(from: now)
        let monthStart = String(todayStr.prefix(8)) + "01"
        let monthEnd: String = {
            if let range = cal.range(of: .day, in: .month, for: now) {
                return String(todayStr.prefix(8)) + String(format: "%02d", range.count)
            }
            return todayStr
        }()
        do {
            let raw = try await Net.shared.getQuery(
                "SIPAIIS_DataCenter/zone/runInfo4Visual.do",
                ["unitId": unit, "stdt": monthStart, "eddt": monthEnd]
            )
            let root = Net.dict(raw)
            let payload = root["result"] ?? root["data"] ?? raw
            let result = (payload as? [String: Any]) ?? Net.objectRows(payload)?.first ?? [:]
            guard !result.isEmpty else { return nil }
            let instVal = SCADALimitStore.parseNumericValue(Net.str(result, "instantaneousFlow"))
            let yestVal = SCADALimitStore.parseNumericValue(Net.str(result, "yesterdayFlow"))
            let monVal = SCADALimitStore.parseNumericValue(Net.str(result, "monFlow"))
            func safeIntText(_ v: Double) -> String? {
                guard v.isFinite else { return nil }
                let r = v.rounded()
                guard r >= Double(Int.min / 2), r <= Double(Int.max / 2) else { return nil }
                return "\(Int(r))"
            }
            let instStr = instVal.flatMap { safeIntText($0).map { "\($0) m³/h" } } ?? "—"
            let yestStr: String = {
                guard let v = yestVal, v.isFinite else { return "—" }
                return v >= 10_000 ? String(format: "%.2f 万吨", v / 10_000.0) : (safeIntText(v).map { "\($0) m³" } ?? "—")
            }()
            let monStr: String = {
                guard let v = monVal, v.isFinite else { return "—" }
                return v >= 10_000 ? String(format: "%.2f 万吨", v / 10_000.0) : (safeIntText(v).map { "\($0) m³" } ?? "—")
            }()
            return (instStr, yestStr, monStr)
        } catch {
            return nil
        }
    }

    private static func fetchActiveAlarmCount(unit: String) async -> Int? {
        let now = Date()
        let start = now.addingTimeInterval(-86_400)
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_DataCenter/work/scadaAlarm/getAlarmListByCache.do",
                [
                    "unitId": unit, "page": "1", "rows": "50", "sort": "insdt", "order": "desc",
                    "stdt": alarmQueryFormatter.string(from: start) + ":00",
                    "eddt": alarmQueryFormatter.string(from: now) + ":59",
                    "alarmLevel": "", "alarmType": "", "subscription": "", "describe": ""
                ]
            )
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            let rows = Net.objectRows(result["list"] ?? result["rows"] ?? root["rows"] ?? root["list"] ?? raw) ?? []
            let hidden = AlarmHiddenStore.shared.hiddenKeys
            return rows.filter { row in
                Net.str(row, "status") == "0" && !hidden.contains(AlarmStore.alarmKey(row))
            }.count
        } catch {
            return nil
        }
    }

    private static func fetchPendingWorkOrderCount(unit: String) async -> Int? {
        let tabs: [FaultTab] = [.repairTask, .maintainTask, .dispose, .dispatch]
        var totalPending = 0
        var anyOK = false
        await withTaskGroup(of: Int?.self) { group in
            for tab in tabs {
                group.addTask {
                    do {
                        let raw = try await Net.shared.query(tab.path, tab.params(unit: unit, search: "", page: 1, pageSize: 1))
                        let root = Net.dict(raw)
                        let res = Net.dict(root["result"])
                        let t = max(Net.int(root, "total"), Net.int(res, "total"))
                        if t > 0 { return t }
                        let rows = Net.objectRows(res["rows"] ?? root["rows"] ?? res["list"] ?? root["list"] ?? raw) ?? []
                        return rows.count
                    } catch {
                        return nil
                    }
                }
            }
            for await count in group {
                if let count {
                    totalPending += count
                    anyOK = true
                }
            }
        }
        return anyOK ? totalPending : nil
    }

    /// 整理当班水质水量纯文字快报（可直接粘贴到微信工作群）
    nonisolated static func formatShiftBrief(
        plantName: String,
        date: String,
        flowInstant: String,
        flowYesterday: String,
        flowMonth: String,
        submitted: Int,
        total: Int,
        activeAlarmCount: Int?,
        pendingOrderCount: Int?,
        snapshot: HomePlantReadings.BriefSnapshot?
    ) -> String {
        let clock = DateRangeBar.display(Date(), includesTime: true)
        var lines: [String] = ["【当班运行快报】\(plantName)（\(clock)）"]
        if flowInstant != "—" || flowYesterday != "—" || flowMonth != "—" {
            lines.append("水量：实时 \(flowInstant)｜昨日 \(flowYesterday)｜本月 \(flowMonth)")
        }
        if let snap = snapshot {
            let outflow = snap.quality.filter { $0.name.hasPrefix("出水") && !$0.value.isEmpty && !$0.digital }
            if !outflow.isEmpty {
                let items = outflow.prefix(6).map {
                    let shortName = $0.name.replacingOccurrences(of: "出水", with: "").trimmingCharacters(in: .whitespaces)
                    return "\(shortName) \(PlantReadingValue.displayValue($0.value))"
                }
                lines.append("出水水质：" + items.joined(separator: "｜"))
            }
            if !snap.removalRates.isEmpty {
                let rates = snap.removalRates.map { "\($0.label) \($0.percentText)" }
                lines.append("去除率：" + rates.joined(separator: "｜"))
            }
            if !snap.alerts.isEmpty {
                let alertNames = snap.alerts.prefix(4).map { "\($0.name)(\($0.violation.detailText))" }
                lines.append("超警戒线（\(snap.alerts.count)项）：" + alertNames.joined(separator: "、"))
            }
        }
        var opsParts: [String] = []
        if total > 0 { opsParts.append("巡检 \(submitted)/\(total)") }
        if let activeAlarmCount { opsParts.append("报警中 \(activeAlarmCount)") }
        if let pendingOrderCount { opsParts.append("待办工单 \(pendingOrderCount)") }
        if !opsParts.isEmpty {
            lines.append("值班概况：" + opsParts.joined(separator: "｜"))
        }
        return lines.joined(separator: "\n")
    }
}

struct HomeScreen: View {
    var isTabActive: Bool = true
    @EnvironmentObject var app: AppState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @StateObject private var store = HomeStore()
    @State private var pullRefreshTick = 0
    @State private var lastLoadedHomeKey = ""
    @State private var readingsSnapshot: HomePlantReadings.BriefSnapshot? = nil

    private static var checklistSymbol: String {
        if #available(iOS 16.0, *) { return "checklist" }
        return "list.bullet.rectangle"
    }

    var body: some View {
        let isCompactH = verticalSizeClass == .compact
        ZStack(alignment: .top) {
            if colorScheme == .dark {
                C.bg.ignoresSafeArea()
            } else {
                C.bg.ignoresSafeArea(edges: .bottom)
                // 状态栏至下拉回弹区统一铺 C.headerTop 纯蓝，与「我的」页顶栏色调完全一致
                VStack(spacing: 0) {
                    C.headerTop.frame(height: isCompactH ? 300 : 420)
                    Spacer(minLength: 0)
                }
                .ignoresSafeArea(edges: .top)
                .allowsHitTesting(false)
                // 单层无缝 HeaderArtwork（从安全区顶部自然淡入，不重复叠图、无横切错位缝、不脏状态栏）
                VStack(spacing: 0) {
                    HeaderArtwork(
                        asset: "moudle_fifth_fg_bg",
                        topFadeEnd: 0.34,
                        bottomFadeStart: 0.80
                    )
                    .frame(height: isCompactH ? 148 : 196)
                    Spacer(minLength: 0)
                }
                .allowsHitTesting(false)
            }

            VStack(spacing: 0) {
                // HIG: 固定顶部互动液态玻璃控件栏在 ScrollView 之外，避免滚动拖拽产生逐帧重采
                // 浅色模式下背景透明，直接透出外层单张无缝 HeaderArtwork，彻底消除双层错位切缝
                plantHeader
                    .padding(.top, isCompactH ? 2 : 4)
                    .padding(.bottom, 4)

                PullRefreshScrollView(
                    softEdges: [],
                    refresh: {
                        pullRefreshTick += 1
                        if !app.isAggregateUnit {
                            await store.load(unit: app.unit, date: app.date, isAggregate: false)
                        }
                    }
                ) {
                    VStack(spacing: 0) {
                        if app.isAggregateUnit {
                            aggregateHeaderAndModules
                        } else {
                            let unsubmittedIcon: String = {
                                if #available(iOS 16.0, *) { return "clock.badge.exclamationmark" }
                                return "clock.fill"
                            }()
                            ZStack(alignment: .top) {
                                Button {
                                    app.pushRoot(.patrol)
                                } label: {
                                    HStack(spacing: 0) {
                                        stat("今日任务", systemName: Self.checklistSymbol, value: store.total)
                                        stat("未提交", systemName: unsubmittedIcon, value: store.unsubmitted)
                                        stat("已提交", systemName: "checkmark.circle.fill", value: store.submitted)
                                    }
                                    .padding(.horizontal, 12)
                                    .frame(minHeight: 50)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.98))
                                .padding(.top, 6)
                                .padding(.bottom, 22)
                            }
                            .frame(minHeight: isCompactH ? 76 : 90, alignment: .top)
                            .background(Color.clear)

                            VStack(spacing: 0) {
                                if let alerts = readingsSnapshot?.alerts, !alerts.isEmpty {
                                    SCADALimitAlarmBanner(alerts: alerts, onTap: { alert in
                                        if !alert.pointID.isEmpty {
                                            let unitText = PlantReadingValue.splitNumberAndUnit(PlantReadingValue.displayValue(alert.valueText)).unit
                                            app.pushRoot(.pointHistory(id: alert.pointID, name: alert.name, unit: unitText))
                                        }
                                    }, onAcknowledge: {
                                        app.show("已确认知悉，数值恢复后再次超限将重新提醒")
                                    })
                                    .elevatedCard(cornerRadius: 14, shadowOpacity: 0.06, shadowRadius: 6, shadowY: 2)
                                    .padding(.horizontal, 12)
                                    .padding(.top, -10)
                                    .padding(.bottom, 8)
                                }

                                currentTaskCard
                                    .padding(.horizontal, 12)
                                    .padding(.top, (readingsSnapshot?.alerts.isEmpty ?? true) ? -12 : 0)
                                    .padding(.bottom, 10)

                                DataAnomalyOngoingBanner(
                                    plantID: app.unit,
                                    excludingExceedancePointIDs: Set((readingsSnapshot?.alerts ?? []).map(\.pointID)),
                                    excludingExceedancePointNames: Set((readingsSnapshot?.alerts ?? []).map { DataAnomalyDetector.normalizedPointName($0.name) }),
                                    onTapRecord: { rec in
                                        if !rec.pointID.isEmpty {
                                            let start = rec.startedAt.addingTimeInterval(-2 * 3600)
                                            let end = Date()
                                            app.pushRoot(.pointHistory(id: rec.pointID, name: rec.pointName, interval: DateInterval(start: start, end: max(start.addingTimeInterval(3600), end)), unit: rec.unitText))
                                        } else {
                                            app.pushRoot(.dataAnomaly)
                                        }
                                    },
                                    onOpenReport: {
                                        app.pushRoot(.dataAnomaly)
                                    },
                                    onAcknowledge: {
                                        app.show("已确认知悉，本次不再提醒，记录仍保留在异常报告中")
                                    }
                                )

                                moduleGrid
                                    .padding(.vertical, 10)
                                    .padding(.horizontal, 6)
                                    .frame(maxWidth: .infinity)
                                    .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                                    .padding(.horizontal, 12)
                                    .padding(.bottom, 10)

                                HomePlantReadings(
                                    unit: app.unit,
                                    refreshTrigger: pullRefreshTick,
                                    isTabActive: isTabActive,
                                    showsInlineAlertBanner: false,
                                    onSnapshotChange: { snapshot in
                                        readingsSnapshot = snapshot
                                    },
                                    onOpenDataAnomaly: {
                                        app.pushRoot(.dataAnomaly)
                                    }
                                ) { row in
                                    let unitText = PlantReadingValue.splitNumberAndUnit(PlantReadingValue.displayValue(row.value)).unit
                                    app.pushRoot(.pointHistory(id: row.pointId, name: row.name, unit: unitText))
                                }
                                .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                                .padding(.horizontal, 12)
                                .padding(.bottom, 12)
                            }
                            .background(colorScheme == .dark ? Color.clear : C.bg)
                        }
                    }
                    .tint(C.barAccent)
                }
                .tint(colorScheme == .dark ? C.barAccent : .white)
                .dismissKeyboardOnDrag()
            }
        }
        .hideSystemNavBar()
        .onAppear {
            if !app.isAggregateUnit && !app.unit.isEmpty && store.loadedUnit != app.unit {
                store.restoreCached(unit: app.unit, date: app.date)
            }
        }
        .task(id: [app.unit, String(app.foregroundRefresh), String(app.patrolRevision), String(app.isAggregateUnit), String(isTabActive)]) {
            guard !app.isAggregateUnit, isTabActive else { return }
            let key = "\(app.unit)|\(app.foregroundRefresh)|\(app.patrolRevision)|\(app.date)"
            if lastLoadedHomeKey == key && store.hasLoaded && store.loadError == nil
                && store.loadedUnit == app.unit && store.loadedDate == app.date { return }
            await store.load(unit: app.unit, date: app.date, isAggregate: false)
            if !Task.isCancelled && store.hasLoaded && store.loadError == nil
                && store.loadedUnit == app.unit && store.loadedDate == app.date {
                lastLoadedHomeKey = key
            }
        }
    }

    private var aggregateHeaderAndModules: some View {
        let isDark = colorScheme == .dark
        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.caption2)
                        .accessibilityHidden(true)
                    Text("多厂区运营总览 · 点击下方厂区卡片进入单厂明细")
                        .font(.caption)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(isDark ? C.sub : .white.opacity(0.88))
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .padding(.bottom, isDark ? 8 : 22)
            }
            .frame(maxWidth: .infinity, minHeight: isDark ? 32 : 54, alignment: .topLeading)
            .background(Color.clear)

            VStack(spacing: 0) {
                moduleGrid
                    .padding(.vertical, 8)
                    .padding(.horizontal, 6)
                    .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                    .padding(.horizontal, 12)
                    .padding(.top, isDark ? 2 : -18)
                    .padding(.bottom, 8)

                DataAnomalyOngoingBanner(
                    plantID: nil,
                    onTapRecord: { _ in
                        app.pushRoot(.dataAnomaly)
                    },
                    onOpenReport: {
                        app.pushRoot(.dataAnomaly)
                    },
                    onAcknowledge: {
                        app.show("已确认知悉，本次不再提醒，记录仍保留在异常报告中")
                    }
                )

                HomeDataAnomalyFooterRow(plantID: nil) {
                    app.pushRoot(.dataAnomaly)
                }
                .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)

                HomeAggregateOverview(
                    unit: app.unit,
                    showsRunOverview: app.showsRunOverview,
                    foregroundRefresh: app.foregroundRefresh,
                    refreshTrigger: pullRefreshTick,
                    isTabActive: isTabActive,
                    selectablePlantIDs: Set(app.orgUnits.map(\.id))
                ) { plantID in
                    Haptics.selection()
                    app.unit = plantID
                }
            }
            .background(isDark ? Color.clear : C.bg)
        }
    }

    private var moduleGrid: some View {
        LazyVGrid(columns: Array(
            repeating: GridItem(.flexible(), spacing: 6),
            count: dynamicTypeSize.isAccessibilitySize ? 2 : 4
        ), spacing: 7) {
            module("巡检任务", systemName: Self.checklistSymbol, accent: C.barAccent, target: .patrol)
            module("异常上报", systemName: "exclamationmark.triangle.fill", accent: C.barAccent, target: .faultReport)
            module("调度申请", systemName: "arrow.triangle.branch", accent: C.barAccent, target: .schedule)
            module("设备查询", systemName: "gearshape.2.fill", accent: C.barAccent, target: .equipment)
            module("历史报警", systemName: "bell.badge.fill", accent: C.barAccent, target: .alarm)
            module("保养工单", systemName: "wrench.and.screwdriver.fill", accent: C.barAccent, target: .maintain)
            module("管网巡检", systemName: "map.fill", accent: C.barAccent, target: .pipeline)
            module("视频监控", systemName: "video.fill", accent: C.barAccent, target: .video)
        }
    }

    private func plantPillLabel(interactive: Bool, needsRetry: Bool = false) -> some View {
        let canSwitchPlant = app.orgUnits.count > 1 || app.plants.count > 1
        let isLoadingInitial = app.loadingPlants && app.orgUnits.isEmpty && app.plants.isEmpty
        return HeaderGlassPill(interactive: interactive, subtlePillOnLegacy: true) {
            HStack(spacing: 6) {
                if isLoadingInitial {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(0.72)
                } else {
                    Image(systemName: app.isAggregateUnit ? "building.2.fill" : "building.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.88))
                        .accessibilityHidden(true)
                }
                Text(app.unitName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if let badge = app.currentOrgUnit?.levelBadge, app.isAggregateUnit {
                    Text(badge)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .minimumScaleFactor(0.85)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.22), in: Capsule())
                }
                if canSwitchPlant {
                    Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.90))
                        .accessibilityHidden(true)
                } else if needsRetry {
                    Image(systemName: "arrow.clockwise").font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.90))
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 36)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private var plantHeader: some View {
        let canSwitchPlant = app.orgUnits.count > 1 || app.plants.count > 1
        let needsPlantRetry = app.orgUnits.isEmpty && app.plants.isEmpty && !app.loadingPlants
        return HStack(spacing: 8) {
            if canSwitchPlant {
                Menu {
                    if !app.orgUnits.isEmpty {
                        ForEach(app.orgUnits) { node in
                            Button {
                                if app.unit != node.id {
                                    Haptics.selection()
                                    app.unit = node.id
                                }
                            } label: {
                                let indent = String(repeating: "　", count: min(node.depth, 3))
                                let prefix = node.isAggregate ? "[\(node.levelBadge)] " : ""
                                let title = "\(indent)\(prefix)\(node.name)"
                                if app.unit == node.id { Label(title, systemImage: "checkmark") }
                                else { Text(title) }
                            }
                        }
                    } else {
                        ForEach(app.plants) { plant in
                            Button {
                                if app.unit != plant.id {
                                    Haptics.selection()
                                    app.unit = plant.id
                                }
                            } label: {
                                if app.unit == plant.id { Label(plant.name, systemImage: "checkmark") }
                                else { Text(plant.name) }
                            }
                        }
                    }
                } label: {
                    plantPillLabel(interactive: true)
                }
                .accessibilityLabel("切换厂区")
                .accessibilityValue(app.unitName)
            } else if needsPlantRetry {
                Button {
                    Haptics.selection()
                    Task { await app.loadPlants() }
                } label: {
                    plantPillLabel(interactive: true, needsRetry: true)
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
                .accessibilityLabel("重新读取厂区")
            } else {
                plantPillLabel(interactive: false)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("当前厂区 \(app.unitName)")
            }
            if !app.isAggregateUnit, let topAggregate = app.topAggregateUnit {
                Button {
                    Haptics.selection()
                    app.unit = topAggregate.id
                } label: {
                    HeaderGlassPill(subtlePillOnLegacy: true) {
                        HStack(spacing: 3) {
                            Image(systemName: "square.grid.2x2")
                                .font(.caption2.weight(.semibold))
                            Text("总览")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 36)
                    }
                    .frame(minHeight: 44)
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
                .accessibilityLabel("返回\(topAggregate.name)多厂区总览")
            }
            Spacer(minLength: 0)
            HeaderGlassCircleButton(
                systemName: "mappin.and.ellipse",
                accessibilityLabel: "查看厂区位置",
                fontSize: 16
            ) {
                app.pushRoot(.pipelineLocation)
            }
            .disabled(app.unit.isEmpty)
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
    }

    private var currentTaskCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                app.pushRoot(.patrol)
            } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        if store.duration.isEmpty && store.currentTask.isEmpty {
                            Text(
                                (store.loadError != nil && !store.hasLoaded)
                                    ? "今日巡检任务读取失败"
                                    : (store.hasLoaded ? "当前暂无进行中的巡检任务" : "正在同步今日巡检任务…")
                            )
                                .font(.system(size: 15, weight: .medium))
                                .foregroundColor(C.text)
                            Text("点击进入今日巡检任务列表")
                                .font(.system(size: 12.5))
                                .foregroundColor(C.sub)
                        } else {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(C.barAccent)
                                    .frame(width: 7, height: 7)
                                    .accessibilityHidden(true)
                                Text(store.currentTask.isEmpty ? "当前巡检任务" : store.currentTask)
                                    .font(.system(size: 15.5, weight: .medium))
                                    .foregroundColor(C.text)
                                    .lineLimit(1)
                            }
                            Text("当前时段  " + (store.duration.isEmpty ? "—" : store.duration))
                                .font(.system(size: 12.5).monospacedDigit())
                                .foregroundColor(C.sub)
                        }
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
            .accessibilityElement(children: .combine)
            .accessibilityHint("进入今日巡检任务列表")

            if let error = store.loadError {
                Button {
                    Task { await store.load(unit: app.unit, date: app.date) }
                } label: {
                    Label("任务读取失败，点击重试", systemImage: "arrow.clockwise")
                        .font(.footnote.weight(.medium))
                        .foregroundColor(C.barAccent)
                        .frame(minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(error)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
    }

    private func stat(_ title: String, systemName: String, value: Int) -> some View {
        let isDark = colorScheme == .dark
        return HStack(spacing: 8) {
            VStack(spacing: 4) {
                Image(systemName: systemName)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(isDark ? C.barAccent : .white)
                    .frame(width: 36, height: 36)
                    .background(
                        isDark ? C.surface : Color.white.opacity(0.18),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(isDark ? C.cardHairline : Color.white.opacity(0.24), lineWidth: 0.6)
                    )
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(isDark ? C.sub : .white.opacity(0.92))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            Text(store.hasLoaded ? String(value) : "—")
                .font(.system(size: 26, weight: .bold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .foregroundColor(isDark ? C.text : .white)
        }
        .frame(maxWidth: .infinity, minHeight: 60)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) \(store.hasLoaded ? "\(value) 项" : "加载中")")
    }

    private func module(_ title: String, systemName: String, accent: Color, target: RootDestination) -> some View {
        Button {
            if case .faultReport = target, app.isAggregateUnit {
                app.show("请先在顶部选择具体厂区后再上报异常", style: .warning)
                return
            }
            app.pushRoot(target)
        } label: {
            VStack(spacing: 6) {
                AdaptiveIconBadge(content: .symbol(systemName), accent: accent, size: 38, cornerRatio: 0.28)
                Text(title)
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundColor(C.bodyText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 58)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
    }
}

// MARK: - 高权限多厂区首页总览（对照原版 MainFragment C/B/CE 布局）

struct HomeAggregateOverview: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let unit: String
    let showsRunOverview: Bool
    let foregroundRefresh: Int
    let refreshTrigger: Int
    let isTabActive: Bool
    let selectablePlantIDs: Set<String>
    let onSelectPlant: (String) -> Void

    struct RunOverview: Codable {
        let currentFlow: String
        let yesterdayTenThousand: String
        let monthTenThousand: String
    }

    struct PlantSummary: Identifiable, Codable {
        let id: String
        let name: String
        let flow: String
        let flowValue: Double
        let yesterdayFlow: String
        let designScale: String
        let loadRate: Double
        let loadRateText: String
    }

    private struct CachePayload: Codable {
        let runOverview: RunOverview?
        let plants: [PlantSummary]
    }

    private enum SortOrder: String, CaseIterable {
        case original = "默认排序"
        case loadDesc = "负荷率优先"
        case flowDesc = "流量优先"
    }

    @State private var runOverview: RunOverview?
    @State private var runOverviewError = false
    @State private var plants: [PlantSummary] = []
    @State private var sortOrder: SortOrder = .original
    @State private var showSortPicker = false
    @State private var plantQuery = ""
    @State private var loading = false
    @State private var error: String?
    @State private var displayedUnit = ""
    @State private var lastLoadedKey = ""
    @State private var lastHandledRefreshTrigger = -1
    @State private var lastHandledForegroundRefresh = -1
    @State private var loadID = UUID()
    @State private var flowBackfillTask: Task<Void, Never>?

    private var sortedPlants: [PlantSummary] {
        let q = plantQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = q.isEmpty ? plants : plants.filter { $0.name.localizedCaseInsensitiveContains(q) }
        switch sortOrder {
        case .original: return base
        case .loadDesc: return base.sorted { $0.loadRate > $1.loadRate }
        case .flowDesc: return base.sorted { $0.flowValue > $1.flowValue }
        }
    }

    private static var checklistSymbol: String {
        if #available(iOS 16.0, *) { return "checklist" }
        return "list.bullet.rectangle"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showsRunOverview {
                runOverviewCard
                    .padding(.horizontal, 12)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Label("下属厂区运行监测", systemImage: "building.2.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(C.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                    if !plants.isEmpty {
                        Text("\(plants.count) 座")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(C.barAccent)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(C.barAccent.opacity(0.12), in: Capsule())
                    }
                    Spacer()
                    if plants.count > 1 {
                        Button {
                            Haptics.selection()
                            showSortPicker = true
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.up.arrow.down")
                                    .font(.caption2)
                                    .accessibilityHidden(true)
                                Text(sortOrder.rawValue)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(C.barAccent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(C.surface, in: Capsule())
                            .overlay(Capsule().strokeBorder(C.cardHairline, lineWidth: 0.6))
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                        .confirmationDialog("排序方式", isPresented: $showSortPicker, titleVisibility: .visible) {
                            ForEach(SortOrder.allCases, id: \.self) { option in
                                Button(sortOrder == option ? "✓ \(option.rawValue)" : option.rawValue) {
                                    Haptics.selection()
                                    sortOrder = option
                                }
                            }
                            Button("取消", role: .cancel) {}
                        }
                        .accessibilityLabel("排序方式")
                        .accessibilityValue(sortOrder.rawValue)
                    }
                }
                .padding(.horizontal, 12)

                if let error, !plants.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(C.warnOrange)
                            .accessibilityHidden(true)
                        Text("刷新失败，当前显示缓存数据")
                            .font(.caption)
                            .foregroundStyle(C.sub)
                        Spacer()
                        Button("重试") { Task { await load() } }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(C.barAccent)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                            .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 2)
                    .background(C.warnOrange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding(.horizontal, 12)
                    .accessibilityHint(error)
                }

                if plants.count > 5 {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        TextField("快速搜索下属厂区", text: $plantQuery)
                            .font(.system(size: 14))
                            .submitLabel(.done)
                        if !plantQuery.isEmpty {
                            Button {
                                plantQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 40, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清空搜索")
                        }
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, plantQuery.isEmpty ? 12 : 4)
                    .frame(minHeight: 44)
                    .adaptiveSearchField()
                    .padding(.horizontal, 12)
                }

                let waitingInitial = loading || (displayedUnit != unit && error == nil && !unit.isEmpty)
                if waitingInitial && plants.isEmpty {
                    WorkOrderSkeletonList(count: 3, horizontalPadding: 12, topPadding: 4)
                } else if let error, plants.isEmpty {
                    VStack(spacing: 8) {
                        Text(error).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Button("重试") { Task { await load() } }
                            .buttonStyle(.bordered)
                            .tint(C.barAccent)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                    .padding(.horizontal, 16)
                } else if sortedPlants.isEmpty {
                    VStack(spacing: 8) {
                        Text(plantQuery.isEmpty ? "暂无下属厂区运行数据" : "未找到匹配「\(plantQuery)」的厂区")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        if !plantQuery.isEmpty {
                            Button("清除筛选") { plantQuery = "" }
                                .font(.footnote.weight(.medium))
                                .buttonStyle(.bordered)
                                .tint(C.barAccent)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                } else {
                    LazyVStack(spacing: 10) {
                        ForEach(sortedPlants) { item in
                            plantCard(item)
                        }
                    }
                    .padding(.horizontal, 12)
                }
            }
            .padding(.bottom, 16)
        }
        .padding(.top, 6)
        .background(C.bg)
        .onAppear {
            if displayedUnit != unit, !unit.isEmpty, restoreCached() {
                displayedUnit = unit
            }
        }
        .onDisappear {
            flowBackfillTask?.cancel()
            flowBackfillTask = nil
        }
        .task(id: [unit, String(showsRunOverview), String(foregroundRefresh), String(refreshTrigger), String(isTabActive)]) {
            guard isTabActive else { return }
            let key = "\(unit)|\(showsRunOverview)|\(foregroundRefresh)|\(refreshTrigger)"
            if displayedUnit == unit && lastLoadedKey == key && error == nil { return }
            let isExplicitRefresh = (lastHandledRefreshTrigger >= 0 && refreshTrigger != lastHandledRefreshTrigger)
                || (lastHandledForegroundRefresh >= 0 && foregroundRefresh != lastHandledForegroundRefresh)
            lastHandledRefreshTrigger = refreshTrigger
            lastHandledForegroundRefresh = foregroundRefresh
            await load(forceRefresh: isExplicitRefresh)
            if !Task.isCancelled && error == nil && displayedUnit == unit {
                lastLoadedKey = key
            }
        }
    }

    private var runOverviewCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("运行总览", systemImage: "waveform.path.ecg")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(C.text)
                Spacer()
                if runOverviewError {
                    Button(runOverview == nil ? "汇总重试" : "缓存数据 · 重试") { Task { await load(forceRefresh: true) } }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(C.barAccent)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        .buttonStyle(.plain)
                } else {
                    Text("实时汇总")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(C.sub)
                }
            }

            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: dynamicTypeSize >= .xxLarge ? 1 : 3),
                spacing: 10
            ) {
                kpiTile(
                    icon: "drop.fill",
                    value: runOverview?.currentFlow ?? "—",
                    title: "实时流量",
                    unit: "m³/h",
                    accent: C.barAccent
                )
                kpiTile(
                    icon: "chart.bar.fill",
                    value: runOverview?.yesterdayTenThousand ?? "—",
                    title: "昨日处理",
                    unit: "万吨",
                    accent: C.infoTeal
                )
                kpiTile(
                    icon: "calendar",
                    value: runOverview?.monthTenThousand ?? "—",
                    title: "本月累计",
                    unit: "万吨",
                    accent: PlantReadingIcon.PaletteToken.slate.color
                )
            }
        }
        .padding(14)
        .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 6)
    }

    private func kpiTile(icon: String, value: String, title: String, unit: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accent)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(C.sub)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            Text(value)
                .font(.system(size: 21, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(unit)
                .font(.caption2.weight(.medium))
                .foregroundStyle(accent)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
        .padding(.horizontal, 9)
        .background(
            LinearGradient(
                colors: [accent.opacity(0.11), accent.opacity(0.04)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(C.cardHairline, lineWidth: 0.5)
        )
    }

    private func plantCard(_ item: PlantSummary) -> some View {
        let canOpen = !item.id.isEmpty && selectablePlantIDs.contains(item.id)
        let isOverload = item.loadRate > 100
        let isHighLoad = item.loadRate >= 90 && !isOverload
        let isStopped = item.flowValue <= 0 && item.loadRate <= 0
        let rateColor: Color = isOverload ? C.dangerRed : (isHighLoad ? C.warnOrange : (isStopped ? C.sub : C.barAccent))
        let rateGradient = LinearGradient(
            colors: [rateColor.opacity(0.75), rateColor],
            startPoint: .leading, endPoint: .trailing
        )
        let statusLabel = isOverload ? "超负荷" : (isHighLoad ? "高负荷" : (isStopped ? "暂无流量" : "正常"))
        let safeLoadPct: Int = {
            guard item.loadRate.isFinite else { return 0 }
            return Int(min(9999, max(0, item.loadRate.rounded())))
        }()
        let frac = CGFloat(min(max(item.loadRate.isFinite ? item.loadRate : 0, 0), 100) / 100.0)

        let statusPillView: some View = Group {
            if item.loadRateText != "—" {
                HStack(spacing: 3) {
                    Image(systemName: isOverload ? "exclamationmark.triangle.fill" : (isHighLoad ? "exclamationmark.circle.fill" : (isStopped ? "pause.circle.fill" : "checkmark.circle.fill")))
                        .font(.system(size: 9.5, weight: .semibold))
                        .accessibilityHidden(true)
                    Text(statusLabel)
                        .font(.caption2.weight(.semibold))
                }
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(rateColor)
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(rateColor.opacity(colorScheme == .dark ? 0.16 : 0.09), in: Capsule())
            }
        }
        let flowPillView: some View = HStack(spacing: 3) {
            Image(systemName: "drop.fill")
                .font(.system(size: 9.5))
                .accessibilityHidden(true)
            Text(item.flow == "—" ? "—" : "\(item.flow) m³/h")
                .font(.system(size: 12.5, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
        .foregroundStyle(item.flowValue > 0 ? C.barAccent : C.sub)
        .padding(.horizontal, 7.5)
        .padding(.vertical, 3.5)
        .background((item.flowValue > 0 ? C.barAccent : C.sub).opacity(colorScheme == .dark ? 0.16 : 0.10), in: Capsule())

        let designScaleDisplay = Self.formattedDesignScale(item.designScale)

        let content = VStack(alignment: .leading, spacing: 9) {
            if dynamicTypeSize >= .xxLarge {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center, spacing: 6) {
                        Circle()
                            .fill(rateColor)
                            .frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                        Text(item.name)
                            .font(.headline)
                            .foregroundStyle(C.text)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 4)
                        if canOpen {
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                    }
                    HStack(spacing: 6) {
                        statusPillView
                        flowPillView
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 5) {
                    Circle()
                        .fill(rateColor)
                        .frame(width: 8, height: 8)
                        .accessibilityHidden(true)

                    Text(item.name)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(C.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)

                    statusPillView

                    Spacer(minLength: 4)

                    flowPillView

                    if canOpen {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                }
            }

            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(C.trackBg)
                    if frac > 0 {
                        Capsule()
                            .fill(rateGradient)
                            .frame(width: max(6, g.size.width * frac))
                    }
                }
            }
            .frame(height: 5)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("运行负荷")
            .accessibilityValue(item.loadRateText == "—" ? "暂无数据" : "\(safeLoadPct)%")

            Group {
                if dynamicTypeSize >= .xxLarge {
                    VStack(alignment: .leading, spacing: 6) {
                        metricCell("昨日水量", value: item.yesterdayFlow == "—" ? "—" : "\(item.yesterdayFlow) m³")
                        Divider()
                        metricCell("设计规模", value: designScaleDisplay)
                        Divider()
                        metricCell("运行负荷", value: item.loadRateText == "—" ? "—" : "\(item.loadRateText)%", valueColor: item.loadRateText == "—" ? .primary : rateColor)
                    }
                } else {
                    HStack(spacing: 0) {
                        metricCell("昨日水量", value: item.yesterdayFlow == "—" ? "—" : "\(item.yesterdayFlow) m³")
                        Divider().frame(height: 22).padding(.horizontal, 8)
                        metricCell("设计规模", value: designScaleDisplay)
                        Divider().frame(height: 22).padding(.horizontal, 8)
                        metricCell(
                            "运行负荷",
                            value: item.loadRateText == "—" ? "—" : "\(item.loadRateText)%",
                            valueColor: item.loadRateText == "—" ? .primary : rateColor,
                            alignment: .trailing,
                            compactWidth: true
                        )
                    }
                }
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 10)
            .background(C.cardBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .padding(.leading, 16)
        .padding(.trailing, 13)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) {
            Capsule()
                .fill(rateColor.opacity(0.9))
                .frame(width: 3.5)
                .padding(.vertical, 10)
                .padding(.leading, 5)
                .accessibilityHidden(true)
        }
        .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isOverload ? C.dangerRed.opacity(0.28) : Color.clear, lineWidth: 1)
        )

        return Group {
            if canOpen {
                Button { onSelectPlant(item.id) } label: {
                    content.contentShape(Rectangle())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                .accessibilityHint("进入该厂区运行明细")
            } else {
                content
            }
        }
    }

    private func metricCell(
        _ title: String,
        value: String,
        valueColor: Color = .primary,
        alignment: HorizontalAlignment = .leading,
        compactWidth: Bool = false
    ) -> some View {
        VStack(alignment: alignment, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(C.sub)
                .lineLimit(1)
            Text(value)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: compactWidth ? nil : .infinity, alignment: alignment == .trailing ? .trailing : .leading)
        .fixedSize(horizontal: compactWidth, vertical: false)
    }

    private static func formattedDesignScale(_ raw: String) -> String {
        let cleaned = PlantReadingValue.clean(raw)
        guard !cleaned.isEmpty else { return "—" }
        let parts = PlantReadingValue.splitNumberAndUnit(PlantReadingValue.displayValue(cleaned))
        let u = parts.unit.lowercased()
        if u.isEmpty || u == "m³/d" || u == "m³/day" || u == "t/d" || u == "吨/日" || u == "m³/日" {
            return "\(parts.number) m³/日"
        }
        return "\(parts.number) \(parts.unit)"
    }

    private static func diskKey(unit: String) -> String {
        "home_agg_v1|\(unit)"
    }

    @discardableResult
    private func restoreCached() -> Bool {
        guard !unit.isEmpty,
              let hit = DiskSWRCache.shared.peekMemory(
                CachePayload.self,
                namespace: DiskSWRCache.currentNamespace(),
                key: Self.diskKey(unit: unit),
                freshTTL: 120,
                maxStaleTTL: 7 * 86400
              ) else { return false }
        plants = hit.value.plants
        runOverview = hit.value.runOverview
        return !hit.value.plants.isEmpty
    }

    private func load(forceRefresh: Bool = false) async {
        let requestedUnit = unit
        guard !requestedUnit.isEmpty else { return }
        let reqID = UUID()
        loadID = reqID
        flowBackfillTask?.cancel()
        flowBackfillTask = nil
        let ns = DiskSWRCache.currentNamespace()
        let dKey = Self.diskKey(unit: requestedUnit)
        var cacheIsFresh = false
        if displayedUnit != requestedUnit {
            plantQuery = ""
            if let memHit = DiskSWRCache.shared.peekMemory(
                CachePayload.self,
                namespace: ns,
                key: dKey,
                freshTTL: 60,
                maxStaleTTL: 7 * 86400
            ) {
                plants = memHit.value.plants
                runOverview = memHit.value.runOverview
                cacheIsFresh = memHit.isFresh && !memHit.value.plants.isEmpty && (!showsRunOverview || memHit.value.runOverview != nil)
            } else {
                plants = []
                runOverview = nil
                if let hit = await DiskSWRCache.shared.load(CachePayload.self, namespace: ns, key: dKey, freshTTL: 60, maxStaleTTL: 7 * 86400) {
                    guard !Task.isCancelled, loadID == reqID, unit == requestedUnit else { return }
                    plants = hit.value.plants
                    runOverview = hit.value.runOverview
                    cacheIsFresh = hit.isFresh && !hit.value.plants.isEmpty && (!showsRunOverview || hit.value.runOverview != nil)
                }
                guard !Task.isCancelled, loadID == reqID, unit == requestedUnit else { return }
            }
            displayedUnit = requestedUnit
        } else if !forceRefresh,
                  let memHit = DiskSWRCache.shared.peekMemory(
                    CachePayload.self,
                    namespace: ns,
                    key: dKey,
                    freshTTL: 60,
                    maxStaleTTL: 7 * 86400
                  ),
                  memHit.isFresh,
                  !memHit.value.plants.isEmpty,
                  (!showsRunOverview || memHit.value.runOverview != nil) {
            cacheIsFresh = true
        }
        if !forceRefresh && cacheIsFresh {
            loading = false
            error = nil
            runOverviewError = false
            return
        }
        loading = plants.isEmpty
        error = nil
        runOverviewError = false
        defer { if loadID == reqID { loading = false } }

        // 并发独立拉取厂区列表与运行总览：厂区列表先到即立刻渲染并落盘缓存，绝不被慢接口 runInfo4Visual.do 卡住缓存！
        let runTask: Task<RunOverview?, Never>? = showsRunOverview
            ? Task { await fetchRunOverview(for: requestedUnit) }
            : nil
        defer { runTask?.cancel() }

        do {
            let list = try await fetchMonitorList(for: requestedUnit)
            try Task.checkCancellation()
            guard loadID == reqID, displayedUnit == requestedUnit else { return }
            plants = list
            loading = false
            if !Net.shared.userid.isEmpty && !list.isEmpty {
                DiskSWRCache.shared.save(CachePayload(runOverview: runOverview, plants: list), namespace: ns, key: dKey)
            }
            scheduleLiveFlowBackfillIfNeeded(
                list: list,
                reqID: reqID,
                requestedUnit: requestedUnit,
                namespace: ns,
                diskKey: dKey,
                forceRefresh: forceRefresh
            )
            if let runTask {
                if let overview = await runTask.value {
                    guard !Task.isCancelled, loadID == reqID, displayedUnit == requestedUnit else { return }
                    runOverview = overview
                    runOverviewError = false
                    if !Net.shared.userid.isEmpty {
                        DiskSWRCache.shared.save(CachePayload(runOverview: overview, plants: plants), namespace: ns, key: dKey)
                    }
                } else if !Task.isCancelled && loadID == reqID && displayedUnit == requestedUnit {
                    runOverviewError = true
                }
            }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && loadID == reqID && displayedUnit == requestedUnit {
                self.error = error.localizedDescription
            }
            // 即使厂区列表偶发失败，如果运行总览成功仍独立渲染
            if let runTask, let overview = await runTask.value,
               !Task.isCancelled, loadID == reqID, displayedUnit == requestedUnit {
                runOverview = overview
                runOverviewError = false
            }
        }
    }

    /// 从单厂实时水量读数中精准提取「瞬时流量（m³/h）」：
    /// 仅匹配真实瞬时流量测点（优先出水瞬时，次选进水瞬时），严格排除累计水量/回流/排泥；若现场确实为 0 则返回 nil。
    nonisolated static func extractLiveInstantFlow(from readings: [HomePlantReadings.Reading]) -> Double? {
        var bestOutflow: Double?
        var bestInflow: Double?
        var bestOther: Double?
        let excludedTokens = ["累计", "累积", "昨日", "昨天", "今日", "今天", "当日", "本月", "当月", "月量", "总量", "排泥", "回流", "加药", "药剂", "液位", "压力"]
        for r in readings where !r.digital {
            let norm = r.name.replacingOccurrences(of: " ", with: "")
            guard !norm.isEmpty else { continue }
            if excludedTokens.contains(where: { norm.contains($0) }) { continue }
            let valLower = r.value.lowercased()
            let hasInstantName = norm.contains("瞬时")
            let hasFlowRateUnit = valLower.contains("/h") || valLower.contains("/s") || valLower.contains("/min") || valLower.contains("每小时")
            let hasPlainVolumeUnit = (valLower.contains("m³") || valLower.contains("m3") || valLower.contains("吨")) && !hasFlowRateUnit
            if hasPlainVolumeUnit && !hasInstantName { continue }
            guard hasInstantName || (norm.contains("流量") && hasFlowRateUnit) else { continue }
            guard let rawNum = SCADALimitStore.parseNumericValue(r.value), rawNum.isFinite, rawNum > 0 else { continue }
            let m3PerHour: Double = {
                if valLower.contains("l/s") || valLower.contains("升/秒") { return rawNum * 3.6 }
                if valLower.contains("/s") { return rawNum * 3600.0 }
                if valLower.contains("/min") { return rawNum * 60.0 }
                return rawNum
            }()
            guard m3PerHour.isFinite, m3PerHour > 0 else { continue }
            if norm.contains("出水") || norm.contains("总排") || norm.contains("排放") {
                if bestOutflow == nil || m3PerHour > (bestOutflow ?? 0) { bestOutflow = m3PerHour }
            } else if norm.contains("进水") || norm.contains("入水") {
                if bestInflow == nil || m3PerHour > (bestInflow ?? 0) { bestInflow = m3PerHour }
            } else if bestOther == nil || m3PerHour > (bestOther ?? 0) {
                bestOther = m3PerHour
            }
        }
        return bestOutflow ?? bestInflow ?? bestOther
    }

    /// 后台低优兜底补查：仅针对「总览接口返回 0 m³/h 但昨日有水量」的少数下属厂区，
    /// 复用 60s 单厂缓存从真实 SCADA 实时读数补全瞬时流量，绝不阻塞主通道、绝不编造数据。
    private func scheduleLiveFlowBackfillIfNeeded(
        list: [PlantSummary],
        reqID: UUID,
        requestedUnit: String,
        namespace: String,
        diskKey: String,
        forceRefresh: Bool
    ) {
        let candidates = list.filter { item in
            !item.id.isEmpty
                && selectablePlantIDs.contains(item.id)
                && item.flowValue <= 0
                && (Self.finiteDouble(item.yesterdayFlow) ?? 0) > 0
        }
        guard !candidates.isEmpty else { return }
        let maxAge: TimeInterval = forceRefresh ? 0 : 60
        flowBackfillTask = Task { @MainActor in
            var updatedAny = false
            await withTaskGroup(of: (String, Double?).self) { group in
                let maxConcurrent = 4
                var nextIdx = 0
                func enqueue() {
                    guard nextIdx < candidates.count else { return }
                    let plantID = candidates[nextIdx].id
                    nextIdx += 1
                    group.addTask {
                        guard !Task.isCancelled else { return (plantID, nil) }
                        guard let map = try? await HomePlantReadings.fetchOrCached(unit: plantID, maxAge: maxAge, background: true) else {
                            return (plantID, nil)
                        }
                        let liveFlow = Self.extractLiveInstantFlow(from: map[.flow] ?? [])
                        return (plantID, liveFlow)
                    }
                }
                for _ in 0..<min(maxConcurrent, candidates.count) { enqueue() }
                for await (plantID, liveFlow) in group {
                    guard !Task.isCancelled, loadID == reqID, displayedUnit == requestedUnit else {
                        group.cancelAll()
                        return
                    }
                    if let liveFlow, liveFlow > 0,
                       let idx = plants.firstIndex(where: { $0.id == plantID }),
                       plants[idx].flowValue <= 0 {
                        let old = plants[idx]
                        plants[idx] = PlantSummary(
                            id: old.id,
                            name: old.name,
                            flow: Self.roundedIntText(liveFlow),
                            flowValue: liveFlow,
                            yesterdayFlow: old.yesterdayFlow,
                            designScale: old.designScale,
                            loadRate: old.loadRate,
                            loadRateText: old.loadRateText
                        )
                        updatedAny = true
                    }
                    enqueue()
                }
            }
            if updatedAny, !Task.isCancelled, loadID == reqID, displayedUnit == requestedUnit, !Net.shared.userid.isEmpty {
                DiskSWRCache.shared.save(CachePayload(runOverview: runOverview, plants: plants), namespace: namespace, key: diskKey)
            }
        }
    }

    private static func finiteDouble(_ raw: String) -> Double? {
        guard let v = SCADALimitStore.parseNumericValue(raw), v.isFinite else { return nil }
        return v
    }

    private static func roundedIntText(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        let rounded = value.rounded()
        guard rounded >= Double(Int.min / 2), rounded <= Double(Int.max / 2) else { return "—" }
        return String(Int(rounded))
    }

    private func fetchMonitorList(for targetUnit: String) async throws -> [PlantSummary] {
        let raw = try await Net.shared.getQuery(
            "SIPAIIS_DataCenter/zone/monitorInfo4Visual.do",
            ["unitId": targetUnit]
        )
        let root = Net.dict(raw)
        let rows = Net.objectRows(root["result"] ?? root["data"] ?? raw) ?? []
        var seen = Set<String>()
        return rows.enumerated().compactMap { index, row in
            let name = Net.str(row, "name")
            guard !name.isEmpty else { return nil }
            let id = Net.str(row, "id")
            let resolvedID = id.isEmpty ? "\(index)-\(name)" : id
            guard seen.insert(resolvedID).inserted else { return nil }
            let flowNum = Self.finiteDouble(Net.str(row, "flow"))
            let yestNum = Self.finiteDouble(Net.str(row, "yesterdayFlow"))
            let parsedRate = Self.finiteDouble(Net.str(row, "rate"))
            let rateNum = parsedRate ?? 0
            let dsnum = PlantReadingValue.clean(Net.str(row, "dsnum"))
            return PlantSummary(
                id: resolvedID,
                name: name,
                flow: Self.roundedIntText(flowNum),
                flowValue: flowNum ?? 0,
                yesterdayFlow: Self.roundedIntText(yestNum),
                designScale: dsnum.isEmpty ? "—" : PlantReadingValue.displayValue(dsnum),
                loadRate: rateNum,
                loadRateText: Self.roundedIntText(parsedRate)
            )
        }
    }

    private func fetchRunOverview(for targetUnit: String) async -> RunOverview? {
        let now = Date()
        let formatter = Self.dayFormatter
        let cal = DateRangeBar.calendar
        let todayStr = formatter.string(from: now)
        let monthStart = String(todayStr.prefix(8)) + "01"
        let endStr: String = {
            if let range = cal.range(of: .day, in: .month, for: now) {
                return String(todayStr.prefix(8)) + String(format: "%02d", range.count)
            }
            return todayStr
        }()
        do {
            let raw = try await Net.shared.getQuery(
                "SIPAIIS_DataCenter/zone/runInfo4Visual.do",
                ["unitId": targetUnit, "stdt": monthStart, "eddt": endStr]
            )
            let root = Net.dict(raw)
            let payload = root["result"] ?? root["data"] ?? raw
            let result = (payload as? [String: Any]) ?? Net.objectRows(payload)?.first ?? [:]
            guard !result.isEmpty else { return nil }
            let inst = Self.roundedIntText(Self.finiteDouble(Net.str(result, "instantaneousFlow")))
            let yest = Self.finiteDouble(Net.str(result, "yesterdayFlow")).map { String(format: "%.2f", $0 / 10000.0) } ?? "—"
            let mon = Self.finiteDouble(Net.str(result, "monFlow")).map { String(format: "%.2f", $0 / 10000.0) } ?? "—"
            return RunOverview(currentFlow: inst, yesterdayTenThousand: yest, monthTenThousand: mon)
        } catch {
            return nil
        }
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
}
