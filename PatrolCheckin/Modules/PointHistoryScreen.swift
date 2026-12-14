import AudioToolbox
import SwiftUI
import UIKit

// MARK: - 国标 GB 18918-2002 达标警戒线预设与本地持久化引擎

struct SCADALimitRange: Equatable, Codable {
    let lower: Double?
    let upper: Double?
    let label: String

    func isExceeded(by value: Double) -> Bool {
        if let upper, value > upper { return true }
        if let lower, value < lower { return true }
        return false
    }

    func violation(for value: Double) -> SCADALimitViolation? {
        if let upper, value > upper {
            return .aboveUpper(value: value, limit: upper, range: self)
        }
        if let lower, value < lower {
            return .belowLower(value: value, limit: lower, range: self)
        }
        return nil
    }

    var badgeText: String {
        switch (lower, upper) {
        case let (l?, u?):
            return "\(label) \(Self.fmt(l))~\(Self.fmt(u))"
        case let (nil, u?):
            return "\(label) ≤\(Self.fmt(u))"
        case let (l?, nil):
            return "\(label) ≥\(Self.fmt(l))"
        case (nil, nil):
            return label
        }
    }

    var compactRangeText: String {
        switch (lower, upper) {
        case let (l?, u?):
            return "\(Self.fmt(l))~\(Self.fmt(u))"
        case let (nil, u?):
            return "≤\(Self.fmt(u))"
        case let (l?, nil):
            return "≥\(Self.fmt(l))"
        case (nil, nil):
            return label
        }
    }

    static func fmt(_ v: Double) -> String {
        PlantReadingValue.displayValue(String(v))
    }
}

enum SCADALimitViolation: Equatable {
    case aboveUpper(value: Double, limit: Double, range: SCADALimitRange)
    case belowLower(value: Double, limit: Double, range: SCADALimitRange)

    var range: SCADALimitRange {
        switch self {
        case let .aboveUpper(_, _, range), let .belowLower(_, _, range):
            return range
        }
    }

    var shortTag: String {
        switch self {
        case .aboveUpper: return "超上限"
        case .belowLower: return "低于下限"
        }
    }

    var detailText: String {
        switch self {
        case let .aboveUpper(_, limit, _):
            return "超上限 \(SCADALimitRange.fmt(limit))"
        case let .belowLower(_, limit, _):
            return "低于下限 \(SCADALimitRange.fmt(limit))"
        }
    }

    var signature: String {
        switch self {
        case let .aboveUpper(_, limit, _):
            return "above:\(limit)"
        case let .belowLower(_, limit, _):
            return "below:\(limit)"
        }
    }
}

/// 持久化 SCADA 警戒线仓库：永久保存每个测点的自定义/国标警戒线，实时判定超限并去重鸣警提醒。
@MainActor
final class SCADALimitStore: ObservableObject {
    static let shared = SCADALimitStore()

    @Published private(set) var limits: [String: SCADALimitRange] = [:]

    private let defaults: UserDefaults
    private let storageKey: String
    private let namespaceProvider: () -> String
    private let cooldownInterval: TimeInterval
    private let nowProvider: () -> Date
    private var notifiedSignatures: [String: String] = [:]
    private var lastNotifiedAt: [String: Date] = [:]
    private var lastAlertSoundDate: Date = .distantPast

    private static let leadingNumberRegex = try? NSRegularExpression(
        pattern: #"^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?"#
    )

    init(
        defaults: UserDefaults = .standard,
        storageKey: String = "com.patrol.checkin.scada.limits.v1",
        namespaceProvider: @escaping () -> String = { Net.server },
        cooldownInterval: TimeInterval = 300,
        nowProvider: @escaping () -> Date = Date.init
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
        self.namespaceProvider = namespaceProvider
        self.cooldownInterval = cooldownInterval
        self.nowProvider = nowProvider
        loadFromDisk()
    }

    private func normalizedKeys(pointID: String, name: String) -> (primary: String?, fallback: String?) {
        let ns = namespaceProvider().trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanID = PlantReadingValue.clean(pointID)
        let cleanName = PlantReadingValue.clean(name)
        let primary = cleanID.isEmpty ? nil : "\(ns)|id:\(cleanID)"
        let fallback = cleanName.isEmpty ? nil : "\(ns)|name:\(cleanName)"
        return (primary, fallback)
    }

    func limit(forPointID pointID: String, name: String) -> SCADALimitRange? {
        guard !limits.isEmpty else { return nil }
        let keys = normalizedKeys(pointID: pointID, name: name)
        if let p = keys.primary, let found = limits[p] { return found }
        if keys.primary == nil, let f = keys.fallback, let found = limits[f] { return found }
        return nil
    }

    func setLimit(_ range: SCADALimitRange?, forPointID pointID: String, name: String) {
        let keys = normalizedKeys(pointID: pointID, name: name)
        guard let targetKey = keys.primary ?? keys.fallback else { return }
        if let range {
            limits[targetKey] = range
            // Clean legacy name-only key if saving under canonical ID
            if keys.primary != nil, let fallback = keys.fallback {
                limits.removeValue(forKey: fallback)
            }
            notifiedSignatures.removeValue(forKey: targetKey)
            lastNotifiedAt.removeValue(forKey: targetKey)
        } else {
            limits.removeValue(forKey: targetKey)
            if let fallback = keys.fallback {
                limits.removeValue(forKey: fallback)
            }
            notifiedSignatures.removeValue(forKey: targetKey)
            lastNotifiedAt.removeValue(forKey: targetKey)
        }
        saveToDisk()
    }

