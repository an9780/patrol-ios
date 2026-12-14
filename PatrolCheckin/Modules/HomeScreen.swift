import SwiftUI

// MARK: - 主页

@MainActor
final class HomeStore: ObservableObject {
    @Published var loadError: String?
    @Published var total = 0
    @Published var unsubmitted = 0
    @Published var submitted = 0
    @Published var currentTask = ""
    @Published var duration = ""
    @Published private(set) var hasLoaded = false
    private var loadedUnit = ""
    private var loadedDate = ""
    private var loadID = UUID()

    private static let clockFormatter: DateFormatter = {
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = TimeZone(identifier: "Asia/Shanghai")
        clock.dateFormat = "yyyy-MM-dd HH:mm"
        return clock
    }()

    private struct Snapshot: Codable {
        let total: Int
        let unsubmitted: Int
        let submitted: Int
        let currentTask: String
        let duration: String
    }

    private static func cacheKey(unit: String, date: String) -> String {
        "com.patrol.checkin.homeSummary.\(Net.server).\(Net.shared.userid).\(unit).\(date)"
    }

    @discardableResult
    func restoreCached(unit: String, date: String) -> Bool {
        guard !unit.isEmpty, !date.isEmpty,
              let data = UserDefaults.standard.data(forKey: Self.cacheKey(unit: unit, date: date)),
              let snap = try? JSONDecoder().decode(Snapshot.self, from: data) else { return false }
        total = snap.total
        unsubmitted = snap.unsubmitted
        submitted = snap.submitted
        currentTask = snap.currentTask
        duration = snap.duration
        return true
    }

    func load(unit: String, date: String, isAggregate: Bool = false) async {
        guard !unit.isEmpty else { return }
        let reqID = UUID()
        loadID = reqID
        if loadedUnit != unit || loadedDate != date {
            if restoreCached(unit: unit, date: date) {
                hasLoaded = true
            } else {
                total = 0
                unsubmitted = 0
                submitted = 0
                currentTask = ""
                duration = ""
                hasLoaded = false
            }
            loadError = nil
            loadedUnit = unit
            loadedDate = date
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
                throw APIError.message("服务未返回今日任务")
            }
            total = arr.count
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
            let now = Self.clockFormatter.string(from: Date())
            if let cur = arr.first(where: {
                let start = Net.str($0, "startTime").replacingOccurrences(of: "T", with: " ")
                let end = Net.str($0, "endTime").replacingOccurrences(of: "T", with: " ")
                return start.count >= 16 && end.count >= 16
                    && String(start.prefix(16)) <= now && now < String(end.prefix(16))
            }) {
                currentTask = Net.str(cur, "name")
                let s = Net.str(cur, "startTime")
                let e = Net.str(cur, "endTime")
                if s.count >= 16 && e.count >= 16 {
                    duration = String(s.dropFirst(11).prefix(5)) + " — " + String(e.dropFirst(11).prefix(5))
                }
            }
            let snap = Snapshot(total: total, unsubmitted: unsubmitted, submitted: submitted,
                                currentTask: currentTask, duration: duration)
            let key = Self.cacheKey(unit: unit, date: date)
            DispatchQueue.global(qos: .utility).async {
                if let encoded = try? JSONEncoder().encode(snap) {
                    UserDefaults.standard.set(encoded, forKey: key)
                }
            }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && loadID == reqID {
                loadError = error.localizedDescription
            }
        }
    }
}

struct HomeScreen: View {
    @EnvironmentObject var app: AppState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @StateObject private var store = HomeStore()
    @State private var pullRefreshTick = 0
    @State private var lastLoadedHomeKey = ""

