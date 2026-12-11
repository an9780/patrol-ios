import SwiftUI

// MARK: - 活体数字水厂 · 工艺段模型与数据引擎

enum WaterPlantStageID: Int, CaseIterable, Identifiable {
    case intake = 0
    case pretreat = 1
    case biochemical = 2
    case clarifier = 3
    case advanced = 4
    case effluent = 5

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .intake:      return "进水泵房"
        case .pretreat:    return "调节初沉"
        case .biochemical: return "生化曝气池"
        case .clarifier:   return "二沉池"
        case .advanced:    return "深度加药滤池"
        case .effluent:    return "总排口出水"
        }
    }

    var subtitle: String {
        switch self {
        case .intake:      return "粗细格栅 · 提升泵"
        case .pretreat:    return "沉砂 · 均质调节"
        case .biochemical: return "AAO 脱氮除磷 · 鼓风"
        case .clarifier:   return "泥水分离 · 回流"
        case .advanced:    return "纤维转盘 · PAC/碳源"
        case .effluent:    return "GB 18918 达标外排"
        }
    }

    var icon: String {
        switch self {
        case .intake:      return "arrow.down.to.line.compact"
        case .pretreat:    return "slider.horizontal.below.rectangle"
        case .biochemical: return "aqi.medium"
        case .clarifier:   return "drop.circle.fill"
        case .advanced:    return "testtube.2"
        case .effluent:    return "checkmark.seal.fill"
        }
    }

    var baseColor: Color {
        switch self {
        case .intake:      return Color(hex: 0x38BDF8)
        case .pretreat:    return Color(hex: 0x60A5FA)
        case .biochemical: return Color(hex: 0x22D3EE)
        case .clarifier:   return Color(hex: 0x34D399)
        case .advanced:    return Color(hex: 0x818CF8)
        case .effluent:    return Color(hex: 0x10B981)
        }
    }
}

struct DigitalPlantMetric: Identifiable {
    let id: String
    let pointId: String
    let name: String
    let valueText: String
    let numericValue: Double?
    let digital: Bool
    let isExceeded: Bool
    let isFault: Bool
}

struct DigitalPlantStageSnapshot: Identifiable {
    let stage: WaterPlantStageID
    var id: Int { stage.rawValue }
    var metrics: [DigitalPlantMetric]
    var hasAlarm: Bool
    var headlineMetric: DigitalPlantMetric? { metrics.first(where: { !$0.digital && !$0.valueText.isEmpty }) ?? metrics.first }
}

@MainActor
final class DigitalPlantStore: ObservableObject {
    @Published var stages: [DigitalPlantStageSnapshot] = WaterPlantStageID.allCases.map {
        DigitalPlantStageSnapshot(stage: $0, metrics: [], hasAlarm: false)
    }
    @Published var allReadings: [HomePlantReadings.Category: [HomePlantReadings.Reading]] = [:]
    @Published var activeAlarms: [[String: Any]] = []
    @Published var loading = false
    @Published var error: String?
    @Published var updatedAt: Date?

    // 24h Time-Lapse Replay state
    @Published var replayActive = false
    @Published var replayLoading = false
    @Published var replayPlaying = false
    @Published var replaySpeed: Double = 1.0
    @Published var replayProgress: Double = 1.0 // 0.0 (24h ago) ... 1.0 (now)
    @Published var replayWindow = DateInterval(start: Date().addingTimeInterval(-86_400), end: Date())
    @Published var replaySeriesCount = 0
    @Published var replayError: String?

    private var replaySeries: [String: [(time: Date, value: Double)]] = [:]
    private var pointUnits: [String: String] = [:]
    private var replayTimerTask: Task<Void, Never>?

    var flowIntensity: Double {
        let flowVal = stages
            .flatMap(\.metrics)
            .first(where: { !$0.digital && ($0.name.contains("瞬时流量") || $0.name.contains("流量")) })?
            .numericValue ?? 40
        return min(max(flowVal / 120.0, 0.35), 2.2)
    }

    var aerationIntensity: Double {
        let doVal = stages[safe: WaterPlantStageID.biochemical.rawValue]?
            .metrics.first(where: { $0.name.contains("溶解氧") || $0.name.lowercased().contains("do") })?.numericValue
        let hzVal = stages[safe: WaterPlantStageID.biochemical.rawValue]?
            .metrics.first(where: { $0.name.contains("频率") || $0.name.contains("风机") })?.numericValue
        if let doVal { return min(max(doVal / 3.0, 0.4), 2.0) }
        if let hzVal { return min(max(hzVal / 35.0, 0.4), 2.0) }
        return 1.0
    }

    var replayTimestamp: Date {
        replayWindow.start.addingTimeInterval(replayWindow.duration * min(max(replayProgress, 0), 1))
    }

    var currentEffluentHealthy: Bool {
        let eff = stages[safe: WaterPlantStageID.effluent.rawValue]
        return !(eff?.hasAlarm ?? false)
    }

