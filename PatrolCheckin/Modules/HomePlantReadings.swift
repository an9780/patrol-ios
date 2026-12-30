import SwiftUI
import UIKit

/// Serial queue for lightweight UserDefaults JSON cache persistence (prevents concurrent out-of-order overwrites).
enum DefaultsCacheIO {
    static let queue = DispatchQueue(label: "com.patrol.checkin.defaults-cache", qos: .utility)
}

struct HomePlantReadings: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject private var limitStore = SCADALimitStore.shared
    let unit: String
    var refreshTrigger: Int = 0
    var isTabActive: Bool = true
    var showsInlineAlertBanner: Bool = true
    var onSnapshotChange: ((BriefSnapshot) -> Void)? = nil
    var onOpenDataAnomaly: (() -> Void)? = nil
    var onSelectReading: ((Reading) -> Void)? = nil

    struct Reading: Identifiable, Codable, Equatable {
        var id: String { pointId + "/" + name }
        let pointId: String
        let name: String
        let value: String
        let digital: Bool
    }

    struct RemovalRateItem: Identifiable, Equatable {
        let id: String
        let label: String
        let percent: Double
        let inflowText: String
        let outflowText: String

        var percentText: String {
            String(format: "%.1f%%", locale: Locale(identifier: "en_US_POSIX"), percent)
        }
    }

    struct BriefSnapshot: Equatable {
        let quality: [Reading]
        let flow: [Reading]
        let removalRates: [RemovalRateItem]
        let alerts: [SCADALimitAlarmBanner.AlertItem]
        let updatedAt: Date?
    }

    private struct CachedEnvelope: Codable {
        let readings: [String: [Reading]]
        let savedAt: Date
    }

    enum Category: String, CaseIterable, Codable {
        case quality, flow, instrument, equipment

        var title: String {
            switch self {
            case .quality: return "水质"
            case .flow: return "水量"
            case .instrument: return "仪表"
            case .equipment: return "设备"
            }
        }
    }

    @State private var selection = 0
    @State private var readings: [Category: [Reading]] = [:]
    @State private var loading = false
    @State private var inFlight = false
    @State private var error: String?
    @State private var displayedUnit = ""
    @State private var lastLoadedKey = ""
    @State private var lastHandledRefreshTrigger = -1
    @State private var lastHandledForegroundRefresh = -1
    @State private var updatedAt: Date?
    @State private var isFromCache = false
    @State private var loadID = UUID()

    private static let updateClock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "HH:mm"
        return f
    }()

    private var showsAnomalyTab: Bool {
        onOpenDataAnomaly != nil
    }

    private var tabTitles: [String] {
        showsAnomalyTab ? Category.allCases.map(\.title) + ["异常"] : Category.allCases.map(\.title)
    }

    private var isAnomalyTabSelected: Bool {
        showsAnomalyTab && selection == Category.allCases.count
    }

    private var selectedCategory: Category {
        Category.allCases.indices.contains(selection) ? Category.allCases[selection] : .quality
    }

    private var allReadingsList: [Reading] {
        var seen = Set<String>()
        var out: [Reading] = []
        for cat in Category.allCases {
            for row in readings[cat] ?? [] where seen.insert(row.id).inserted {
                out.append(row)
            }
        }
        return out
    }

    private var activeThresholdAlerts: [SCADALimitAlarmBanner.AlertItem] {
        guard !limitStore.limits.isEmpty else { return [] }
        var seenPointIDs = Set<String>()
        var out: [SCADALimitAlarmBanner.AlertItem] = allReadingsList.compactMap { row in
            guard let violation = limitStore.evaluate(valueText: row.value, digital: row.digital, pointID: row.pointId, name: row.name) else {
                return nil
            }
            if !row.pointId.isEmpty { seenPointIDs.insert(row.pointId) }
            return SCADALimitAlarmBanner.AlertItem(
                id: row.id,
                pointID: row.pointId,
                name: row.name,
                valueText: row.value,
                violation: violation
            )
        }
        for extra in limitStore.activeOffHomeAlerts {
            if extra.pointID.isEmpty || seenPointIDs.insert(extra.pointID).inserted {
                out.append(extra)
            }
        }
        return out.filter { !limitStore.isAlertAcknowledged($0) }
    }

    /// 根据首页已拉取的进水/出水实测值自动计算 COD、氨氮、TN、TP 去除率（%）
    nonisolated static func computeRemovalRates(from qualityRows: [Reading]) -> [RemovalRateItem] {
        let specs: [(id: String, label: String, tokens: [String])] = [
            ("cod", "COD", ["cod"]),
            ("nh3", "氨氮", ["氨氮", "nh3", "nh4"]),
            ("tn", "TN", ["总氮", "tn"]),
            ("tp", "TP", ["总磷", "tp"])
        ]
        var result: [RemovalRateItem] = []
        for spec in specs {
            func findValue(direction: String) -> (Double, String)? {
                for row in qualityRows where !row.digital && !row.value.isEmpty {
                    let norm = row.name.replacingOccurrences(of: "入水", with: "进水")
                    guard norm.contains(direction) else { continue }
                    let lower = norm.lowercased()
                    guard spec.tokens.contains(where: { lower.contains($0) }) else { continue }
                    if let val = SCADALimitStore.parseNumericValue(row.value), val.isFinite {
                        return (val, PlantReadingValue.displayValue(row.value))
                    }
                }
                return nil
            }
            guard let inflow = findValue(direction: "进水"),
                  let outflow = findValue(direction: "出水"),
                  inflow.0 >= 0.5, outflow.0 >= 0 else { continue }
            let rate = ((inflow.0 - outflow.0) / inflow.0) * 100.0
            guard rate.isFinite, rate > -500, rate <= 100.0 else { continue }
            result.append(RemovalRateItem(
                id: spec.id,
                label: spec.label,
                percent: rate,
                inflowText: inflow.1,
                outflowText: outflow.1
            ))
        }
        return result
    }

    private var autoRefreshEnabled: Bool {
        scenePhase == .active && !unit.isEmpty
    }

    private func publishSnapshot() {
        guard displayedUnit == unit else { return }
        let quality = readings[.quality] ?? []
        let flow = readings[.flow] ?? []
        let rates = Self.computeRemovalRates(from: quality)
        let alerts = activeThresholdAlerts
        onSnapshotChange?(BriefSnapshot(
            quality: quality,
            flow: flow,
            removalRates: rates,
            alerts: alerts,
            updatedAt: updatedAt
        ))
    }

    var body: some View {
        let alerts = (showsInlineAlertBanner && displayedUnit == unit) ? activeThresholdAlerts : []
        let activeReadings = (displayedUnit == unit) ? readings : [:]
        let waitingInitial = loading || (displayedUnit != unit && error == nil && !unit.isEmpty)
        let currentCategory = selectedCategory
        let removalRates = currentCategory == .quality ? Self.computeRemovalRates(from: activeReadings[.quality] ?? []) : []

        VStack(alignment: .leading, spacing: 0) {
            MonitoringTabs(titles: tabTitles, selection: $selection, horizontalPadding: 0, backgroundColor: .clear)
                .padding(.horizontal, 12)
                .padding(.top, 3)
            if isAnomalyTabSelected, let openReport = onOpenDataAnomaly {
                HomeInlineAnomalyTabPanel(
                    plantID: unit,
                    onOpenFullReport: openReport,
                    onTapRecord: { rec in
                        if !rec.pointID.isEmpty {
                            let start = rec.startedAt.addingTimeInterval(-2 * 3600)
                            let end = min(Date(), max(rec.effectiveEndDate.addingTimeInterval(2 * 3600), rec.startedAt.addingTimeInterval(4 * 3600)))
                            app.pushRoot(.pointHistory(
                                id: rec.pointID,
                                name: rec.pointName,
                                interval: DateInterval(start: start, end: max(start.addingTimeInterval(3600), end)),
                                unit: rec.unitText
                            ))
                        } else {
                            openReport()
                        }
                    },
                    onCopyText: { text, toast in
                        UIPasteboard.general.string = text
                        Haptics.success()
                        app.show(toast)
                    }
                )
            } else if currentCategory == .equipment {
                let resolvedUnitName = app.unitName == "正在加载…" ? "" : app.unitName
                HomePlantEquipmentSection(
                    unit: unit,
                    fallbackHomeEquipment: activeReadings[.equipment] ?? [],
                    refreshTrigger: refreshTrigger + app.foregroundRefresh,
                    isActive: isTabActive
                ) { device in
                    app.pushRootView {
                        PlantEquipmentDetailScreen(
                            unitID: unit,
                            unitName: resolvedUnitName,
                            device: device
                        )
                    }
                }
            } else {
            if showsInlineAlertBanner && !alerts.isEmpty {
                SCADALimitAlarmBanner(alerts: alerts) { alert in
                    if let matched = allReadingsList.first(where: { $0.id == alert.id }) {
                        onSelectReading?(matched)
                    } else if !alert.pointID.isEmpty {
                        let unitText = PlantReadingValue.splitNumberAndUnit(PlantReadingValue.displayValue(alert.valueText)).unit
                        app.pushRoot(.pointHistory(id: alert.pointID, name: alert.name, unit: unitText))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .padding(.bottom, 6)
            }
            if waitingInitial && activeReadings.isEmpty {
                let placeholderAlpha: Double = colorScheme == .dark ? 0.13 : 0.08
                VStack(spacing: 0) {
                    ForEach(0..<4, id: \.self) { idx in
                        HStack(spacing: 10) {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(Color.primary.opacity(placeholderAlpha))
                                .frame(width: 30, height: 30)
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.primary.opacity(placeholderAlpha))
                                .frame(width: idx % 2 == 0 ? 128 : 104, height: 13)
                            Spacer()
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.primary.opacity(placeholderAlpha))
                                .frame(width: 56, height: 13)
                        }
                        .frame(minHeight: 46)
                        .padding(.vertical, 3)
                        .padding(.horizontal, 12)
                        if idx < 3 { Divider().padding(.leading, 52) }
                    }
                }
                .padding(.vertical, 4)
                .allowsHitTesting(false)
            } else if let error = error, activeReadings.isEmpty {
                VStack(spacing: 8) {
                    Text(error)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    Button("重试") { Task { await load() } }
                        .buttonStyle(.bordered)
                        .tint(C.barAccent)
                        .frame(minHeight: 44)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
                .padding(.horizontal, 16)
            } else if let rows = activeReadings[currentCategory], !rows.isEmpty {
                if !removalRates.isEmpty {
                    removalRateStrip(removalRates)
                }
                let hasLimits = !limitStore.limits.isEmpty
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row in
                        let violation = hasLimits ? limitStore.evaluate(valueText: row.value, digital: row.digital, pointID: row.pointId, name: row.name) : nil
                        let configuredLimit = (hasLimits && !row.digital) ? limitStore.limit(forPointID: row.pointId, name: row.name) : nil
                        Button {
                            onSelectReading?(row)
                        } label: {
                            readingRowContent(
                                row: row,
                                isWaterVolume: currentCategory == .flow,
                                violation: violation,
                                configuredLimit: configuredLimit
                            )
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                        .disabled(row.pointId.isEmpty)
                        .accessibilityElement(children: .combine)
                        .accessibilityHint(row.pointId.isEmpty ? "" : "查看历史曲线")
                        .contextMenu {
                            if !row.digital && !row.value.isEmpty {
                                Button {
                                    UIPasteboard.general.string = "\(row.name)：\(PlantReadingValue.displayValue(row.value))"
                                    Haptics.success()
                                    app.show("已复制 \(row.name)", style: .success)
                                } label: {
                                    Label("复制测点数值", systemImage: "doc.on.doc")
                                }
                            }
                            if !row.pointId.isEmpty {
                                Button {
                                    onSelectReading?(row)
                                } label: {
                                    Label("查看历史曲线", systemImage: Self.historyChartSymbol)
                                }
                            }
                        }
                        if row.id != rows.last?.id {
                            Divider().padding(.leading, 52)
                        }
                    }
                }
                .transaction { $0.animation = nil }
                if updatedAt != nil || error != nil {
                    HStack(spacing: 8) {
                        if let error, !error.isEmpty {
                            Button {
                                Task { await load() }
                            } label: {
                                Label("刷新失败，点击重试", systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(C.warnOrange)
                                    .frame(minHeight: 44, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint(error)
                        }
                        Spacer()
                        if let updatedAt {
                            Text(isFromCache
                                 ? "缓存于 \(Self.updateClock.string(from: updatedAt))"
                                 : "\(Self.updateClock.string(from: updatedAt)) 更新")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(isFromCache ? C.warnOrange : C.sub)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
                    .padding(.bottom, 8)
                }
            } else {
                Text("暂无指标")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            }
            }
        }
        .background(
            TabScopedPoller(
                tabRouter: app.tabRouter,
                activeTab: 0,
                enabled: autoRefreshEnabled,
                key: unit,
                intervalSeconds: 30,
                runImmediately: false
            ) {
                if !inFlight { await load(quiet: true) }
            }
        )
        .onAppear {
            if displayedUnit != unit, !unit.isEmpty {
                syncUnitStateFromCache(for: unit)
            }
            publishSnapshot()
        }
        .onChange(of: unit) { nextUnit in
            if displayedUnit != nextUnit {
                syncUnitStateFromCache(for: nextUnit)
            }
        }
        .onChange(of: limitStore.limits) { _ in
            publishSnapshot()
        }
        .onChange(of: limitStore.activeOffHomeAlerts) { _ in
            publishSnapshot()
        }
        .onChange(of: limitStore.acknowledgedAlertSignatures) { _ in
            publishSnapshot()
        }
        .task(id: [unit, String(app.foregroundRefresh), String(refreshTrigger), String(isTabActive)]) {
            guard isTabActive else { return }
            let key = "\(unit)|\(app.foregroundRefresh)|\(refreshTrigger)"
            if displayedUnit == unit && lastLoadedKey == key && error == nil && !isFromCache {
                publishSnapshot()
                return
            }
            let isExplicitRefresh = (lastHandledRefreshTrigger >= 0 && refreshTrigger != lastHandledRefreshTrigger)
                || (lastHandledForegroundRefresh >= 0 && app.foregroundRefresh != lastHandledForegroundRefresh)
            lastHandledRefreshTrigger = refreshTrigger
            lastHandledForegroundRefresh = app.foregroundRefresh
            let ok = await load(quiet: displayedUnit == unit && !readings.isEmpty, maxAge: isExplicitRefresh ? 0 : 25)
            if ok && !Task.isCancelled && error == nil && displayedUnit == unit {
                lastLoadedKey = key
            }
        }
    }

    @ViewBuilder
    private func removalRateStrip(_ items: [RemovalRateItem]) -> some View {
        let cols = Array(
            repeating: GridItem(.flexible(), spacing: 6),
            count: dynamicTypeSize >= .xLarge ? 2 : min(4, items.count)
        )
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.down.right.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(C.okGreen)
                    .accessibilityHidden(true)
                Text("实时去除率")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(C.sub)
                Spacer()
                Text("进出水自动计算")
                    .font(.caption2)
                    .foregroundStyle(C.sub)
            }
            LazyVGrid(columns: cols, spacing: 6) {
                ForEach(items) { item in
                    let color: Color = item.percent < 0 ? C.dangerRed
                        : (item.percent < 60 ? C.warnOrange
                           : (item.percent < 80 ? C.barAccent : C.okGreen))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.label)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(C.sub)
                            .lineLimit(1)
                        Text(item.percentText)
                            .font(.subheadline.weight(.bold).monospacedDigit())
                            .foregroundStyle(color)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 6)
                    .background(color.opacity(colorScheme == .dark ? 0.14 : 0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(item.label) 去除率 \(item.percentText)，进水 \(item.inflowText)，出水 \(item.outflowText)")
                }
            }
        }
        .padding(8)
        .background(C.cardBg.opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private func equipmentSummaryBar(running: Int, stopped: Int, fault: Int) -> some View {
        let items = Group {
            HStack(spacing: 4) {
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(C.okGreen)
                    .accessibilityHidden(true)
                Text("运行 \(running)")
                    .font(.caption.weight(.medium).monospacedDigit())
                    .lineLimit(1)
                    .foregroundStyle(C.bodyText)
            }
            .fixedSize(horizontal: true, vertical: false)
            HStack(spacing: 4) {
                Image(systemName: "stop.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(C.dangerRed)
                    .accessibilityHidden(true)
                Text("停止 \(stopped)")
                    .font(.caption.weight(.medium).monospacedDigit())
                    .lineLimit(1)
                    .foregroundStyle(C.sub)
            }
            .fixedSize(horizontal: true, vertical: false)
            if fault > 0 {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(C.dangerRed)
                        .accessibilityHidden(true)
                    Text("故障 \(fault)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .lineLimit(1)
                        .foregroundStyle(C.dangerRed)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        Group {
            if dynamicTypeSize >= .xxLarge {
                VStack(alignment: .leading, spacing: 6) { items }
            } else {
                HStack(spacing: 12) { items; Spacer() }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(C.cardBg.opacity(0.75), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 2)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func readingRowContent(
        row: Reading,
        isWaterVolume: Bool,
        violation: SCADALimitViolation?,
        configuredLimit: SCADALimitRange?
    ) -> some View {
        HStack(spacing: 10) {
            PlantReadingIcon(name: row.name, isWaterVolume: isWaterVolume, size: 30).equatable()
            VStack(alignment: .leading, spacing: 3) {
                Text(row.name)
                    .font(.system(size: 15, weight: violation != nil ? .semibold : .regular))
                    .foregroundColor(violation != nil ? C.dangerRed : C.bodyText)
                    .fixedSize(horizontal: false, vertical: true)
                if let violation {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 9.5, weight: .bold))
                            .accessibilityHidden(true)
                        Text(violation.detailText)
                            .font(.system(size: 10.5, weight: .semibold))
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                            .minimumScaleFactor(0.80)
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2)
                    .background(C.dangerRedSolid, in: Capsule())
                } else if let configuredLimit {
                    Text("警戒 \(configuredLimit.compactRangeText)")
                        .font(.caption2)
                        .foregroundColor(C.sub)
                }
                if dynamicTypeSize.isAccessibilitySize {
                    PlantReadingValue(
                        name: row.name,
                        value: row.value,
                        digital: row.digital,
                        valueColor: violation != nil ? C.dangerRed : C.bodyText,
                        numberSize: 15.5,
                        unitSize: 11.5,
                        numberWeight: violation != nil ? .bold : .medium
                    )
                }
            }
            Spacer(minLength: 8)
            if !dynamicTypeSize.isAccessibilitySize {
                PlantReadingValue(
                    name: row.name,
                    value: row.value,
                    digital: row.digital,
                    valueColor: violation != nil ? C.dangerRed : C.bodyText,
                    numberSize: 15.5,
                    unitSize: 11.5,
                    numberWeight: violation != nil ? .bold : .medium
                )
                .multilineTextAlignment(.trailing)
                .frame(minWidth: 64, alignment: .trailing)
                .layoutPriority(1)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.tertiary)
                .opacity(row.pointId.isEmpty ? 0 : 1)
                .accessibilityHidden(true)
        }
        .frame(minHeight: 46)
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(
            violation != nil ? C.dangerRed.opacity(colorScheme == .dark ? 0.15 : 0.08) : Color.clear,
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
    }

    private static var historyChartSymbol: String {
        if #available(iOS 16.0, *) { return "chart.xyaxis.line" }
        return "chart.line.uptrend.xyaxis"
    }

    private func syncUnitStateFromCache(for targetUnit: String) {
        if !targetUnit.isEmpty, let cached = Self.peekCachedReadings(unit: targetUnit) {
            readings = cached.readings
            displayedUnit = targetUnit
            updatedAt = cached.savedAt
            let isRecentMemoryHit = cached.savedAt.map { Date().timeIntervalSince($0) <= 25 } ?? false
            isFromCache = !isRecentMemoryHit
            error = nil
        } else {
            readings = [:]
            displayedUnit = ""
            updatedAt = nil
            isFromCache = false
            error = nil
        }
        publishSnapshot()
    }

    private final class SingleFlightReadingFetch {
        let background: Bool
        let generation: UInt64
        let task: Task<[Category: [Reading]], Error>
        var waiters: [UUID: CheckedContinuation<[Category: [Reading]], Error>] = [:]
        var isFinished = false

        init(background: Bool, generation: UInt64, task: Task<[Category: [Reading]], Error>) {
            self.background = background
            self.generation = generation
            self.task = task
        }
    }

    @MainActor
    private static var cacheGeneration: UInt64 = 0
    @MainActor
    private static var memoryCache: [String: (readings: [Category: [Reading]], savedAt: Date)] = [:]
    @MainActor
    private static var inFlightFetches: [String: SingleFlightReadingFetch] = [:]

    @MainActor
    static func cachedMemoryReadings(unit: String, maxAge: TimeInterval = 300) -> [Category: [Reading]]? {
        guard let key = readingsCacheKey(unit: unit), let hit = memoryCache[key] else { return nil }
        guard Date().timeIntervalSince(hit.savedAt) <= maxAge else { return nil }
        return hit.readings
    }

    /// Single-flight cached fetch shared by HomePlantReadings, ProductionBoardScreen, and ComparePointPickerSheet.
    /// Waiter-tracked so cancelling one caller never cancels or stalls concurrent waiters.
    @MainActor
    static func fetchOrCached(unit: String, maxAge: TimeInterval = 0, background: Bool = false) async throws -> [Category: [Reading]] {
        try Task.checkCancellation()
        if maxAge > 0 {
            if let cached = cachedMemoryReadings(unit: unit, maxAge: maxAge) {
                return cached
            }
            if let disk = await loadDiskCachedReadings(unit: unit, freshTTL: maxAge),
               disk.isFresh, !disk.readings.isEmpty {
                return disk.readings
            }
        }
        let key = readingsCacheKey(unit: unit) ?? unit
        let gen = cacheGeneration
        let entry: SingleFlightReadingFetch
        // 前台请求绝不复用后台低优在途任务，防止优先级反转
        if let existing = inFlightFetches[key], !existing.isFinished, existing.generation == gen, (background || !existing.background) {
            entry = existing
        } else {
            let task = Task<[Category: [Reading]], Error> {
                try await Self.fetch(unit: unit, background: background)
            }
            let created = SingleFlightReadingFetch(background: background, generation: gen, task: task)
            inFlightFetches[key] = created
            Task { @MainActor in
                do {
                    let fresh = try await task.value
                    if cacheGeneration == gen, !fresh.isEmpty {
                        saveCachedReadings(fresh, unit: unit, savedAt: Date())
                    }
                    completeSingleFlight(key: key, entry: created, result: .success(fresh))
                } catch {
                    completeSingleFlight(key: key, entry: created, result: .failure(error))
                }
            }
            entry = created
        }

        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled || entry.isFinished {
                    continuation.resume(throwing: CancellationError())
                    if entry.waiters.isEmpty && !entry.isFinished {
                        entry.isFinished = true
                        if inFlightFetches[key] === entry { inFlightFetches.removeValue(forKey: key) }
                        entry.task.cancel()
                    }
                    return
                }
                entry.waiters[waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor in
                guard let cont = entry.waiters.removeValue(forKey: waiterID) else { return }
                cont.resume(throwing: CancellationError())
                if entry.waiters.isEmpty && !entry.isFinished {
                    entry.isFinished = true
                    if inFlightFetches[key] === entry { inFlightFetches.removeValue(forKey: key) }
                    entry.task.cancel()
                }
            }
        }
    }

    @MainActor
    private static func completeSingleFlight(key: String, entry: SingleFlightReadingFetch, result: Result<[Category: [Reading]], Error>) {
        guard !entry.isFinished else { return }
        entry.isFinished = true
        if inFlightFetches[key] === entry {
            inFlightFetches.removeValue(forKey: key)
        }
        let waiters = entry.waiters
        entry.waiters.removeAll()
        for (_, cont) in waiters {
            cont.resume(with: result)
        }
    }

    @MainActor
    static func clearMemoryCache() {
        cacheGeneration &+= 1
        memoryCache.removeAll()
        let active = inFlightFetches
        inFlightFetches.removeAll()
        for (_, entry) in active {
            entry.isFinished = true
            entry.task.cancel()
            let waiters = entry.waiters
            entry.waiters.removeAll()
            for (_, cont) in waiters {
                cont.resume(throwing: CancellationError())
            }
        }
    }

    @MainActor
    private static func readingsCacheKey(unit: String) -> String? {
        let uid = Net.shared.userid
        guard !uid.isEmpty, !unit.isEmpty else { return nil }
        return "com.patrol.checkin.homeReadings.\(Net.server).\(uid).\(unit)"
    }

    private static func readingsDiskKey(unit: String) -> String {
        "home_readings_v1|\(unit)"
    }

    nonisolated private static func decodeEnvelope(_ env: CachedEnvelope) -> [Category: [Reading]] {
        var mapped: [Category: [Reading]] = [:]
        for (k, v) in env.readings {
            if let cat = Category(rawValue: k) {
                switch cat {
                case .flow: mapped[cat] = Self.sortFlowReadings(v)
                case .quality: mapped[cat] = Self.sortQualityOrInstrumentReadings(v, keepOutflowZeroInPlace: true)
                case .instrument: mapped[cat] = Self.sortQualityOrInstrumentReadings(v, keepOutflowZeroInPlace: false)
                case .equipment: mapped[cat] = v
                }
            }
        }
        return mapped
    }

    @MainActor
    static func peekCachedReadings(unit: String) -> (readings: [Category: [Reading]], savedAt: Date?)? {
        guard let key = readingsCacheKey(unit: unit) else { return nil }
        if let mem = memoryCache[key] {
            return (mem.readings, mem.savedAt)
        }
        if let hit = DiskSWRCache.shared.peekMemory(
            CachedEnvelope.self,
            namespace: DiskSWRCache.currentNamespace(),
            key: readingsDiskKey(unit: unit),
            freshTTL: 300,
            maxStaleTTL: 7 * 86400
        ) {
            let mapped = decodeEnvelope(hit.value)
            if !mapped.isEmpty {
                memoryCache[key] = (mapped, hit.value.savedAt)
                return (mapped, hit.value.savedAt)
            }
        }
        return nil
    }

    @MainActor
    static func loadCachedReadings(unit: String) -> (readings: [Category: [Reading]], savedAt: Date?)? {
        peekCachedReadings(unit: unit)
    }

    @MainActor
    static func loadDiskCachedReadings(unit: String, freshTTL: TimeInterval = 300) async -> (readings: [Category: [Reading]], savedAt: Date?, isFresh: Bool)? {
        guard let key = readingsCacheKey(unit: unit) else { return nil }
        if let mem = memoryCache[key] {
            return (mem.readings, mem.savedAt, Date().timeIntervalSince(mem.savedAt) <= freshTTL)
        }
        let ns = DiskSWRCache.currentNamespace()
        if let hit = await DiskSWRCache.shared.load(
            CachedEnvelope.self,
            namespace: ns,
            key: readingsDiskKey(unit: unit),
            freshTTL: freshTTL,
            maxStaleTTL: 7 * 86400
        ) {
            let mapped = decodeEnvelope(hit.value)
            if !mapped.isEmpty {
                memoryCache[key] = (mapped, hit.value.savedAt)
                return (mapped, hit.value.savedAt, hit.isFresh)
            }
        }
        return nil
    }

    @MainActor
    private static func saveCachedReadings(_ map: [Category: [Reading]], unit: String, savedAt: Date) {
        guard !map.isEmpty, let key = readingsCacheKey(unit: unit) else { return }
        memoryCache[key] = (map, savedAt)
        var raw: [String: [Reading]] = [:]
        for (k, v) in map { raw[k.rawValue] = v }
        let env = CachedEnvelope(readings: raw, savedAt: savedAt)
        DiskSWRCache.shared.save(env, namespace: DiskSWRCache.currentNamespace(), key: readingsDiskKey(unit: unit))
    }

    @discardableResult
    private func load(quiet: Bool = false, maxAge: TimeInterval = 0) async -> Bool {
        guard !unit.isEmpty, unit == app.unit else { return false }
        let id = UUID()
        loadID = id
        defer {
            if loadID == id {
                loading = false
                inFlight = false
            }
        }
        var effectiveQuiet = quiet
        if displayedUnit != unit || readings.isEmpty {
            if displayedUnit != unit {
                updatedAt = nil
                isFromCache = false
                error = nil
            }
            if let mem = Self.peekCachedReadings(unit: unit) {
                readings = mem.readings
                updatedAt = mem.savedAt
                let isRecentMemoryHit = mem.savedAt.map { Date().timeIntervalSince($0) <= 25 } ?? false
                isFromCache = !isRecentMemoryHit
                effectiveQuiet = true
                displayedUnit = unit
                publishSnapshot()
            } else {
                displayedUnit = unit
                if readings.isEmpty { loading = true }
                if let disk = await Self.loadDiskCachedReadings(unit: unit, freshTTL: max(25, maxAge)) {
                    guard loadID == id, unit == app.unit else { return false }
                    readings = disk.readings
                    updatedAt = disk.savedAt
                    isFromCache = !disk.isFresh
                    effectiveQuiet = true
                    publishSnapshot()
                } else {
                    guard loadID == id, unit == app.unit else { return false }
                    readings = [:]
                    effectiveQuiet = false
                    publishSnapshot()
                }
            }
        }
        inFlight = true
        if !effectiveQuiet {
            loading = true
            error = nil
        }
        do {
            let next = try await Self.fetchOrCached(unit: unit, maxAge: maxAge)
            try Task.checkCancellation()
            guard loadID == id, unit == app.unit else { return false }
            let now = Date()
            let changed = readings != next
            let wasFromCache = isFromCache
            let prevClock = updatedAt.map { Self.updateClock.string(from: $0) }
            let nextClock = Self.updateClock.string(from: now)
            if changed { readings = next }
            if displayedUnit != unit { displayedUnit = unit }
            if wasFromCache || prevClock != nextClock || updatedAt == nil { updatedAt = now }
            if isFromCache { isFromCache = false }
            if error != nil { error = nil }
            Self.saveCachedReadings(next, unit: unit, savedAt: now)
            publishSnapshot()
            var seenLiveKeys = Set<String>()
            var flat: [(pointID: String, name: String, valueText: String, digital: Bool)] = []
            for cat in Category.allCases {
                for row in next[cat] ?? [] {
                    let dedup = row.pointId.isEmpty ? row.name : row.pointId
                    guard seenLiveKeys.insert(dedup).inserted else { continue }
                    flat.append((pointID: row.pointId, name: row.name, valueText: row.value, digital: row.digital))
                }
            }
            let limitSoundPlayed = !limitStore.limits.isEmpty && limitStore.notifyIfNewlyExceeded(flat)
            let resolvedPlantName = app.unitName == "正在加载…" ? "" : app.unitName
            DataAnomalyStore.shared.observeLiveReadings(
                plantID: unit,
                plantName: resolvedPlantName,
                readings: flat,
                operatorName: app.currentUserName,
                playFeedback: !limitSoundPlayed
            )
            if !limitStore.limits.isEmpty && !app.isAggregateUnit {
                limitStore.pollOffHomeLimitsIfNeeded(
                    plantID: unit,
                    plantName: resolvedPlantName,
                    seenHomePointIDs: seenLiveKeys
                )
            }
            if !app.orgUnits.isEmpty || !app.plants.isEmpty {
                DataAnomalyStore.shared.scheduleAutoScanIfNeeded(
                    plantID: unit,
                    plantName: resolvedPlantName,
                    operatorName: app.currentUserName,
                    orgUnits: app.orgUnits,
                    isAggregate: app.isAggregateUnit
                )
            }
            if !app.isAggregateUnit {
                PlantEquipmentHubPrewarmer.shared.prewarmIfNeeded(
                    unit: unit,
                    fallbackHomeEquipment: next[.equipment] ?? []
                )
            }
            return true
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && loadID == id && unit == app.unit {
                self.error = error.localizedDescription
            }
            return false
        }
    }

    nonisolated static func fetch(unit: String, background: Bool = false) async throws -> [Category: [Reading]] {
        let raw = try await Net.shared.query(
            "SIPAIIS_DataCenter/zone/getBizWaterDataByFile4GY.do",
            ["unitId": unit, "ng": ""],
            background: background)
        let root = Net.dict(raw)
        let payload = root["result"] ?? root["data"] ?? raw
        let decoded = Net.objectRows(payload)
        let candidate = decoded?.first ?? Net.dict(payload)
        guard decoded?.isEmpty == true || Category.allCases.contains(where: {
            if let v = candidate[$0.rawValue], !(v is NSNull) { return true }
            return false
        }) else {
            throw APIError.message(Net.message(raw, fallback: "服务器未返回厂区指标配置"))
        }
        var next: [Category: [Reading]] = [:]
        for category in Category.allCases {
            let entries = Net.array(candidate, key: category.rawValue)
            let rows: [Reading]
            switch category {
            case .equipment:
                rows = entries.flatMap { item -> [Reading] in
                    let name = Net.str(item, "name")
                    guard !name.isEmpty else { return [] }
                    return [Reading(pointId: Net.str(item, "runMPointId"), name: name + "运行", value: PlantReadingValue.clean(Net.str(item, "runStatus")), digital: true),
                            Reading(pointId: Net.str(item, "faultMPointId"), name: name + "故障", value: PlantReadingValue.clean(Net.str(item, "faultStatus")), digital: true)]
                }
            case .instrument:
                rows = entries.flatMap { item -> [Reading] in
                    let options = Net.array(item, key: "option")
                    if options.isEmpty { return reading(item).map { [$0] } ?? [] }
                    return options.compactMap { reading($0, group: Net.str(item, "name")) }
                }
            case .quality:
                let readings = entries.flatMap { group in
                    let options = Net.array(group, key: "option")
                    if options.isEmpty {
                        guard group["value"] != nil || group["mpointId"] != nil else { return [] as [Reading] }
                        return reading(group).map { [$0] } ?? []
                    }
                    return options.compactMap { reading($0, group: Net.str(group, "name")) }
                }
                let outflow = readings.filter { $0.name.hasPrefix("出水") }
                let inflow = readings.filter { $0.name.hasPrefix("进水") }
                let other = readings.filter { !$0.name.hasPrefix("出水") && !$0.name.hasPrefix("进水") }
                rows = outflow + inflow + other
            case .flow:
                let readings = entries.flatMap { group in
                    let options = Net.array(group, key: "option")
                    if options.isEmpty {
                        guard group["value"] != nil || group["mpointId"] != nil else { return [] as [Reading] }
                        return reading(group).map { [$0] } ?? []
                    }
                    return options.compactMap { reading($0, group: Net.str(group, "name")) }
                }
                rows = Self.sortFlowReadings(readings)
            }
            var seen = Set<String>()
            let visible = rows.filter { FormOption.showsProcessItem($0.name) && seen.insert($0.id).inserted }
            switch category {
            case .flow:
                next[category] = visible
            case .quality:
                next[category] = Self.sortQualityOrInstrumentReadings(visible, keepOutflowZeroInPlace: true)
            case .instrument:
                next[category] = Self.sortQualityOrInstrumentReadings(visible, keepOutflowZeroInPlace: false)
            case .equipment:
                next[category] = visible.filter { !$0.value.isEmpty } + visible.filter { $0.value.isEmpty }
            }
        }
        return next
    }

    nonisolated private static func reading(_ item: [String: Any], group: String = "") -> Reading? {
        let name = PlantReadingValue.clean(Net.str(item, "name"))
        guard !name.isEmpty else { return nil }
        let groupName = PlantReadingValue.clean(group).replacingOccurrences(of: "入水", with: "进水")
        let directions = ["进水", "出水"].filter { groupName.contains($0) }
        let prefix = directions.count == 1 ? directions[0] : groupName
        let nameWithDirection = name.replacingOccurrences(of: "入水", with: "进水")
        let hasDirection = nameWithDirection.contains("进水") || nameWithDirection.contains("出水")
        let title = prefix.isEmpty || nameWithDirection.hasPrefix(prefix) || hasDirection
            ? nameWithDirection : prefix + nameWithDirection
        let raw = PlantReadingValue.clean(Net.str(item, "value"))
        let signalRaw = Net.str(item, "signaltype")
        let signal = (signalRaw.isEmpty ? Net.str(item, "signalType") : signalRaw).uppercased()
        let digital = signal == "DI" || signal == "DO"
        let unitRaw = ["unit", "parmunit", "parmUnit", "mpunit"]
            .map { PlantReadingValue.clean(Net.str(item, $0)) }
            .first(where: { !$0.isEmpty }) ?? ""
        let value = digital || raw.isEmpty ? raw : PlantReadingValue.withUnit(raw, unit: unitRaw)
        return Reading(pointId: Net.str(item, "mpointId"), name: title, value: value, digital: digital)
    }

    /// 水量页签按时间维度配对排序（同维度下进水与出水紧挨展示：瞬时→今日→昨日→本月→总累计→其他），便于一眼对比进出水差异
    nonisolated static func sortFlowReadings(_ readings: [Reading]) -> [Reading] {
        func periodRank(_ name: String) -> Int {
            let n = name.replacingOccurrences(of: " ", with: "")
            if n.contains("瞬时") || (n.contains("流量") && !n.contains("累计")) { return 0 }
            if n.contains("今日") || n.contains("今天") || n.contains("当日")
                || (n.contains("日累计") && !n.contains("昨") && !n.contains("前")) { return 1 }
            if n.contains("昨日") || n.contains("昨天") { return 2 }
            if n.contains("本月") || n.contains("当月") || (n.contains("月累计") && !n.contains("上月")) { return 3 }
            if n.contains("总累计") || n.contains("累计总量") || n.contains("累计") { return 4 }
            return 5
        }
        func directionRank(_ name: String) -> Int {
            if name.contains("进水") || name.contains("入水") { return 0 }
            if name.contains("出水") { return 1 }
            return 2
        }
        return readings.enumerated().sorted { lhs, rhs in
            let lp = periodRank(lhs.element.name)
            let rp = periodRank(rhs.element.name)
            if lp != rp { return lp < rp }
            let ld = directionRank(lhs.element.name)
            let rd = directionRank(rhs.element.name)
            if ld != rd { return ld < rd }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// 判断模拟量/开关量是否具备有效非零读数（空值、"—" 及 0 值模拟量视为无数据，统一排到列表末尾）
    nonisolated static func hasEffectiveReading(_ reading: Reading) -> Bool {
        let trimmed = reading.value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "—", trimmed != "-", trimmed != "--" else { return false }
        if reading.digital { return true }
        guard let num = SCADALimitStore.parseNumericValue(trimmed), num.isFinite else { return false }
        return abs(num) > 1e-9
    }

    /// 水质与仪表页签排序：有效非零读数按原序排在前面，0 值与空值（无数据）自动移至末尾；
    /// 当 `keepOutflowZeroInPlace` 为 true（首页「水质」页签）时，出水测点数值为 0 仍保持原位不后移。
    nonisolated static func sortQualityOrInstrumentReadings(
        _ readings: [Reading],
        keepOutflowZeroInPlace: Bool = false
    ) -> [Reading] {
        func staysInPrimary(_ r: Reading) -> Bool {
            if hasEffectiveReading(r) { return true }
            guard keepOutflowZeroInPlace else { return false }
            let normName = r.name.replacingOccurrences(of: " ", with: "")
            guard normName.hasPrefix("出水") else { return false }
            let trimmed = r.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "—", trimmed != "-", trimmed != "--" else { return false }
            return SCADALimitStore.parseNumericValue(trimmed)?.isFinite == true
        }
        let valid = placePHAfterAmmonia(readings.filter { staysInPrimary($0) })
        let deferred = readings.filter { !staysInPrimary($0) }
        let zeroOnly = placePHAfterAmmonia(deferred.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        let emptyOnly = placePHAfterAmmonia(deferred.filter { $0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        return valid + zeroOnly + emptyOnly
    }

    /// 首页「水质」页签：将「出水 PH」与「进水 PH」分别调整到「出水氨氮」和「进水氨氮」后面（其他测点保持原序）
    nonisolated private static func placePHAfterAmmonia(_ list: [Reading]) -> [Reading] {
        var reordered = list
        for prefixes in [["出水"], ["进水", "入水"]] {
            func matchesPrefix(_ name: String) -> Bool {
                let n = name.replacingOccurrences(of: " ", with: "")
                return prefixes.contains { n.hasPrefix($0) }
            }
            func isPH(_ r: Reading) -> Bool {
                let n = r.name.replacingOccurrences(of: " ", with: "").lowercased()
                return matchesPrefix(r.name) && n.contains("ph")
            }
            func isAmmonia(_ r: Reading) -> Bool {
                let n = r.name.replacingOccurrences(of: " ", with: "").lowercased()
                return matchesPrefix(r.name) && (n.contains("氨氮") || n.contains("nh3"))
            }
            if let phIdx = reordered.firstIndex(where: isPH),
               let nhIdx = reordered.firstIndex(where: isAmmonia),
               phIdx < nhIdx {
                let phItem = reordered.remove(at: phIdx)
                if let newNHIdx = reordered.firstIndex(where: isAmmonia) {
                    reordered.insert(phItem, at: newNHIdx + 1)
                } else {
                    reordered.insert(phItem, at: min(phIdx, reordered.count))
                }
            }
        }
        return reordered
    }

}

struct PlantReadingValue: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let name: String
    let value: String
    let digital: Bool
    var valueColor: Color = C.bodyText
    var numberSize: CGFloat = 15.5
    var unitSize: CGFloat = 11.5
    var numberWeight: Font.Weight = .medium

    nonisolated private static let missingTokens: Set<String> = [
        "", "-", "--", "—", "null", "<null>", "nan", "+nan", "-nan",
        "inf", "+inf", "-inf", "infinity", "+infinity", "-infinity", "n/a"
    ]

    nonisolated static func clean(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return missingTokens.contains(trimmed.lowercased()) ? "" : trimmed
    }

    nonisolated static func normalizeUnit(_ rawUnit: String) -> String {
        var u = rawUnit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty else { return "" }
        u = u.replacingOccurrences(of: "m^3", with: "m³", options: .caseInsensitive)
            .replacingOccurrences(of: "m3", with: "m³", options: .caseInsensitive)
            .replacingOccurrences(of: " / ", with: "/")
            .replacingOccurrences(of: "/ ", with: "/")
            .replacingOccurrences(of: " /", with: "/")
        let lower = u.lowercased()
        switch lower {
        case "mg/l": return "mg/L"
        case "ug/l", "μg/l": return "μg/L"
        case "g/l": return "g/L"
        case "ml/l": return "mL/L"
        case "ntu": return "NTU"
        case "°c", "℃": return "℃"
        case "kw": return "kW"
        case "kwh", "kw·h", "kw.h": return "kWh"
        case "kv": return "kV"
        case "kva": return "kVA"
        case "a": return "A"
        case "v": return "V"
        case "mpa": return "MPa"
        case "kpa": return "kPa"
        case "pa": return "Pa"
        case "hz": return "Hz"
        case "mv": return "mV"
        case "us/cm", "μs/cm": return "μS/cm"
        case "ms/cm": return "mS/cm"
        case "m³/h": return "m³/h"
        case "m³/min": return "m³/min"
        case "m³/s": return "m³/s"
        case "nm³/h": return "Nm³/h"
        case "m³/d", "m³/day": return "m³/d"
        case "l/s": return "L/s"
        case "l/min": return "L/min"
        case "l/h": return "L/h"
        default:
            return u
        }
    }

    nonisolated static func withUnit(_ value: String, unit: String) -> String {
        let normalizedUnit = normalizeUnit(unit)
        let normalizedValue = value
            .replacingOccurrences(of: "m^3", with: "m³", options: .caseInsensitive)
            .replacingOccurrences(of: "m3", with: "m³", options: .caseInsensitive)
        guard !normalizedUnit.isEmpty else { return normalizedValue }
        let existingParts = splitNumberAndUnit(normalizedValue)
        if !existingParts.unit.isEmpty {
            return normalizedValue
        }
        guard !normalizedValue.lowercased().hasSuffix(normalizedUnit.lowercased()) else {
            return normalizedValue
        }
        return normalizedValue + " " + normalizedUnit
    }

    nonisolated private static let numberRegex = try? NSRegularExpression(
        pattern: #"^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?"#
    )
    nonisolated private static let posixLocale = Locale(identifier: "en_US_POSIX")

    nonisolated private static func leadingNumberRange(in text: String) -> Range<String.Index>? {
        guard let regex = numberRegex else { return nil }
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: fullRange) else { return nil }
        return Range(match.range, in: text)
    }

    nonisolated static func displayValue(_ value: String) -> String {
        guard let digits = leadingNumberRange(in: value) else { return value }
        let number = String(value[digits])
        guard number.contains(".") || number.localizedCaseInsensitiveContains("e") else { return value }
        let suffix = String(value[digits.upperBound...])
        if let first = suffix.trimmingCharacters(in: .whitespaces).first,
           first.isNumber || ["-", "+", ":", "."].contains(first) { return value }
        guard var decimal = Decimal(string: number, locale: posixLocale), !decimal.isNaN else { return value }
        var rounded = Decimal()
        NSDecimalRound(&rounded, &decimal, 4, .plain)
        if rounded == 0 && decimal == 0 {
            return "0" + suffix
        }
        if rounded == 0, decimal != 0, let tiny = Double(number), tiny.isFinite, tiny != 0 {
            return String(format: "%.4g", locale: posixLocale, tiny) + suffix
        }
        return NSDecimalNumber(decimal: rounded).stringValue + suffix
    }

    /// Computes LED lamp color, active glow state, and semantic VoiceOver status in one pass.
    /// Shares `PlantReadingIcon.isFaultChannel` so fault/overheat/e-stop channels NEVER invert polarity.
    nonisolated static func digitalStatus(name: String, value: String) -> (color: Color, active: Bool, label: String) {
        let isFault = PlantReadingIcon.isFaultChannel(name)
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let code: Double? = {
            if let parsed = Double(trimmed), parsed.isFinite { return parsed }
            let lower = trimmed.lowercased()
            if ["true", "yes", "on", "运行", "运行中", "启动", "开", "开启", "开到位", "故障", "报警", "异常"].contains(lower) {
                return 1
            }
            if ["false", "no", "off", "停止", "已停止", "停机", "关", "关闭", "关到位", "正常", "无故障"].contains(lower) {
                return 0
            }
            return nil
        }()
        if isFault {
            if let code, code > 0 {
                let mild = name.contains("警告") || name.contains("需维护") || name.contains("超时")
                return (mild ? C.warnOrange : C.dangerRed, true, mild ? "预警" : "故障报警")
            }
            return (Color(uiColor: .systemGray3), false, code == nil ? "无状态" : "正常")
        }
        guard let code else {
            return (Color(uiColor: .systemGray3), false, "无状态")
        }
        if code <= 0 {
            return (C.dangerRed, true, "停止")
        }
        return (C.okGreen, true, "运行")
    }

    nonisolated static func splitNumberAndUnit(_ formatted: String) -> (number: String, unit: String) {
        guard let range = leadingNumberRange(in: formatted) else {
            return (formatted, "")
        }
        let num = String(formatted[range])
        let rawUnit = String(formatted[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        if let first = rawUnit.first, first.isNumber || ["-", "+", ":", ".", ",", "/", "~"].contains(first) {
            return (formatted, "")
        }
        return (num, normalizeUnit(rawUnit))
    }

    /// 为万级及以上的纯数值（如百万立方米级累计流量 `1387724`）添加千分位分隔符，提升手机端可读性。
    nonisolated static func formatGroupedNumber(_ rawNumber: String) -> String {
        let trimmed = rawNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(","), !trimmed.localizedCaseInsensitiveContains("e") else {
            return rawNumber
        }
        let isNeg = trimmed.hasPrefix("-")
        let isPos = trimmed.hasPrefix("+")
        let body = (isNeg || isPos) ? String(trimmed.dropFirst()) : trimmed
        let comps = body.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let intPart = comps.first, intPart.count >= 4, intPart.allSatisfy(\.isNumber) else {
            return rawNumber
        }
        var grouped = ""
        grouped.reserveCapacity(intPart.count + intPart.count / 3)
        for (idx, ch) in intPart.reversed().enumerated() {
            if idx > 0 && idx % 3 == 0 {
                grouped.append(",")
            }
            grouped.append(ch)
        }
        let prefix = isNeg ? "-" : (isPos ? "+" : "")
        let formattedInt = prefix + String(grouped.reversed())
        if comps.count == 2 {
            return formattedInt + "." + comps[1]
        }
        return formattedInt
    }

    private static func digitalSymbol(for label: String) -> String {
        switch label {
        case "运行": return "play.circle.fill"
        case "停止": return "stop.circle.fill"
        case "故障报警": return "exclamationmark.triangle.fill"
        case "预警": return "exclamationmark.circle.fill"
        case "正常": return "checkmark.circle"
        default: return "minus.circle"
        }
    }

    var body: some View {
        if digital {
            let status = Self.digitalStatus(name: name, value: value)
            let symbol = Self.digitalSymbol(for: status.label)
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 11.5, weight: .semibold))
                    .accessibilityHidden(true)
                Text(status.label)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(status.active ? status.color : C.sub)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(
                (status.active ? status.color : C.sub).opacity(status.active ? 0.14 : 0.10),
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    (status.active ? status.color : C.sub).opacity(status.active ? 0.28 : 0.16),
                    lineWidth: 0.55
                )
            )
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text(status.label))
        } else if value.isEmpty {
            Text("—")
                .font(.system(size: numberSize, weight: .regular))
                .foregroundColor(C.sub)
                .accessibilityLabel("暂无数据")
        } else {
            let formatted = Self.displayValue(value)
            let parts = Self.splitNumberAndUnit(formatted)
            let displayNum = Self.formatGroupedNumber(parts.number)
            if parts.unit.isEmpty {
                Text(displayNum)
                    .font(.system(size: numberSize, weight: numberWeight))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                    .foregroundColor(valueColor)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(displayNum)
                        .font(.system(size: numberSize, weight: numberWeight))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)
                        .foregroundColor(valueColor)
                    Text(parts.unit)
                        .font(.system(size: unitSize, weight: .regular))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .foregroundColor(C.sub)
                }
            }
        }
    }
}

/// 通用矢量微章组件（深浅模式自适应底板 + 半透圆角矩形 + 精细描边 + 高清矢量图标/化学简写）
/// 零位图糊边、零深色模式刺眼白底，且纯原生矢量绘制确保列表 120fps 丝滑滚动。
struct AdaptiveIconBadge: View, Equatable {
    @Environment(\.colorScheme) private var colorScheme

    enum Content: Equatable {
        case glyph(String)
        case symbol(String)
    }

    let content: Content
    let accent: Color
    var size: CGFloat = 30
    var cornerRatio: CGFloat = 0.30

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.content == rhs.content && lhs.size == rhs.size && lhs.cornerRatio == rhs.cornerRatio && lhs.accent == rhs.accent
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * cornerRatio, style: .continuous)
        ZStack {
            shape.fill(C.surface)
            shape.fill(
                LinearGradient(
                    colors: [
                        accent.opacity(colorScheme == .dark ? 0.26 : 0.16),
                        accent.opacity(colorScheme == .dark ? 0.12 : 0.08)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            shape.strokeBorder(
                accent.opacity(colorScheme == .dark ? 0.36 : 0.24),
                lineWidth: colorScheme == .dark ? 0.65 : 0.55
            )
            switch content {
            case .glyph(let text):
                glyphView(text)
            case .symbol(let symbolName):
                Image(systemName: symbolName)
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(accent)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func glyphView(_ text: String) -> some View {
        if let subIdx = text.firstIndex(where: { $0 == "₂" || $0 == "₃" }) {
            let base = String(text[..<subIdx])
            let subChar = text[subIdx] == "₃" ? "3" : "2"
            HStack(alignment: .lastTextBaseline, spacing: 0.5) {
                Text(base)
                    .font(.system(size: size * 0.36, weight: .bold, design: .rounded))
                    .tracking(-0.35)
                Text(subChar)
                    .font(.system(size: size * 0.25, weight: .heavy, design: .rounded))
                    .baselineOffset(-size * 0.05)
            }
            .foregroundStyle(accent)
            .lineLimit(1)
            .minimumScaleFactor(0.68)
            .padding(.horizontal, 1.5)
        } else {
            let ratio: CGFloat = text.count <= 2 ? 0.40 : 0.33
            Text(text)
                .font(.system(size: size * ratio, weight: .bold, design: .rounded))
                .tracking(text.count <= 2 ? -0.25 : -0.45)
                .foregroundStyle(accent)
                .lineLimit(1)
                .minimumScaleFactor(0.68)
                .padding(.horizontal, 1.5)
        }
    }
}

struct PlantReadingIcon: View, Equatable {
    let name: String
    var isWaterVolume = false
    var size: CGFloat = 30

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.name == rhs.name && lhs.isWaterVolume == rhs.isWaterVolume && lhs.size == rhs.size
    }

    enum Kind: String, Equatable {
        case cod, bod, ph, nh3, tn, tp, doValue, ss, chlorine, orp, conductivity
        case waterVolume, flowRate
        case level, temperature, pressure, airflow, frequency, electrical, valveOpening, runtime
        case faultChannel, blower, pump, mechanical, valve, dosing, controlMode, genericEquipment
    }

    struct Spec: Equatable {
        let kind: Kind
        let content: AdaptiveIconBadge.Content
        let palette: PaletteToken
    }

    enum PaletteToken: Equatable {
        case amber, teal, sky, indigo, violet, aqua, ochre, emerald, rose, ocean, coral, gold, slate

        private static func makeColor(light: UInt32, dark: UInt32) -> Color {
            Color(UIColor { traits in
                let hex = traits.userInterfaceStyle == .dark ? dark : light
                return UIColor(
                    red: CGFloat((hex >> 16) & 0xFF) / 255,
                    green: CGFloat((hex >> 8) & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255,
                    alpha: 1
                )
            })
        }

        private static let amberColor = makeColor(light: 0xB45309, dark: 0xFF9F0A)
        private static let tealColor = makeColor(light: 0x0D605A, dark: 0x2DD4BF)
        private static let skyColor = makeColor(light: 0x0369A1, dark: 0x38BDF8)
        private static let indigoColor = makeColor(light: 0x4338CA, dark: 0x818CF8)
        private static let violetColor = makeColor(light: 0x6D28D9, dark: 0xC084FC)
        private static let aquaColor = makeColor(light: 0x0C5F78, dark: 0x22D3EE)
        private static let ochreColor = makeColor(light: 0x8A3C0B, dark: 0xFBBF24)
        private static let emeraldColor = makeColor(light: 0x046548, dark: 0x34D399)
        private static let roseColor = makeColor(light: 0xBE185D, dark: 0xF472B6)
        private static let oceanColor = makeColor(light: 0x1D4ED8, dark: 0x60A5FA)
        private static let coralColor = makeColor(light: 0xA8320A, dark: 0xFB923C)
        private static let goldColor = makeColor(light: 0x854D0E, dark: 0xFACC15)
        private static let slateColor = makeColor(light: 0x475569, dark: 0x94A3B8)

        var color: Color {
            switch self {
            case .amber: return Self.amberColor
            case .teal: return Self.tealColor
            case .sky: return Self.skyColor
            case .indigo: return Self.indigoColor
            case .violet: return Self.violetColor
            case .aqua: return Self.aquaColor
            case .ochre: return Self.ochreColor
            case .emerald: return Self.emeraldColor
            case .rose: return Self.roseColor
            case .ocean: return Self.oceanColor
            case .coral: return Self.coralColor
            case .gold: return Self.goldColor
            case .slate: return Self.slateColor
            }
        }
    }

    nonisolated private static let faultKeywords = [
        "故障", "报警", "告警", "过载", "急停", "保护", "缺相", "断相",
        "漏水", "渗漏", "浸水", "超温", "过热", "过流", "过压", "欠压",
        "失电", "卡阻", "警告", "需维护", "超时", "跳闸", "堵转", "异常"
    ]

    nonisolated private static let roomPrefixes = [
        "进水泵房", "提升泵房", "回流泵房", "污泥泵房", "鼓风机房", "风机房",
        "曝气沉砂池", "曝气池", "脱水机房", "加药间", "配电房", "在线仪表房"
    ]

    nonisolated static func isFaultChannel(_ name: String) -> Bool {
        if name.hasSuffix("运行")
            && !name.contains("故障")
            && !name.contains("报警")
            && !name.contains("告警")
            && !name.contains("异常") {
            return false
        }
        return faultKeywords.contains { name.contains($0) }
    }

    nonisolated private static func containsASCIIWord(_ token: String, in lowerText: String) -> Bool {
        var searchStart = lowerText.startIndex
        while let range = lowerText.range(of: token, range: searchStart..<lowerText.endIndex) {
            let leftOK: Bool = {
                guard range.lowerBound > lowerText.startIndex else { return true }
                let prev = lowerText[lowerText.index(before: range.lowerBound)]
                return !(prev.isASCII && prev.isLetter)
            }()
            let rightOK: Bool = {
                guard range.upperBound < lowerText.endIndex else { return true }
                let next = lowerText[range.upperBound]
                return !(next.isASCII && next.isLetter)
            }()
            if leftOK && rightOK { return true }
            searchStart = range.upperBound
        }
        return false
    }

    private final class SpecCacheBox: @unchecked Sendable {
        static let shared = SpecCacheBox()
        private let lock = NSLock()
        private var cache: [String: Spec] = [:]
        func get(_ key: String) -> Spec? {
            lock.lock()
            let v = cache[key]
            lock.unlock()
            return v
        }
        func set(_ spec: Spec, forKey key: String) {
            lock.lock()
            if cache.count >= 512 { cache.removeAll(keepingCapacity: true) }
            cache[key] = spec
            lock.unlock()
        }
    }

    nonisolated static func resolveSpec(name: String, isWaterVolume: Bool = false) -> Spec {
        let cacheKey = isWaterVolume ? "V|\(name)" : "N|\(name)"
        if let hit = SpecCacheBox.shared.get(cacheKey) {
            return hit
        }
        let computed = computeSpec(name: name, isWaterVolume: isWaterVolume)
        SpecCacheBox.shared.set(computed, forKey: cacheKey)
        return computed
    }

    nonisolated private static func computeSpec(name: String, isWaterVolume: Bool) -> Spec {
        let text = name.lowercased()

        // 1) 故障 / 报警 / 保护类监测点最优先（避免「流量计故障」「COD分析仪故障」「绕组超温报警」被误判为水量/水质/仪表）
        if isFaultChannel(name) {
            return Spec(kind: .faultChannel, content: .symbol("exclamationmark.triangle.fill"), palette: .amber)
        }

        // 2) 水量页签
        if isWaterVolume {
            let isInstantFlow = text.contains("瞬时") || (text.contains("流量") && !text.contains("累计"))
            let sym: String = {
                if isInstantFlow {
                    if #available(iOS 16.0, *) { return "water.waves" }
                }
                return "drop.fill"
            }()
            return Spec(kind: isInstantFlow ? .flowRate : .waterVolume, content: .symbol(sym), palette: .ocean)
        }

        // 3) 水质参数（精准化学缩写 + 统一品牌蓝，避免多色杂乱）
        if text.contains("cod") || text.contains("化学需氧量") {
            return Spec(kind: .cod, content: .glyph("COD"), palette: .ocean)
        }
        if text.contains("bod") || text.contains("生化需氧量") {
            return Spec(kind: .bod, content: .glyph("BOD"), palette: .ocean)
        }
        if text.contains("氨氮") || text.contains("nh3") || text.contains("nh4") {
            return Spec(kind: .nh3, content: .glyph("NH₃"), palette: .ocean)
        }
        if text.contains("酸碱") || containsASCIIWord("ph", in: text) {
            return Spec(kind: .ph, content: .glyph("pH"), palette: .ocean)
        }
        if text.contains("总氮") || text.contains("硝态氮") || text.contains("no3") || containsASCIIWord("tn", in: text) {
            return Spec(kind: .tn, content: .glyph("TN"), palette: .ocean)
        }
        if text.contains("总磷") || containsASCIIWord("tp", in: text) {
            return Spec(kind: .tp, content: .glyph("TP"), palette: .ocean)
        }
        if text.contains("溶解氧") || text.contains("溶氧") || (!text.contains("通道") && containsASCIIWord("do", in: text)) {
            return Spec(kind: .doValue, content: .glyph("DO"), palette: .ocean)
        }
        if text.contains("污泥浓度") || text.contains("mlss") || text.contains("悬浮物") || text.contains("浊度") || containsASCIIWord("ss", in: text) {
            return Spec(kind: .ss, content: .glyph("SS"), palette: .ocean)
        }
        if text.contains("余氯") || text.contains("总氯") || text.contains("cl2") {
            return Spec(kind: .chlorine, content: .glyph("Cl₂"), palette: .ocean)
        }
        if text.contains("氧化还原") || containsASCIIWord("orp", in: text) {
            return Spec(kind: .orp, content: .glyph("ORP"), palette: .ocean)
        }
        if text.contains("电导") || text.contains("盐度") || containsASCIIWord("ec", in: text) || containsASCIIWord("tds", in: text) {
            return Spec(kind: .conductivity, content: .glyph("EC"), palette: .ocean)
        }

        // 3.5) 生产看板设计规模 / 负荷率（避免「负荷率」误命中电气闪电图标）
        if text.contains("设计规模") {
            return Spec(kind: .waterVolume, content: .symbol("building.2.fill"), palette: .ocean)
        }
        if text.contains("负荷率") || text.contains("运行负荷") {
            return Spec(kind: .pressure, content: .symbol("gauge"), palette: .ocean)
        }

        // 4) 仪表与工艺遥测（冷静钢灰克制配色，先检查电/风/温/压/液/频，避免「电度累计量」「风量累计量」误入水量）
        if text.contains("电流") || text.contains("电压") || text.contains("电度") || text.contains("电表")
            || text.contains("电耗") || text.contains("单耗") || text.contains("功率")
            || text.contains("用电") || text.contains("电量") || text.contains("电能") || text.contains("能耗")
            || text.contains("kwh") || text.contains("三相") || text.contains("扭矩") || text.contains("负荷") {
            return Spec(kind: .electrical, content: .symbol("bolt.fill"), palette: .slate)
        }
        if text.contains("风量") || text.contains("气量") || text.contains("风速") {
            return Spec(kind: .airflow, content: .symbol("wind"), palette: .slate)
        }
        if text.contains("温度") || text.contains("水温") || text.contains("室温") || text.contains("油温") || text.contains("绕组") || text.contains("轴承温") {
            return Spec(kind: .temperature, content: .symbol("thermometer"), palette: .slate)
        }
        if text.contains("压力") || text.contains("压差") || text.contains("压强") || text.contains("真空")
            || text.contains("风压") || text.contains("水压") || text.contains("油压") || text.contains("气压") || text.contains("扬程")
            || containsASCIIWord("mpa", in: text) || containsASCIIWord("kpa", in: text) {
            return Spec(kind: .pressure, content: .symbol("gauge"), palette: .slate)
        }
        if text.contains("液位") || text.contains("水位") || text.contains("泥位") || text.contains("料位") || text.contains("池位") {
            let levelSym: String = {
                if #available(iOS 16.0, *) { return "humidity.fill" }
                return "drop.fill"
            }()
            return Spec(kind: .level, content: .symbol(levelSym), palette: .ocean)
        }
        if text.contains("频率") || text.contains("转速") || containsASCIIWord("hz", in: text) {
            return Spec(kind: .frequency, content: .glyph("Hz"), palette: .slate)
        }
        if text.contains("开度") || text.contains("阀位") || text.contains("闸位") || text.contains("导叶") || text.contains("行程") {
            return Spec(kind: .valveOpening, content: .symbol("dial.max.fill"), palette: .slate)
        }
        if text.contains("运行时间") || text.contains("运行时长") || text.contains("累计时间")
            || text.contains("累计运行") || text.contains("运行小时") || text.contains("启停次数") || text.contains("时长") {
            return Spec(kind: .runtime, content: .symbol("clock.fill"), palette: .slate)
        }
        if text.contains("流量") || text.contains("水量") || text.contains("排泥量")
            || text.contains("进水累计") || text.contains("入水累计") || text.contains("出水累计")
            || text.contains("日累计") || text.contains("总累计") || text.contains("累计量") {
            let sym: String = {
                if #available(iOS 16.0, *), text.contains("流量") && !text.contains("累计") {
                    return "water.waves"
                }
                return "drop.fill"
            }()
            return Spec(kind: text.contains("累计") ? .waterVolume : .flowRate, content: .symbol(sym), palette: .ocean)
        }

        // 5) 设备状态与开关量：剥离工段/泵房前缀防止「1#进水泵房粗格栅」「曝气沉砂池提升泵」误判
        var equipText = text
        for prefix in roomPrefixes {
            if let range = equipText.range(of: prefix), range.upperBound < equipText.endIndex {
                let tail = String(equipText[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty {
                    equipText = tail
                    break
                }
            }
        }
        if equipText.contains("格栅") || equipText.contains("搅拌") || equipText.contains("推流")
            || equipText.contains("刮泥") || equipText.contains("吸泥") || equipText.contains("行车") || equipText.contains("桁车")
            || equipText.contains("转盘")
            || equipText.contains("转刷") || equipText.contains("转碟") || equipText.contains("脱水")
            || equipText.contains("离心机") || equipText.contains("压滤") || equipText.contains("叠螺")
            || equipText.contains("板框") || equipText.contains("滗水器") || equipText.contains("砂水分离")
            || equipText.contains("输送") || equipText.contains("螺旋") || equipText.contains("浓缩") || equipText.contains("除砂") {
            return Spec(kind: .mechanical, content: .symbol("gearshape.2.fill"), palette: .ocean)
        }
        if equipText.contains("阀") || equipText.contains("闸") || equipText.contains("启闭") {
            return Spec(kind: .valve, content: .symbol("slider.horizontal.3"), palette: .ocean)
        }
        if equipText.contains("风机") || equipText.contains("鼓风") || equipText.contains("罗茨")
            || equipText.contains("空压机") || equipText.contains("磁悬浮") || equipText.contains("空气悬浮")
            || equipText.contains("曝气") {
            let sym: String = {
                if #available(iOS 16.0, *) { return "fanblades.fill" }
                return "wind"
            }()
            return Spec(kind: .blower, content: .symbol(sym), palette: .ocean)
        }
        if equipText.contains("泵") {
            return Spec(kind: .pump, content: .symbol("arrow.triangle.2.circlepath"), palette: .ocean)
        }
        if equipText.contains("加药") || equipText.contains("消毒") || equipText.contains("紫外")
            || equipText.contains("臭氧") || equipText.contains("除臭") || equipText.contains("碳源")
            || equipText.contains("次氯酸") || containsASCIIWord("pac", in: equipText) || containsASCIIWord("pam", in: equipText) {
            return Spec(kind: .dosing, content: .symbol("eyedropper.halffull"), palette: .ocean)
        }
        if equipText.contains("远程") || equipText.contains("就地") || equipText.contains("自动")
            || equipText.contains("手动") || equipText.contains("联锁") || equipText.contains("开关") || equipText.contains("控制") {
            return Spec(kind: .controlMode, content: .symbol("switch.2"), palette: .slate)
        }

        // 6) 其余通用设备默认矢量图标
        return Spec(kind: .genericEquipment, content: .symbol("gearshape.fill"), palette: .ocean)
    }

    var body: some View {
        let spec = Self.resolveSpec(name: name, isWaterVolume: isWaterVolume)
        AdaptiveIconBadge(
            content: spec.content,
            accent: spec.palette.color,
            size: size
        )
    }
}

/// 首页「水质 / 水量 / 仪表 / 设备 / 月报」中独立的「月报」页签面板：
/// 单独观察 DataAnomalyStore，仅在切到「月报」页签时挂载，零父级重绘，直接展示真实超标与同值明细及一键复制发领导汇报。
private struct HomeInlineAnomalyTabPanel: View {
    @ObservedObject private var store = DataAnomalyStore.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let plantID: String
    let onOpenFullReport: () -> Void
    let onTapRecord: (DataAnomalyRecord) -> Void
    let onCopyText: (String, String) -> Void

    private static var historyChartSymbol: String {
        if #available(iOS 16.0, *) { return "chart.xyaxis.line" }
        return "chart.line.uptrend.xyaxis"
    }

    var body: some View {
        let monthKey = store.currentMonthKey
        let summary = store.monthlySummary(monthKey: monthKey, plantID: plantID)
        let ongoingList = store.allOngoingRecords(plantID: plantID)
        let monthItems = store.records(forMonth: monthKey, plantID: plantID).filter(\.isEffectiveReport)
        let pillAlpha: Double = colorScheme == .dark ? 0.20 : 0.12
        // 优先置顶跨月/当月未恢复项，再拼接本月其余记录（最多显示 8 条，完整历史点右上角「完整报告」）
        let mergedItems: [DataAnomalyRecord] = {
            var seen = Set<String>()
            var out: [DataAnomalyRecord] = []
            for r in ongoingList where seen.insert(r.id).inserted { out.append(r) }
            for r in monthItems where seen.insert(r.id).inserted { out.append(r) }
            return Array(out.prefix(8))
        }()

        VStack(alignment: .leading, spacing: 0) {
            // 顶部精简汇总条（左侧可横滑，右侧「完整报告」永不挤爆）
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Text("本月 \(summary.effectiveTotal) 份")
                            .font(.caption.weight(.bold).monospacedDigit())
                            .foregroundStyle(summary.effectiveTotal > 0 ? C.text : C.sub)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        if summary.exceedanceCount > 0 {
                            Text("超标 \(summary.exceedanceCount)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(C.dangerRed)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(C.dangerRed.opacity(pillAlpha), in: Capsule())
                        }
                        if summary.flatlineCount > 0 {
                            Text("同值 \(summary.flatlineCount)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(C.warnOrange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(C.warnOrange.opacity(pillAlpha), in: Capsule())
                        }
                        if summary.phExemptCount > 0 {
                            Text("pH免报 \(summary.phExemptCount)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(C.okGreen)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(C.okGreen.opacity(pillAlpha), in: Capsule())
                        }
                        if !ongoingList.isEmpty {
                            Text("\(ongoingList.count) 未恢复")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(C.dangerRedSolid, in: Capsule())
                        }
                    }
                }
                Button {
                    Haptics.selection()
                    onOpenFullReport()
                } label: {
                    HStack(spacing: 2) {
                        Text("完整报告")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(C.barAccent)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 34)
                    .background(C.barAccent.opacity(colorScheme == .dark ? 0.18 : 0.11), in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
            }
            .padding(.horizontal, 12)
            .padding(.top, 2)
            .padding(.bottom, 6)

            if mergedItems.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(C.okGreen)
                    Text("本月出水达标，暂无超标或同值异常")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(C.text)
                        .multilineTextAlignment(.center)
                    Text("自动记录超标、同值及恢复时间，按月归档留存。")
                        .font(.caption2)
                        .foregroundStyle(C.sub)
                        .multilineTextAlignment(.center)
                    Button {
                        Haptics.selection()
                        onOpenFullReport()
                    } label: {
                        Text("打开月度异常报告 / 立即巡检")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                            .foregroundStyle(C.barAccent)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 36)
                            .background(C.barAccent.opacity(colorScheme == .dark ? 0.18 : 0.11), in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                    .padding(.top, 2)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 18)
                .padding(.vertical, 20)
            } else {
                Divider().padding(.horizontal, 12)
                LazyVStack(spacing: 0) {
                    ForEach(mergedItems) { rec in
                        let accent: Color = rec.kind == .exceedance ? C.dangerRed : (rec.kind == .flatline ? C.warnOrange : C.barAccent)
                        HStack(alignment: .center, spacing: 6) {
                            Button {
                                Haptics.selection()
                                onTapRecord(rec)
                            } label: {
                                HStack(alignment: .center, spacing: 10) {
                                    AdaptiveIconBadge(content: .symbol(rec.kind.symbol), accent: accent, size: 30)
                                    VStack(alignment: .leading, spacing: 2.5) {
                                        HStack(spacing: 5) {
                                            Text(rec.pointName)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(C.text)
                                                .lineLimit(1)
                                            Text(rec.isRecovered ? "已恢复" : "未恢复")
                                                .font(.caption2.weight(.semibold))
                                                .lineLimit(1)
                                                .fixedSize(horizontal: true, vertical: false)
                                                .foregroundStyle(rec.isRecovered ? C.okGreen : C.dangerRed)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background((rec.isRecovered ? C.okGreen : C.dangerRed).opacity(0.12), in: Capsule())
                                        }
                                        if !rec.observedValue.isEmpty {
                                            Text(rec.kind == .flatline
                                                 ? "恒定 \(rec.observedValue) · 连续 \(DataAnomalyRecord.formatDuration(minutes: rec.durationMinutes))"
                                                 : (rec.hourlyAverageDetail.isEmpty ? rec.observedValue : "\(rec.observedValue) · \(rec.hourlyAverageDetail)"))
                                                .font(.caption.weight(.bold).monospacedDigit())
                                                .foregroundStyle(accent)
                                                .lineLimit(2)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                        Text(rec.leaderBriefText)
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(C.sub)
                                            .lineLimit(2)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(.leading, 12)
                                .padding(.vertical, 9)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))

                            Button {
                                onCopyText(rec.leaderBriefText, "已复制汇报，可直接粘贴发给领导")
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(C.barAccent)
                                    .frame(width: 34, height: 34)
                                    .background(C.barAccent.opacity(colorScheme == .dark ? 0.18 : 0.11), in: Circle())
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.92))
                            .padding(.trailing, 4)
                            .accessibilityLabel("复制汇报：\(rec.leaderBriefText)")
                        }
                        .contextMenu {
                            Button {
                                onCopyText(rec.leaderBriefText, "已复制汇报，可直接粘贴发给领导")
                            } label: {
                                Label("复制精简汇报（发领导）", systemImage: "doc.on.doc")
                            }
                            Button {
                                onCopyText(rec.leaderDetailText, "已复制详细汇报（含数值）")
                            } label: {
                                Label("复制详细汇报（含数值）", systemImage: "doc.text")
                            }
                            Button {
                                onTapRecord(rec)
                            } label: {
                                Label("查看历史曲线", systemImage: Self.historyChartSymbol)
                            }
                        }
                        if rec.id != mergedItems.last?.id {
                            Divider().padding(.leading, 52)
                        }
                    }
                }
                Divider().padding(.horizontal, 12)
                Button {
                    Haptics.selection()
                    onOpenFullReport()
                } label: {
                    HStack(spacing: 4) {
                        Text("查看全部 \(summary.effectiveTotal) 份异常报告与月度统计")
                            .font(.caption.weight(.semibold))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    .foregroundStyle(C.barAccent)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
            }
        }
    }
}

/// 独立观察 DataAnomalyStore 的首页/总览紧凑入口行，避免父级高频视图订阅无关更新
struct HomeDataAnomalyFooterRow: View {
    @ObservedObject private var anomalyStore = DataAnomalyStore.shared
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let plantID: String?
    let action: () -> Void

    var body: some View {
        let count = anomalyStore.effectiveCount(forMonth: anomalyStore.currentMonthKey, plantID: plantID)
        let ongoing = anomalyStore.ongoingCount(plantID: plantID, now: Date())
        let countBadge = Text("本月 \(count) 份")
            .font(.caption.weight(.semibold).monospacedDigit())
            .foregroundStyle(ongoing > 0 ? C.dangerRed : (count > 0 ? C.warnOrange : C.sub))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                (ongoing > 0 ? C.dangerRed : (count > 0 ? C.warnOrange : C.sub)).opacity(0.12),
                in: Capsule()
            )
        Button {
            Haptics.selection()
            action()
        } label: {
            HStack(spacing: 10) {
                AdaptiveIconBadge(content: .symbol("waveform.path.ecg"), accent: ongoing > 0 ? C.dangerRed : C.barAccent, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text("数据异常报告")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(C.text)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    Text(ongoing > 0 ? "当前 \(ongoing) 项异常未恢复 · 自动追踪恢复时间" : "自动记录超标/恒值与恢复 · 按月存档")
                        .font(.caption2)
                        .foregroundStyle(ongoing > 0 ? C.dangerRed : C.sub)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    if dynamicTypeSize.isAccessibilitySize {
                        countBadge
                            .padding(.top, 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if !dynamicTypeSize.isAccessibilitySize {
                    countBadge
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("数据异常报告，本月 \(count) 份\(ongoing > 0 ? "，\(ongoing) 项未恢复" : "")")
    }
}
