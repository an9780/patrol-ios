import SwiftUI

private struct ProductionBoardPayloadError: LocalizedError {
    var errorDescription: String? { "看板数据格式异常，请稍后重试" }
}

enum ProductionBoardKind: String, CaseIterable, Identifiable {
    case overview = "运行概况"
    case flow = "水量统计"
    case quality = "出水水质"

    var id: Self { self }

    var path: String {
        let name: String
        switch self {
        case .overview: name = "monitorInfo4Visual"
        case .flow: name = "runInfo4Visual"
        case .quality: name = "getWaterInfo4VisualByFile"
        }
        return "SIPAIIS_DataCenter/zone/\(name).do"
    }

    @MainActor
    func fetch(unit: String, from: String, through: String) async throws -> [ProductionBoardGroup] {
        var fields = ["unitId": unit]
        let response: Any
        switch self {
        case .overview:
            response = try await Net.shared.getQuery(path, fields)
        case .flow:
            fields["stdt"] = from
            fields["eddt"] = through
            response = try await Net.shared.getQuery(path, fields)
        case .quality:
            response = try await Net.shared.query(path, fields)
        }
        return try ProductionBoardGroup.decode(response, kind: self)
    }
}

struct ProductionBoardGroup: Identifiable, Codable, Sendable {
    let id: Int
    let title: String
    let rows: [Row]

    struct Row: Identifiable, Codable, Sendable {
        let id: Int
        let label: String
        let value: String
        var pointID: String? = nil
    }

    private static func values(_ data: [String: Any], fields: [(String, String)]) -> [Row] {
        fields.enumerated().compactMap { index, field in
            let value = PlantReadingValue.clean(Net.str(data, field.0))
            guard !value.isEmpty else { return nil }
            return Row(id: index, label: field.1, value: PlantReadingValue.displayValue(value))
        }
    }

    static func decode(_ response: Any, kind: ProductionBoardKind) throws -> [Self] {
        let envelope = Net.dict(response)
        let code = Net.str(envelope, "code")
        guard code.isEmpty || code == "1" else {
            throw APIError.message(Net.message(response, fallback: "看板数据读取失败"))
        }
        let packed = envelope["result"] ?? envelope["data"] ?? response
        let payload: Any
        if let string = packed as? String,
           let decoded = try? JSONSerialization.jsonObject(with: Data(string.utf8), options: .fragmentsAllowed) {
            payload = decoded
        } else {
            payload = packed
        }
        if payload is NSNull { return [] }
        switch kind {
        case .overview:
            guard let rows = Net.objectRows(payload) else { break }
            return rows.enumerated().compactMap { index, row in
                let metrics = values(row, fields: [("dsnum", "设计规模"), ("rate", "负荷率"),
                                                   ("yesterdayFlow", "昨日水量"), ("flow", "实时流量")])
                guard !metrics.isEmpty else { return nil }
                return Self(id: index, title: Net.str(row, "name"), rows: metrics)
            }
        case .flow:
            let row: [String: Any]
            if let dict = payload as? [String: Any] {
                row = dict
            } else if let arr = Net.objectRows(payload) {
                if arr.isEmpty { return [] }
                guard arr.count == 1 else { break }
                row = arr[0]
            } else {
                break
            }
            let fields = [("instantaneousFlow", "瞬时流量"), ("yesterdayFlow", "昨日水量"), ("monFlow", "本月累计水量")]
            if row.isEmpty { return [] }
            guard fields.contains(where: { row[$0.0] != nil }) else { break }
            let metrics = values(row, fields: fields).map { metric in
                var result = metric
                let key = fields[metric.id].0
                if key != "yesterdayFlow" {
                    let candidates = [key + "Id", key + "ID", key + "MPointId", key + "MpointId"]
                    let id = candidates.lazy
                        .map { PlantReadingValue.clean(Net.str(row, $0)) }
                        .first { !$0.isEmpty } ?? ""
                    if !id.isEmpty { result.pointID = id }
                }
                return result
            }
            guard !metrics.isEmpty else { return [] }
            return [Self(id: 0, title: "水量概况", rows: metrics)]
        case .quality:
            guard let groups = Net.objectRows(Net.dict(payload)["data"] ?? payload) else { break }
            var result: [Self] = []
            for group in groups {
                let title = Net.str(group, "title")
                for plant in Net.array(group, key: "biz") {
                    let metrics = values(plant, fields: [("OUTCOD", "出水 COD"), ("OUTIF", "出水流量"),
                                                          ("OUTNH4N", "出水氨氮"), ("OUTPH", "出水 pH"),
                                                          ("OUTTN", "出水总氮"), ("OUTTP", "出水总磷")])
                    guard !metrics.isEmpty else { continue }
                    let name = Net.str(plant, "bizName")
                    let heading = [title, name].filter { !$0.isEmpty }.joined(separator: " · ")
                    result.append(Self(id: result.count, title: heading, rows: metrics))
                }
            }
            return result
        }
        throw ProductionBoardPayloadError()
    }

    static func snapshot(_ readings: [HomePlantReadings.Category: [HomePlantReadings.Reading]],
                         kind: ProductionBoardKind) -> [Self] {
        let flows = readings[.flow] ?? []
        let outflowQuality = (readings[.quality] ?? []).filter { $0.name.contains("出水") }
        let values: [(String, [HomePlantReadings.Reading])]
        switch kind {
        case .overview: values = [("当前水量", flows), ("当前出水水质", outflowQuality)]
        case .flow: values = [("当前水量", flows)]
        case .quality: values = [("当前出水水质", outflowQuality)]
        }
        return values.enumerated().compactMap { index, entry in
            let rows = entry.1.filter { !$0.value.isEmpty }.enumerated().map { offset, reading in
                let pointID = PlantReadingValue.clean(reading.pointId)
                return Row(id: offset,
                           label: reading.name,
                           value: PlantReadingValue.displayValue(reading.value),
                           pointID: pointID.isEmpty ? nil : pointID)
            }
            guard !rows.isEmpty else { return nil }
            return Self(id: index, title: entry.0, rows: rows)
        }
    }