    func load(unit: String) async {
        guard !unit.isEmpty else { return }
        // Instant 0ms digital twin seed from cached live readings before background refresh!
        if updatedAt == nil, let cached = HomePlantReadings.loadCachedReadings(unit: unit), !cached.isEmpty {
            allReadings = cached
            let seed = HomePlantReadings.Category.allCases.flatMap { cached[$0] ?? [] }
            for item in seed where !item.pointId.isEmpty {
                pointUnits[item.pointId] = extractUnit(from: item.value)
            }
            rebuildStages(from: seed, atReplayDate: nil)
            updatedAt = Date()
        }
        loading = (updatedAt == nil)
        error = nil
        defer { loading = false }

        async let readingsTask = try? HomePlantReadings.fetch(unit: unit)
        async let alarmsTask = fetchRecentAlarms(unit: unit)
        async let centralTask = fetchCentralSCADAPoints(unit: unit)

        let fetchedReadings = await readingsTask
        let fetchedAlarms = await alarmsTask
        let centralExtras = await centralTask

        guard !Task.isCancelled else { return }
        activeAlarms = fetchedAlarms
        if let fetchedReadings {
            allReadings = fetchedReadings
            var combined: [HomePlantReadings.Reading] = HomePlantReadings.Category.allCases.flatMap { fetchedReadings[$0] ?? [] }
            var seen = Set(combined.map(\.pointId).filter { !$0.isEmpty })
            for extra in centralExtras where extra.pointId.isEmpty || seen.insert(extra.pointId).inserted {
                combined.append(extra)
            }
            for item in combined where !item.pointId.isEmpty {
                pointUnits[item.pointId] = extractUnit(from: item.value)
            }
            rebuildStages(from: combined, atReplayDate: nil)
            updatedAt = Date()
        } else {
            error = "未能读取厂区实时指标，请点击重试"
        }
    }

    func toggleTimeLapse(unit: String) async {
        if replayActive {
            stopTimeLapse()
            return
        }
        replayError = nil
        replayLoading = true
        defer { replayLoading = false }

        let now = Date()
        let window = DateInterval(start: now.addingTimeInterval(-86_400), end: now)
        replayWindow = window

        // Pick up to 8 key analog points with valid pointIds across inlet, bio, and effluent
        let allMetrics = stages.flatMap(\.metrics).filter { !$0.digital && !$0.pointId.isEmpty }
        var seen = Set<String>()
        var prioritized: [DigitalPlantMetric] = []
        let keywords = ["出水cod", "出水氨氮", "出水总磷", "出水tp", "出水总氮", "出水tn", "出水ph", "溶解氧", "瞬时流量", "进水cod", "进水氨氮", "风机"]
        for kw in keywords {
            if let hit = allMetrics.first(where: { $0.name.lowercased().contains(kw) && seen.insert($0.pointId).inserted }) {
                prioritized.append(hit)
            }
            if prioritized.count >= 8 { break }
        }
        for m in allMetrics where prioritized.count < 8 && seen.insert(m.pointId).inserted {
            prioritized.append(m)
        }

        guard !prioritized.isEmpty else {
            replayError = "当前厂区无可回放的历史测点"
            return
        }

        let bizIDs = [unit, Net.shared.bizid].filter { !$0.isEmpty }
        var loadedMap: [String: [(time: Date, value: Double)]] = [:]

        await withTaskGroup(of: (String, [(time: Date, value: Double)]).self) { group in
            for m in prioritized {
                group.addTask {
                    let pts = await Self.fetch24hHistory(pointID: m.pointId, bizIDs: bizIDs, window: window)
                    return (m.pointId, pts)
                }
            }
            for await (pid, pts) in group {
                if !pts.isEmpty { loadedMap[pid] = pts }
            }
        }

        guard !Task.isCancelled else { return }
        guard !loadedMap.isEmpty else {
            replayError = "近 24 小时暂无历史采样数据可回放"
            return
        }
        replaySeries = loadedMap
        replaySeriesCount = loadedMap.count
        replayActive = true
        replayProgress = 0.0
        applyReplayProgress(0.0)
        startReplayPlayback()
    }

