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
    private var loadedUnit = ""
    private var loadedDate = ""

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
        if loadedUnit != unit || loadedDate != date {
            if !restoreCached(unit: unit, date: date) {
                total = 0
                unsubmitted = 0
                submitted = 0
                currentTask = ""
                duration = ""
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
        } catch { if !Task.isCancelled { loadError = error.localizedDescription } }
    }
}

struct HomeScreen: View {
    private enum ModuleDestination: Identifiable {
        case patrol, faultReport, schedule, equipment, alarm, maintain, pipeline, pipelineLocation, video, digitalPlant
        case pointHistory(id: String, name: String)

        var id: String {
            switch self {
            case .patrol: return "patrol"
            case .faultReport: return "faultReport"
            case .schedule: return "schedule"
            case .equipment: return "equipment"
            case .alarm: return "alarm"
            case .maintain: return "maintain"
            case .pipeline: return "pipeline"
            case .pipelineLocation: return "pipelineLocation"
            case .video: return "video"
            case .digitalPlant: return "digitalPlant"
            case let .pointHistory(id, name): return "pointHistory:\(id):\(name)"
            }
        }
    }

    @EnvironmentObject var app: AppState
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @StateObject private var store = HomeStore()
    @State private var destination: ModuleDestination?
    @State private var pullRefreshTick = 0
    @State private var lastLoadedHomeKey = ""
    @State private var showCommandCenter = false
    @State private var aiContext: AICopilotContext? = nil
    @State private var preparingAI = false

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                if app.isAggregateUnit {
                    aggregateHeaderAndModules
                    HomeAggregateOverview(
                        unit: app.unit,
                        showsRunOverview: app.showsRunOverview,
                        refreshTrigger: pullRefreshTick,
                        selectablePlantIDs: Set(app.orgUnits.map(\.id))
                    ) { plantID in
                        Haptics.selection()
                        app.unit = plantID
                    }
                } else {
                    ZStack(alignment: .top) {
                        VStack(spacing: 0) {
                            plantHeader
                                .padding(.top, 4)

                            Button {
                                destination = .patrol
                            } label: {
                                HStack(spacing: 0) {
                                    stat("今日任务", "moudle_all_count", store.total)
                                    stat("未提交", "moudle_uncom_count", store.unsubmitted)
                                    stat("已提交", "moudle_com_count", store.submitted)
                                }
                                .padding(.horizontal, 12)
                                .frame(height: 50)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.98))
                            .padding(.top, 2)
                        }
                    }
                    .frame(height: 118, alignment: .top)
                    .background { HeaderArtwork(asset: "moudle_main_title_bg", bottomCornerRadius: 14) }

                    currentTaskCard
                        .padding(.horizontal, 12)
                        .padding(.top, -12)
                        .padding(.bottom, 8)