    static func enrichFlowGroups(_ groups: [Self], with flowReadings: [HomePlantReadings.Reading]) -> [Self] {
        let validFlows = flowReadings.filter { !PlantReadingValue.clean($0.pointId).isEmpty || !$0.value.isEmpty }
        guard !validFlows.isEmpty else { return groups }

        func matchedPointID(for label: String) -> String? {
            let candidates = validFlows.filter { !PlantReadingValue.clean($0.pointId).isEmpty }
            if label.contains("累计") {
                return candidates.first(where: { $0.name.contains("出水") && $0.name.contains("累计") })?.pointId
                    ?? candidates.first(where: { $0.name.contains("累计") })?.pointId
            }
            if label.contains("瞬时") || label.contains("实时") {
                return candidates.first(where: { $0.name.contains("出水") && $0.name.contains("瞬时") })?.pointId
                    ?? candidates.first(where: { $0.name.contains("瞬时") })?.pointId
                    ?? candidates.first(where: { $0.name.contains("流量") && !$0.name.contains("累计") })?.pointId
            }
            return nil
        }

        var enriched = groups.map { group in
            let updatedRows = group.rows.map { row -> Row in
                guard row.pointID == nil, let matched = matchedPointID(for: row.label) else { return row }
                var copy = row
                copy.pointID = matched
                return copy
            }
            return Self(id: group.id, title: group.title, rows: updatedRows)
        }

        let pointRows = validFlows.enumerated().map { offset, reading in
            let pid = PlantReadingValue.clean(reading.pointId)
            return Row(id: offset,
                       label: reading.name,
                       value: reading.value.isEmpty ? "—" : PlantReadingValue.displayValue(reading.value),
                       pointID: pid.isEmpty ? nil : pid)
        }
        if !pointRows.isEmpty && !enriched.contains(where: { $0.title == "当前水量" || $0.title == "厂区水量测点" }) {
            enriched.append(Self(id: (enriched.map(\.id).max() ?? 0) + 1, title: "厂区水量测点", rows: pointRows))
        }
        return enriched
    }

    struct FlowPointCandidate: Equatable, Sendable {
        let pointID: String
        let name: String
        let unit: String
        let isTotalizer: Bool
    }

    struct PeriodFlowCalculation: Equatable, Sendable {
        let volume: Double
        let startReading: Double?
        let endReading: Double?
        let startTime: Date
        let endTime: Date
        let sampleCount: Int
        let isEstimatedFromInstantFlow: Bool
    }

    /// 优先挑选厂区真实总累计水量表底测点，次选累计测点，最后回退到出水瞬时流量做梯形积分。
    static func pickPeriodFlowPoint(from groups: [Self]) -> FlowPointCandidate? {
        let prioritizedGroups = groups.sorted { a, b in
            let aIsPointList = (a.title == "厂区水量测点" || a.title == "当前水量")
            let bIsPointList = (b.title == "厂区水量测点" || b.title == "当前水量")
            if aIsPointList != bIsPointList { return aIsPointList }
            return a.id < b.id
        }
        let rows = prioritizedGroups.flatMap(\.rows).compactMap { row -> (id: String, label: String, unit: String)? in
            let pid = PlantReadingValue.clean(row.pointID ?? "")
            guard !pid.isEmpty else { return nil }
            let unit = PlantReadingValue.splitNumberAndUnit(row.value).unit
            return (pid, row.label, unit)
        }
        guard !rows.isEmpty else { return nil }

        let resetPeriodWords = ["今日", "昨日", "当日", "日累计", "本月", "当月", "月累计", "年累计"]
        func isResettingCounter(_ label: String) -> Bool {
            resetPeriodWords.contains { label.contains($0) }
        }

        if let outTotal = rows.first(where: { $0.label.contains("出水") && $0.label.contains("累计") && !isResettingCounter($0.label) }) {
            return FlowPointCandidate(pointID: outTotal.id, name: outTotal.label, unit: outTotal.unit.isEmpty ? "m³" : outTotal.unit, isTotalizer: true)
        }
        if let anyTotal = rows.first(where: { $0.label.contains("总累计") && !isResettingCounter($0.label) }) {
            return FlowPointCandidate(pointID: anyTotal.id, name: anyTotal.label, unit: anyTotal.unit.isEmpty ? "m³" : anyTotal.unit, isTotalizer: true)
        }
        if let anyCum = rows.first(where: { $0.label.contains("累计") && !isResettingCounter($0.label) }) {
            return FlowPointCandidate(pointID: anyCum.id, name: anyCum.label, unit: anyCum.unit.isEmpty ? "m³" : anyCum.unit, isTotalizer: true)
        }
        if let anyLabeledCum = rows.first(where: { $0.label.contains("累计") }) {
            return FlowPointCandidate(pointID: anyLabeledCum.id, name: anyLabeledCum.label, unit: anyLabeledCum.unit.isEmpty ? "m³" : anyLabeledCum.unit, isTotalizer: true)
        }
        if let outInstant = rows.first(where: { $0.label.contains("出水") && ($0.label.contains("瞬时") || $0.label.contains("流量")) }) {
            return FlowPointCandidate(pointID: outInstant.id, name: outInstant.label, unit: outInstant.unit.isEmpty ? "m³/h" : outInstant.unit, isTotalizer: false)
        }
        if let anyInstant = rows.first(where: { $0.label.contains("瞬时") || $0.label.contains("流量") }) {
            return FlowPointCandidate(pointID: anyInstant.id, name: anyInstant.label, unit: anyInstant.unit.isEmpty ? "m³/h" : anyInstant.unit, isTotalizer: false)
        }
        return nil
    }