    func startReplayPlayback() {
        replayTimerTask?.cancel()
        replayPlaying = true
        replayTimerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000) // 4 Hz smooth, low-CPU telemetry advance
                guard !Task.isCancelled, let self, self.replayPlaying else { break }
                // 30s full 24h sweep at 1x speed
                let step = (0.25 / 30.0) * self.replaySpeed
                var next = self.replayProgress + step
                if next >= 1.0 { next = 0.0 }
                self.replayProgress = next
                self.applyReplayProgress(next)
            }
        }
    }

    func toggleReplayPlayPause() {
        if replayPlaying {
            replayPlaying = false
            replayTimerTask?.cancel()
        } else {
            startReplayPlayback()
        }
    }

    func scrubReplay(to progress: Double) {
        replayProgress = min(max(progress, 0), 1)
        applyReplayProgress(replayProgress)
    }

    func stopTimeLapse() {
        replayTimerTask?.cancel()
        replayTimerTask = nil
        replayPlaying = false
        replayActive = false
        replayProgress = 1.0
        let combined = HomePlantReadings.Category.allCases.flatMap { allReadings[$0] ?? [] }
        if !combined.isEmpty {
            rebuildStages(from: combined, atReplayDate: nil)
        }
    }

    private func applyReplayProgress(_ progress: Double) {
        let targetDate = replayWindow.start.addingTimeInterval(replayWindow.duration * progress)
        let combined = HomePlantReadings.Category.allCases.flatMap { allReadings[$0] ?? [] }
        rebuildStages(from: combined, atReplayDate: targetDate)
    }

    private func rebuildStages(from readings: [HomePlantReadings.Reading], atReplayDate: Date?) {
        var buckets: [WaterPlantStageID: [DigitalPlantMetric]] = [:]
        for st in WaterPlantStageID.allCases { buckets[st] = [] }

        for r in readings {
            let stage = Self.classifyStage(for: r.name)
            var displayVal = r.value
            var numVal = r.digital ? nil : AIOfflineRuleAnalyzer.numericValue(from: r.value)

            if let targetDate = atReplayDate,
               !r.digital, !r.pointId.isEmpty,
               let series = replaySeries[r.pointId], !series.isEmpty {
                let interpolated = Self.interpolateValue(in: series, at: targetDate)
                numVal = interpolated
                let formattedNum = PlantReadingValue.displayValue(String(format: "%.3f", interpolated))
                let unit = pointUnits[r.pointId] ?? ""
                displayVal = unit.isEmpty ? formattedNum : "\(formattedNum) \(unit)"
            }

            var isExceeded = false
            if !r.digital, let v = numVal, r.name.contains("出水"),
               let preset = SCADALimitPresets.presets(for: r.name).first {
                isExceeded = preset.isExceeded(by: v)
            }
            let isFault = r.digital && (r.name.contains("故障") || r.name.contains("报警")) && Double(r.value) == 1

            let metric = DigitalPlantMetric(
                id: r.id,
                pointId: r.pointId,
                name: r.name,
                valueText: displayVal,
                numericValue: numVal,
                digital: r.digital,
                isExceeded: isExceeded,
                isFault: isFault
            )
            buckets[stage, default: []].append(metric)
        }

        let unconfirmedAlarms = activeAlarms.filter { Net.str($0, "status") == "0" }
        stages = WaterPlantStageID.allCases.map { st in
            let list = buckets[st] ?? []
            let metricAlarm = list.contains { $0.isExceeded || $0.isFault }
            let textAlarm = (atReplayDate == nil) && unconfirmedAlarms.contains { row in
                let desc = Net.str(row, "describe") + Net.str(row, "content")
                return Self.classifyStage(for: desc) == st
            }
            return DigitalPlantStageSnapshot(stage: st, metrics: list, hasAlarm: metricAlarm || textAlarm)
        }
    }

    nonisolated static func classifyStage(for name: String) -> WaterPlantStageID {
        let lower = name.lowercased()
        if name.contains("出水") || name.contains("总排") || name.contains("排放") || lower.contains("out") {
            return .effluent
        }
        if name.contains("溶解氧") || lower.contains("do") || name.contains("污泥浓度") || lower.contains("mlss")
            || name.contains("鼓风机") || name.contains("风机") || name.contains("曝气") || name.contains("生化")
            || name.contains("厌氧") || name.contains("缺氧") || name.contains("好氧") || name.contains("氧化沟") {
            return .biochemical
        }
        if name.contains("二沉") || name.contains("刮泥") || name.contains("回流") || name.contains("剩泥") || name.contains("泥泵") {
            return .clarifier
        }
        if name.contains("加药") || lower.contains("pac") || lower.contains("pam") || name.contains("次氯酸")
            || name.contains("碳源") || name.contains("转盘") || name.contains("滤池") || name.contains("消毒")
            || name.contains("紫外") || name.contains("脱水") || name.contains("深度") {
            return .advanced
        }
        if name.contains("初沉") || name.contains("沉砂") || name.contains("调节") || name.contains("水解")
            || name.contains("液位") || name.contains("温度") {
            return .pretreat
        }
        return .intake
    }

    nonisolated static func interpolateValue(in series: [(time: Date, value: Double)], at date: Date) -> Double {
        guard let first = series.first else { return 0 }
        if date <= first.time { return first.value }
        guard let last = series.last else { return first.value }
        if date >= last.time { return last.value }
        var lo = 0
        var hi = series.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if series[mid].time <= date { lo = mid } else { hi = mid }
        }
        let a = series[lo]
        let b = series[hi]
        let span = b.time.timeIntervalSince(a.time)
        guard span > 0 else { return a.value }
        let ratio = date.timeIntervalSince(a.time) / span
        return a.value + (b.value - a.value) * ratio
    }

    private func extractUnit(from valueText: String) -> String {
        let parts = valueText.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
        return parts.count >= 2 ? String(parts.last ?? "") : ""
    }

    private func fetchRecentAlarms(unit: String) async -> [[String: Any]] {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(identifier: "Asia/Shanghai")
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let now = Date()
        let start = now.addingTimeInterval(-86_400)
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_DataCenter/work/scadaAlarm/getAlarmListByCache.do",
                ["unitId": unit, "page": "1", "rows": "30", "sort": "insdt", "order": "desc",
                 "stdt": fmt.string(from: start), "eddt": fmt.string(from: now),
                 "alarmLevel": "", "alarmType": "", "subscription": "", "describe": ""]
            )
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            let payload: Any = result["list"] ?? result["rows"] ?? root["rows"] ?? raw
            return Net.objectRows(payload) ?? []
        } catch {
            return []
        }
    }

    private func fetchCentralSCADAPoints(unit: String) async -> [HomePlantReadings.Reading] {
        do {
            let groupsRaw = try await Net.shared.query(
                "SIPAIIS_DataCenter/work/scadaPic/getlist4Combo.do",
                ["companyId": unit, "type": "1"]
            )
            guard let firstID = Net.objectRows(groupsRaw)?.first.map({ Net.str($0, "id") }), !firstID.isEmpty else {
                return []
            }
            let pointsRaw = try await Net.shared.query(
                "SIPAIIS_DataCenter/work/scadaPic/getMPointList.do",
                ["companyId": unit, "pid": firstID]
            )
            guard let rows = Net.objectRows(pointsRaw) else { return [] }
            return rows.compactMap { row -> HomePlantReadings.Reading? in
                let mp = Net.dict(row["mPoint"])
                let id = Net.str(mp, "id")
                let name = Net.str(mp, "parmname").replacingOccurrences(of: "入水", with: "进水")
                guard !id.isEmpty, !name.isEmpty, FormOption.showsProcessItem(name) else { return nil }
                let val = PlantReadingValue.clean(Net.str(mp, "parmvalue"))
                let kind = Net.str(mp, "signaltype").isEmpty ? Net.str(mp, "signalType") : Net.str(mp, "signaltype")
                let digital = kind.uppercased() == "DI" || kind.uppercased() == "DO"
                let unitStr = PlantReadingValue.clean(Net.str(mp, "unit"))
                let display = digital || val.isEmpty ? val : PlantReadingValue.withUnit(val, unit: unitStr)
                return HomePlantReadings.Reading(pointId: id, name: name, value: display, digital: digital)
            }
        } catch {
            return []
        }
    }

    private static let historyFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    private static func fetch24hHistory(pointID: String, bizIDs: [String], window: DateInterval) async -> [(time: Date, value: Double)] {
        for biz in bizIDs {
            do {
                let raw = try await Net.shared.query(
                    "SIPAIIS_DataCenter/work/mpoint/getHistory.do",
                    ["bizId": biz, "ids": pointID, "sort": "insdt", "order": "desc",
                     "sdt": historyFmt.string(from: window.start), "edt": historyFmt.string(from: window.end)]
                )
                let rows = extractHistoryRows(raw)
                let parsed: [(time: Date, value: Double)] = rows.compactMap { row in
                    guard let d = parseHistoryDate(row),
                          let v = Double(Net.str(row, "parmvalue")), v.isFinite else { return nil }
                    return (d, v)
                }.sorted { $0.time < $1.time }
                if !parsed.isEmpty { return parsed }
            } catch {
                continue
            }
        }
        return []
    }

    private static func extractHistoryRows(_ value: Any) -> [[String: Any]] {
        if let rows = Net.objectRows(value) { return rows }
        if let series = value as? [[[String: Any]]], series.count == 1 { return series[0] }
        let dict = Net.dict(value)
        for key in ["result", "data", "rows", "list"] {
            if let nested = dict[key] {
                let r = extractHistoryRows(nested)
                if !r.isEmpty { return r }
            }
        }
        return []
    }

    private static func parseHistoryDate(_ row: [String: Any]) -> Date? {
        for key in ["measuredt", "insdt"] {
            let raw = Net.str(row, key).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { continue }
            if let num = Double(raw), num.isFinite, num > 1_000_000_000 {
                return Date(timeIntervalSince1970: num > 10_000_000_000 ? num / 1000.0 : num)
            }
            let norm = raw.replacingOccurrences(of: "T", with: " ")
            if norm.count >= 19, let d = historyFmt.date(from: String(norm.prefix(19))) { return d }
        }
        return nil
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

// MARK: - 活体数字水厂 · 120Hz 动态工艺流画布（可独立使用，也可嵌入战情大屏）

struct DigitalPlantFlowCanvas: View {
    @ObservedObject var store: DigitalPlantStore
    var compact: Bool = false
    let onTapStage: (DigitalPlantStageSnapshot) -> Void

    var body: some View {
        GeometryReader { geo in
            let w = max(geo.size.width, 240)
            let h = max(geo.size.height, compact ? 180 : 320)
            let coords = stageCenters(width: w, height: h)
            let cardW: CGFloat = compact
                ? min(114, max(76, floor((w - 22) / 3)))
                : min(154, max(124, floor((w - 28) / 2)))
            let cardH: CGFloat = compact
                ? min(76, max(58, floor((h - 22) / 2)))
                : min(98, max(76, floor((h - 36) / 3)))

            ZStack {
                // 1. 仅纯 Metal Canvas 在 TimelineView 内驱动 60/120Hz 水流粒子与曝气气泡（零 SwiftUI 按钮重排！）
                TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
                    let t = timeline.date.timeIntervalSinceReferenceDate
                    let flowSpeed = store.flowIntensity * 0.52
                    let aeration = store.aerationIntensity
                    Canvas { context, _ in
                        for i in 0..<(coords.count - 1) {
                            let a = coords[i]
                            let b = coords[i + 1]
                            var pipe = Path()
                            pipe.move(to: a)
                            if abs(a.y - b.y) < 10 {
                                pipe.addLine(to: b)
                            } else {
                                let midY = (a.y + b.y) * 0.5
                                pipe.addCurve(
                                    to: b,
                                    control1: CGPoint(x: a.x, y: midY),
                                    control2: CGPoint(x: b.x, y: midY)
                                )
                            }
                            context.stroke(pipe, with: .color(Color(hex: 0x38BDF8).opacity(0.24)), style: StrokeStyle(lineWidth: compact ? 4.5 : 6.5, lineCap: .round))
                            context.stroke(pipe, with: .color(Color(hex: 0x0EA5E9).opacity(0.45)), style: StrokeStyle(lineWidth: compact ? 2 : 2.5, lineCap: .round))

                            let dropletCount = compact ? 3 : 4
                            for d in 0..<dropletCount {
                                let rawFrac = (t * flowSpeed + Double(d) / Double(dropletCount) + Double(i) * 0.17)
                                let frac = rawFrac - floor(rawFrac)
                                let pt = pointOnSegment(from: a, to: b, t: frac)
                                let r: CGFloat = compact ? 2.4 : 3.2
                                let glowRect = CGRect(x: pt.x - r * 2, y: pt.y - r * 2, width: r * 4, height: r * 4)
                                context.fill(Path(ellipseIn: glowRect), with: .color(Color(hex: 0x38BDF8).opacity(0.32)))
                                let coreRect = CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)
                                context.fill(Path(ellipseIn: coreRect), with: .color(Color(hex: 0xE0F2FE)))
                            }
                        }

                        if coords.indices.contains(2) {
                            let bioCenter = coords[2]
                            let bubbleCount = Int(5.0 * aeration) + 4
                            for b in 0..<bubbleCount {
                                let seed = Double(b) * 1.37
                                let rise = (t * (0.55 * aeration) + seed).truncatingRemainder(dividingBy: 1.0)
                                let bx = bioCenter.x + CGFloat(sin(seed * 4.1 + t) * Double(cardW) * 0.34)
                                let by = bioCenter.y + cardH * 0.32 - CGFloat(rise * Double(cardH) * 0.72)
                                let br: CGFloat = compact ? 1.8 : 2.3
                                let rect = CGRect(x: bx - br, y: by - br, width: br * 2, height: br * 2)
                                context.fill(Path(ellipseIn: rect), with: .color(Color(hex: 0x67E8F9).opacity(0.62 * (1.0 - rise))))
                            }
                        }
                    }
                }
                .allowsHitTesting(false)

                // 2. 6 大工艺池交互卡片完全在 TimelineView 之外，零逐帧重绘，点击 0ms 响应！
                ForEach(Array(store.stages.enumerated()), id: \.element.id) { idx, snap in
                    if coords.indices.contains(idx) {
                        DigitalPlantStageCard(
                            snap: snap,
                            compact: compact,
                            width: cardW,
                            height: cardH,
                            onTap: { onTapStage(snap) }
                        )
                        .position(coords[idx])
                    }
                }
            }
        }
    }

    private func stageCenters(width: CGFloat, height: CGFloat) -> [CGPoint] {
        if compact {
            let cols: [CGFloat] = [width * 0.17, width * 0.50, width * 0.83]
            let rows: [CGFloat] = [height * 0.27, height * 0.73]
            return [
                CGPoint(x: cols[0], y: rows[0]),
                CGPoint(x: cols[1], y: rows[0]),
                CGPoint(x: cols[2], y: rows[0]),
                CGPoint(x: cols[2], y: rows[1]),
                CGPoint(x: cols[1], y: rows[1]),
                CGPoint(x: cols[0], y: rows[1])
            ]
        } else {
            let cols: [CGFloat] = [width * 0.265, width * 0.735]
            let rows: [CGFloat] = [height * 0.17, height * 0.50, height * 0.83]
            return [
                CGPoint(x: cols[0], y: rows[0]),
                CGPoint(x: cols[1], y: rows[0]),
                CGPoint(x: cols[1], y: rows[1]),
                CGPoint(x: cols[0], y: rows[1]),
                CGPoint(x: cols[0], y: rows[2]),
                CGPoint(x: cols[1], y: rows[2])
            ]
        }
    }

    private func pointOnSegment(from a: CGPoint, to b: CGPoint, t: Double) -> CGPoint {
        let u = CGFloat(t)
        if abs(a.y - b.y) < 10 {
            return CGPoint(x: a.x + (b.x - a.x) * u, y: a.y + (b.y - a.y) * u)
        }
        let midY = (a.y + b.y) * 0.5
        let c1 = CGPoint(x: a.x, y: midY)
        let c2 = CGPoint(x: b.x, y: midY)
        let inv = 1 - u
        let x = inv * inv * inv * a.x + 3 * inv * inv * u * c1.x + 3 * inv * u * u * c2.x + u * u * u * b.x
        let y = inv * inv * inv * a.y + 3 * inv * inv * u * c1.y + 3 * inv * u * u * c2.y + u * u * u * b.y
        return CGPoint(x: x, y: y)
    }
}