    var body: some View {
        ZStack(alignment: .top) {
            if colorScheme == .dark {
                C.bg.ignoresSafeArea()
                VStack(spacing: 0) {
                    C.headerTop.frame(height: 88)
                    LinearGradient(colors: [C.headerTop, C.bg], startPoint: .top, endPoint: .bottom)
                        .frame(height: 46)
                }
                .ignoresSafeArea(edges: .top)
                .allowsHitTesting(false)
            } else {
                C.bg.ignoresSafeArea(edges: .bottom)
            }

            PullRefreshScrollView(
                softEdges: colorScheme == .dark ? .vertical : .bottom,
                refresh: {
                    pullRefreshTick += 1
                    if !app.isAggregateUnit {
                        await store.load(unit: app.unit, date: app.date, isAggregate: false)
                    } else {
                        try? await Task.sleep(nanoseconds: 350_000_000)
                    }
                }
            ) {
                VStack(spacing: 0) {
                    if app.isAggregateUnit {
                        aggregateHeaderAndModules
                        HomeAggregateOverview(
                            unit: app.unit,
                            showsRunOverview: app.showsRunOverview,
                            foregroundRefresh: app.foregroundRefresh,
                            refreshTrigger: pullRefreshTick,
                            selectablePlantIDs: Set(app.orgUnits.map(\.id))
                        ) { plantID in
                            Haptics.selection()
                            app.unit = plantID
                        }
                    } else {
                        let unsubmittedIcon: String = {
                            if #available(iOS 16.0, *) { return "clock.badge.exclamationmark" }
                            return "clock.fill"
                        }()
                        ZStack(alignment: .top) {
                            VStack(spacing: 0) {
                                plantHeader
                                    .padding(.top, 4)

                                Button {
                                    app.pushRoot(.patrol)
                                } label: {
                                    HStack(spacing: 0) {
                                        stat("今日任务", systemName: "checklist", value: store.total)
                                        stat("未提交", systemName: unsubmittedIcon, value: store.unsubmitted)
                                        stat("已提交", systemName: "checkmark.circle.fill", value: store.submitted)
                                    }
                                    .padding(.horizontal, 12)
                                    .frame(minHeight: 50)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.98))
                                .padding(.top, 2)
                                .padding(.bottom, 18)
                            }
                        }
                        .frame(minHeight: 118, alignment: .top)
                        .background { HeaderArtwork(asset: "moudle_main_title_bg", bottomCornerRadius: 14) }

                        currentTaskCard
                            .padding(.horizontal, 12)
                            .padding(.top, -12)
                            .padding(.bottom, 10)

                        moduleGrid
                            .padding(.vertical, 10)
                            .padding(.horizontal, 6)
                            .frame(maxWidth: .infinity)
                            .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 10)

                        HomePlantReadings(unit: app.unit, refreshTrigger: pullRefreshTick) { row in
                            app.pushRoot(.pointHistory(id: row.pointId, name: row.name))
                        }
                        .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 12)
                    }
                }
            }
            .dismissKeyboardOnDrag()
        }
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .task(id: [app.unit, String(app.foregroundRefresh), String(app.patrolRevision), String(app.isAggregateUnit)]) {
            guard !app.isAggregateUnit else { return }
            let key = "\(app.unit)|\(app.foregroundRefresh)|\(app.patrolRevision)|\(app.date)"
            if lastLoadedHomeKey == key && store.hasLoaded && store.loadError == nil { return }
            await store.load(unit: app.unit, date: app.date, isAggregate: false)
            if !Task.isCancelled && store.hasLoaded && store.loadError == nil {
                lastLoadedHomeKey = key
            }
        }
    }

    private var aggregateHeaderAndModules: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                plantHeader
                    .padding(.top, 8)
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.caption2)
                        .accessibilityHidden(true)
                    Text("多厂区运营总览 · 点击下方厂区卡片进入单厂明细")
                        .font(.caption)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }
                .foregroundStyle(.white.opacity(0.86))
                .padding(.horizontal, 12)
                .padding(.bottom, 22)
            }
            .frame(minHeight: 106, alignment: .top)
            .background { HeaderArtwork(asset: "moudle_main_title_bg", bottomCornerRadius: 18) }

            moduleGrid
                .padding(.vertical, 8)
                .padding(.horizontal, 6)
                .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                .padding(.horizontal, 12)
                .padding(.top, -18)
                .padding(.bottom, 8)
        }
        .background(colorScheme == .dark ? Color.clear : C.bg)
    }

    private var moduleGrid: some View {
        LazyVGrid(columns: Array(
            repeating: GridItem(.flexible(), spacing: 6),
            count: dynamicTypeSize.isAccessibilitySize ? 2 : 4
        ), spacing: 7) {
            module("巡检任务", systemName: "checklist", accent: C.bar, target: .patrol)
            module("异常上报", systemName: "exclamationmark.triangle.fill", accent: PlantReadingIcon.PaletteToken.coral.color, target: .faultReport)
            module("调度申请", systemName: "arrow.triangle.branch", accent: PlantReadingIcon.PaletteToken.indigo.color, target: .schedule)
            module("设备查询", systemName: "gearshape.2.fill", accent: PlantReadingIcon.PaletteToken.teal.color, target: .equipment)
            module("历史报警", systemName: "bell.badge.fill", accent: C.dangerRed, target: .alarm)
            module("保养工单", systemName: "wrench.and.screwdriver.fill", accent: C.okGreen, target: .maintain)
            module("管网巡检", systemName: "map.fill", accent: PlantReadingIcon.PaletteToken.sky.color, target: .pipeline)
            module("视频监控", systemName: "video.fill", accent: PlantReadingIcon.PaletteToken.violet.color, target: .video)
        }
    }

    private var plantHeader: some View {
        AdaptiveGlassContainer(spacing: 8) {
            HStack(spacing: 8) {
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
                    if app.orgUnits.isEmpty && app.plants.isEmpty {
                        Text(app.loadingPlants ? "正在读取厂区" : app.plantError ?? "暂无可选厂区")
                        if !app.loadingPlants { Button("重新读取") { Task { await app.loadPlants() } } }
                    }
                } label: {
                    HeaderGlassPill(subtlePillOnLegacy: true) {
                        HStack(spacing: 6) {
                            Image(systemName: app.isAggregateUnit ? "building.2.fill" : "building.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.88))
                                .accessibilityHidden(true)
                            Text(app.unitName)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .minimumScaleFactor(0.84)
                            if let badge = app.currentOrgUnit?.levelBadge, app.isAggregateUnit {
                                Text(badge)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.white.opacity(0.22), in: Capsule())
                            }
                            if app.orgUnits.count > 1 || app.plants.count > 1 {
                                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.90))
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    }
                    .frame(minHeight: 44)
                }
                .accessibilityLabel("切换厂区")
                .accessibilityValue(app.unitName)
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
                            .padding(.horizontal, 9)
                            .padding(.vertical, 8)
                        }
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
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
        }
        .padding(.horizontal, 10)
    }

    private var currentTaskCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                app.pushRoot(.patrol)
            } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        if store.duration.isEmpty && store.currentTask.isEmpty {
                            Text(store.hasLoaded || store.loadError != nil ? "当前暂无进行中的巡检任务" : "正在同步今日巡检任务…")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundColor(C.text)
                            Text("点击进入今日巡检任务列表")
                                .font(.system(size: 12.5))
                                .foregroundColor(C.sub)
                        } else {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(C.bar)
                                    .frame(width: 7, height: 7)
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
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))

            if let error = store.loadError {
                Button {
                    Task { await store.load(unit: app.unit, date: app.date) }
                } label: {
                    Label("任务读取失败，点击重试", systemImage: "arrow.clockwise")
                        .font(.footnote.weight(.medium))
                        .foregroundColor(C.bar)
                        .frame(minHeight: 36, alignment: .leading)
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
        HStack(spacing: 6) {
            VStack(spacing: 3) {
                Image(systemName: systemName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .frame(width: 26, height: 26)
                    .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 11.5, weight: .medium)).foregroundColor(.white.opacity(0.88))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            .frame(maxWidth: .infinity)
            Text(store.hasLoaded ? String(value) : "—")
                .font(.system(size: 24, weight: .bold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .foregroundColor(.white)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: 48)
        .frame(maxWidth: .infinity)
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

private struct HomeAggregateOverview: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let unit: String
    let showsRunOverview: Bool
    let foregroundRefresh: Int
    let refreshTrigger: Int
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
    @State private var plants: [PlantSummary] = []
    @State private var sortOrder: SortOrder = .original
    @State private var plantQuery = ""
    @State private var loading = false
    @State private var error: String?
    @State private var displayedUnit = ""
    @State private var lastLoadedKey = ""
    @State private var loadID = UUID()

    private var sortedPlants: [PlantSummary] {
        let q = plantQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = q.isEmpty ? plants : plants.filter { $0.name.localizedCaseInsensitiveContains(q) }
        switch sortOrder {
        case .original: return base
        case .loadDesc: return base.sorted { $0.loadRate > $1.loadRate }
        case .flowDesc: return base.sorted { $0.flowValue > $1.flowValue }
        }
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
                    if !plants.isEmpty {
                        Text("\(plants.count) 座")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(C.bar)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(C.bar.opacity(0.10), in: Capsule())
                    }
                    Spacer()
                    if plants.count > 1 {
                        Menu {
                            ForEach(SortOrder.allCases, id: \.self) { option in
                                Button {
                                    Haptics.selection()
                                    sortOrder = option
                                } label: {
                                    if sortOrder == option {
                                        Label(option.rawValue, systemImage: "checkmark")
                                    } else {
                                        Text(option.rawValue)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.up.arrow.down")
                                    .font(.caption2)
                                Text(sortOrder.rawValue)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(C.bar)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(C.surface, in: Capsule())
                            .overlay(Capsule().strokeBorder(C.cardHairline, lineWidth: 0.6))
                            .frame(minHeight: 34)
                            .contentShape(Rectangle())
                        }
                    }
                }
                .padding(.horizontal, 12)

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
                                    .frame(width: 34, height: 34)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清空搜索")
                        }
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, plantQuery.isEmpty ? 12 : 4)
                    .frame(minHeight: 38)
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
        .task(id: [unit, String(showsRunOverview), String(foregroundRefresh), String(refreshTrigger)]) {
            let key = "\(unit)|\(showsRunOverview)|\(foregroundRefresh)|\(refreshTrigger)"
            if displayedUnit == unit && lastLoadedKey == key && error == nil { return }
            await load()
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
                Text("实时汇总")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(C.sub)
            }

            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: dynamicTypeSize.isAccessibilitySize ? 1 : 3),
                spacing: 10
            ) {
                kpiTile(
                    icon: "drop.fill",
                    value: runOverview?.currentFlow ?? "—",
                    title: "实时流量",
                    unit: "m³/h",
                    accent: C.bar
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
                    accent: PlantReadingIcon.PaletteToken.violet.color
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
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(value)
                .font(.system(size: 21, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(unit)
                .font(.caption2)
                .foregroundStyle(accent.opacity(0.9))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
        .padding(.horizontal, 9)
        .background(
            LinearGradient(
                colors: [accent.opacity(0.11), accent.opacity(0.04)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 12)
        )
    }

    private func plantCard(_ item: PlantSummary) -> some View {
        let canOpen = !item.id.isEmpty && selectablePlantIDs.contains(item.id)
        let isOverload = item.loadRate > 100
        let isHighLoad = item.loadRate >= 90 && !isOverload
        let rateColor: Color = isOverload ? C.dangerRed : (isHighLoad ? C.warnOrange : C.bar)
        let rateGradient = LinearGradient(
            colors: isOverload
                ? [Color(hex: 0xFF7043), C.dangerRed]
                : (isHighLoad ? [Color(hex: 0xFFB74D), C.warnOrange] : [C.blue, C.bar]),
            startPoint: .leading, endPoint: .trailing
        )
        let statusLabel = isOverload ? "超负荷" : (isHighLoad ? "高负荷" : "运行正常")

        let content = HStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 2)
                .fill(rateColor)
                .frame(width: 4)
                .padding(.vertical, 12)
                .padding(.leading, 6)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(item.name)
                        .font(.system(size: 16.5, weight: .semibold))
                        .foregroundStyle(C.text)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    HStack(spacing: 3) {
                        Image(systemName: "drop.fill")
                            .font(.system(size: 10))
                        Text(item.flow == "—" ? "—" : "\(item.flow) m³/h")
                            .font(.system(size: 13, weight: .semibold))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(C.bar)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(C.bar.opacity(0.10), in: Capsule())
                    if canOpen {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text("运行负荷")
                            .font(.caption2)
                            .foregroundStyle(C.sub)
                        Spacer()
                        HStack(spacing: 3) {
                            if item.loadRateText != "—" {
                                Image(systemName: isOverload ? "exclamationmark.triangle.fill" : (isHighLoad ? "exclamationmark.circle.fill" : "checkmark.circle.fill"))
                                    .font(.system(size: 10, weight: .semibold))
                                    .accessibilityHidden(true)
                            }
                            Text(item.loadRateText == "—" ? "—" : "\(item.loadRateText)% · \(statusLabel)")
                                .font(.caption2.weight(.semibold))
                                .monospacedDigit()
                        }
                        .foregroundStyle(item.loadRateText == "—" ? C.sub : rateColor)
                    }
                    let frac = CGFloat(min(max(item.loadRate, 0), 100) / 100.0)
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(C.trackBg)
                        if frac > 0 {
                            Capsule()
                                .fill(rateGradient)
                                .scaleEffect(x: max(0.03, frac), y: 1, anchor: .leading)
                        }
                    }
                    .frame(height: 6)
                    .clipShape(Capsule())
                }

                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 6) {
                            metricCell("昨日水量", value: item.yesterdayFlow == "—" ? "—" : "\(item.yesterdayFlow) m³")
                            Divider()
                            metricCell("设计规模", value: item.designScale == "—" ? "—" : "\(item.designScale) m³/h")
                        }
                    } else {
                        HStack(spacing: 0) {
                            metricCell("昨日水量", value: item.yesterdayFlow == "—" ? "—" : "\(item.yesterdayFlow) m³")
                            Divider().frame(height: 22).padding(.horizontal, 10)
                            metricCell("设计规模", value: item.designScale == "—" ? "—" : "\(item.designScale) m³/h")
                        }
                    }
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 10)
                .background(C.cardBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)

        return Group {
            if canOpen {
                Button { onSelectPlant(item.id) } label: {
                    content.contentShape(Rectangle())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
            } else {
                content
            }
        }
    }

    private func metricCell(_ title: String, value: String, valueColor: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static func cacheKey(unit: String) -> String {
        "com.patrol.checkin.aggregateOverview.\(Net.server).\(Net.shared.userid).\(unit)"
    }

    static func loadCachedPlants(unit: String) -> [PlantSummary] {
        guard !unit.isEmpty,
              let data = UserDefaults.standard.data(forKey: cacheKey(unit: unit)),
              let payload = try? JSONDecoder().decode(CachePayload.self, from: data) else { return [] }
        return payload.plants
    }

    @discardableResult
    private func restoreCached() -> Bool {
        guard !unit.isEmpty,
              let data = UserDefaults.standard.data(forKey: Self.cacheKey(unit: unit)),
              let payload = try? JSONDecoder().decode(CachePayload.self, from: data) else { return false }
        plants = payload.plants
        runOverview = payload.runOverview
        return !payload.plants.isEmpty
    }

    private func load() async {
        let requestedUnit = unit
        guard !requestedUnit.isEmpty else { return }
        let reqID = UUID()
        loadID = reqID
        if displayedUnit != requestedUnit {
            plantQuery = ""
            if !restoreCached() {
                plants = []
                runOverview = nil
            }
            displayedUnit = requestedUnit
        }
        loading = plants.isEmpty
        error = nil
        defer { if loadID == reqID { loading = false } }

        async let monitorTask: [PlantSummary] = fetchMonitorList(for: requestedUnit)
        async let runTask: RunOverview? = showsRunOverview ? fetchRunOverview(for: requestedUnit) : nil

        do {
            let (list, overview) = try await (monitorTask, runTask)
            try Task.checkCancellation()
            guard loadID == reqID, displayedUnit == requestedUnit else { return }
            plants = list
            if let overview { runOverview = overview }
            let payload = CachePayload(runOverview: runOverview, plants: list)
            let key = Self.cacheKey(unit: requestedUnit)
            DispatchQueue.global(qos: .utility).async {
                if let data = try? JSONEncoder().encode(payload) {
                    UserDefaults.standard.set(data, forKey: key)
                }
            }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && loadID == reqID && displayedUnit == requestedUnit {
                self.error = error.localizedDescription
            }
        }
    }

    private static func finiteDouble(_ raw: String) -> Double? {
        guard let v = Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)), v.isFinite else { return nil }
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
        return rows.enumerated().compactMap { index, row in
            let name = Net.str(row, "name")
            guard !name.isEmpty else { return nil }
            let id = Net.str(row, "id")
            let flowNum = Self.finiteDouble(Net.str(row, "flow"))
            let yestNum = Self.finiteDouble(Net.str(row, "yesterdayFlow"))
            let parsedRate = Self.finiteDouble(Net.str(row, "rate"))
            let rateNum = parsedRate ?? 0
            let dsnum = PlantReadingValue.clean(Net.str(row, "dsnum"))
            return PlantSummary(
                id: id.isEmpty ? "\(index)-\(name)" : id,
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
        let todayStr = formatter.string(from: now)
        let monthStart = String(todayStr.prefix(8)) + "01"
        let endDate = now.addingTimeInterval(20 * 86400)
        let endStr = formatter.string(from: endDate)
        do {
            let raw = try await Net.shared.getQuery(
                "SIPAIIS_DataCenter/zone/runInfo4Visual.do",
                ["unitId": targetUnit, "stdt": monthStart, "eddt": endStr]
            )
            let result = Net.dict(Net.dict(raw)["result"])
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