    /// 累计表底单调正向差值计算：自动过滤通讯断线造成的孤立 0 值跌落与单点异常尖峰，避免负数或虚高。
    static func computeTotalizerVolume(samples rawSamples: [(date: Date, value: Double)]) -> PeriodFlowCalculation? {
        let finite = rawSamples
            .filter { $0.value.isFinite }
            .sorted { $0.date < $1.date }
        guard !finite.isEmpty else { return nil }
        let positives = finite.filter { $0.value > 0 }
        let cleaned = positives.isEmpty ? finite : positives
        guard let first = cleaned.first, let last = cleaned.last else { return nil }
        if cleaned.count == 1 {
            return PeriodFlowCalculation(
                volume: 0,
                startReading: first.value,
                endReading: last.value,
                startTime: first.date,
                endTime: last.date,
                sampleCount: 1,
                isEstimatedFromInstantFlow: false
            )
        }
        var filtered: [(date: Date, value: Double)] = []
        filtered.reserveCapacity(cleaned.count)
        for i in cleaned.indices {
            let cur = cleaned[i]
            if i > 0 && i + 1 < cleaned.count {
                let prev = cleaned[i - 1]
                let next = cleaned[i + 1]
                // 过滤孤立单点向上毛刺（如表底瞬间多一位数后下一条恢复正常）
                if cur.value > prev.value && next.value < cur.value && next.value >= prev.value {
                    let spikeDelta = cur.value - prev.value
                    let normalDelta = max(100.0, next.value - prev.value)
                    if spikeDelta > normalDelta * 10.0 {
                        continue
                    }
                }
            }
            filtered.append(cur)
        }
        guard let startPt = filtered.first, let endPt = filtered.last else { return nil }
        var total = 0.0
        for i in 1..<filtered.count {
            let diff = filtered[i].value - filtered[i - 1].value
            if diff > 0 {
                total += diff
            }
        }
        return PeriodFlowCalculation(
            volume: total,
            startReading: startPt.value,
            endReading: endPt.value,
            startTime: startPt.date,
            endTime: endPt.date,
            sampleCount: filtered.count,
            isEstimatedFromInstantFlow: false
        )
    }

    /// 瞬时流量梯形积分估算时段水量（当厂区无累计表底测点时兜底）。
    static func computeIntegratedInstantFlow(samples rawSamples: [(date: Date, value: Double)], unit: String) -> PeriodFlowCalculation? {
        let valid = rawSamples
            .filter { $0.value.isFinite && $0.value >= 0 }
            .sorted { $0.date < $1.date }
        guard let first = valid.first, let last = valid.last, valid.count >= 2 else { return nil }
        let normalizedUnit = unit.lowercased().replacingOccurrences(of: " ", with: "")
        let perHourFactor: Double
        if normalizedUnit.contains("l/s") {
            perHourFactor = 3.6
        } else if normalizedUnit.contains("/s") {
            perHourFactor = 3600.0
        } else if normalizedUnit.contains("/min") || normalizedUnit.contains("/m") && !normalizedUnit.contains("m³") && !normalizedUnit.contains("m3") {
            perHourFactor = 60.0
        } else {
            perHourFactor = 1.0 // 默认 m³/h
        }
        var total = 0.0
        for i in 1..<valid.count {
            let dtHours = valid[i].date.timeIntervalSince(valid[i - 1].date) / 3600.0
            guard dtHours > 0, dtHours <= 6.0 else { continue }
            let avgFlowPerHour = 0.5 * (valid[i - 1].value + valid[i].value) * perHourFactor
            total += avgFlowPerHour * dtHours
        }
        return PeriodFlowCalculation(
            volume: total,
            startReading: nil,
            endReading: nil,
            startTime: first.date,
            endTime: last.date,
            sampleCount: valid.count,
            isEstimatedFromInstantFlow: true
        )
    }
}

struct ProductionBoardScreen: View {
    var embedded = false
    var isTabActive: Bool = true

    private struct BoardCacheEntry: Codable {
        let groups: [ProductionBoardGroup]
        let snapshot: Bool
    }

    private struct HistoryTarget: Identifiable {
        let id = UUID()
        let pointID: String
        let label: String
        let unit: String
        let interval: DateInterval?
    }

    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private enum FlowDatePreset: String, CaseIterable, Identifiable {
        case thisMonth = "本月"
        case days7 = "近7天"
        case days3 = "近3天"
        case today = "今日"
        case custom = "自定义"
        var id: String { rawValue }
    }

    private struct PeriodFlowStats: Equatable {
        let pointID: String
        let pointName: String
        let fromDay: String
        let throughDay: String
        let dayCount: Int
        let totalVolume: Double
        let dailyAverage: Double
        let startReading: Double?
        let endReading: Double?
        let startTime: Date
        let endTime: Date
        let sampleCount: Int
        let isEstimatedFromInstantFlow: Bool
    }

    @ObservedObject private var limitStore = SCADALimitStore.shared
    @State private var kind = ProductionBoardKind.overview
    @State private var flowDatePreset: FlowDatePreset = .thisMonth
    @State private var start = DateRangeBar.calendar.dateInterval(of: .month, for: Date())?.start ?? Date()
    @State private var end = Date()
    @State private var groups: [ProductionBoardGroup] = []
    @State private var loading = false
    @State private var message: String?
    @State private var snapshot = false
    @State private var loadID = UUID()
    @State private var selectedHistory: HistoryTarget?
    @State private var lastLoadedKey = ""
    @State private var periodFlowStats: PeriodFlowStats?
    @State private var loadingPeriodFlow = false
    @State private var periodFlowError: String?
    @State private var periodFlowEmpty = false
    @State private var periodFlowLoadID = UUID()
    @State private var periodFlowRetryNonce = 0
    @State private var periodFlowCache: [String: PeriodFlowStats] = [:]
    @State private var showUnitPicker = false