private struct DigitalPlantStageCard: View {
    let snap: DigitalPlantStageSnapshot
    let compact: Bool
    let width: CGFloat
    let height: CGFloat
    let onTap: () -> Void
    @State private var pulseHigh = false

    var body: some View {
        let accent: Color = snap.hasAlarm ? Color(hex: 0xF87171) : snap.stage.baseColor
        Button {
            Haptics.selection()
            onTap()
        } label: {
            VStack(alignment: .leading, spacing: compact ? 2 : 4) {
                HStack(spacing: 4) {
                    Image(systemName: snap.stage.icon)
                        .font(.system(size: compact ? 10.5 : 13, weight: .bold))
                        .foregroundStyle(accent)
                    Text(snap.stage.title)
                        .font(.system(size: compact ? 11 : 13, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 2)
                    Circle()
                        .fill(snap.hasAlarm ? Color(hex: 0xEF4444) : Color(hex: 0x34D399))
                        .frame(width: 6, height: 6)
                }

                if let top = snap.headlineMetric {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(top.name)
                            .font(.system(size: compact ? 9 : 10.5))
                            .foregroundStyle(.white.opacity(0.68))
                            .lineLimit(1)
                        Text(top.valueText.isEmpty ? "—" : PlantReadingValue.displayValue(top.valueText))
                            .font(.system(size: compact ? 12 : 14.5, weight: .bold).monospacedDigit())
                            .foregroundStyle(top.isExceeded ? Color(hex: 0xFCA5A5) : .white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.72)
                    }
                } else {
                    Text(snap.stage.subtitle)
                        .font(.system(size: compact ? 9 : 10.5))
                        .foregroundStyle(.white.opacity(0.62))
                        .lineLimit(2)
                }

                if !compact && snap.metrics.count > 1 {
                    let second = snap.metrics[1]
                    HStack(spacing: 4) {
                        Text(second.name)
                            .font(.system(size: 9.5))
                            .foregroundStyle(.white.opacity(0.62))
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        Text(second.valueText.isEmpty ? "—" : PlantReadingValue.displayValue(second.valueText))
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .foregroundStyle(second.isExceeded ? Color(hex: 0xFCA5A5) : Color(hex: 0xBAE6FD))
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, compact ? 7 : 10)
            .padding(.vertical, compact ? 6 : 8)
            .frame(width: width, height: height, alignment: .topLeading)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: compact ? 11 : 14, style: .continuous)
                        .fill(Color(hex: 0x0F1C34).opacity(0.88))
                    RoundedRectangle(cornerRadius: compact ? 11 : 14, style: .continuous)
                        .fill(accent.opacity(snap.hasAlarm ? (pulseHigh ? 0.28 : 0.14) : 0.10))
                }
            )
            .overlay(
                RoundedRectangle(cornerRadius: compact ? 11 : 14, style: .continuous)
                    .strokeBorder(accent.opacity(snap.hasAlarm ? (pulseHigh ? 0.95 : 0.45) : 0.42), lineWidth: snap.hasAlarm ? 1.5 : 0.9)
            )
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
        .onAppear {
            if snap.hasAlarm {
                withAnimation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true)) {
                    pulseHigh = true
                }
            }
        }
        .onChange(of: snap.hasAlarm) { active in
            if active {
                withAnimation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true)) {
                    pulseHigh = true
                }
            } else {
                pulseHigh = false
            }
        }
    }
}