    nonisolated static func parseNumericValue(_ raw: String) -> Double? {
        let cleaned = PlantReadingValue.clean(raw)
        guard !cleaned.isEmpty, let regex = leadingNumberRegex else { return nil }
        let fullRange = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
        guard let match = regex.firstMatch(in: cleaned, range: fullRange),
              let range = Range(match.range, in: cleaned) else { return nil }
        let suffix = String(cleaned[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        if let first = suffix.first, first.isNumber || ["-", "+", ":", "."].contains(first) {
            return nil
        }
        guard let val = Double(cleaned[range]), val.isFinite else { return nil }
        return val
    }

    func evaluate(valueText: String, digital: Bool = false, pointID: String, name: String) -> SCADALimitViolation? {
        guard !digital,
              let range = limit(forPointID: pointID, name: name),
              let numeric = Self.parseNumericValue(valueText) else {
            return nil
        }
        return range.violation(for: numeric)
    }

    /// 检测新触发的超限测点并给出单次震动与警示音提醒（同测点 5 分钟冷却，避免临界值抖动反复响铃）。
    @discardableResult
    func notifyIfNewlyExceeded(_ readings: [(pointID: String, name: String, valueText: String, digital: Bool)], playFeedback: Bool = true) -> Bool {
        let now = nowProvider()
        var pendingCommits: [(key: String, signature: String)] = []
        for item in readings {
            let keys = normalizedKeys(pointID: item.pointID, name: item.name)
            guard let key = keys.primary ?? keys.fallback else { continue }
            if let violation = evaluate(valueText: item.valueText, digital: item.digital, pointID: item.pointID, name: item.name) {
                if notifiedSignatures[key] != violation.signature {
                    let lastTime = lastNotifiedAt[key] ?? .distantPast
                    if now.timeIntervalSince(lastTime) >= cooldownInterval {
                        pendingCommits.append((key, violation.signature))
                    } else {
                        notifiedSignatures[key] = violation.signature
                    }
                }
            } else {
                notifiedSignatures.removeValue(forKey: key)
            }
        }
        guard !pendingCommits.isEmpty else { return false }
        guard now.timeIntervalSince(lastAlertSoundDate) >= 3.0 else { return false }
        for entry in pendingCommits {
            notifiedSignatures[entry.key] = entry.signature
            lastNotifiedAt[entry.key] = now
        }
        lastAlertSoundDate = now
        if playFeedback {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            let soundEnabled = UserDefaults.standard.object(forKey: "alarmSoundEnabled") as? Bool ?? true
            if soundEnabled {
                AudioServicesPlaySystemSound(1007)
            }
        }
        return true
    }

    private func loadFromDisk() {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([String: SCADALimitRange].self, from: data) else {
            limits = [:]
            return
        }
        limits = decoded
    }

    private func saveToDisk() {
        if limits.isEmpty {
            defaults.removeObject(forKey: storageKey)
        } else if let data = try? JSONEncoder().encode(limits) {
            defaults.set(data, forKey: storageKey)
        }
    }
}

/// 可复用的实时警戒线超限报警横幅（用于主页指标卡片与生产监视页顶部）
struct SCADALimitAlarmBanner: View {
    struct AlertItem: Identifiable {
        let id: String
        let pointID: String
        let name: String
        let valueText: String
        let violation: SCADALimitViolation
    }

    let alerts: [AlertItem]
    let onTap: (AlertItem) -> Void

    var body: some View {
        if !alerts.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Image(systemName: "bell.badge.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(C.dangerRed)
                    Text("警戒线超限报警（\(alerts.count)项）")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(C.dangerRed)
                    Spacer(minLength: 4)
                    Text("点击查看曲线")
                        .font(.caption2)
                        .foregroundColor(C.dangerRed.opacity(0.78))
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(alerts) { item in
                            Button {
                                Haptics.selection()
                                onTap(item)
                            } label: {
                                HStack(spacing: 5) {
                                    Text(item.name)
                                        .font(.caption.weight(.semibold))
                                        .foregroundColor(C.text)
                                        .lineLimit(1)
                                    Text(PlantReadingValue.displayValue(item.valueText))
                                        .font(.caption.weight(.bold).monospacedDigit())
                                        .foregroundColor(C.dangerRed)
                                    Text(item.violation.detailText)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(C.dangerRedSolid, in: Capsule())
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(C.surface, in: Capsule())
                                .overlay(Capsule().strokeBorder(C.dangerRed.opacity(0.32), lineWidth: 0.9))
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                            .accessibilityLabel("\(item.name)，当前值 \(PlantReadingValue.displayValue(item.valueText))，\(item.violation.detailText)，点击查看曲线")
                        }
                    }
                    .padding(.vertical, 1)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .background(C.dangerRed.opacity(0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(C.dangerRed.opacity(0.26), lineWidth: 0.9)
            )
        }
    }
}

enum SCADALimitPresets {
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

    nonisolated static func isPHName(_ pointName: String) -> Bool {
        if pointName.contains("酸碱") { return true }
        let lower = pointName.lowercased()
        guard lower.contains("ph") else { return false }
        return containsASCIIWord("ph", in: lower)
    }

    static func presets(for pointName: String) -> [SCADALimitRange] {
        let lower = pointName.lowercased()
        if lower.contains("cod") || pointName.contains("化学需氧量") {
            return [
                SCADALimitRange(lower: nil, upper: 50, label: "一级A"),
                SCADALimitRange(lower: nil, upper: 60, label: "一级B")
            ]
        }
        if pointName.contains("氨氮") || lower.contains("nh3") || lower.contains("nh4") {
            return [
                SCADALimitRange(lower: nil, upper: 5, label: "一级A"),
                SCADALimitRange(lower: nil, upper: 8, label: "一级B")
            ]
        }
        if pointName.contains("总磷") || containsASCIIWord("tp", in: lower) {
            return [
                SCADALimitRange(lower: nil, upper: 0.5, label: "一级A"),
                SCADALimitRange(lower: nil, upper: 1.0, label: "一级B")
            ]
        }
        if pointName.contains("总氮") || containsASCIIWord("tn", in: lower) {
            return [
                SCADALimitRange(lower: nil, upper: 15, label: "一级A"),
                SCADALimitRange(lower: nil, upper: 20, label: "一级B")
            ]
        }
        if isPHName(pointName) {
            return [
                SCADALimitRange(lower: 6.0, upper: 9.0, label: "国标 pH")
            ]
        }
        if !lower.contains("mlss") && (pointName.contains("悬浮物") || containsASCIIWord("ss", in: lower)) {
            return [
                SCADALimitRange(lower: nil, upper: 10, label: "一级A"),
                SCADALimitRange(lower: nil, upper: 20, label: "一级B")
            ]
        }
        if pointName.contains("溶解氧") || pointName.contains("溶氧") || (!pointName.contains("通道") && containsASCIIWord("do", in: lower)) {
            return [
                SCADALimitRange(lower: 2.0, upper: nil, label: "工艺参考")
            ]
        }
        return []
    }
}

// MARK: - 历史曲线 / 专业 SCADA 多测点叠加分析仪

struct PointHistoryScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let pointId: String
    let pointName: String

    @State private var interval: DateInterval
    @State private var query: DateInterval
    @State private var reloadCount = 0
    @State private var lastForegroundRefresh = 0
    @State private var samples: [HistorySample] = []
    @State private var loading = true
    @State private var error: String?
    @State private var filtersExpanded = true

    // Multi-series SCADA overlay state
    @State private var compareTargets: [ComparePointOption] = []
    @State private var compareSamples: [String: [HistorySample]] = [:]
    @State private var compareLoading: Set<String> = []
    @State private var compareErrors: [String: String] = [:]
    @State private var compareRequestID = UUID()
    @State private var independentAxes = true

    // GB 18918 / Custom threshold state (persisted via SCADALimitStore)
    @ObservedObject private var limitStore = SCADALimitStore.shared
    @State private var activeLimit: SCADALimitRange? = nil
    @State private var customLowerText = ""
    @State private var customUpperText = ""
    @State private var activeSheet: ActiveSheet?

    private enum DateBoundary: String, Identifiable, Hashable {
        case start = "开始时间"
        case end = "结束时间"
        var id: Self { self }
    }

    private enum ActiveSheet: Identifiable {
        case date(DateBoundary)
        case compare
        case customLimit

        var id: String {
            switch self {
            case .date(let boundary): return "date-\(boundary.rawValue)"
            case .compare: return "compare"
            case .customLimit: return "customLimit"
            }
        }
    }

    private static let zone = TimeZone(identifier: "Asia/Shanghai") ?? .current
    private static let timestamp = formatter("yyyy-MM-dd HH:mm:ss")
    private static let minuteTimestamp = formatter("yyyy-MM-dd HH:mm")
    private static let dayTimestamp = formatter("yyyy-MM-dd")

    private static let seriesPalette: [Color] = [
        PlantReadingIcon.PaletteToken.emerald.color, // Primary: High-contrast Emerald
        PlantReadingIcon.PaletteToken.ocean.color,   // Overlay 1: High-contrast Azure Blue
        PlantReadingIcon.PaletteToken.amber.color    // Overlay 2: High-contrast Warm Amber
    ]

    init(pointId: String, pointName: String, initialInterval: DateInterval? = nil) {
        self.pointId = pointId
        self.pointName = pointName
        let now = Date()
        let window = initialInterval ?? DateInterval(start: now.addingTimeInterval(-86_400), end: now)
        _interval = State(initialValue: window)
        _query = State(initialValue: window)
        _activeLimit = State(initialValue: SCADALimitStore.shared.limit(forPointID: pointId, name: pointName))
    }

    private var isNearRealTime: Bool {
        guard let latest = samples.last else { return false }
        return abs(latest.time.timeIntervalSinceNow) <= 3600 && abs(query.end.timeIntervalSinceNow) <= 3600
    }

    private func applyLimit(_ next: SCADALimitRange?) {
        activeLimit = next
        limitStore.setLimit(next, forPointID: pointId, name: pointName)
        if let latest = samples.last, next != nil, isNearRealTime {
            limitStore.notifyIfNewlyExceeded([(pointID: pointId, name: pointName, valueText: String(latest.value), digital: false)])
        }
    }

    private var latestViolation: SCADALimitViolation? {
        guard let latest = samples.last, let limit = activeLimit else { return nil }
        return limit.violation(for: latest.value)
    }

    private var availablePresets: [SCADALimitRange] {
        SCADALimitPresets.presets(for: pointName)
    }

    private var chartSeries: [ChartSeries] {
        var out: [ChartSeries] = [
            ChartSeries(
                id: PlantReadingValue.clean(pointId),
                name: pointName,
                color: Self.seriesPalette[0],
                samples: samples,
                isPrimary: true,
                seriesIndex: 0
            )
        ]
        for (idx, target) in compareTargets.enumerated() {
            let color = Self.seriesPalette[min(idx + 1, Self.seriesPalette.count - 1)]
            out.append(ChartSeries(
                id: target.id,
                name: target.name,
                color: color,
                samples: compareSamples[target.id] ?? [],
                isPrimary: false,
                seriesIndex: idx + 1
            ))
        }
        return out
    }

    private var exceedanceCount: Int {
        guard let limit = activeLimit else { return 0 }
        return samples.reduce(0) { $0 + (limit.isExceeded(by: $1.value) ? 1 : 0) }
    }

    private var useScrollableLayout: Bool {
        verticalSizeClass == .compact || dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(
                title: "历史曲线",
                trailing: AnyView(
                    Button {
                        Haptics.selection()
                        activeSheet = .compare
                    } label: {
                        HeaderGlassPill {
                            HStack(spacing: 4) {
                                Image(systemName: "chart.xyaxis.line")
                                    .font(.caption.weight(.semibold))
                                Text(compareTargets.isEmpty ? "叠加对比" : "对比(\(compareTargets.count))")
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                        }
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                    .accessibilityLabel("叠加对比其他测点")
                ),
                back: { dismiss() }
            )

            if useScrollableLayout {
                ScrollView {
                    historyContent(chartMinHeight: verticalSizeClass == .compact ? 220 : 280)
                        .padding(.top, 8)
                }
                .softScrollEdges(.bottom)
            } else {
                historyContent(chartMinHeight: nil)
                    .padding(.top, 8)
            }
        }
        .environment(\.timeZone, Self.zone)
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .navigationPopGuard(disableContentPop: true)
        .task(id: [reloadCount, app.foregroundRefresh]) {
            let foregroundOnly = app.foregroundRefresh != lastForegroundRefresh && !samples.isEmpty
            lastForegroundRefresh = app.foregroundRefresh
            await loadAll(window: query, quiet: foregroundOnly)
        }
        .onAppear {
            let stored = limitStore.limit(forPointID: pointId, name: pointName)
            if activeLimit != stored {
                activeLimit = stored
            }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .date(let boundary):
                BusinessDatePickerSheet(title: "选择" + boundary.rawValue,
                                        date: boundary == .start ? interval.start : interval.end, includesTime: true) {
                    updateDate($0, start: boundary == .start)
                }
            case .compare:
                ComparePointPickerSheet(
                    unit: app.unit,
                    primaryPointID: PlantReadingValue.clean(pointId),
                    selected: $compareTargets,
                    onApply: {
                        autoTuneAxisMode()
                        Task { await loadCompareSeries(window: query) }
                    }
                )
            case .customLimit:
                customLimitEditorSheet
            }
        }
    }

    @ViewBuilder
    private func historyContent(chartMinHeight: CGFloat?) -> some View {
        VStack(spacing: 8) {
            VStack(spacing: 9) {
                HStack(spacing: 8) {
                    AdaptiveIconBadge(
                        content: .symbol("waveform.path.ecg"),
                        accent: C.bar,
                        size: 28,
                        cornerRatio: 0.28
                    )
                    Text(pointName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    limitMenuButton
                    Button {
                        Haptics.selection()
                        withAnimation(.easeInOut(duration: 0.2)) {
                            filtersExpanded.toggle()
                        }
                    } label: {
                        Image(systemName: filtersExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(C.sub)
                            .frame(width: 30, height: 30)
                            .background(C.cardBg, in: Circle())
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(filtersExpanded ? "收起时间筛选" : "展开时间筛选")
                }

                if filtersExpanded {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            quickRangeChip("近6小时", hours: 6)
                            quickRangeChip("近24小时", hours: 24)
                            quickRangeChip("近3天", hours: 72)
                            quickRangeChip("近7天", hours: 168)
                        }
                        .padding(.horizontal, 2)
                        .padding(.vertical, 2)
                    }

                    HStack(spacing: 6) {
                        dateControl(.start, date: interval.start)
                        Text("至").font(.caption).foregroundStyle(.secondary)
                        dateControl(.end, date: interval.end)
                    }

                    HStack(spacing: 8) {
                        action("上一天", primary: false) { shift(-1) }
                        action("查询", primary: true) { runQuery() }
                        action("下一天", primary: false) { shift(1) }
                    }
                }
            }
            .padding(12)
            .elevatedCard(cornerRadius: 14, shadowRadius: 5)
            .padding(.horizontal, 12)

            if !compareTargets.isEmpty {
                compareLegendBar
                    .padding(.horizontal, 12)
            }

            if !loading && error == nil, let latest = samples.last, let violation = latestViolation {
                HStack(spacing: 8) {
                    Image(systemName: isNearRealTime ? "bell.badge.fill" : "exclamationmark.triangle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(isNearRealTime ? C.dangerRed : C.warnOrange)
                    Text(isNearRealTime
                         ? "实时超限报警：最新值 \(SCADALimitRange.fmt(latest.value)) 已\(violation.detailText)"
                         : "时段末值超限：末点值 \(SCADALimitRange.fmt(latest.value)) 已\(violation.detailText)")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(isNearRealTime ? C.dangerRed : C.warnOrange)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background((isNearRealTime ? C.dangerRed : C.warnOrange).opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder((isNearRealTime ? C.dangerRed : C.warnOrange).opacity(0.28), lineWidth: 0.9)
                )
                .padding(.horizontal, 12)
            }

            if !loading && error == nil && !samples.isEmpty {
                HistorySummaryBar(
                    samples: samples,
                    pointName: pointName,
                    exceedanceCount: activeLimit != nil ? exceedanceCount : nil
                )
                .padding(.horizontal, 12)
            }

            Group {
                if loading {
                    ProgressView("正在读取历史曲线…")
                        .font(.footnote)
                } else if let error {
                    EmptyHint(
                        text: error,
                        systemImage: "exclamationmark.triangle",
                        isError: true,
                        actionTitle: "重试",
                        action: { runQuery() }
                    )
                } else if samples.isEmpty {
                    EmptyHint(text: "该时段暂无历史数据", systemImage: "chart.xyaxis.line")
                } else {
                    HistoryChart(
                        seriesList: chartSeries,
                        independentAxes: compareTargets.isEmpty ? false : independentAxes,
                        limit: activeLimit
                    )
                }
            }
            .frame(maxWidth: .infinity, minHeight: chartMinHeight ?? 0, maxHeight: chartMinHeight == nil ? .infinity : nil)
            .elevatedCard(cornerRadius: 14, shadowRadius: 5)
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
    }

    // MARK: - 警戒线选择菜单与自定义面板

    private var limitMenuButton: some View {
        Menu {
            Button {
                Haptics.selection()
                applyLimit(nil)
            } label: {
                if activeLimit == nil {
                    Label("关闭警戒线", systemImage: "checkmark")
                } else {
                    Text("关闭警戒线")
                }
            }
            if !availablePresets.isEmpty {
                Divider()
                ForEach(availablePresets, id: \.label) { preset in
                    Button {
                        Haptics.selection()
                        applyLimit(preset)
                    } label: {
                        if activeLimit == preset {
                            Label(preset.badgeText, systemImage: "checkmark")
                        } else {
                            Text(preset.badgeText)
                        }
                    }
                }
            }
            Divider()
            Button {
                customLowerText = activeLimit?.lower.map { PlantReadingValue.displayValue(String($0)) } ?? ""
                customUpperText = activeLimit?.upper.map { PlantReadingValue.displayValue(String($0)) } ?? ""
                activeSheet = .customLimit
            } label: {
                Label("自定义上下限…", systemImage: "slider.horizontal.3")
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: activeLimit != nil ? "exclamationmark.triangle.fill" : "line.3.horizontal.decrease")
                    .font(.caption2.weight(.semibold))
                Text(activeLimit?.badgeText ?? "警戒线")
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundColor(activeLimit != nil ? C.dangerRed : C.bar)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                (activeLimit != nil ? C.dangerRed : C.bar).opacity(0.11),
                in: Capsule()
            )
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private static func parseCustomBound(_ raw: String) -> (valid: Bool, value: Double?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return (true, nil) }
        guard let val = NumericInputParser.parseSignedBound(trimmed) else { return (false, nil) }
        return (true, val)
    }

    private var customLimitEditorSheet: some View {
        let lowerParsed = Self.parseCustomBound(customLowerText)
        let upperParsed = Self.parseCustomBound(customUpperText)
        let validationError: String? = {
            if !upperParsed.valid { return "上限值格式不正确，请输入有效数字（如 50 或 -10）" }
            if !lowerParsed.valid { return "下限值格式不正确，请输入有效数字（如 6 或 -200）" }
            if let l = lowerParsed.value, let u = upperParsed.value, l >= u {
                return "下限值必须小于上限值"
            }
            return nil
        }()
        let canSave = validationError == nil && (lowerParsed.value != nil || upperParsed.value != nil)

        return StackNavigation {
            Form {
                Section(header: Text("为「\(pointName)」设置警戒阈值"),
                        footer: Text("警戒线将自动永久保存，重启应用不丢失；首页及生产监视页测点超限时会自动标红报警提醒。")) {
                    HStack {
                        Text("上限值")
                        Spacer()
                        TextField("例如 50（留空不限）", text: $customUpperText)
                            .keyboardType(.numbersAndPunctuation)
                            .multilineTextAlignment(.trailing)
                            .accessibilityLabel("上限值")
                    }
                    HStack {
                        Text("下限值")
                        Spacer()
                        TextField("例如 6 或 -200（留空不限）", text: $customLowerText)
                            .keyboardType(.numbersAndPunctuation)
                            .multilineTextAlignment(.trailing)
                            .accessibilityLabel("下限值")
                    }
                    if let validationError {
                        Text(validationError)
                            .font(.caption)
                            .foregroundColor(C.dangerRed)
                    }
                }
                .listRowBackground(C.surface)
                if activeLimit != nil {
                    Section {
                        Button("清除警戒线", role: .destructive) {
                            applyLimit(nil)
                            activeSheet = nil
                        }
                    }
                    .listRowBackground(C.surface)
                }
            }
            .hideScrollBackground()
            .background(C.bg)
            .keyboardDoneToolbar()
            .dismissKeyboardOnDrag()
            .navigationTitle("自定义警戒线")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { activeSheet = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存并启用") {
                        guard canSave else { return }
                        applyLimit(SCADALimitRange(lower: lowerParsed.value, upper: upperParsed.value, label: "自定义"))
                        Haptics.selection()
                        activeSheet = nil
                    }
                    .font(.body.weight(.semibold))
                    .disabled(!canSave)
                }
            }
        }
    }

    // MARK: - 多测点对比图例条

    @ViewBuilder
    private func legendMarker(seriesIndex: Int, color: Color) -> some View {
        switch seriesIndex {
        case 0:
            Circle().fill(color).frame(width: 7, height: 7)
        case 1:
            Rectangle()
                .fill(color)
                .frame(width: 6.5, height: 6.5)
                .rotationEffect(.degrees(45))
        default:
            RoundedRectangle(cornerRadius: 1.5)
                .fill(color)
                .frame(width: 7, height: 7)
        }
    }

    private var compareLegendBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    legendMarker(seriesIndex: 0, color: Self.seriesPalette[0])
                    Text(pointName)
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(C.text)
                        .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(C.surface, in: Capsule())
                .overlay(Capsule().strokeBorder(C.cardHairline, lineWidth: 0.6))

                ForEach(Array(compareTargets.enumerated()), id: \.element.id) { idx, target in
                    let color = Self.seriesPalette[min(idx + 1, Self.seriesPalette.count - 1)]
                    let isBusy = compareLoading.contains(target.id)
                    let failed = compareErrors[target.id] != nil
                    HStack(spacing: 5) {
                        if failed {
                            Button {
                                Haptics.selection()
                                Task { await loadCompareSeries(window: query) }
                            } label: {
                                HStack(spacing: 4) {
                                    legendMarker(seriesIndex: idx + 1, color: C.dangerRed)
                                    Text("\(target.name) · 重试")
                                        .font(.caption2.weight(.medium))
                                        .foregroundColor(C.dangerRed)
                                        .lineLimit(1)
                                }
                            }
                            .buttonStyle(.plain)
                        } else {
                            if isBusy {
                                ProgressView().scaleEffect(0.6)
                            } else {
                                legendMarker(seriesIndex: idx + 1, color: color)
                            }
                            Text(target.name)
                                .font(.caption2.weight(.medium))
                                .foregroundColor(C.text)
                                .lineLimit(1)
                        }
                        Button {
                            Haptics.selection()
                            compareTargets.removeAll { $0.id == target.id }
                            compareSamples.removeValue(forKey: target.id)
                            compareErrors.removeValue(forKey: target.id)
                            compareLoading.remove(target.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption2)
                                .foregroundColor(C.sub)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("移除对比测点 \(target.name)")
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(C.surface, in: Capsule())
                    .overlay(Capsule().strokeBorder(color.opacity(0.45), lineWidth: 0.8))
                }

                Button {
                    Haptics.selection()
                    independentAxes.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: dualAxisIconName)
                            .font(.caption2.weight(.semibold))
                        Text(independentAxes ? "双轴缩放" : "同轴数值")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundColor(C.bar)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(C.bar.opacity(0.11), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.vertical, 1)
        }
    }

    private var dualAxisIconName: String {
        guard independentAxes else { return "equal.circle" }
        if #available(iOS 16.0, *) { return "arrow.up.and.down.text.horizontal" }
        return "arrow.up.arrow.down"
    }

    private func quickRangeChip(_ title: String, hours: Double) -> some View {
        Button {
            Haptics.selection()
            let now = Date()
            interval = DateInterval(start: now.addingTimeInterval(-hours * 3600), end: now)
            runQuery()
        } label: {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(C.bar)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .liquidGlassChip(selected: false, unselectedFill: C.cardBg)
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
    }

    private func dateControl(_ boundary: DateBoundary, date: Date) -> some View {
        let label = DateRangeBar.display(date, includesTime: true)
        return Button {
            activeSheet = .date(boundary)
        } label: {
            Text(label)
                .font(.system(size: 12)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.72)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, minHeight: 34)
                .padding(.horizontal, 6)
                .background(C.cardBg, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(C.cardHairline, lineWidth: 0.6))
                .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(boundary.rawValue)
        .accessibilityValue(label)
    }

    private func updateDate(_ date: Date, start: Bool) {
        let span = max(3600, interval.duration)
        if start {
            let newEnd = date < interval.end ? interval.end : date.addingTimeInterval(span)
            interval = DateInterval(start: date, end: newEnd)
        } else {
            let newStart = date > interval.start ? interval.start : date.addingTimeInterval(-span)
            interval = DateInterval(start: newStart, end: date)
        }
    }

    private func action(_ title: String, primary: Bool, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(title)
                .font(.system(size: 14, weight: primary ? .semibold : .medium))
                .foregroundColor(primary ? .white : C.bar)
                .frame(maxWidth: .infinity, minHeight: 34)
                .background(primary ? C.bar : C.bar.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }

    private func shift(_ days: Int) {
        let seconds = TimeInterval(days) * 86_400
        interval = DateInterval(start: interval.start.addingTimeInterval(seconds), duration: interval.duration)
        runQuery()
    }

    private func runQuery() {
        query = interval
        reloadCount += 1
    }

    private func autoTuneAxisMode() {
        guard !compareTargets.isEmpty else { return }
        let primaryPH = SCADALimitPresets.isPHName(pointName)
        let allPH = primaryPH && compareTargets.allSatisfy { SCADALimitPresets.isPHName($0.name) }
        independentAxes = !allPH
    }

    private func loadAll(window: DateInterval, quiet: Bool = false) async {
        async let primary: Void = loadPrimary(window: window, quiet: quiet)
        async let compares: Void = loadCompareSeries(window: window)
        _ = await (primary, compares)
    }

    private var candidateBizIDs: [String] {
        var ids: [String] = []
        for candidate in [app.unit, Net.shared.bizid] {
            let clean = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && !ids.contains(clean) {
                ids.append(clean)
            }
        }
        return ids
    }

    private func loadPrimary(window: DateInterval, quiet: Bool = false) async {
        if !quiet || samples.isEmpty {
            loading = true
            samples = []
        }
        error = nil
        defer { if !Task.isCancelled { loading = false } }
        let id = PlantReadingValue.clean(pointId)
        guard !id.isEmpty else {
            error = "该测点暂无历史记录编号"
            return
        }
        let bizIDs = candidateBizIDs
        guard !bizIDs.isEmpty else {
            error = "登录信息缺少所属组织，请重新登录"
            return
        }
        guard window.duration > 0 else {
            error = "结束时间需晚于开始时间"
            return
        }
        do {
            let fetched = try await fetchSeries(pointID: id, bizIDs: bizIDs, window: window)
            try Task.checkCancellation()
            samples = fetched
            if let latest = fetched.last,
               abs(latest.time.timeIntervalSinceNow) <= 3600,
               abs(window.end.timeIntervalSinceNow) <= 3600 {
                limitStore.notifyIfNewlyExceeded([(pointID: pointId, name: pointName, valueText: String(latest.value), digital: false)])
            }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && (!quiet || samples.isEmpty) {
                self.error = error.localizedDescription
            }
        }
    }

    private func loadCompareSeries(window: DateInterval) async {
        let reqID = UUID()
        compareRequestID = reqID
        let targets = compareTargets
        guard !targets.isEmpty else {
            compareSamples = [:]
            compareLoading = []
            compareErrors = [:]
            return
        }
        let bizIDs = candidateBizIDs
        guard !bizIDs.isEmpty, window.duration > 0 else { return }
        let targetIDs = Set(targets.map(\.id))
        compareLoading = targetIDs
        for id in targetIDs { compareErrors.removeValue(forKey: id) }

        await withTaskGroup(of: (String, Result<[HistorySample], Error>).self) { group in
            for target in targets {
                group.addTask {
                    do {
                        let list = try await self.fetchSeries(pointID: target.id, bizIDs: bizIDs, window: window)
                        return (target.id, .success(list))
                    } catch {
                        return (target.id, .failure(error))
                    }
                }
            }
            for await (id, outcome) in group {
                guard !Task.isCancelled, compareRequestID == reqID else { continue }
                compareLoading.remove(id)
                guard compareTargets.contains(where: { $0.id == id }) else { continue }
                switch outcome {
                case .success(let list):
                    compareSamples[id] = list
                    compareErrors.removeValue(forKey: id)
                case .failure(let err):
                    compareSamples[id] = []
                    compareErrors[id] = err.localizedDescription
                }
            }
        }
    }

    private func fetchSeries(pointID: String, bizIDs: [String], window: DateInterval) async throws -> [HistorySample] {
        var records: [[String: Any]] = []
        var hadSuccessfulResponse = false
        var lastError: Error?
        for candidate in bizIDs {
            do {
                let fetched = try await fetchRecords(bizID: candidate, pointID: pointID, window: window)
                hadSuccessfulResponse = true
                if !fetched.isEmpty {
                    records = fetched
                    break
                }
            } catch {
                if Task.isCancelled { throw error }
                lastError = error
            }
        }
        if !hadSuccessfulResponse, let lastError {
            throw lastError
        }
        try Task.checkCancellation()
        let decoded = records.compactMap { record -> HistorySample? in
            guard let date = Self.parseDate(record),
                  let value = Double(Net.str(record, "parmvalue")), value.isFinite else { return nil }
            return HistorySample(time: date, value: value)
        }.sorted { $0.time < $1.time }
        if !records.isEmpty && decoded.isEmpty {
            throw APIError.message("历史数据格式异常，请稍后重试")
        }
        return decoded
    }

    private func fetchRecords(bizID: String, pointID: String, window: DateInterval) async throws -> [[String: Any]] {
        let raw = try await Net.shared.query(
            "SIPAIIS_DataCenter/work/mpoint/getHistory.do",
            ["bizId": bizID, "ids": pointID, "sort": "insdt", "order": "desc",
             "sdt": Self.timestamp.string(from: window.start), "edt": Self.timestamp.string(from: window.end)])
        try Task.checkCancellation()
        guard let records = Self.historyRows(raw) else {
            throw APIError.message(Net.message(raw, fallback: "历史数据查询失败，请重试"))
        }
        return records
    }

    private static func parseDate(_ record: [String: Any]) -> Date? {
        for key in ["measuredt", "insdt"] {
            let raw = Net.str(record, key).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { continue }
            if let numeric = Double(raw), numeric.isFinite, numeric > 1_000_000_000 {
                let seconds = numeric > 10_000_000_000 ? numeric / 1000.0 : numeric
                return Date(timeIntervalSince1970: seconds)
            }
            let normalized = raw.replacingOccurrences(of: "T", with: " ")
            if normalized.count >= 19, let date = timestamp.date(from: String(normalized.prefix(19))) {
                return date
            }
            if normalized.count >= 16, let date = minuteTimestamp.date(from: String(normalized.prefix(16))) {
                return date
            }
            if normalized.count >= 10, let date = dayTimestamp.date(from: String(normalized.prefix(10))) {
                return date
            }
        }
        return nil
    }

    private static func historyRows(_ value: Any) -> [[String: Any]]? {
        if let rows = Net.objectRows(value) { return rows }
        // 一次查询一个测点。接口直接返回时，最外层按测点分组。
        if let series = value as? [[[String: Any]]], series.count == 1 {
            return series[0]
        }
        if let text = value as? String,
           let decoded = try? JSONSerialization.jsonObject(with: Data(text.utf8)) {
            return historyRows(decoded)
        }
        let payload = Net.dict(value)
        for key in ["result", "data", "rows", "list"] {
            if let nested = payload[key], let rows = historyRows(nested) { return rows }
        }
        return nil
    }

    fileprivate static func formatter(_ pattern: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = pattern
        return formatter
    }
}

// MARK: - 叠加对比测点选择器

private struct ComparePointOption: Identifiable, Hashable {
    let id: String
    let name: String
    let group: String
}

private struct ComparePointPickerSheet: View {
    let unit: String
    let primaryPointID: String
    @Binding var selected: [ComparePointOption]
    let onApply: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var options: [ComparePointOption] = []
    @State private var loading = true
    @State private var error: String?
    @State private var query = ""
    @State private var draft: [ComparePointOption] = []

    private var filteredOptions: [ComparePointOption] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return options }
        return options.filter {
            $0.name.localizedCaseInsensitiveContains(q) || $0.group.localizedCaseInsensitiveContains(q)
        }
    }

    private var groupedOptions: [(String, [ComparePointOption])] {
        var order: [String] = []
        var buckets: [String: [ComparePointOption]] = [:]
        for item in filteredOptions {
            if buckets[item.group] == nil { order.append(item.group) }
            buckets[item.group, default: []].append(item)
        }
        return order.map { ($0, buckets[$0] ?? []) }
    }

    var body: some View {
        StackNavigation {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索叠加测点（如 进水氨氮、溶解氧、流量）", text: $query)
                        .font(.subheadline)
                        .submitLabel(.search)
                        .disableAutocorrection(true)
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除搜索")
                    }
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 38)
                .adaptiveSearchField()
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                HStack {
                    Text("最多可叠加 2 个对比测点（已选 \(draft.count)/2）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !draft.isEmpty {
                        Button("清空已选") {
                            Haptics.selection()
                            draft.removeAll()
                        }
                        .font(.caption.weight(.medium))
                        .foregroundColor(C.dangerRed)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 6)

                List {
                    if loading {
                        ProgressView("正在读取本厂测点…")
                            .listRowBackground(C.bg)
                    } else if let error {
                        Text(error).foregroundStyle(.secondary).listRowBackground(C.bg)
                        Button("重试") { Task { await loadOptions() } }.listRowBackground(C.bg)
                    } else if filteredOptions.isEmpty {
                        Text(query.isEmpty ? "暂无可叠加的模拟量测点" : "未找到匹配「\(query)」的测点")
                            .foregroundStyle(.secondary)
                            .listRowBackground(C.bg)
                    } else {
                        ForEach(groupedOptions, id: \.0) { groupName, items in
                            Section(groupName) {
                                ForEach(items) { item in
                                    let isChosen = draft.contains(where: { $0.id == item.id })
                                    Button {
                                        toggle(item)
                                    } label: {
                                        HStack(spacing: 10) {
                                            PlantReadingIcon(name: item.name, size: 28)
                                            Text(item.name)
                                                .font(.subheadline)
                                                .foregroundColor(C.text)
                                            Spacer()
                                            Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                                                .foregroundColor(isChosen ? C.bar : C.sub.opacity(0.4))
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .disabled(!isChosen && draft.count >= 2)
                                }
                            }
                            .listRowBackground(C.surface)
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .hideScrollBackground()
                .background(C.bg)
                .dismissKeyboardOnDrag()
            }
            .background(C.bg)
            .keyboardDoneToolbar()
            .navigationTitle("叠加对比测点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确定") {
                        selected = draft
                        dismiss()
                        onApply()
                    }
                    .font(.body.weight(.semibold))
                }
            }
            .onAppear { draft = selected }
            .task { await loadOptions() }
        }
    }

    private func toggle(_ item: ComparePointOption) {
        Haptics.selection()
        if let idx = draft.firstIndex(where: { $0.id == item.id }) {
            draft.remove(at: idx)
        } else if draft.count < 2 {
            draft.append(item)
        }
    }

    private func loadOptions() async {
        loading = true
        error = nil
        defer { loading = false }
        guard !unit.isEmpty else {
            error = "请先选择具体厂区"
            return
        }
        var seen = Set<String>([primaryPointID])
        var collected: [ComparePointOption] = []

        if let homeReadings = try? await HomePlantReadings.fetch(unit: unit) {
            for category in HomePlantReadings.Category.allCases {
                for r in homeReadings[category] ?? [] {
                    let pid = PlantReadingValue.clean(r.pointId)
                    guard !r.digital, !pid.isEmpty, seen.insert(pid).inserted else { continue }
                    collected.append(ComparePointOption(id: pid, name: r.name, group: category.title))
                }
            }
        }

        // Also enrich from SCADA central monitoring groups in parallel so blowers/DO/levels are available
        if let rawGroups = try? await Net.shared.query(
            "SIPAIIS_DataCenter/work/scadaPic/getlist4Combo.do",
            ["companyId": unit, "type": "1"]
        ), let groupRows = Net.objectRows(rawGroups) {
            let targets: [(idx: Int, id: String, name: String)] = groupRows.prefix(4).enumerated().compactMap { idx, grp in
                let gid = Net.str(grp, "id")
                guard !gid.isEmpty else { return nil }
                return (idx, gid, Net.str(grp, "text"))
            }
            let fetchedGroups = await withTaskGroup(of: (Int, String, [[String: Any]]).self) { group -> [(Int, String, [[String: Any]])] in
                for item in targets {
                    group.addTask {
                        let rawPts = try? await Net.shared.query(
                            "SIPAIIS_DataCenter/work/scadaPic/getMPointList.do",
                            ["companyId": unit, "pid": item.id]
                        )
                        let ptRows = rawPts.flatMap { Net.objectRows($0) } ?? []
                        return (item.idx, item.name, ptRows)
                    }
                }
                var results: [(Int, String, [[String: Any]])] = []
                for await res in group { results.append(res) }
                return results.sorted { $0.0 < $1.0 }
            }
            guard !Task.isCancelled else { return }
            for (_, gname, ptRows) in fetchedGroups {
                for row in ptRows {
                    let pt = Net.dict(row["mPoint"])
                    let pid = PlantReadingValue.clean(Net.str(pt, "id"))
                    let pname = Net.str(pt, "parmname").replacingOccurrences(of: "入水", with: "进水")
                    let sig = (Net.str(pt, "signaltype").isEmpty ? Net.str(pt, "signalType") : Net.str(pt, "signaltype")).uppercased()
                    guard sig != "DI", sig != "DO", !pid.isEmpty, !pname.isEmpty,
                          FormOption.showsProcessItem(pname),
                          seen.insert(pid).inserted else { continue }
                    collected.append(ComparePointOption(id: pid, name: pname, group: gname.isEmpty ? "集控测点" : gname))
                }
            }
        }

        options = collected
        if collected.isEmpty {
            error = "未读取到本厂其他可叠加测点"
        }
    }
}

// MARK: - 统计栏与专业多通道 SCADA 曲线画布

private struct HistorySample: Equatable {
    let time: Date
    let value: Double
}

private struct ChartSeries: Identifiable, Equatable {
    let id: String
    let name: String
    let color: Color
    let samples: [HistorySample]
    let isPrimary: Bool
    let seriesIndex: Int
}

private struct HistorySummaryBar: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let samples: [HistorySample]
    let pointName: String
    var exceedanceCount: Int? = nil

    private var isCumulative: Bool {
        pointName.contains("累计")
    }

    private func formatted(_ value: Double) -> String {
        PlantReadingValue.displayValue(String(value))
    }

    var body: some View {
        let first = samples.first?.value ?? 0
        let last = samples.last?.value ?? 0
        let (minVal, maxVal): (Double, Double) = {
            guard var lo = samples.first?.value else { return (0, 0) }
            var hi = lo
            for s in samples {
                if s.value < lo { lo = s.value }
                if s.value > hi { hi = s.value }
            }
            return (lo, hi)
        }()
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    if isCumulative && samples.count >= 2 {
                        let delta = last - first
                        metric("起始", formatted(first))
                        metric("结束", formatted(last))
                        metric("时段累计", delta >= 0 ? formatted(delta) : "表计重置", highlight: delta >= 0)
                    } else {
                        metric("最新", formatted(last), highlight: true)
                        metric("最大", formatted(maxVal))
                        metric("最小", formatted(minVal))
                    }
                    if let exceedanceCount {
                        metric(
                            exceedanceCount > 0 ? "超标点数" : "达标状态",
                            exceedanceCount > 0 ? "\(exceedanceCount) 次" : "全部达标",
                            customColor: exceedanceCount > 0 ? C.dangerRed : C.okGreen
                        )
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
            } else {
                HStack(spacing: 0) {
                    if isCumulative && samples.count >= 2 {
                        let delta = last - first
                        metric("起始", formatted(first))
                        Divider().frame(height: 26)
                        metric("结束", formatted(last))
                        Divider().frame(height: 26)
                        metric("时段累计", delta >= 0 ? formatted(delta) : "表计重置", highlight: delta >= 0)
                    } else {
                        metric("最新", formatted(last), highlight: true)
                        Divider().frame(height: 26)
                        metric("最大", formatted(maxVal))
                        Divider().frame(height: 26)
                        metric("最小", formatted(minVal))
                    }
                    if let exceedanceCount {
                        Divider().frame(height: 26)
                        metric(
                            exceedanceCount > 0 ? "超标点数" : "达标状态",
                            exceedanceCount > 0 ? "\(exceedanceCount) 次" : "全部达标",
                            customColor: exceedanceCount > 0 ? C.dangerRed : C.okGreen
                        )
                    }
                }
                .padding(.vertical, 6)
            }
        }
        .background(C.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(C.cardHairline, lineWidth: 0.6))
    }

    private func metric(_ title: String, _ value: String, highlight: Bool = false, customColor: Color? = nil) -> some View {
        VStack(spacing: 2) {
            Text(title).font(.caption2).foregroundColor(C.sub)
            Text(value)
                .font(.system(size: 13, weight: (highlight || customColor != nil) ? .semibold : .regular))
                .monospacedDigit()
                .foregroundColor(customColor ?? (highlight ? C.blue : C.text))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 4)
    }
}

private enum HistoryChartMath {
    static let axisDate = PointHistoryScreen.formatter("MM-dd HH:mm")
    static let readingDate = PointHistoryScreen.formatter("yyyy-MM-dd HH:mm:ss")

    static func plotRect(_ size: CGSize, hasRightAxis: Bool) -> CGRect {
        let leftMargin: CGFloat = 48
        let rightMargin: CGFloat = hasRightAxis ? 48 : 14
        return CGRect(x: leftMargin, y: 26,
                      width: max(1, size.width - leftMargin - rightMargin),
                      height: max(1, size.height - 54))
    }

    static func fullTimeBounds(in seriesList: [ChartSeries]) -> (first: Date, last: Date) {
        var first: Date?
        var last: Date?
        for s in seriesList {
            if let f = s.samples.first?.time {
                first = first.map { min($0, f) } ?? f
            }
            if let l = s.samples.last?.time {
                last = last.map { max($0, l) } ?? l
            }
        }
        let start = first ?? Date()
        return (start, last ?? start)
    }

    static func visibleTimeBounds(in seriesList: [ChartSeries], zoomScale: CGFloat, panFraction: Double) -> (first: Date, last: Date) {
        let (fullFirst, fullLast) = fullTimeBounds(in: seriesList)
        let total = fullLast.timeIntervalSince(fullFirst)
        guard total > 0, zoomScale > 1.01 else { return (fullFirst, fullLast) }
        let visibleDuration = total / Double(zoomScale)
        let maxShift = max(0, total - visibleDuration)
        let start = fullFirst.addingTimeInterval(maxShift * min(1, max(0, panFraction)))
        return (start, start.addingTimeInterval(visibleDuration))
    }

    private static func niceStep(_ rawStep: Double) -> Double {
        let safe = max(rawStep, 1e-6)
        let exponent = floor(log10(safe))
        let power = pow(10, exponent)
        let fraction = safe / power
        let niceFraction: Double
        if fraction <= 1.0 { niceFraction = 1.0 }
        else if fraction <= 2.0 { niceFraction = 2.0 }
        else if fraction <= 2.5 { niceFraction = 2.5 }
        else if fraction <= 5.0 { niceFraction = 5.0 }
        else { niceFraction = 10.0 }
        return max(niceFraction * power, 1e-6)
    }

    static func computeRange(
        minVal: Double,
        maxVal: Double,
        isPH: Bool,
        includeLimit: SCADALimitRange?,
        fixedSteps: Int? = nil
    ) -> (bottom: Double, top: Double, steps: Int) {
        var loVal = minVal
        var hiVal = maxVal
        if let u = includeLimit?.upper { loVal = min(loVal, u); hiVal = max(hiVal, u) }
        if let l = includeLimit?.lower { loVal = min(loVal, l); hiVal = max(hiVal, l) }
        if isPH && loVal >= 0 && hiVal <= 14 && fixedSteps == nil {
            return (0, 14, 7)
        }
        let span = max(0, hiVal - loVal)
        let topHeadroom = max(span * 0.08, max(abs(hiVal), abs(loVal)) * 0.025, 0.1)
        let low: Double
        let high: Double
        if loVal > 0 && span < hiVal * 0.5 {
            let pad = span > 0 ? span * 0.14 : max(abs(loVal) * 0.05, 0.5)
            low = max(0, loVal - pad)
            high = hiVal + pad
        } else {
            let hasLowerLimit = includeLimit?.lower != nil
            low = loVal < 0 ? (loVal - topHeadroom) : (hasLowerLimit ? max(0, loVal - topHeadroom) : min(0, loVal))
            high = max(hiVal + topHeadroom, low + 0.0001)
        }
        let targetSteps = max(2, fixedSteps ?? 5)
        let step = niceStep((high - low) / Double(targetSteps))
        let bottom = floor(low / step) * step
        if let fixedSteps {
            let needed = max(1, Int(ceil((high - bottom) / step)))
            if needed <= fixedSteps {
                return (bottom, bottom + step * Double(fixedSteps), fixedSteps)
            }
            let adjusted = niceStep((high - bottom) / Double(fixedSteps))
            let adjBottom = floor(low / adjusted) * adjusted
            return (adjBottom, adjBottom + adjusted * Double(fixedSteps), fixedSteps)
        }
        let top = max(ceil(high / step) * step, bottom + step)
        let computedSteps = max(2, min(8, Int(((top - bottom) / step).rounded())))
        return (bottom, top, computedSteps)
    }

    static func axisRange(for series: ChartSeries, includeLimit: SCADALimitRange?, fixedSteps: Int? = nil) -> (bottom: Double, top: Double, steps: Int) {
        var minVal = Double.infinity
        var maxVal = -Double.infinity
        for s in series.samples {
            if s.value < minVal { minVal = s.value }
            if s.value > maxVal { maxVal = s.value }
        }
        if !minVal.isFinite { minVal = 0; maxVal = 1 }
        return computeRange(minVal: minVal, maxVal: maxVal, isPH: SCADALimitPresets.isPHName(series.name), includeLimit: includeLimit, fixedSteps: fixedSteps)
    }

    static func sharedAxisRange(in seriesList: [ChartSeries], limit: SCADALimitRange?) -> (bottom: Double, top: Double, steps: Int) {
        var minVal = Double.infinity
        var maxVal = -Double.infinity
        var allPH = !seriesList.isEmpty
        for series in seriesList {
            if allPH && !SCADALimitPresets.isPHName(series.name) { allPH = false }
            for s in series.samples {
                if s.value < minVal { minVal = s.value }
                if s.value > maxVal { maxVal = s.value }
            }
        }
        if !minVal.isFinite { minVal = 0; maxVal = 1 }
        return computeRange(minVal: minVal, maxVal: maxVal, isPH: allPH, includeLimit: limit)
    }

    static func lowerBoundIndex(in list: [HistorySample], for time: Date) -> Int {
        var lo = 0
        var hi = list.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if list[mid].time < time { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    static func upperBoundIndex(in list: [HistorySample], for time: Date) -> Int {
        var lo = 0
        var hi = list.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if list[mid].time <= time { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    static func formatAxisValue(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        let absVal = abs(value)
        if absVal < 1e-9 { return "0" }
        func trim(_ s: String) -> String {
            guard s.contains(".") else { return s }
            var out = s
            while out.hasSuffix("0") { out.removeLast() }
            if out.hasSuffix(".") { out.removeLast() }
            return out
        }
        if absVal >= 100_000_000 {
            let scaled = value / 100_000_000
            return trim(String(format: abs(scaled) >= 10 ? "%.1f" : "%.2f", scaled)) + "亿"
        }
        if absVal >= 10_000 {
            let scaled = value / 10_000
            return trim(String(format: abs(scaled) >= 100 ? "%.0f" : "%.1f", scaled)) + "万"
        }
        if absVal >= 1_000 {
            return String(format: "%.0f", value)
        }
        if absVal >= 10 {
            return trim(String(format: "%.1f", value))
        }
        if absVal >= 0.01 {
            return trim(String(format: "%.2f", value))
        }
        return String(format: "%.3g", value)
    }

    static func nearestSample(in list: [HistorySample], to time: Date) -> HistorySample? {
        guard !list.isEmpty else { return nil }
        var low = 0
        var high = list.count - 1
        while low < high {
            let mid = (low + high) / 2
            if list[mid].time < time { low = mid + 1 }
            else { high = mid }
        }
        if low > 0 {
            let prev = list[low - 1]
            let curr = list[low]
            return abs(prev.time.timeIntervalSince(time)) <= abs(curr.time.timeIntervalSince(time)) ? prev : curr
        }
        return list[low]
    }
}

/// 静态曲线层（Equatable 隔离）：拖动十字光标 120Hz 查值时零重绘、零重新抽稀。
private struct StaticHistoryChartCanvas: View, Equatable {
    let seriesList: [ChartSeries]
    let independentAxes: Bool
    let limit: SCADALimitRange?
    let zoomScale: CGFloat
    let panFraction: Double
    let colorScheme: ColorScheme

    private var secondarySeries: ChartSeries? {
        seriesList.dropFirst().first { !$0.samples.isEmpty }
    }

    private var hasRightAxis: Bool {
        independentAxes && secondarySeries != nil
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let gridColor = isDark ? Color.white.opacity(0.14) : Color.gray.opacity(0.24)
        let axisColor = isDark ? Color.white.opacity(0.28) : Color.gray.opacity(0.45)
        Canvas { context, size in
            let plot = HistoryChartMath.plotRect(size, hasRightAxis: hasRightAxis)
            let (first, last) = HistoryChartMath.visibleTimeBounds(in: seriesList, zoomScale: zoomScale, panFraction: panFraction)
            let duration = last.timeIntervalSince(first)

            let shared = HistoryChartMath.sharedAxisRange(in: seriesList, limit: limit)
            let primaryRange: (bottom: Double, top: Double, steps: Int) = {
                if independentAxes, let firstSeries = seriesList.first {
                    return HistoryChartMath.axisRange(for: firstSeries, includeLimit: limit)
                }
                return shared
            }()
            let secondaryRange: (bottom: Double, top: Double, steps: Int)? = {
                guard hasRightAxis, let secSeries = secondarySeries else { return nil }
                return HistoryChartMath.axisRange(for: secSeries, includeLimit: nil, fixedSteps: primaryRange.steps)
            }()

            // Grid lines + left primary Y-axis (+ right secondary Y-axis when dual-scale)
            for index in 0...primaryRange.steps {
                let fraction = Double(index) / Double(primaryRange.steps)
                let y = plot.maxY - plot.height * fraction
                var grid = Path()
                grid.move(to: CGPoint(x: plot.minX, y: y))
                grid.addLine(to: CGPoint(x: plot.maxX, y: y))
                context.stroke(grid, with: .color(gridColor), style: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                let leftVal = primaryRange.bottom + (primaryRange.top - primaryRange.bottom) * fraction
                context.draw(
                    Text(HistoryChartMath.formatAxisValue(leftVal))
                        .font(.system(size: 10))
                        .foregroundColor(seriesList.count > 1 && independentAxes ? seriesList[0].color : C.sub),
                    at: CGPoint(x: plot.minX - 5, y: y),
                    anchor: .trailing
                )
                if let sec = secondaryRange, let secSeries = secondarySeries {
                    let rightVal = sec.bottom + (sec.top - sec.bottom) * fraction
                    context.draw(
                        Text(HistoryChartMath.formatAxisValue(rightVal))
                            .font(.system(size: 10))
                            .foregroundColor(secSeries.color),
                        at: CGPoint(x: plot.maxX + 5, y: y),
                        anchor: .leading
                    )
                }
            }

            // Axes border
            var axes = Path()
            axes.move(to: CGPoint(x: plot.minX, y: plot.minY))
            axes.addLine(to: CGPoint(x: plot.minX, y: plot.maxY))
            axes.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY))
            if hasRightAxis {
                axes.move(to: CGPoint(x: plot.maxX, y: plot.minY))
                axes.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY))
            }
            context.stroke(axes, with: .color(axisColor), lineWidth: 0.6)

            // Time X-axis labels
            let labelCount = max(1, min(4, Int(plot.width / 78)))
            for index in 0...labelCount {
                if duration == 0 && index != 0 { continue }
                let fraction = Double(index) / Double(labelCount)
                let time = first.addingTimeInterval(duration * fraction)
                let x = plot.minX + plot.width * fraction
                let anchor: UnitPoint = index == 0 ? .topLeading : index == labelCount ? .topTrailing : .top
                context.draw(
                    Text(HistoryChartMath.axisDate.string(from: time)).font(.system(size: 9.5)).foregroundColor(C.sub),
                    at: CGPoint(x: x, y: plot.maxY + 4),
                    anchor: anchor
                )
            }

            // Draw GB / Custom threshold dashed reference lines (clipped to plot)
            var limitLines: [(value: Double, label: String, isLower: Bool)] = []
            if let upper = limit?.upper {
                limitLines.append((upper, "上限 \(PlantReadingValue.displayValue(String(upper)))", false))
            }
            if let lower = limit?.lower {
                limitLines.append((lower, "下限 \(PlantReadingValue.displayValue(String(lower)))", true))
            }
            var drawnLabelYs: [CGFloat] = []
            for item in limitLines {
                let norm = (item.value - primaryRange.bottom) / max(1e-9, primaryRange.top - primaryRange.bottom)
                guard norm >= 0 && norm <= 1 else { continue }
                let y = plot.maxY - plot.height * norm
                var dash = Path()
                dash.move(to: CGPoint(x: plot.minX, y: y))
                dash.addLine(to: CGPoint(x: plot.maxX, y: y))
                context.stroke(dash, with: .color(C.dangerRed.opacity(0.85)),
                               style: StrokeStyle(lineWidth: 1.1, dash: [5, 3]))
                var labelY = item.isLower ? min(plot.maxY - 9, y + 9) : max(plot.minY + 9, y - 9)
                if let prevY = drawnLabelYs.first(where: { abs($0 - labelY) < 16 }) {
                    labelY = item.isLower
                        ? min(plot.maxY - 9, prevY + 18)
                        : max(plot.minY + 9, prevY - 18)
                }
                drawnLabelYs.append(labelY)
                let tag = Text(item.label).font(.system(size: 9.5, weight: .semibold)).foregroundColor(C.dangerRed)
                let resolved = context.resolve(tag)
                let tagSize = resolved.measure(in: CGSize(width: plot.width, height: 20))
                let pillRect = CGRect(
                    x: plot.maxX - tagSize.width - 10,
                    y: labelY - tagSize.height / 2 - 2,
                    width: tagSize.width + 8,
                    height: tagSize.height + 4
                )
                context.fill(Path(roundedRect: pillRect, cornerRadius: 4), with: .color(C.surface.opacity(0.86)))
                context.draw(resolved, at: CGPoint(x: plot.maxX - 6, y: labelY), anchor: .trailing)
            }

            // Draw all curves inside clipped plot area
            context.drawLayer { layer in
                layer.clip(to: Path(plot.insetBy(dx: -1, dy: -2)))

                // Draw overlay series first, primary on top
                let orderedSeries = seriesList.filter { !$0.isPrimary } + seriesList.filter(\.isPrimary)
                for series in orderedSeries {
                    guard !series.samples.isEmpty else { continue }
                    let range: (bottom: Double, top: Double, steps: Int)
                    if series.isPrimary {
                        range = primaryRange
                    } else if independentAxes {
                        if let secSeries = secondarySeries, series.id == secSeries.id, let sec = secondaryRange {
                            range = sec
                        } else {
                            range = HistoryChartMath.axisRange(for: series, includeLimit: nil, fixedSteps: primaryRange.steps)
                        }
                    } else {
                        range = shared
                    }
                    let ySpan = max(1e-9, range.top - range.bottom)

                    let list = series.samples
                    let loIdx = HistoryChartMath.lowerBoundIndex(in: list, for: first)
                    let hiIdx = HistoryChartMath.upperBoundIndex(in: list, for: last)
                    let startIdx = max(0, min(loIdx - 1, list.count - 1))
                    let endIdx = max(startIdx, min(list.count - 1, hiIdx))
                    var points: [(CGPoint, Double)] = []
                    let visibleCount = endIdx - startIdx + 1
                    let maxDrawablePoints = max(120, Int(plot.width * 2))
                    if visibleCount > maxDrawablePoints {
                        // Min/Max pixel-column bucket decimation preserves all spikes, flat segments & limit violations at 120Hz
                        let bucketCount = max(60, Int(plot.width))
                        let step = Double(visibleCount) / Double(bucketCount)
                        points.reserveCapacity(bucketCount * 2 + 2)
                        for b in 0..<bucketCount {
                            let bStart = startIdx + Int(Double(b) * step)
                            let bEnd = (b == bucketCount - 1) ? endIdx : min(endIdx, startIdx + Int(Double(b + 1) * step) - 1)
                            guard bStart <= bEnd else { continue }
                            var minIdx = bStart
                            var maxIdx = bStart
                            for k in bStart...bEnd {
                                if list[k].value < list[minIdx].value { minIdx = k }
                                if list[k].value > list[maxIdx].value { maxIdx = k }
                            }
                            let ordered: [Int]
                            if minIdx == maxIdx {
                                ordered = [minIdx]
                            } else if minIdx < maxIdx {
                                ordered = [minIdx, maxIdx]
                            } else {
                                ordered = [maxIdx, minIdx]
                            }
                            for idx in ordered {
                                let sample = list[idx]
                                let frac = duration > 0 ? sample.time.timeIntervalSince(first) / duration : 0.5
                                let x = plot.minX + plot.width * frac
                                let y = plot.maxY - plot.height * ((sample.value - range.bottom) / ySpan)
                                points.append((CGPoint(x: x, y: y), sample.value))
                            }
                        }
                    } else if startIdx <= endIdx {
                        points.reserveCapacity(visibleCount)
                        for idx in startIdx...endIdx {
                            let sample = list[idx]
                            let frac = duration > 0 ? sample.time.timeIntervalSince(first) / duration : 0.5
                            let x = plot.minX + plot.width * frac
                            let y = plot.maxY - plot.height * ((sample.value - range.bottom) / ySpan)
                            points.append((CGPoint(x: x, y: y), sample.value))
                        }
                    }
                    guard !points.isEmpty else { continue }

                    var line = Path()
                    for (i, item) in points.enumerated() {
                        if i == 0 { line.move(to: item.0) } else { line.addLine(to: item.0) }
                    }

                    // Subtle gradient area under primary curve in single-series mode
                    if series.isPrimary && seriesList.count == 1 && points.count >= 2 {
                        var area = line
                        area.addLine(to: CGPoint(x: points.last!.0.x, y: plot.maxY))
                        area.addLine(to: CGPoint(x: points.first!.0.x, y: plot.maxY))
                        area.closeSubpath()
                        layer.fill(
                            area,
                            with: .linearGradient(
                                Gradient(colors: [series.color.opacity(0.18), series.color.opacity(0.0)]),
                                startPoint: CGPoint(x: plot.midX, y: plot.minY),
                                endPoint: CGPoint(x: plot.midX, y: plot.maxY)
                            )
                        )
                    }

                    let seriesDash: [CGFloat] = {
                        switch series.seriesIndex {
                        case 0: return []
                        case 1: return [7, 4]
                        default: return [2.5, 3]
                        }
                    }()
                    layer.stroke(line, with: .color(series.color),
                                 style: StrokeStyle(lineWidth: series.isPrimary ? 1.9 : 1.6, lineCap: .round, lineJoin: .round, dash: seriesDash))

                    // Highlight out-of-limit segments on primary curve in vivid thicker crimson
                    if series.isPrimary, let limit, points.count >= 2 {
                        var alertPath = Path()
                        for i in 1..<points.count {
                            let a = points[i - 1]
                            let b = points[i]
                            if limit.isExceeded(by: a.1) || limit.isExceeded(by: b.1) {
                                alertPath.move(to: a.0)
                                alertPath.addLine(to: b.0)
                            }
                        }
                        if !alertPath.isEmpty {
                            layer.stroke(alertPath, with: .color(C.dangerRed),
                                         style: StrokeStyle(lineWidth: 2.8, lineCap: .round, lineJoin: .round))
                        }
                    }

                    if points.count == 1 {
                        let p = points[0].0
                        let isBad = series.isPrimary && (limit?.isExceeded(by: points[0].1) == true)
                        layer.fill(Path(ellipseIn: CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6)),
                                   with: .color(isBad ? C.dangerRed : series.color))
                    }
                }
            }
        }
    }
}

private struct HistoryChart: View {
    @Environment(\.colorScheme) private var colorScheme
    let seriesList: [ChartSeries]
    let independentAxes: Bool
    let limit: SCADALimitRange?

    @State private var selectedTime: Date?
    @State private var dragStartedSelectedTime: Date?
    @State private var committedZoomScale: CGFloat = 1.0
    @State private var panFraction: Double = 0.5 // 0 = leftmost, 0.5 = center, 1 = rightmost of zoomed window
    @GestureState private var pinchScale: CGFloat = 1.0

    private var effectiveZoomScale: CGFloat {
        min(8.0, max(1.0, committedZoomScale * pinchScale))
    }

    private var isPinching: Bool {
        abs(pinchScale - 1.0) > 0.001
    }

    private var primarySamples: [HistorySample] {
        seriesList.first?.samples ?? []
    }

    private var secondarySeries: ChartSeries? {
        seriesList.dropFirst().first { !$0.samples.isEmpty }
    }

    private var hasRightAxis: Bool {
        independentAxes && secondarySeries != nil
    }

    private func selectTime(at location: CGPoint, in size: CGSize) {
        let (first, last) = HistoryChartMath.visibleTimeBounds(in: seriesList, zoomScale: effectiveZoomScale, panFraction: panFraction)
        let duration = last.timeIntervalSince(first)
        let plot = HistoryChartMath.plotRect(size, hasRightAxis: hasRightAxis)
        let fraction = min(1, max(0, (location.x - plot.minX) / plot.width))
        let targetTime = first.addingTimeInterval(duration * fraction)
        if let snapped = HistoryChartMath.nearestSample(in: primarySamples, to: targetTime) {
            selectedTime = snapped.time
        } else {
            selectedTime = targetTime
        }
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            StaticHistoryChartCanvas(
                seriesList: seriesList,
                independentAxes: independentAxes,
                limit: limit,
                zoomScale: effectiveZoomScale,
                panFraction: panFraction,
                colorScheme: colorScheme
            )
            .equatable()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("历史曲线")
            .accessibilityValue(readingSummary)
            .accessibilityHint("上下轻扫切换时间点，双指缩放时间轴")
            .accessibilityAdjustableAction { direction in
                guard !primarySamples.isEmpty else { return }
                let idx = selectedTime.flatMap { t in
                    primarySamples.indices.min {
                        abs(primarySamples[$0].time.timeIntervalSince(t)) < abs(primarySamples[$1].time.timeIntervalSince(t))
                    }
                }
                switch direction {
                case .increment:
                    let next = min((idx ?? -1) + 1, primarySamples.count - 1)
                    selectedTime = primarySamples[next].time
                case .decrement:
                    let prev = max((idx ?? primarySamples.count) - 1, 0)
                    selectedTime = primarySamples[prev].time
                @unknown default:
                    break
                }
            }
            .overlay {
                // Lightweight 120Hz crosshair & multi-series SCADA HUD layer (isolated from static curve Canvas)
                if let activeTime = selectedTime {
                    Canvas { context, size in
                        let plot = HistoryChartMath.plotRect(size, hasRightAxis: hasRightAxis)
                        let (first, last) = HistoryChartMath.visibleTimeBounds(in: seriesList, zoomScale: effectiveZoomScale, panFraction: panFraction)
                        let duration = last.timeIntervalSince(first)
                        let frac = duration > 0 ? activeTime.timeIntervalSince(first) / duration : 0.5
                        guard frac >= 0 && frac <= 1 else { return }

                        let shared = independentAxes ? (bottom: 0.0, top: 1.0, steps: 5) : HistoryChartMath.sharedAxisRange(in: seriesList, limit: limit)
                        let primaryRange: (bottom: Double, top: Double, steps: Int) = {
                            if independentAxes, let firstSeries = seriesList.first {
                                return HistoryChartMath.axisRange(for: firstSeries, includeLimit: limit)
                            }
                            return shared
                        }()
                        let secondaryRange: (bottom: Double, top: Double, steps: Int)? = {
                            guard hasRightAxis, let secSeries = secondarySeries else { return nil }
                            return HistoryChartMath.axisRange(for: secSeries, includeLimit: nil, fixedSteps: primaryRange.steps)
                        }()

                        let x = plot.minX + plot.width * frac
                        var guide = Path()
                        guide.move(to: CGPoint(x: x, y: plot.minY))
                        guide.addLine(to: CGPoint(x: x, y: plot.maxY))
                        context.stroke(guide, with: .color(.orange.opacity(0.75)), lineWidth: 1)

                        let staleTolerance = max(1800.0, duration * 0.15)
                        var hudRows: [(color: Color, name: String, valueText: String, exceeded: Bool)] = []
                        var anchorY = plot.midY
                        for series in seriesList {
                            guard let sample = HistoryChartMath.nearestSample(in: series.samples, to: activeTime) else { continue }
                            let isStaleOverlay = !series.isPrimary && duration > 0 && abs(sample.time.timeIntervalSince(activeTime)) > staleTolerance
                            if isStaleOverlay {
                                hudRows.append((color: series.color, name: series.name, valueText: "—", exceeded: false))
                                continue
                            }
                            let range: (bottom: Double, top: Double, steps: Int)
                            if series.isPrimary {
                                range = primaryRange
                            } else if independentAxes {
                                if let secSeries = secondarySeries, series.id == secSeries.id, let sec = secondaryRange {
                                    range = sec
                                } else {
                                    range = HistoryChartMath.axisRange(for: series, includeLimit: nil, fixedSteps: primaryRange.steps)
                                }
                            } else {
                                range = shared
                            }
                            let ySpan = max(1e-9, range.top - range.bottom)
                            let sx = duration > 0 ? plot.minX + plot.width * (sample.time.timeIntervalSince(first) / duration) : x
                            let sy = plot.maxY - plot.height * ((sample.value - range.bottom) / ySpan)
                            let exceeded = series.isPrimary && (limit?.isExceeded(by: sample.value) == true)
                            if sx >= plot.minX - 2 && sx <= plot.maxX + 2 && sy >= plot.minY - 2 && sy <= plot.maxY + 2 {
                                context.fill(Path(ellipseIn: CGRect(x: sx - 4.5, y: sy - 4.5, width: 9, height: 9)),
                                             with: .color(.white))
                                context.fill(Path(ellipseIn: CGRect(x: sx - 3.2, y: sy - 3.2, width: 6.4, height: 6.4)),
                                             with: .color(exceeded ? C.dangerRed : series.color))
                            }
                            if series.isPrimary { anchorY = sy }
                            hudRows.append((
                                color: exceeded ? C.dangerRed : series.color,
                                name: series.name,
                                valueText: PlantReadingValue.displayValue(String(sample.value)),
                                exceeded: exceeded
                            ))
                        }

                        if !hudRows.isEmpty {
                            let rowH: CGFloat = 17
                            let dateText = context.resolve(
                                Text(HistoryChartMath.readingDate.string(from: activeTime))
                                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                    .foregroundColor(.white.opacity(0.78))
                            )
                            var requiredWidth = dateText.measure(in: CGSize(width: 260, height: 20)).width + 16
                            var resolvedRows: [(color: Color, name: GraphicsContext.ResolvedText?, value: GraphicsContext.ResolvedText)] = []
                            for row in hudRows {
                                let shortName = row.name.count > 8 ? String(row.name.prefix(8)) + "…" : row.name
                                let resolvedName = seriesList.count > 1
                                    ? context.resolve(Text(shortName).font(.system(size: 10.5)).foregroundColor(.white.opacity(0.88)))
                                    : nil
                                let resolvedVal = context.resolve(
                                    Text(row.valueText + (row.exceeded ? " !" : ""))
                                        .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                                        .foregroundColor(row.exceeded ? Color(hex: 0xFCA5A5) : .white)
                                )
                                let nameW = resolvedName?.measure(in: CGSize(width: 140, height: 20)).width ?? 0
                                let valW = resolvedVal.measure(in: CGSize(width: 140, height: 20)).width
                                let rowW = 24 + nameW + (resolvedName != nil ? 10 : 0) + valW + 10
                                requiredWidth = max(requiredWidth, rowW)
                                resolvedRows.append((row.color, resolvedName, resolvedVal))
                            }
                            let width = min(max(154, ceil(requiredWidth)), max(154, size.width - 16))
                            let height: CGFloat = 24 + CGFloat(resolvedRows.count) * rowH + 6
                            let boxX: CGFloat = x + width + 10 <= size.width - 4
                                ? x + 8
                                : max(4, x - width - 8)
                            let boxY = min(max(anchorY - height / 2, plot.minY), max(plot.minY, plot.maxY - height))
                            let box = CGRect(x: boxX, y: boxY, width: width, height: height)
                            context.fill(Path(roundedRect: box, cornerRadius: 8), with: .color(Color.black.opacity(0.82)))
                            context.stroke(Path(roundedRect: box, cornerRadius: 8), with: .color(Color.white.opacity(0.16)), lineWidth: 0.6)

                            context.draw(dateText, at: CGPoint(x: box.minX + 8, y: box.minY + 12), anchor: .leading)
                            for (i, row) in resolvedRows.enumerated() {
                                let ry = box.minY + 28 + CGFloat(i) * rowH
                                context.fill(Path(ellipseIn: CGRect(x: box.minX + 8, y: ry - 3, width: 6, height: 6)),
                                             with: .color(row.color))
                                if let resolvedName = row.name {
                                    context.draw(resolvedName, at: CGPoint(x: box.minX + 18, y: ry), anchor: .leading)
                                }
                                context.draw(row.value, at: CGPoint(x: box.maxX - 8, y: ry), anchor: .trailing)
                            }
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
            .overlay {
                GeometryReader { proxy in
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                                .onChanged { value in
                                    guard !isPinching else { return }
                                    if dragStartedSelectedTime == nil {
                                        dragStartedSelectedTime = selectedTime
                                    }
                                    selectTime(at: value.location, in: proxy.size)
                                }
                                .onEnded { value in
                                    let prev = dragStartedSelectedTime
                                    dragStartedSelectedTime = nil
                                    guard !isPinching, let prev else { return }
                                    let travel = hypot(value.translation.width, value.translation.height)
                                    if travel < 6, let curr = selectedTime, curr == prev {
                                        selectedTime = nil
                                    }
                                }
                        )
                        .simultaneousGesture(
                            MagnificationGesture()
                                .updating($pinchScale) { value, state, _ in
                                    state = value
                                }
                                .onEnded { scale in
                                    let next = min(8.0, max(1.0, committedZoomScale * scale))
                                    committedZoomScale = next
                                    if next <= 1.01 {
                                        committedZoomScale = 1.0
                                        panFraction = 0.5
                                    }
                                }
                        )
                }
                .accessibilityHidden(true)
            }

            if effectiveZoomScale > 1.05 {
                HStack(spacing: 4) {
                    Button {
                        Haptics.selection()
                        panFraction = max(0, panFraction - 0.25)
                    } label: {
                        Image(systemName: "chevron.left").font(.caption2.weight(.semibold))
                            .frame(width: 40, height: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(panFraction <= 0.01)
                    .accessibilityLabel("向左平移")

                    Button("重置 \(String(format: "%.1f×", effectiveZoomScale))") {
                        Haptics.selection()
                        withAnimation(.easeOut(duration: 0.18)) {
                            committedZoomScale = 1.0
                            panFraction = 0.5
                        }
                    }
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .frame(minHeight: 40)

                    Button {
                        Haptics.selection()
                        panFraction = min(1, panFraction + 0.25)
                    } label: {
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                            .frame(width: 40, height: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(panFraction >= 0.99)
                    .accessibilityLabel("向右平移")
                }
                .foregroundColor(C.bar)
                .padding(.horizontal, 6)
                .background(C.surface.opacity(0.92), in: Capsule())
                .overlay(Capsule().strokeBorder(C.cardHairline, lineWidth: 0.6))
                .padding(.top, 4)
                .padding(.trailing, hasRightAxis ? 50 : 12)
            }
        }
    }

    private var readingSummary: String {
        guard let activeTime = selectedTime, let sample = HistoryChartMath.nearestSample(in: primarySamples, to: activeTime) else {
            return "\(primarySamples.count) 条历史读数"
        }
        return PlantReadingValue.displayValue(String(sample.value)) + "，" + HistoryChartMath.readingDate.string(from: sample.time)
    }
}