    var body: some View {
        VStack(spacing: 0) {
            if embedded {
                BlueHeader(title: "生产监视", leading: app.orgUnits.count > 1 ? AnyView(unitSwitchMenu) : nil)
            } else {
                BlueHeader(title: "生产看板", back: { dismiss() })
            }
            MonitoringTabs(
                titles: ProductionBoardKind.allCases.map(\.rawValue),
                selection: Binding(
                    get: { ProductionBoardKind.allCases.firstIndex(of: kind) ?? 0 },
                    set: { idx in
                        if ProductionBoardKind.allCases.indices.contains(idx) {
                            kind = ProductionBoardKind.allCases[idx]
                        }
                    }
                ),
                accessibilityTitle: "看板类型"
            )
            if kind == .flow && !app.isAggregateUnit {
                VStack(spacing: 4) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(FlowDatePreset.allCases) { preset in
                                let selected = flowDatePreset == preset
                                Button {
                                    Haptics.selection()
                                    applyFlowDatePreset(preset)
                                } label: {
                                    HStack(spacing: 3) {
                                        if preset == .custom {
                                            Image(systemName: "calendar")
                                                .font(.system(size: 10.5, weight: .semibold))
                                        }
                                        Text(preset.rawValue)
                                            .font(.caption.weight(selected ? .semibold : .medium))
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                    .foregroundStyle(selected ? .white : C.bodyText)
                                    .padding(.horizontal, 11)
                                    .frame(minHeight: 30)
                                    .liquidGlassChip(selected: selected, tint: C.bar, unselectedFill: C.surface)
                                    .frame(minHeight: 38)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
                            }
                        }
                        .padding(.horizontal, 12)
                    }
                    if flowDatePreset == .custom {
                        DateRangeBar(start: $start, end: $end, includesTime: false)
                            .onChange(of: start) { _ in validateDateRangeIfFlow() }
                            .onChange(of: end) { _ in validateDateRangeIfFlow() }
                    }
                }
                .padding(.bottom, 4)
            }
            PullRefreshScrollView(
                softEdges: .vertical,
                refresh: {
                    await load(quiet: !groups.isEmpty, forceRefresh: true)
                    if kind == .flow && !app.isAggregateUnit {
                        await loadPeriodFlow(forceRefresh: true)
                    }
                }
            ) {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if !app.unit.isEmpty {
                        HStack(spacing: 10) {
                            AdaptiveIconBadge(
                                content: .symbol(app.isAggregateUnit ? "building.2.fill" : "building.fill"),
                                accent: C.barAccent,
                                size: 34,
                                cornerRatio: 0.28
                            )
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.isAggregateUnit ? "当前管辖单位" : "当前厂区")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                HStack(spacing: 6) {
                                    Text(app.unitName)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(C.text)
                                        .lineLimit(1)
                                    if let badge = app.currentOrgUnit?.levelBadge, app.isAggregateUnit {
                                        Text(badge)
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(C.barAccent)
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(C.barAccent.opacity(0.14), in: Capsule())
                                    }
                                }
                            }
                            Spacer(minLength: 4)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                    }

                    if kind == .flow && !app.isAggregateUnit && !app.unit.isEmpty {
                        periodFlowCard
                    }

                    let currentTaskKey = "\(app.unit)|\(kind.rawValue)|\(app.foregroundRefresh)"
                    let showInitialLoading = (loading || (lastLoadedKey != currentTaskKey && message == nil)) && groups.isEmpty
                    if showInitialLoading {
                        WorkOrderSkeletonList(count: 3, horizontalPadding: 0, topPadding: 2)
                    } else if let message {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(message)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            Button("重试") { Task { await load() } }
                                .buttonStyle(.bordered)
                                .tint(C.barAccent)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                    } else if !loading && groups.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(kind == .flow ? "当前厂区暂无水量数据" : "当前厂区暂无\(kind.rawValue)数据")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            Button("重试") { Task { await load() } }
                                .buttonStyle(.bordered)
                                .tint(C.barAccent)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                    }

                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: 6) {
                            if !group.title.isEmpty {
                                Text(group.title)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 4)
                            }
                            VStack(spacing: 0) {
                                ForEach(Array(group.rows.enumerated()), id: \.element.id) { idx, row in
                                    let displayRow = formattedBoardRow(row)
                                    let violation = limitStore.evaluate(
                                        valueText: displayRow.value,
                                        digital: false,
                                        pointID: displayRow.pointID ?? "",
                                        name: displayRow.label
                                    )
                                    let extractedUnit = PlantReadingValue.splitNumberAndUnit(displayRow.value).unit
                                    let rowContent = boardRowContent(row: displayRow, violation: violation, clickable: displayRow.pointID != nil)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 4)
                                        .background(violation != nil ? C.dangerRed.opacity(colorScheme == .dark ? 0.15 : 0.08) : Color.clear)
                                    Group {
                                        if let pointID = displayRow.pointID {
                                            Button {
                                                Haptics.selection()
                                                let iv = kind == .flow ? historyInterval : nil
                                                if embedded {
                                                    app.pushRootView {
                                                        PointHistoryScreen(pointId: pointID, pointName: displayRow.label, unit: extractedUnit, initialInterval: iv)
                                                    }
                                                } else {
                                                    selectedHistory = HistoryTarget(
                                                        pointID: pointID,
                                                        label: displayRow.label,
                                                        unit: extractedUnit,
                                                        interval: iv
                                                    )
                                                }
                                            } label: {
                                                rowContent
                                            }
                                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.99))
                                        } else {
                                            rowContent
                                        }
                                    }
                                    if idx + 1 < group.rows.count {
                                        Divider().padding(.leading, 48)
                                    }
                                }
                            }
                            .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                        }
                    }

                    if kind == .flow && !loading && !groups.isEmpty {
                        let hasHistoryPoints = groups.flatMap(\.rows).contains { $0.pointID != nil }
                        if !hasHistoryPoints {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("历史曲线")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 4)
                                Text("暂未配置可查看历史曲线的水量测点")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .padding(14)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .elevatedCard(cornerRadius: 14, shadowOpacity: 0.03, shadowRadius: 4, shadowY: 1)
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 18)
            }
            .background(C.bg)
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .sheet(isPresented: $showUnitPicker) {
            OrgUnitPickerSheet(
                orgUnits: app.orgUnits,
                plants: app.plants,
                selectedUnitID: app.unit
            ) { nextID in
                if app.unit != nextID {
                    Haptics.selection()
                    app.unit = nextID
                }
            }
        }
        .background {
            Color.clear
                .push(item: $selectedHistory) { target in
                    PointHistoryScreen(pointId: target.pointID, pointName: target.label, unit: target.unit, initialInterval: target.interval)
                        .environmentObject(app)
                        .hideTabBar()
                }
        }
        .onAppear {
            guard groups.isEmpty, !app.unit.isEmpty else { return }
            let ns = DiskSWRCache.currentNamespace()
            let cacheKey = "prod_board|\(app.unit)|\(kind.rawValue)"
            if let memHit = DiskSWRCache.shared.peekMemory(BoardCacheEntry.self, namespace: ns, key: cacheKey, freshTTL: 60),
               !memHit.value.groups.isEmpty {
                groups = memHit.value.groups
                snapshot = memHit.value.snapshot
            } else if !app.isAggregateUnit,
                      let readings = HomePlantReadings.cachedMemoryReadings(unit: app.unit, maxAge: 300) {
                let fallback = ProductionBoardGroup.snapshot(readings, kind: kind)
                if !fallback.isEmpty {
                    groups = fallback
                    snapshot = true
                }
            }
        }
        .task(id: [app.unit, kind.rawValue, String(app.foregroundRefresh), String(!embedded || isTabActive)]) {
            if embedded && !isTabActive { return }
            let key = "\(app.unit)|\(kind.rawValue)|\(app.foregroundRefresh)"
            if message == nil && lastLoadedKey == key { return }
            // 「水量概况」与切换页签优先命中 60s 内热缓存秒出，避免反复切换转圈！
            let sameUnitAndKind = !groups.isEmpty && lastLoadedKey.hasPrefix("\(app.unit)|\(kind.rawValue)|")
            let ok = await load(quiet: sameUnitAndKind)
            if ok && !Task.isCancelled && message == nil {
                lastLoadedKey = key
            }
        }
        .task(id: "\(app.unit)|\(kind == .flow)|\(fromDay)|\(throughDay)|\(primaryFlowCandidate?.pointID ?? "")|\(periodFlowRetryNonce)|\(String(!embedded || isTabActive))") {
            if embedded && !isTabActive { return }
            guard kind == .flow && !app.isAggregateUnit && !app.unit.isEmpty else { return }
            await loadPeriodFlow(forceRefresh: false)
        }
    }

    private var primaryFlowCandidate: ProductionBoardGroup.FlowPointCandidate? {
        ProductionBoardGroup.pickPeriodFlowPoint(from: groups)
    }

    private var selectedDayCount: Int {
        let cal = DateRangeBar.calendar
        let s = cal.startOfDay(for: start)
        let e = cal.startOfDay(for: end)
        let diff = cal.dateComponents([.day], from: s, to: e).day ?? 0
        return max(1, diff + 1)
    }

    private var periodRangeLabel: String {
        if fromDay == throughDay { return fromDay }
        return "\(fromDay) ~ \(throughDay)"
    }

    private func formattedVolume(_ value: Double) -> String {
        let nf = NumberFormatter()
        nf.numberStyle = .decimal
        nf.maximumFractionDigits = value >= 1000 ? 1 : 2
        nf.minimumFractionDigits = 0
        return nf.string(from: NSNumber(value: value)) ?? String(format: "%.1f", value)
    }

    private func formattedBoardRow(_ row: ProductionBoardGroup.Row) -> ProductionBoardGroup.Row {
        guard kind == .overview || kind == .flow else { return row }
        let parts = PlantReadingValue.splitNumberAndUnit(row.value)
        guard parts.unit.isEmpty, Double(parts.number) != nil else { return row }
        let inferredUnit: String
        switch row.label {
        case "设计规模": inferredUnit = "m³/日"
        case "负荷率": inferredUnit = "%"
        case "昨日水量", "本月累计水量": inferredUnit = "m³"
        case "实时流量", "瞬时流量": inferredUnit = "m³/h"
        default: inferredUnit = ""
        }
        guard !inferredUnit.isEmpty else { return row }
        let nextVal = inferredUnit == "%" ? "\(parts.number)%" : "\(parts.number) \(inferredUnit)"
        return ProductionBoardGroup.Row(id: row.id, label: row.label, value: nextVal, pointID: row.pointID)
    }

    @ViewBuilder
    private var periodFlowCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("时段水量统计")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)

            Group {
                if fromDay > throughDay {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(C.warnOrange)
                        Text("结束日期需等于或晚于开始日期")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(14)
                } else if loadingPeriodFlow && periodFlowStats == nil {
                    HStack(spacing: 10) {
                        ProgressView()
                        VStack(alignment: .leading, spacing: 2) {
                            Text("正在统计所选时段水量…")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(C.text)
                            Text(periodRangeLabel)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(14)
                } else if let stats = periodFlowStats {
                    Button {
                        Haptics.selection()
                        let iv = historyInterval
                        if embedded {
                            app.pushRootView {
                                PointHistoryScreen(pointId: stats.pointID, pointName: stats.pointName, unit: "m³", initialInterval: iv)
                            }
                        } else {
                            selectedHistory = HistoryTarget(
                                pointID: stats.pointID,
                                label: stats.pointName,
                                unit: "m³",
                                interval: iv
                            )
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(alignment: .center, spacing: 8) {
                                AdaptiveIconBadge(content: .symbol("drop.fill"), accent: C.barAccent, size: 30, cornerRatio: 0.30)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(stats.isEstimatedFromInstantFlow ? "时段估算水量" : "时段累计水量")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                        if loadingPeriodFlow {
                                            ProgressView()
                                                .scaleEffect(0.7)
                                        }
                                    }
                                    Text(periodRangeLabel)
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 4)
                                Text("共 \(stats.dayCount) 天")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(C.barAccent)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(C.barAccent.opacity(0.12), in: Capsule())
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }

                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text(formattedVolume(stats.totalVolume))
                                    .font(.system(size: 27, weight: .bold, design: .rounded).monospacedDigit())
                                    .foregroundStyle(C.barAccent)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.72)
                                Text("m³")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer(minLength: 8)
                                VStack(alignment: .trailing, spacing: 1) {
                                    Text("日均水量")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Text("\(formattedVolume(stats.dailyAverage)) m³/日")
                                        .font(.footnote.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(C.text)
                                }
                            }

                            Divider()

                            HStack(spacing: 6) {
                                Text(stats.pointName)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                if let sVal = stats.startReading, let eVal = stats.endReading {
                                    Text("表底 \(formattedVolume(sVal)) → \(formattedVolume(eVal))")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.75)
                                } else {
                                    Text("有效采样 \(stats.sampleCount) 条")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Text("实际数据起止：\(Self.shortDateTimeFormat.string(from: stats.startTime)) ~ \(Self.shortDateTimeFormat.string(from: stats.endTime))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .padding(14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                } else if let err = periodFlowError {
                    HStack(spacing: 8) {
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Spacer(minLength: 6)
                        Button("重试") {
                            periodFlowRetryNonce &+= 1
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(C.barAccent)
                    }
                    .padding(14)
                } else if periodFlowEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("所选时段（\(periodRangeLabel)）暂无历史水量记录")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        if let cand = primaryFlowCandidate {
                            Button("查看「\(cand.name)」历史曲线") {
                                let iv = historyInterval
                                if embedded {
                                    app.pushRootView {
                                        PointHistoryScreen(pointId: cand.pointID, pointName: cand.name, unit: cand.unit, initialInterval: iv)
                                    }
                                } else {
                                    selectedHistory = HistoryTarget(pointID: cand.pointID, label: cand.name, unit: cand.unit, interval: iv)
                                }
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(C.barAccent)
                        }
                    }
                    .padding(14)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .elevatedCard(cornerRadius: 14, shadowOpacity: 0.045, shadowRadius: 6, shadowY: 2)
        }
    }

    private func loadPeriodFlow(forceRefresh: Bool) async {
        let unit = app.unit
        let from = fromDay
        let through = throughDay
        guard !unit.isEmpty, from <= through else {
            periodFlowStats = nil
            periodFlowError = nil
            periodFlowEmpty = false
            loadingPeriodFlow = false
            return
        }
        guard let candidate = primaryFlowCandidate else {
            if !loading {
                periodFlowStats = nil
                periodFlowEmpty = !groups.isEmpty
                periodFlowError = nil
                loadingPeriodFlow = false
            }
            return
        }
        let cacheKey = "\(unit)|\(candidate.pointID)|\(from)|\(through)"
        if !forceRefresh, let cached = periodFlowCache[cacheKey] {
            periodFlowStats = cached
            periodFlowError = nil
            periodFlowEmpty = false
            loadingPeriodFlow = false
            return
        }

        let reqID = UUID()
        periodFlowLoadID = reqID
        loadingPeriodFlow = true
        periodFlowError = nil
        periodFlowEmpty = false
        if periodFlowStats?.pointID != candidate.pointID {
            periodFlowStats = nil
        }
        defer {
            if periodFlowLoadID == reqID { loadingPeriodFlow = false }
        }

        let iv = historyInterval
        let dayCount = selectedDayCount
        do {
            var samples: [(date: Date, value: Double)] = []
            if candidate.isTotalizer && dayCount > 14 {
                // 超长区间采用首尾 3 天边界并发快查，毫秒级出表底差值
                let span = min(3 * 86_400.0, iv.duration * 0.5)
                let startWindow = DateInterval(start: iv.start, end: min(iv.end, iv.start.addingTimeInterval(span)))
                let endWindow = DateInterval(start: max(iv.start, iv.end.addingTimeInterval(-span)), end: iv.end)
                async let headRows = Self.fetchHistorySamples(bizID: unit, pointID: candidate.pointID, window: startWindow)
                async let tailRows = Self.fetchHistorySamples(bizID: unit, pointID: candidate.pointID, window: endWindow)
                let (h, t) = try await (headRows, tailRows)
                if !h.isEmpty && !t.isEmpty {
                    samples = h + t
                } else {
                    // 若起始日尚未投运，回退拉取整段边界样本
                    samples = try await Self.fetchHistorySamples(bizID: unit, pointID: candidate.pointID, window: iv)
                }
            } else {
                let queryWindow: DateInterval
                if !candidate.isTotalizer && dayCount > 14 {
                    queryWindow = DateInterval(start: max(iv.start, iv.end.addingTimeInterval(-14 * 86_400)), end: iv.end)
                } else {
                    queryWindow = iv
                }
                samples = try await Self.fetchHistorySamples(bizID: unit, pointID: candidate.pointID, window: queryWindow)
            }

            try Task.checkCancellation()
            guard periodFlowLoadID == reqID else { return }

            let calc: ProductionBoardGroup.PeriodFlowCalculation?
            if candidate.isTotalizer {
                calc = ProductionBoardGroup.computeTotalizerVolume(samples: samples)
            } else {
                calc = ProductionBoardGroup.computeIntegratedInstantFlow(samples: samples, unit: candidate.unit)
            }
            guard let calc else {
                periodFlowStats = nil
                periodFlowEmpty = true
                return
            }
            let effectiveSpanDays = max(1.0, max(Double(dayCount), calc.endTime.timeIntervalSince(calc.startTime) / 86_400.0))
            let actualSpanDays = max(1.0, calc.endTime.timeIntervalSince(calc.startTime) / 86_400.0)
            let denomDays = actualSpanDays < Double(dayCount) * 0.5 ? actualSpanDays : effectiveSpanDays
            let stats = PeriodFlowStats(
                pointID: candidate.pointID,
                pointName: candidate.name,
                fromDay: from,
                throughDay: through,
                dayCount: dayCount,
                totalVolume: calc.volume,
                dailyAverage: calc.volume / max(1.0, denomDays),
                startReading: calc.startReading,
                endReading: calc.endReading,
                startTime: calc.startTime,
                endTime: calc.endTime,
                sampleCount: calc.sampleCount,
                isEstimatedFromInstantFlow: calc.isEstimatedFromInstantFlow
            )
            periodFlowCache[cacheKey] = stats
            periodFlowStats = stats
            periodFlowEmpty = false
            periodFlowError = nil
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && periodFlowLoadID == reqID {
                periodFlowStats = nil
                periodFlowError = "时段水量查询失败：\(error.localizedDescription)"
            }
        }
    }

    private static func fetchHistorySamples(bizID: String, pointID: String, window: DateInterval) async throws -> [(date: Date, value: Double)] {
        let raw = try await Net.shared.query(
            "SIPAIIS_DataCenter/work/mpoint/getHistory.do",
            [
                "bizId": bizID,
                "ids": pointID,
                "sort": "insdt",
                "order": "desc",
                "sdt": timestampFormat.string(from: window.start),
                "edt": timestampFormat.string(from: window.end)
            ]
        )
        try Task.checkCancellation()
        let dict = Net.dict(raw)
        let code = Net.str(dict, "code")
        if !code.isEmpty && code != "1" && code != "0" && code != "200" {
            throw APIError.message(Net.message(raw, fallback: "历史水量读取失败"))
        }
        let rows: [[String: Any]] = {
            if let arr = Net.objectRows(dict["rows"] ?? dict["result"] ?? dict["data"]) { return arr }
            if let arr = Net.objectRows(raw) { return arr }
            let sub = Net.dict(dict["result"] ?? dict["data"])
            return Net.objectRows(sub["rows"] ?? sub["list"] ?? sub["data"]) ?? []
        }()
        var out: [(date: Date, value: Double)] = []
        out.reserveCapacity(rows.count)
        for row in rows {
            let dtStr = Net.str(row, "insdt").isEmpty ? (Net.str(row, "tm").isEmpty ? Net.str(row, "time") : Net.str(row, "tm")) : Net.str(row, "insdt")
            guard let date = PointHistoryScreen.parseHistoryDateString(dtStr) else { continue }
            let rawVal = row["mpvalue"] ?? row["value"] ?? row["val"] ?? row["parmvalue"] ?? row["v"]
            let num: Double? = {
                if let n = rawVal as? NSNumber { return n.doubleValue }
                if let s = rawVal as? String {
                    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    return Double(t) ?? SCADALimitStore.parseNumericValue(t)
                }
                return nil
            }()
            if let num, num.isFinite {
                out.append((date: date, value: num))
            }
        }
        return out
    }

    private func applyFlowDatePreset(_ preset: FlowDatePreset) {
        flowDatePreset = preset
        let cal = DateRangeBar.calendar
        let now = Date()
        switch preset {
        case .thisMonth:
            start = cal.dateInterval(of: .month, for: now)?.start ?? cal.startOfDay(for: now)
            end = now
        case .days7:
            let todayStart = cal.startOfDay(for: now)
            start = cal.date(byAdding: .day, value: -6, to: todayStart) ?? todayStart
            end = now
        case .days3:
            let todayStart = cal.startOfDay(for: now)
            start = cal.date(byAdding: .day, value: -2, to: todayStart) ?? todayStart
            end = now
        case .today:
            start = cal.startOfDay(for: now)
            end = now
        case .custom:
            break
        }
        validateDateRangeIfFlow()
    }

    @ViewBuilder
    private var unitSwitchMenu: some View {
        let pillLabel = HeaderGlassPill(subtlePillOnLegacy: true) {
            HStack(spacing: 3) {
                Text(app.unitName)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .frame(maxWidth: 88, alignment: .leading)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .foregroundColor(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
        }
        .frame(minHeight: 44)

        if app.orgUnits.count > 6 {
            Button {
                Haptics.selection()
                showUnitPicker = true
            } label: {
                pillLabel
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
            .accessibilityLabel("切换厂区")
            .accessibilityValue(app.unitName)
        } else {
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
                pillLabel
            }
            .accessibilityLabel("切换厂区")
            .accessibilityValue(app.unitName)
        }
    }

    @ViewBuilder
    private func boardRowContent(row: ProductionBoardGroup.Row, violation: SCADALimitViolation?, clickable: Bool) -> some View {
        let valueColor: Color = violation != nil ? C.dangerRed : ((!clickable && (row.value.isEmpty || row.value == "—")) ? C.sub : C.text)
        let readingValue = PlantReadingValue(
            name: row.label,
            value: row.value,
            digital: false,
            valueColor: valueColor,
            numberSize: 15.5,
            unitSize: 11.5,
            numberWeight: violation != nil ? .bold : .semibold
        )
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 9) {
                        PlantReadingIcon(name: row.label, isWaterVolume: kind == .flow, size: 26).equatable()
                        Text(row.label)
                            .font(.system(size: 15, weight: violation != nil ? .semibold : .medium))
                            .foregroundStyle(violation != nil ? C.dangerRed : C.text)
                        Spacer(minLength: 4)
                        if clickable {
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                    }
                    HStack(spacing: 8) {
                        if let violation {
                            Text(violation.detailText)
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundColor(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(C.dangerRedSolid, in: Capsule())
                        }
                        Spacer(minLength: 4)
                        readingValue
                    }
                }
                .padding(.vertical, 4)
            } else {
                HStack(spacing: 9) {
                    PlantReadingIcon(name: row.label, isWaterVolume: kind == .flow, size: 26).equatable()
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.label)
                            .font(.system(size: 15, weight: violation != nil ? .semibold : .medium))
                            .foregroundStyle(violation != nil ? C.dangerRed : C.text)
                        if let violation {
                            Text(violation.detailText)
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundColor(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(C.dangerRedSolid, in: Capsule())
                        }
                    }
                    Spacer(minLength: 8)
                    readingValue
                        .minimumScaleFactor(0.8)
                        .layoutPriority(1)
                    if clickable {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private var fromDay: String { Self.dateFormat.string(from: start) }
    private var throughDay: String { Self.dateFormat.string(from: end) }
    private var historyInterval: DateInterval {
        let calendar = DateRangeBar.calendar
        let first = calendar.startOfDay(for: start)
        let last = calendar.startOfDay(for: end)
        let nextDay = calendar.date(byAdding: .day, value: 1, to: last) ?? last.addingTimeInterval(86_400)
        let rawEnd = nextDay.addingTimeInterval(-1)
        let now = Date()
        let clampedEnd = calendar.isDateInToday(end) ? min(now, rawEnd) : rawEnd
        return DateInterval(start: first, end: max(first.addingTimeInterval(60), clampedEnd))
    }

    private func validateDateRangeIfFlow() {
        guard kind == .flow else { return }
        if fromDay > throughDay {
            periodFlowStats = nil
            periodFlowError = nil
            periodFlowEmpty = false
        } else if message == "结束日期需等于或晚于开始日期" {
            message = nil
            Task { await load(quiet: !groups.isEmpty) }
        }
    }

    @discardableResult
    private func load(quiet: Bool = false, forceRefresh: Bool = false) async -> Bool {
        let id = UUID()
        loadID = id
        let unit = app.unit
        let selectedKind = kind
        let from = fromDay
        let through = throughDay
        let validInput = !unit.isEmpty && (selectedKind != .flow || from <= through)
        guard validInput else {
            loading = false
            if unit.isEmpty { groups = [] }
            message = unit.isEmpty ? "请选择厂区" : "结束日期需等于或晚于开始日期"
            return false
        }
        let ns = DiskSWRCache.currentNamespace()
        let cacheKey = "prod_board|\(unit)|\(selectedKind.rawValue)"
        var hydratedFromCache = false
        if !forceRefresh && !quiet {
            if let memHit = DiskSWRCache.shared.peekMemory(BoardCacheEntry.self, namespace: ns, key: cacheKey, freshTTL: 60),
               !memHit.value.groups.isEmpty {
                groups = memHit.value.groups
                snapshot = memHit.value.snapshot
                hydratedFromCache = true
                if memHit.isFresh {
                    message = nil
                    loading = false
                    return true
                }
            } else {
                // 切换页签或厂区未命中内存热缓存时立即清旧列表并展示加载态，避免旧页签指标闪现
                groups = []
                snapshot = false
                loading = true
                if let hit = await DiskSWRCache.shared.load(BoardCacheEntry.self, namespace: ns, key: cacheKey, freshTTL: 60),
                   !hit.value.groups.isEmpty {
                    guard loadID == id else { return false }
                    groups = hit.value.groups
                    snapshot = hit.value.snapshot
                    hydratedFromCache = true
                    if hit.isFresh {
                        message = nil
                        loading = false
                        return true
                    }
                }
            }
        }
        guard !Task.isCancelled, loadID == id else { return false }
        let effectiveQuiet = quiet || hydratedFromCache
        message = nil
        if !effectiveQuiet { loading = true }
        defer { if loadID == id { loading = false } }
        func persistIfNonEmpty() {
            if !groups.isEmpty {
                DiskSWRCache.shared.save(BoardCacheEntry(groups: groups, snapshot: snapshot), namespace: ns, key: cacheKey)
            }
        }
        do {
            var qualityReadError: String?
            let aggregate = app.isAggregateUnit
            if selectedKind == .quality && !aggregate {
                // 单厂出水水质严格使用本厂实时指标，绝不回退到多厂汇总接口
                do {
                    try await loadSnapshot(unit: unit, kind: selectedKind, id: id, forceRefresh: forceRefresh)
                } catch {
                    qualityReadError = error.localizedDescription
                    if Net.isUnconfirmedNetworkError(error) { throw error }
                }
                try Task.checkCancellation()
                guard loadID == id else { return false }
                if !groups.isEmpty && qualityReadError == nil {
                    persistIfNonEmpty()
                    return true
                }
                if effectiveQuiet && !groups.isEmpty && qualityReadError != nil {
                    if forceRefresh {
                        app.show("刷新失败：\(qualityReadError ?? "")", style: .warning)
                    }
                    return false
                }
                if let qualityReadError {
                    message = qualityReadError
                    return false
                }
                return true
            }
            if selectedKind == .flow {
                if !aggregate && groups.isEmpty,
                   let memReadings = HomePlantReadings.cachedMemoryReadings(unit: unit, maxAge: 300) {
                    let seed = ProductionBoardGroup.snapshot(memReadings, kind: .flow)
                    if !seed.isEmpty {
                        groups = seed
                        snapshot = true
                    }
                }
                async let plantReadingsTask: [HomePlantReadings.Category: [HomePlantReadings.Reading]]? = {
                    guard !aggregate else { return nil }
                    return try? await HomePlantReadings.fetchOrCached(unit: unit, maxAge: forceRefresh ? 0 : 120)
                }()
                var visualGroups: [ProductionBoardGroup] = []
                var visualError: Error?
                do {
                    visualGroups = try await selectedKind.fetch(unit: unit, from: from, through: through)
                } catch {
                    visualError = error
                }
                let plantReadings = await plantReadingsTask
                try Task.checkCancellation()
                guard loadID == id else { return false }
                let flowReadings = plantReadings?[.flow] ?? []
                if !visualGroups.isEmpty {
                    groups = ProductionBoardGroup.enrichFlowGroups(visualGroups, with: flowReadings)
                    snapshot = false
                    persistIfNonEmpty()
                    return true
                }
                if let readings = plantReadings {
                    let fallback = ProductionBoardGroup.snapshot(readings, kind: .flow)
                    if !fallback.isEmpty {
                        groups = fallback
                        snapshot = true
                        persistIfNonEmpty()
                        return true
                    }
                }
                if let visualError {
                    throw visualError
                }
                groups = []
                snapshot = false
                return true
            }
            // 单厂运行概况：并发预拉本厂实时读数，monitorInfo4Visual.do 为空/格式异常时零延迟切换快照
            async let overviewFallbackTask: [HomePlantReadings.Category: [HomePlantReadings.Reading]]? = {
                guard selectedKind == .overview && !aggregate else { return nil }
                return try? await HomePlantReadings.fetchOrCached(unit: unit, maxAge: forceRefresh ? 0 : 90, background: true)
            }()
            let result: [ProductionBoardGroup]
            do {
                result = try await selectedKind.fetch(unit: unit, from: from, through: through)
            } catch let error as ProductionBoardPayloadError {
                if selectedKind != .quality && !aggregate {
                    if let readings = await overviewFallbackTask {
                        guard loadID == id else { return false }
                        let snap = ProductionBoardGroup.snapshot(readings, kind: selectedKind)
                        if !snap.isEmpty {
                            groups = snap
                            snapshot = true
                            persistIfNonEmpty()
                            return true
                        }
                    }
                    try await loadSnapshot(unit: unit, kind: selectedKind, id: id, forceRefresh: forceRefresh)
                    persistIfNonEmpty()
                }
                if loadID == id && groups.isEmpty { message = error.localizedDescription; return false }
                return !groups.isEmpty
            }
            try Task.checkCancellation()
            guard loadID == id else { return false }
            if result.isEmpty, selectedKind != .quality, !aggregate {
                if let readings = await overviewFallbackTask {
                    let snap = ProductionBoardGroup.snapshot(readings, kind: selectedKind)
                    if !snap.isEmpty {
                        groups = snap
                        snapshot = true
                        persistIfNonEmpty()
                        return true
                    }
                }
                try await loadSnapshot(unit: unit, kind: selectedKind, id: id, forceRefresh: forceRefresh)
                persistIfNonEmpty()
            } else {
                groups = result
                snapshot = false
                persistIfNonEmpty()
                if result.isEmpty { message = qualityReadError }
            }
            return message == nil
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && loadID == id {
                if !effectiveQuiet || groups.isEmpty {
                    message = error.localizedDescription
                } else if forceRefresh {
                    app.show("刷新失败：\(error.localizedDescription)", style: .warning)
                }
            }
            return false
        }
    }

    private func loadSnapshot(unit: String, kind: ProductionBoardKind, id: UUID, forceRefresh: Bool = false) async throws {
        let readings = try await HomePlantReadings.fetchOrCached(unit: unit, maxAge: forceRefresh ? 0 : 90)
        try Task.checkCancellation()
        guard loadID == id else { return }
        groups = ProductionBoardGroup.snapshot(readings, kind: kind)
        snapshot = !groups.isEmpty
    }

    private static let dateFormat: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "Asia/Shanghai")
        format.dateFormat = "yyyy-MM-dd"
        return format
    }()

    private static let timestampFormat: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "Asia/Shanghai")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return format
    }()

    private static let shortDateTimeFormat: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "Asia/Shanghai")
        format.dateFormat = "MM-dd HH:mm"
        return format
    }()
}