// MARK: - 活体数字水厂独立全屏页面（含 24 小时时光回放）

struct DigitalPlantScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = DigitalPlantStore()

    private struct CurveTarget: Identifiable {
        let id: String
        let name: String
    }

    @State private var selectedStage: DigitalPlantStageSnapshot? = nil
    @State private var curveTarget: CurveTarget? = nil
    @State private var showVideo = false
    @State private var showEquipment = false
    @State private var showCommandCenter = false
    @State private var aiContext: AICopilotContext? = nil

    private static let replayClockFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(hex: 0x061024), Color(hex: 0x091A36), Color(hex: 0x050C1B)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar

                if store.loading && store.updatedAt == nil {
                    Spacer()
                    ProgressView("正在构建数字孪生水厂…")
                        .tint(Color(hex: 0x38BDF8))
                        .foregroundStyle(.white.opacity(0.85))
                    Spacer()
                } else {
                    statusRibbon

                    DigitalPlantFlowCanvas(store: store, compact: false) { stage in
                        selectedStage = stage
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 8)

                    if let replayErr = store.replayError {
                        Text(replayErr)
                            .font(.caption)
                            .foregroundStyle(Color(hex: 0xFCA5A5))
                            .padding(.horizontal, 16)
                            .padding(.bottom, 4)
                    }

                    bottomTimeLapseDock
                }
            }
        }
        .preferredColorScheme(.dark)
        .hideSystemNavBar()
        .task(id: app.unit) {
            await store.load(unit: app.unit)
        }
        .onDisappear { store.stopTimeLapse() }
        .sheet(item: $selectedStage) { snap in
            stageDetailSheet(snap)
        }
        .sheet(item: $aiContext) { ctx in
            AICopilotSheet(context: ctx)
        }
        .push(item: $curveTarget) { t in
            PointHistoryScreen(pointId: t.id, pointName: t.name)
        }
        .push(isPresented: $showVideo) {
            VideoCatalogScreen()
        }
        .push(isPresented: $showEquipment) {
            EquipmentSearchScreen()
        }
        .fullScreenCover(isPresented: $showCommandCenter) {
            CommandCenterScreen().environmentObject(app)
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            HeaderGlassCircleButton(systemName: "chevron.left", accessibilityLabel: "返回", fontSize: 16) {
                store.stopTimeLapse()
                dismiss()
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text("活体数字水厂")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(store.replayActive ? "时光回放" : "实时孪生")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(store.replayActive ? Color.black : Color(hex: 0x38BDF8))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            store.replayActive ? Color(hex: 0xFBBF24) : Color(hex: 0x38BDF8).opacity(0.18),
                            in: Capsule()
                        )
                }
                Text(app.unitName)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(1)
            }
            Spacer(minLength: 4)

            Button {
                Haptics.selection()
                showCommandCenter = true
            } label: {
                HeaderGlassPill {
                    HStack(spacing: 3) {
                        Image(systemName: "rectangle.on.rectangle.angled")
                            .font(.caption2.weight(.semibold))
                        Text("大屏")
                            .font(.caption.weight(.semibold))
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                }
                .frame(minHeight: 40)
            }
            .buttonStyle(.plain)

            HeaderGlassCircleButton(systemName: "arrow.clockwise", accessibilityLabel: "刷新", fontSize: 15) {
                Task { await store.load(unit: app.unit) }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }

    private var statusRibbon: some View {
        HStack(spacing: 10) {
            HStack(spacing: 5) {
                Circle()
                    .fill(store.currentEffluentHealthy ? Color(hex: 0x34D399) : Color(hex: 0xF87171))
                    .frame(width: 7, height: 7)
                Text(store.currentEffluentHealthy ? "出水国标达标" : "发现超标/告警池体")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(store.currentEffluentHealthy ? Color(hex: 0x6EE7B7) : Color(hex: 0xFCA5A5))
            }
            Spacer()
            Text("点击任意工艺池可钻取曲线 / 监控 / AI 诊断")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.62))
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    private var bottomTimeLapseDock: some View {
        VStack(spacing: 8) {
            if store.replayActive {
                HStack(spacing: 10) {
                    Button {
                        Haptics.selection()
                        store.toggleReplayPlayPause()
                    } label: {
                        Image(systemName: store.replayPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(width: 34, height: 34)
                            .background(Color(hex: 0xFBBF24), in: Circle())
                    }
                    .buttonStyle(.plain)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("24h 时光回放 · \(Self.replayClockFmt.string(from: store.replayTimestamp))")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(Color(hex: 0xFDE68A))
                            Spacer()
                            Text("已同步 \(store.replaySeriesCount) 路曲线")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.65))
                        }
                        Slider(
                            value: Binding(
                                get: { store.replayProgress },
                                set: { store.scrubReplay(to: $0) }
                            ),
                            in: 0...1
                        )
                        .tint(Color(hex: 0xFBBF24))
                    }

                    Button {
                        Haptics.selection()
                        store.replaySpeed = store.replaySpeed >= 4 ? 1 : (store.replaySpeed * 2)
                    } label: {
                        Text("\(Int(store.replaySpeed))×")
                            .font(.caption.weight(.bold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        Haptics.selection()
                        store.stopTimeLapse()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 28, height: 28)
                            .background(Color.white.opacity(0.12), in: Circle())
                    }
                    .buttonStyle(.plain)
                }
            } else {
                HStack(spacing: 10) {
                    Button {
                        Haptics.light()
                        Task { await store.toggleTimeLapse(unit: app.unit) }
                    } label: {
                        HStack(spacing: 6) {
                            if store.replayLoading {
                                ProgressView().tint(.black).scaleEffect(0.8)
                            } else {
                                Image(systemName: "clock.arrow.2.circlepath")
                                    .font(.subheadline.weight(.bold))
                            }
                            Text(store.replayLoading ? "正在拉取24h曲线…" : "24小时时光回放 ▶")
                                .font(.subheadline.weight(.bold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.82)
                        }
                        .padding(.horizontal, 10)
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity, minHeight: 42)
                        .background(
                            LinearGradient(colors: [Color(hex: 0x38BDF8), Color(hex: 0x34D399)], startPoint: .leading, endPoint: .trailing),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.97))
                    .disabled(store.replayLoading)

                    Button {
                        Haptics.selection()
                        openPlantAICopilot()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "sparkles")
                                .font(.subheadline.weight(.bold))
                            Text("AI 体检")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .frame(height: 42)
                        .background(Color(hex: 0x4F46E5), in: Capsule())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(hex: 0x0B152A).opacity(0.95))
        .overlay(alignment: .top) { Rectangle().fill(Color.white.opacity(0.10)).frame(height: 0.6) }
    }

    private func stageDetailSheet(_ snap: DigitalPlantStageSnapshot) -> some View {
        StackNavigation {
            List {
                Section("实时工艺指标（点击任意测点查曲线）") {
                    if snap.metrics.isEmpty {
                        Text("该工艺段暂未映射到独立测点").foregroundStyle(.secondary)
                    }
                    ForEach(snap.metrics) { m in
                        Button {
                            guard !m.pointId.isEmpty else { return }
                            let target = CurveTarget(id: m.pointId, name: m.name)
                            selectedStage = nil
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.34) {
                                curveTarget = target
                            }
                        } label: {
                            HStack {
                                PlantReadingIcon(name: m.name, size: 26)
                                Text(m.name)
                                    .font(.subheadline)
                                    .foregroundStyle(C.text)
                                Spacer()
                                PlantReadingValue(
                                    name: m.name,
                                    value: m.valueText,
                                    digital: m.digital,
                                    valueColor: m.isExceeded ? C.dangerRed : C.text
                                )
                                if !m.pointId.isEmpty {
                                    Image(systemName: "chevron.right")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }

                Section("直达现场工具") {
                    Button {
                        selectedStage = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.34) {
                            showVideo = true
                        }
                    } label: {
                        Label("查看厂区视频监控", systemImage: "video.fill")
                    }
                    Button {
                        selectedStage = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.34) {
                            showEquipment = true
                        }
                    } label: {
                        Label("查询工艺段机电设备", systemImage: "wrench.and.screwdriver.fill")
                    }
                    Button {
                        let summary = snap.metrics.map { "\($0.name): \($0.valueText)" }.joined(separator: "；")
                        let ctx = AICopilotContext(
                            unitId: app.unit,
                            plantName: app.unitName,
                            sceneTitle: "\(snap.stage.title) · AI 诊断",
                            structuredData: "厂区：\(app.unitName)\n工艺段：\(snap.stage.title)（\(snap.stage.subtitle)）\n实时数据：\(summary.isEmpty ? "暂无明细" : summary)",
                            quickActions: [
                                AIQuickAction(title: "本工艺段健康评估", icon: "stethoscope", prompt: "请分析该工艺段当前运行状态是否存在隐患，给出操作微调建议。"),
                                AIQuickAction(title: "节能与加药优化", icon: "bolt.fill", prompt: "针对当前工艺段实测数据，提出曝气/加药/回流节能优化建议。")
                            ],
                            autoRunActionIndex: 0
                        )
                        selectedStage = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.34) {
                            aiContext = ctx
                        }
                    } label: {
                        Label("AI 诊断「\(snap.stage.title)」", systemImage: "sparkles")
                    }
                }
            }
            .navigationTitle(snap.stage.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { selectedStage = nil }
                }
            }
        }
    }

    private func openPlantAICopilot() {
        let health = AIOfflineRuleAnalyzer.analyzePlantReadings(plantName: app.unitName, readings: store.allReadings)
        aiContext = AICopilotContext(
            unitId: app.unit,
            plantName: app.unitName,
            sceneTitle: "数字水厂全工艺链 AI 诊断",
            structuredData: health.structuredSummary,
            offlinePreviewText: health.exceeded.isEmpty ? "本机国标初筛：全部核心出水指标处于一级 A 达标范围内。" : "超标预警：" + health.exceeded.joined(separator: "；"),
            quickActions: [
                AIQuickAction(title: "全厂工艺链体检", icon: "waveform.path.ecg", prompt: "请结合从进水泵房到总排口的全部工艺段数据，做一次全流程工艺链健康体检并指出瓶颈环节。"),
                AIQuickAction(title: "60秒语音厂情早报", icon: "speaker.wave.2.fill", prompt: "请用口语化播音风格生成一段约150字的《今日厂情早报》，包含进出水关键指标、风险提醒与本班重点。", autoSpeak: true)
            ],
            autoRunActionIndex: 0
        )
    }
}
