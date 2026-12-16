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
            if kind == .flow {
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
            List {
                if !app.unit.isEmpty {
                    Section {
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
                                        .foregroundStyle(.primary)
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
                            Spacer()
                        }
                        .padding(.vertical, 2)
                    } footer: {
                        if kind == .flow && !loading && !groups.isEmpty {
                            Text(snapshot
                                 ? "下方为当前厂区实时水量测点，点击可查上方所选时段的历史曲线与累计差值。"
                                 : "「水量概况」为当前汇总（不随上方日期变化）；点击带箭头的测点可查所选时段历史曲线与累计差值。")
                        }
                    }
                    .listRowBackground(C.surface)
                }
                let currentTaskKey = "\(app.unit)|\(kind.rawValue)|\(app.foregroundRefresh)"
                let showInitialLoading = (loading || (lastLoadedKey != currentTaskKey && message == nil)) && groups.isEmpty
                if showInitialLoading {
                    Section {
                        WorkOrderSkeletonList(count: 3, horizontalPadding: 0, topPadding: 2)
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                } else if let message {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(message).foregroundStyle(.secondary)
                            Button("重试") { Task { await load() } }
                                .buttonStyle(.bordered)
                                .tint(C.barAccent)
                        }
                    }
                    .listRowBackground(C.surface)
                } else if !loading && groups.isEmpty {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(kind == .flow ? "当前厂区暂无水量数据" : "当前厂区暂无\(kind.rawValue)数据")
                                .foregroundStyle(.secondary)
                            Button("重试") { Task { await load() } }
                                .buttonStyle(.bordered)
                                .tint(C.barAccent)
                        }
                    }
                    .listRowBackground(C.surface)
                }
                ForEach(groups) { group in
                    Section(group.title) {
                        ForEach(group.rows) { row in
                            let violation = limitStore.evaluate(
                                valueText: row.value,
                                digital: false,
                                pointID: row.pointID ?? "",
                                name: row.label
                            )
                            let extractedUnit = PlantReadingValue.splitNumberAndUnit(row.value).unit
                            let rowContent = boardRowContent(row: row, violation: violation, clickable: row.pointID != nil)
                            Group {
                                if let pointID = row.pointID {
                                    Button {
                                        Haptics.selection()
                                        let iv = kind == .flow ? historyInterval : nil
                                        if embedded {
                                            app.pushRootView {
                                                PointHistoryScreen(pointId: pointID, pointName: row.label, unit: extractedUnit, initialInterval: iv)
                                            }
                                        } else {
                                            selectedHistory = HistoryTarget(
                                                pointID: pointID,
                                                label: row.label,
                                                unit: extractedUnit,
                                                interval: iv
                                            )
                                        }
                                    } label: {
                                        rowContent
                                    }
                                } else {
                                    rowContent
                                        .listRowSeparatorTint(Color(uiColor: .separator))
                                }
                            }
                            .listRowBackground(
                                ZStack {
                                    C.surface
                                    if violation != nil {
                                        C.dangerRed.opacity(colorScheme == .dark ? 0.15 : 0.08)
                                    }
                                }
                            )
                        }
                    }
                }
                if kind == .flow && !loading && !groups.isEmpty {
                    let hasHistoryPoints = groups.flatMap(\.rows).contains { $0.pointID != nil }
                    if !hasHistoryPoints {
                        Section("历史曲线") {
                            Text("暂未配置可查看历史曲线的水量测点").font(.footnote).foregroundStyle(.secondary)
                        }
                        .listRowBackground(C.surface)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .hideScrollBackground()
            .background(C.bg)
            .compactFormTopPadding(8)
            .softScrollEdges(.vertical)
            .refreshable { await load(quiet: !groups.isEmpty, forceRefresh: true) }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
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

    private var unitSwitchMenu: some View {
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
        }
        .accessibilityLabel("切换厂区")
        .accessibilityValue(app.unitName)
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
            message = "结束日期需等于或晚于开始日期"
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
}