                    smartOpsStrip
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)

                    moduleGrid
                        .padding(.vertical, 9)
                        .padding(.horizontal, 6)
                        .frame(maxWidth: .infinity)
                        .elevatedCard(cornerRadius: 13, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 9)

                    HomePlantReadings(unit: app.unit, refreshTrigger: pullRefreshTick) { row in
                        destination = .pointHistory(id: row.pointId, name: row.name)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .elevatedCard(cornerRadius: 13, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                }
            }
        }
        .softScrollEdges(.bottom)
        .refreshable {
            pullRefreshTick += 1
            if !app.isAggregateUnit {
                await store.load(unit: app.unit, date: app.date, isAggregate: false)
            } else {
                try? await Task.sleep(nanoseconds: 450_000_000)
            }
        }
        .background(C.bg, ignoresSafeAreaEdges: .bottom)
        .hideSystemNavBar()
        .push(item: $destination) { target in
            moduleView(for: target)
        }
        .sheet(item: $aiContext) { ctx in
            AICopilotSheet(context: ctx)
        }
        .fullScreenCover(isPresented: $showCommandCenter) {
            CommandCenterScreen().environmentObject(app)
        }
        .task(id: [app.unit, String(app.foregroundRefresh), String(app.isAggregateUnit)]) {
            guard !app.isAggregateUnit else { return }
            let key = "\(app.unit)|\(app.foregroundRefresh)|\(app.date)"
            if lastLoadedHomeKey == key && store.loadError == nil { return }
            lastLoadedHomeKey = key
            await store.load(unit: app.unit, date: app.date, isAggregate: false)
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
                    Text("多厂区运营总览 · 点击下方厂区卡片可直接进入单厂明细")
                        .font(.caption)
                }
                .foregroundStyle(.white.opacity(0.84))
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            }
            .frame(height: 106, alignment: .top)
            .background { HeaderArtwork(asset: "moudle_main_title_bg", bottomCornerRadius: 18) }

            moduleGrid
                .padding(.vertical, 6)
                .padding(.horizontal, 6)
                .elevatedCard(cornerRadius: 13, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                .padding(.horizontal, 12)
                .padding(.top, -18)
                .padding(.bottom, 6)

            smartOpsStrip
                .padding(.horizontal, 12)
                .padding(.bottom, 4)
        }
        .background(C.bg)
    }

    private var moduleGrid: some View {
        LazyVGrid(columns: Array(
            repeating: GridItem(.flexible(), spacing: 6),
            count: dynamicTypeSize.isAccessibilitySize ? 2 : 4
        ), spacing: 7) {
            module("巡检任务", "moudle_fg_main_patrol", target: .patrol)
            module("异常上报", "moudle_fg_main_fault", target: .faultReport)
            module("调度申请", "moudle_fg_main_data", target: .schedule)
            module("设备查询", "moudle_fg_main_equ", target: .equipment)
            module("历史报警", "moudle_fg_main_alarm", target: .alarm)
            module("保养工单", "moudle_fg_main_com_adj", target: .maintain)
            module("管网巡检", "moudle_fg_main_file", target: .pipeline)
            module("视频监控", "moudle_fg_main_video", target: .video)
        }
    }

    @ViewBuilder
    private func moduleView(for target: ModuleDestination) -> some View {
        switch target {
        case .patrol: PatrolScreen()
        case .faultReport: FaultReportScreen()
        case .schedule: ScheduleListScreen()
        case .equipment: EquipmentSearchScreen()
        case .alarm: AlarmScreen()
        case .maintain: MaintainScreen()
        case .pipeline: PipelineMapScreen(unit: app.unit, plant: app.unitName, date: app.date)
        case .pipelineLocation: PipelineMapScreen(unit: app.unit, plant: app.unitName, date: app.date, locationOnly: true)
        case .video: VideoCatalogScreen()
        case .digitalPlant: DigitalPlantScreen()
        case let .pointHistory(id, name): PointHistoryScreen(pointId: id, pointName: name)
        }
    }

    private var smartOpsStrip: some View {
        HStack(spacing: 8) {
            Button {
                Haptics.selection()
                Task { await openHomeAICopilot() }
            } label: {
                HStack(spacing: 5) {
                    if preparingAI {
                        ProgressView().tint(.white).scaleEffect(0.72)
                    } else {
                        Image(systemName: "sparkles")
                            .font(.system(size: 13, weight: .bold))
                    }
                    Text("AI 随身厂长")
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }
                .padding(.horizontal, 6)
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 38)
                .background(
                    LinearGradient(colors: [Color(hex: 0x3B82F6), Color(hex: 0x4F46E5)], startPoint: .leading, endPoint: .trailing),
                    in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                )
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
            .disabled(preparingAI)

            if !app.isAggregateUnit {
                Button {
                    Haptics.selection()
                    destination = .digitalPlant
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "aqi.medium")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(C.infoTeal)
                        Text("活体水厂")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(C.text)
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                    }
                    .padding(.horizontal, 6)
                    .frame(maxWidth: .infinity, minHeight: 38)
                    .elevatedCard(cornerRadius: 11, shadowOpacity: 0.03, shadowRadius: 4, shadowY: 1)
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
            }

            Button {
                Haptics.selection()
                showCommandCenter = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: app.isAggregateUnit ? "globe.asia.australia.fill" : "rectangle.on.rectangle.angled")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(C.bar)
                    Text("战情大屏")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(C.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, minHeight: 38)
                .elevatedCard(cornerRadius: 11, shadowOpacity: 0.03, shadowRadius: 4, shadowY: 1)
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
        }
    }

    private func openHomeAICopilot() async {
        guard !preparingAI else { return }
        preparingAI = true
        defer { preparingAI = false }

        if app.isAggregateUnit {
            var lines: [String] = ["当前管辖单位：\(app.unitName)（共 \(app.plants.count) 座厂区）"]
            let cachedPlants = HomeAggregateOverview.loadCachedPlants(unit: app.unit)
            if !cachedPlants.isEmpty {
                for p in cachedPlants.prefix(20) {
                    lines.append("· \(p.name)：实时流量 \(p.flow) m³/h，负荷率 \(p.loadRateText)%")
                }
            } else if let raw = try? await Net.shared.getQuery("SIPAIIS_DataCenter/zone/monitorInfo4Visual.do", ["unitId": app.unit]) {
                let packed = Net.dict(raw)["result"] ?? Net.dict(raw)["data"] ?? raw
                let rows = Net.objectRows(packed) ?? []
                for row in rows.prefix(20) {
                    let name = Net.str(row, "name")
                    let flow = PlantReadingValue.clean(Net.str(row, "flow"))
                    let rate = PlantReadingValue.clean(Net.str(row, "rate"))
                    if !name.isEmpty {
                        lines.append("· \(name)：实时流量 \(flow.isEmpty ? "—" : flow) m³/h，负荷率 \(rate.isEmpty ? "—" : rate)%")
                    }
                }
            }
            aiContext = AICopilotContext(
                unitId: app.unit,
                plantName: app.unitName,
                sceneTitle: "AI 随身厂长 · 片区总览",
                structuredData: lines.joined(separator: "\n"),
                quickActions: [
                    AIQuickAction(title: "多厂区风险点名榜", icon: "flame.fill", prompt: "请对照下属各厂区流量和负荷率，排出一份【Top 3 重点风险关注厂区点名榜】，并给每个厂写一句调度建议。"),
                    AIQuickAction(title: "60秒语音片区早报", icon: "speaker.wave.2.fill", prompt: "请用播音口吻写一段约150字的《片区今日水务早报》，包含总运行态势、高负荷厂区与今日管控重点。", autoSpeak: true),
                    AIQuickAction(title: "微信群领导汇报稿", icon: "paperplane.fill", prompt: "请整理一份可直接发微信工作群的片区早/晚班运行简报。")
                ]
            )
            return
        }

        // Instant 0ms open using cached live readings; only hit network when cache is empty!
        let cached = HomePlantReadings.loadCachedReadings(unit: app.unit)
        let readings: [HomePlantReadings.Category: [HomePlantReadings.Reading]]
        if let cached, !cached.isEmpty {
            readings = cached
        } else {
            readings = (try? await HomePlantReadings.fetch(unit: app.unit)) ?? [:]
        }
        let health = AIOfflineRuleAnalyzer.analyzePlantReadings(plantName: app.unitName, readings: readings)
        let patrolLine = "今日巡检：总任务 \(store.total) 项，已提交 \(store.submitted)，未提交 \(store.unsubmitted)" + (store.currentTask.isEmpty ? "" : "（当前时段：\(store.currentTask) \(store.duration)）")
        let fullData = health.structuredSummary + "\n" + patrolLine
        let offlineMsg: String
        if !health.exceeded.isEmpty {
            offlineMsg = "⚠️ 国标初筛发现超标：" + health.exceeded.joined(separator: "；")
        } else if !health.nearLimit.isEmpty {
            offlineMsg = "⚡ 全部指标暂达标，但以下余量偏紧：" + health.nearLimit.joined(separator: "；")
        } else {
            offlineMsg = "✅ 本机国标初筛：全部核心出水指标处于 GB 18918 一级 A 达标区间（\(patrolLine)）。"
        }

        aiContext = AICopilotContext(
            unitId: app.unit,
            plantName: app.unitName,
            sceneTitle: "AI 随身厂长",
            structuredData: fullData,
            offlinePreviewText: offlineMsg,
            quickActions: [
                AIQuickAction(title: "全厂运行体检", icon: "stethoscope", prompt: "请对照 GB 18918 一级 A 标准做一次本厂全面运行体检：指出达标余量、潜在超标风险、工艺调整优先级。"),
                AIQuickAction(title: "微信交接班快报", icon: "paperplane.fill", prompt: "请套用上面本厂真实进出水、水量和今日巡检数据，生成一份格式清爽、可直接复制到微信工作群的《当班交接班快报》。"),
                AIQuickAction(title: "60秒语音厂情早报", icon: "speaker.wave.2.fill", prompt: "请用自然口语播报风格生成一段约150字的《今日厂情早报》，让一线员工边走边听：报进出水核心指标、巡检进度和今天最需注意的1件事。", autoSpeak: true),
                AIQuickAction(title: "精准加药参谋", icon: "drop.triangle.fill", prompt: "请结合本厂当前进出水 COD、氨氮、总磷、总氮与水量，测算除磷剂(PAC)、外加碳源与次氯酸钠的投加微调建议与小试复核要点。"),
                AIQuickAction(title: "鼓风机曝气节能", icon: "wind", prompt: "请结合当前进水负荷、溶解氧与氨氮情况，给出鼓风机频率与曝气节能优化建议。"),
                AIQuickAction(title: "暴雨/高浓度应急", icon: "cloud.bolt.rain.fill", prompt: "如遇暴雨大水量或高浓度进水冲击，请基于本厂当前实时状态给出一份分步骤（0~30分钟/1~4小时）现场应急处置预案。"),
                AIQuickAction(title: "显微镜污泥镜检", icon: "viewfinder.circle.fill", prompt: "请分析我拍摄的活性污泥显微镜照片：识别丝状菌膨胀程度、菌胶团紧密程度及钟虫/轮虫/累枝虫等指示性原生动物，给出污泥龄(SRT)与排泥/曝气建议。", prefersCameraPhoto: true),
                AIQuickAction(title: "有限空间气体核验", icon: "shield.lefthalf.filled", prompt: "请识别这张四合一气体检测仪屏幕上的 O2、H2S、CO、LEL(CH4) 数值，严格对照有限空间下井安全红线判定【允许下井 / 禁止下井】并给出强制通风和监护要求。", prefersCameraPhoto: true)
            ]
        )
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
                            Text(app.isAggregateUnit ? "当前单位" : "当前厂区")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.76))
                            Text(app.unitName)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            if let badge = app.currentOrgUnit?.levelBadge, app.isAggregateUnit {
                                Text(badge)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.white.opacity(0.22), in: Capsule())
                            }
                            if app.orgUnits.count > 1 || app.plants.count > 1 {
                                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.90))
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
                    destination = .pipelineLocation
                }
                .disabled(app.unit.isEmpty)
            }
        }
        .padding(.horizontal, 10)
    }

    private var currentTaskCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                destination = .patrol
            } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        if store.duration.isEmpty && store.currentTask.isEmpty {
                            Text("当前暂无进行中的巡检任务")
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
                        .font(.footnote)
                }
                .accessibilityHint(error)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .elevatedCard(cornerRadius: 13, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
    }

    private func stat(_ title: String, _ icon: String, _ value: Int) -> some View {
        HStack(spacing: 5) {
            VStack(spacing: 2) {
                Image(icon).resizable().scaledToFit()
                    .frame(height: 26)
                Text(title)
                    .font(.system(size: 12, weight: .medium)).foregroundColor(.white.opacity(0.88))
            }
            .frame(maxWidth: .infinity)
            Text(store.loadError == nil ? String(value) : "—")
                .font(.system(size: 24, weight: .bold))
                .monospacedDigit()
                .foregroundColor(.white)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 48)
        .frame(maxWidth: .infinity)
    }

    private func module(_ title: String, _ icon: String, target: ModuleDestination) -> some View {
        Button {
            if case .faultReport = target, app.isAggregateUnit {
                app.show("非厂级单位，请先在顶部切换至具体厂区后再上报异常")
                return
            }
            destination = target
        } label: {
            VStack(spacing: 5) {
                Image(icon).resizable().scaledToFit()
                    .frame(width: 34, height: 34)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundColor(C.bodyText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
    }
}

// MARK: - 高权限多厂区首页总览（对照原版 MainFragment C/B/CE 布局）

private struct HomeAggregateOverview: View {
    @EnvironmentObject private var app: AppState
    let unit: String
    let showsRunOverview: Bool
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
                            }
                            .foregroundStyle(C.bar)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(C.surface, in: Capsule())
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
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 34)
                    .adaptiveSearchField()
                    .padding(.horizontal, 12)
                }

                if loading && plants.isEmpty {
                    ProgressView("正在读取各厂区运行数据")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                } else if let error, plants.isEmpty {
                    VStack(spacing: 8) {
                        Text(error).font(.footnote).foregroundStyle(.secondary)
                        Button("重试") { Task { await load() } }
                            .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                } else if sortedPlants.isEmpty {
                    Text(plantQuery.isEmpty ? "暂无下属厂区运行数据" : "未找到匹配「\(plantQuery)」的厂区")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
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
        .task(id: [unit, String(showsRunOverview), String(app.foregroundRefresh), String(refreshTrigger)]) {
            let key = "\(unit)|\(showsRunOverview)|\(app.foregroundRefresh)|\(refreshTrigger)"
            if displayedUnit == unit && !plants.isEmpty && lastLoadedKey == key { return }
            lastLoadedKey = key
            await load()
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
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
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
                    accent: Color.purple
                )
            }
        }
        .padding(12)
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
                    }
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
                    HStack {
                        Text("运行负荷")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(item.loadRateText == "—" ? "—" : "\(item.loadRateText)% · \(statusLabel)")
                            .font(.caption2.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(item.loadRateText == "—" ? .secondary : rateColor)
                    }
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color(uiColor: .systemGray5))
                            .frame(height: 6)
                        Capsule()
                            .fill(rateGradient)
                            .frame(height: 6)
                            .scaleEffect(x: CGFloat(min(max(item.loadRate, 0), 100) / 100.0), y: 1, anchor: .leading)
                    }
                    .frame(height: 6)
                }

                HStack(spacing: 0) {
                    metricCell("昨日水量", value: item.yesterdayFlow == "—" ? "—" : "\(item.yesterdayFlow) m³")
                    Divider().frame(height: 22).padding(.horizontal, 8)
                    metricCell("设计规模", value: item.designScale == "—" ? "—" : "\(item.designScale) m³/h")
                    Divider().frame(height: 22).padding(.horizontal, 8)
                    metricCell("当前负荷", value: item.loadRateText == "—" ? "—" : "\(item.loadRateText)%",
                               valueColor: item.loadRateText == "—" ? .secondary : rateColor)
                }
                .padding(.vertical, 7)
                .padding(.horizontal, 10)
                .background(C.cardBg, in: RoundedRectangle(cornerRadius: 10))
            }
            .padding(11)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .elevatedCard(cornerRadius: 13, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)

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
        guard !unit.isEmpty else { return }
        if displayedUnit != unit {
            if !restoreCached() {
                plants = []
                runOverview = nil
            }
            displayedUnit = unit
        }
        loading = plants.isEmpty
        error = nil
        defer { loading = false }

        async let monitorTask: [PlantSummary] = fetchMonitorList()
        async let runTask: RunOverview? = showsRunOverview ? fetchRunOverview() : nil

        do {
            let (list, overview) = try await (monitorTask, runTask)
            try Task.checkCancellation()
            plants = list
            if let overview { runOverview = overview }
            let payload = CachePayload(runOverview: runOverview, plants: list)
            let key = Self.cacheKey(unit: unit)
            DispatchQueue.global(qos: .utility).async {
                if let data = try? JSONEncoder().encode(payload) {
                    UserDefaults.standard.set(data, forKey: key)
                }
            }
        } catch {
            if !Task.isCancelled {
                self.error = error.localizedDescription
            }
        }
    }

    private func fetchMonitorList() async throws -> [PlantSummary] {
        let raw = try await Net.shared.getQuery(
            "SIPAIIS_DataCenter/zone/monitorInfo4Visual.do",
            ["unitId": unit]
        )
        let root = Net.dict(raw)
        let rows = Net.objectRows(root["result"] ?? root["data"] ?? raw) ?? []
        return rows.enumerated().compactMap { index, row in
            let name = Net.str(row, "name")
            guard !name.isEmpty else { return nil }
            let id = Net.str(row, "id")
            let flowNum = Double(Net.str(row, "flow"))
            let yestNum = Double(Net.str(row, "yesterdayFlow"))
            let parsedRate = Double(Net.str(row, "rate"))
            let rateNum = parsedRate ?? 0
            let dsnum = PlantReadingValue.clean(Net.str(row, "dsnum"))
            return PlantSummary(
                id: id.isEmpty ? "\(index)-\(name)" : id,
                name: name,
                flow: flowNum.map { String(Int($0.rounded())) } ?? "—",
                flowValue: flowNum ?? 0,
                yesterdayFlow: yestNum.map { String(Int($0.rounded())) } ?? "—",
                designScale: dsnum.isEmpty ? "—" : PlantReadingValue.displayValue(dsnum),
                loadRate: rateNum,
                loadRateText: parsedRate.map { String(Int($0.rounded())) } ?? "—"
            )
        }
    }

    private func fetchRunOverview() async -> RunOverview? {
        let now = Date()
        let formatter = Self.dayFormatter
        let todayStr = formatter.string(from: now)
        let monthStart = String(todayStr.prefix(8)) + "01"
        let endDate = now.addingTimeInterval(20 * 86400)
        let endStr = formatter.string(from: endDate)
        do {
            let raw = try await Net.shared.getQuery(
                "SIPAIIS_DataCenter/zone/runInfo4Visual.do",
                ["unitId": unit, "stdt": monthStart, "eddt": endStr]
            )
            let result = Net.dict(Net.dict(raw)["result"])
            guard !result.isEmpty else { return nil }
            let inst = Double(Net.str(result, "instantaneousFlow")).map { String(Int($0.rounded())) } ?? "—"
            let yest = Double(Net.str(result, "yesterdayFlow")).map { String(format: "%.2f", $0 / 10000.0) } ?? "—"
            let mon = Double(Net.str(result, "monFlow")).map { String(format: "%.2f", $0 / 10000.0) } ?? "—"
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
