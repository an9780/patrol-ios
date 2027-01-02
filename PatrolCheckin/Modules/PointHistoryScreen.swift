import AudioToolbox
import SwiftUI
import UIKit

// MARK: - 国标 GB 18918-2002 达标警戒线预设与本地持久化引擎

struct SCADALimitRange: Equatable, Codable, Sendable {
    let lower: Double?
    let upper: Double?
    let label: String

    func isExceeded(by value: Double) -> Bool {
        guard value.isFinite else { return false }
        if let upper, value > upper { return true }
        if let lower, value < lower { return true }
        return false
    }

    func violation(for value: Double) -> SCADALimitViolation? {
        guard value.isFinite else { return nil }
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

    static let digitalFaultWatchLabel = "故障报警"
    static let digitalStopFaultWatchLabel = "停机故障报警"

    static var digitalFaultWatch: SCADALimitRange {
        SCADALimitRange(lower: nil, upper: 0.5, label: digitalFaultWatchLabel)
    }

    static var digitalStopFaultWatch: SCADALimitRange {
        SCADALimitRange(lower: 0.5, upper: nil, label: digitalStopFaultWatchLabel)
    }

    var isDigitalAlarmWatch: Bool {
        label == Self.digitalFaultWatchLabel || label == Self.digitalStopFaultWatchLabel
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
        if range.label == SCADALimitRange.digitalFaultWatchLabel { return "故障报警" }
        if range.label == SCADALimitRange.digitalStopFaultWatchLabel { return "停机故障" }
        switch self {
        case .aboveUpper: return "超上限"
        case .belowLower: return "低于下限"
        }
    }

    var detailText: String {
        if range.label == SCADALimitRange.digitalFaultWatchLabel { return "设备触发故障报警" }
        if range.label == SCADALimitRange.digitalStopFaultWatchLabel { return "设备停机/跳故障" }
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

    struct PointMetadata: Codable, Equatable, Sendable {
        var plantID: String
        var plantName: String
        var unit: String
    }

    /// 独立的自定义警戒线触发日志（不混入「数据异常报告」，仅供操作员随时回看哪一刻触发了哪条警戒线）
    struct AlarmLogEntry: Identifiable, Codable, Equatable, Sendable {
        let id: String
        let pointID: String
        let pointName: String
        let plantID: String
        let plantName: String
        let valueText: String
        let limitText: String
        let detailText: String
        let triggeredAt: Date
        let signature: String
    }

    struct AlertBannerEvent: Identifiable, Equatable {
        let id = UUID()
        let message: String
    }

    struct ManagedLimitEntry: Identifiable, Equatable {
        let key: String
        let pointID: String?
        let displayName: String
        let range: SCADALimitRange
        var plantID: String? = nil
        var plantName: String? = nil
        var unit: String? = nil
        var id: String { key }
    }

    @Published private(set) var limits: [String: SCADALimitRange] = [:]
    @Published private(set) var pointNames: [String: String] = [:]
    @Published private(set) var pointMeta: [String: PointMetadata] = [:]
    @Published private(set) var alarmLogs: [AlarmLogEntry] = []
    @Published private(set) var activeOffHomeAlerts: [SCADALimitAlarmBanner.AlertItem] = []
    @Published private(set) var acknowledgedAlertSignatures: [String: String] = [:]
    @Published private(set) var latestAlertBanner: AlertBannerEvent?

    private let defaults: UserDefaults
    private let storageKey: String
    private let namesStorageKey: String
    private let metaStorageKey: String
    private let alarmLogsStorageKey: String
    private let ackSignaturesStorageKey: String
    private let namespaceProvider: @MainActor () -> String
    private let cooldownInterval: TimeInterval
    private let nowProvider: () -> Date
    private var notifiedSignatures: [String: String] = [:]
    private var lastNotifiedAt: [String: Date] = [:]
    private var lastAlertSoundDate: Date = .distantPast
    private var lastOffHomePollAt: Date = .distantPast
    private var offHomePollTask: Task<Void, Never>?

    nonisolated private static let leadingNumberRegex = try? NSRegularExpression(
        pattern: #"^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?"#
    )

    init(
        defaults: UserDefaults = .standard,
        storageKey: String = "com.patrol.checkin.scada.limits.v1",
        namespaceProvider: (@MainActor () -> String)? = nil,
        cooldownInterval: TimeInterval = 300,
        nowProvider: @escaping () -> Date = Date.init
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
        self.namesStorageKey = storageKey + ".names"
        self.metaStorageKey = storageKey + ".meta"
        self.alarmLogsStorageKey = storageKey + ".alarmLogs"
        self.ackSignaturesStorageKey = storageKey + ".ackSignatures"
        self.namespaceProvider = namespaceProvider ?? { Net.server }
        self.cooldownInterval = cooldownInterval
        self.nowProvider = nowProvider
        loadFromDisk()
    }

    private static func isValidRange(_ range: SCADALimitRange) -> Bool {
        if let l = range.lower, !l.isFinite { return false }
        if let u = range.upper, !u.isFinite { return false }
        if let l = range.lower, let u = range.upper, l >= u { return false }
        return range.lower != nil || range.upper != nil
    }

    private func normalizedNamespace() -> String {
        namespaceProvider().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func normalizedKeys(pointID: String, name: String) -> (primary: String?, fallback: String?) {
        let ns = normalizedNamespace()
        let cleanID = PlantReadingValue.clean(pointID)
        let cleanName = PlantReadingValue.clean(name)
        let primary = cleanID.isEmpty ? nil : "\(ns)|id:\(cleanID)"
        let fallback = cleanName.isEmpty ? nil : "\(ns)|name:\(cleanName)"
        return (primary, fallback)
    }

    var currentNamespaceEntries: [ManagedLimitEntry] {
        let prefix = "\(normalizedNamespace())|"
        return limits.compactMap { key, range -> ManagedLimitEntry? in
            guard key.hasPrefix(prefix), Self.isValidRange(range) else { return nil }
            let suffix = String(key.dropFirst(prefix.count))
            let pointID: String?
            let fallbackTitle: String
            if suffix.hasPrefix("id:") {
                let rawID = String(suffix.dropFirst(3))
                pointID = rawID
                fallbackTitle = "测点 \(rawID)"
            } else if suffix.hasPrefix("name:") {
                pointID = nil
                fallbackTitle = String(suffix.dropFirst(5))
            } else {
                pointID = nil
                fallbackTitle = suffix
            }
            let storedName = pointNames[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let displayName = storedName.isEmpty ? fallbackTitle : storedName
            let meta = pointMeta[key]
            return ManagedLimitEntry(
                key: key,
                pointID: pointID,
                displayName: displayName,
                range: range,
                plantID: meta?.plantID.isEmpty == false ? meta?.plantID : nil,
                plantName: meta?.plantName.isEmpty == false ? meta?.plantName : nil,
                unit: meta?.unit.isEmpty == false ? meta?.unit : nil
            )
        }
        .sorted { $0.displayName.localizedCompare($1.displayName) == .orderedAscending }
    }

    func resetForNewSession() {
        cancelOffHomePolling()
        notifiedSignatures.removeAll()
        lastNotifiedAt.removeAll()
        lastAlertSoundDate = .distantPast
        lastOffHomePollAt = .distantPast
        activeOffHomeAlerts = []
        latestAlertBanner = nil
        objectWillChange.send()
    }

    func cancelOffHomePolling() {
        offHomePollTask?.cancel()
        offHomePollTask = nil
    }

    func clearAlarmLogs() {
        alarmLogs = []
        defaults.removeObject(forKey: alarmLogsStorageKey)
    }

    @discardableResult
    func recordAlarmLogIfNew(
        pointID: String,
        pointName: String,
        plantID: String,
        plantName: String,
        valueText: String,
        range: SCADALimitRange,
        violation: SCADALimitViolation,
        triggeredAt: Date
    ) -> Bool {
        let cleanID = PlantReadingValue.clean(pointID)
        let cleanName = PlantReadingValue.clean(pointName)
        let ptKey = cleanID.isEmpty ? cleanName : cleanID
        guard !ptKey.isEmpty else { return false }
        // 15 分钟同测点同方向去重，既保证每次超限有独立报警记录，又不刷屏
        let dupWindow: TimeInterval = 15 * 60
        if alarmLogs.contains(where: { entry in
            let ek = entry.pointID.isEmpty ? entry.pointName : entry.pointID
            return ek == ptKey
                && entry.signature == violation.signature
                && abs(entry.triggeredAt.timeIntervalSince(triggeredAt)) < dupWindow
        }) {
            return false
        }
        let log = AlarmLogEntry(
            id: UUID().uuidString,
            pointID: cleanID,
            pointName: cleanName.isEmpty ? "测点 \(cleanID)" : cleanName,
            plantID: PlantReadingValue.clean(plantID),
            plantName: plantName == "正在加载…" ? "" : PlantReadingValue.clean(plantName),
            valueText: PlantReadingValue.displayValue(valueText),
            limitText: range.badgeText,
            detailText: violation.detailText,
            triggeredAt: triggeredAt,
            signature: violation.signature
        )
        alarmLogs.insert(log, at: 0)
        alarmLogs.sort { $0.triggeredAt > $1.triggeredAt }
        if alarmLogs.count > 100 {
            alarmLogs = Array(alarmLogs.prefix(100))
        }
        saveAlarmLogsToDisk()
        return true
    }

    /// 前台轻量盯盘「用户已设自定义警戒线、但不在首页接口里」的测点（如「监视 → 所有点 → 水丰农场泵站 当前液位 1~4 m」）：
    /// 60 秒冷却、仅查近 30 分钟、2 路后台轻并发，完全不写入「数据异常报告」；触发超限时响铃+震动+顶部横幅+记录至「警戒线报警记录」。
    func pollOffHomeLimitsIfNeeded(
        plantID: String,
        plantName: String,
        seenHomePointIDs: Set<String>
    ) {
        guard !plantID.isEmpty, !Net.shared.token.isEmpty else { return }
        let now = nowProvider()
        guard now.timeIntervalSince(lastOffHomePollAt) >= 60 else { return }
        let info = ProcessInfo.processInfo
        if info.isLowPowerModeEnabled || info.thermalState == .serious || info.thermalState == .critical {
            return
        }
        if CameraAudioSessionCoordinator.shared.hasActivePlayback || offHomePollTask != nil { return }

        let safePlantName = plantName == "正在加载…" ? "" : plantName
        var targets: [(plantID: String, plantName: String, pointID: String, name: String, unit: String, range: SCADALimitRange)] = []
        for entry in currentNamespaceEntries {
            guard let pid = entry.pointID, !pid.isEmpty, !seenHomePointIDs.contains(pid) else { continue }
            if let metaPID = entry.plantID, !metaPID.isEmpty, metaPID != plantID {
                continue
            }
            targets.append((
                plantID: entry.plantID ?? plantID,
                plantName: entry.plantName ?? safePlantName,
                pointID: pid,
                name: entry.displayName,
                unit: entry.unit ?? "",
                range: entry.range
            ))
            if targets.count >= 8 { break }
        }
        guard !targets.isEmpty else {
            if !activeOffHomeAlerts.isEmpty { activeOffHomeAlerts = [] }
            return
        }

        lastOffHomePollAt = now
        let defaultBizID = Net.shared.bizid
        offHomePollTask = Task(priority: .utility) { @MainActor [weak self] in
            defer { self?.offHomePollTask = nil }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled, let self else { return }
            if CameraAudioSessionCoordinator.shared.hasActivePlayback { return }

            let end = Date()
            let window = DateInterval(start: end.addingTimeInterval(-30 * 60), end: end)
            var nextActiveAlerts: [SCADALimitAlarmBanner.AlertItem] = []
            var liveReadings: [(pointID: String, name: String, valueText: String, digital: Bool)] = []
            var newlyLoggedBanner: String?

            await withTaskGroup(of: (Int, [HistorySample]?).self) { group in
                let maxConcurrent = min(2, targets.count)
                var nextIdx = 0
                func enqueue() {
                    guard !Task.isCancelled, nextIdx < targets.count else { return }
                    let idx = nextIdx
                    let t = targets[idx]
                    nextIdx += 1
                    let bizIDs = !t.plantID.isEmpty ? [t.plantID] : (defaultBizID.isEmpty ? [] : [defaultBizID])
                    group.addTask(priority: .utility) {
                        let series = try? await PointHistoryScreen.fetchSeries(
                            pointID: t.pointID,
                            bizIDs: bizIDs,
                            window: window,
                            background: true,
                            maxChunkDays: 1
                        )
                        return (idx, series)
                    }
                }
                for _ in 0..<maxConcurrent { enqueue() }
                for await (idx, series) in group {
                    guard !Task.isCancelled else {
                        group.cancelAll()
                        return
                    }
                    let t = targets[idx]
                    guard let samples = series, !samples.isEmpty else {
                        enqueue()
                        continue
                    }
                    if let latest = samples.last {
                        let latestText = t.unit.isEmpty
                            ? PlantReadingValue.displayValue(String(latest.value))
                            : "\(PlantReadingValue.displayValue(String(latest.value))) \(t.unit)"
                        liveReadings.append((pointID: t.pointID, name: t.name, valueText: latestText, digital: false))
                        if let v = t.range.violation(for: latest.value) {
                            nextActiveAlerts.append(SCADALimitAlarmBanner.AlertItem(
                                id: "offhome|\(t.pointID)",
                                pointID: t.pointID,
                                name: t.name,
                                valueText: latestText,
                                violation: v
                            ))
                        }
                    }
                    // 检查近 30 分钟内是否发生过短时超限（如当前液位跌到 0.95 m 后又回升），记入独立警戒线报警日志并提醒
                    var worstSample: (sample: HistorySample, violation: SCADALimitViolation, severity: Double)?
                    for s in samples {
                        guard let v = t.range.violation(for: s.value) else { continue }
                        let sev: Double = {
                            if let u = t.range.upper, s.value > u { return s.value - u }
                            if let l = t.range.lower, s.value < l { return l - s.value }
                            return 0
                        }()
                        if worstSample == nil || sev > (worstSample?.severity ?? -1) {
                            worstSample = (s, v, sev)
                        }
                    }
                    if let worst = worstSample {
                        let valText = t.unit.isEmpty
                            ? PlantReadingValue.displayValue(String(worst.sample.value))
                            : "\(PlantReadingValue.displayValue(String(worst.sample.value))) \(t.unit)"
                        let logged = self.recordAlarmLogIfNew(
                            pointID: t.pointID,
                            pointName: t.name,
                            plantID: t.plantID,
                            plantName: t.plantName,
                            valueText: valText,
                            range: t.range,
                            violation: worst.violation,
                            triggeredAt: worst.sample.time
                        )
                        if logged && newlyLoggedBanner == nil {
                            newlyLoggedBanner = "警戒线报警：\(t.name) \(valText)（\(worst.violation.detailText)）"
                        }
                    }
                    enqueue()
                }
            }

            guard !Task.isCancelled else { return }
            self.activeOffHomeAlerts = nextActiveAlerts
            let soundPlayed = !liveReadings.isEmpty && self.notifyIfNewlyExceeded(liveReadings)
            if let msg = newlyLoggedBanner {
                self.latestAlertBanner = AlertBannerEvent(message: msg)
                if !soundPlayed && self.nowProvider().timeIntervalSince(self.lastAlertSoundDate) >= 3.0 {
                    self.lastAlertSoundDate = self.nowProvider()
                    UINotificationFeedbackGenerator().notificationOccurred(.warning)
                    let soundEnabled = UserDefaults.standard.object(forKey: "alarmSoundEnabled") as? Bool ?? false
                    if soundEnabled {
                        AudioServicesPlaySystemSound(1007)
                    }
                }
            }
        }
    }

    func limit(forPointID pointID: String, name: String) -> SCADALimitRange? {
        guard !limits.isEmpty else { return nil }
        let keys = normalizedKeys(pointID: pointID, name: name)
        if let p = keys.primary, let found = limits[p] { return found }
        if keys.primary == nil, let f = keys.fallback, let found = limits[f] { return found }
        return nil
    }

    func setLimit(
        _ range: SCADALimitRange?,
        forPointID pointID: String,
        name: String,
        plantID: String = "",
        plantName: String = "",
        unit: String = ""
    ) {
        let keys = normalizedKeys(pointID: pointID, name: name)
        guard let targetKey = keys.primary ?? keys.fallback else { return }
        let cleanName = PlantReadingValue.clean(name)
        let cleanPlantID = PlantReadingValue.clean(plantID)
        let cleanPlantName = PlantReadingValue.clean(plantName)
        let cleanUnit = PlantReadingValue.clean(unit)
        if let range {
            guard Self.isValidRange(range) else { return }
            limits[targetKey] = range
            if !cleanName.isEmpty {
                pointNames[targetKey] = cleanName
            }
            if !cleanPlantID.isEmpty || !cleanPlantName.isEmpty || !cleanUnit.isEmpty {
                var meta = pointMeta[targetKey] ?? PointMetadata(plantID: "", plantName: "", unit: "")
                if !cleanPlantID.isEmpty { meta.plantID = cleanPlantID }
                if !cleanPlantName.isEmpty { meta.plantName = cleanPlantName }
                if !cleanUnit.isEmpty { meta.unit = cleanUnit }
                pointMeta[targetKey] = meta
            }
            // Clean legacy name-only key if saving under canonical ID
            if keys.primary != nil, let fallback = keys.fallback {
                limits.removeValue(forKey: fallback)
                pointNames.removeValue(forKey: fallback)
                pointMeta.removeValue(forKey: fallback)
            }
            notifiedSignatures.removeValue(forKey: targetKey)
            lastNotifiedAt.removeValue(forKey: targetKey)
            if acknowledgedAlertSignatures.removeValue(forKey: targetKey) != nil {
                saveAcknowledgedSignaturesToDisk()
            }
        } else {
            limits.removeValue(forKey: targetKey)
            pointNames.removeValue(forKey: targetKey)
            pointMeta.removeValue(forKey: targetKey)
            var ackChanged = acknowledgedAlertSignatures.removeValue(forKey: targetKey) != nil
            if let fallback = keys.fallback {
                limits.removeValue(forKey: fallback)
                pointNames.removeValue(forKey: fallback)
                pointMeta.removeValue(forKey: fallback)
                if acknowledgedAlertSignatures.removeValue(forKey: fallback) != nil {
                    ackChanged = true
                }
            }
            notifiedSignatures.removeValue(forKey: targetKey)
            lastNotifiedAt.removeValue(forKey: targetKey)
            if ackChanged {
                saveAcknowledgedSignaturesToDisk()
            }
        }
        saveToDisk()
    }

    /// 静默补齐已有警戒线测点的所属厂区与单位元数据（不改变警戒线数值与冷却态）
    func recordPointMetadata(forPointID pointID: String, name: String, plantID: String, plantName: String, unit: String) {
        let keys = normalizedKeys(pointID: pointID, name: name)
        let targetKey: String? = {
            if let p = keys.primary, limits[p] != nil { return p }
            if let f = keys.fallback, limits[f] != nil { return f }
            return nil
        }()
        guard let key = targetKey else { return }
        let cleanPlantID = PlantReadingValue.clean(plantID)
        let cleanPlantName = PlantReadingValue.clean(plantName)
        let cleanUnit = PlantReadingValue.clean(unit)
        guard !cleanPlantID.isEmpty || !cleanPlantName.isEmpty || !cleanUnit.isEmpty else { return }
        var meta = pointMeta[key] ?? PointMetadata(plantID: "", plantName: "", unit: "")
        let prev = meta
        if !cleanPlantID.isEmpty { meta.plantID = cleanPlantID }
        if !cleanPlantName.isEmpty && cleanPlantName != "正在加载…" { meta.plantName = cleanPlantName }
        if !cleanUnit.isEmpty { meta.unit = cleanUnit }
        guard meta != prev else { return }
        pointMeta[key] = meta
        saveToDisk()
    }

    func updateLimit(_ range: SCADALimitRange, forStorageKey key: String) {
        guard Self.isValidRange(range), limits[key] != nil else { return }
        limits[key] = range
        notifiedSignatures.removeValue(forKey: key)
        lastNotifiedAt.removeValue(forKey: key)
        if acknowledgedAlertSignatures.removeValue(forKey: key) != nil {
            saveAcknowledgedSignaturesToDisk()
        }
        saveToDisk()
    }

    func removeLimit(forStorageKey key: String) {
        limits.removeValue(forKey: key)
        pointNames.removeValue(forKey: key)
        pointMeta.removeValue(forKey: key)
        notifiedSignatures.removeValue(forKey: key)
        lastNotifiedAt.removeValue(forKey: key)
        if acknowledgedAlertSignatures.removeValue(forKey: key) != nil {
            saveAcknowledgedSignaturesToDisk()
        }
        saveToDisk()
    }

    func clearCurrentNamespaceLimits() {
        let prefix = "\(normalizedNamespace())|"
        let doomed = limits.keys.filter { $0.hasPrefix(prefix) }
        guard !doomed.isEmpty else { return }
        var ackChanged = false
        for key in doomed {
            limits.removeValue(forKey: key)
            pointNames.removeValue(forKey: key)
            pointMeta.removeValue(forKey: key)
            notifiedSignatures.removeValue(forKey: key)
            lastNotifiedAt.removeValue(forKey: key)
            if acknowledgedAlertSignatures.removeValue(forKey: key) != nil {
                ackChanged = true
            }
        }
        if ackChanged {
            saveAcknowledgedSignaturesToDisk()
        }
        saveToDisk()
    }

    func isAlertAcknowledged(_ item: SCADALimitAlarmBanner.AlertItem) -> Bool {
        let keys = normalizedKeys(pointID: item.pointID, name: item.name)
        guard let key = keys.primary ?? keys.fallback else { return false }
        return acknowledgedAlertSignatures[key] == item.violation.signature
    }

    func acknowledgeAlerts(_ items: [SCADALimitAlarmBanner.AlertItem]) {
        var changed = false
        for item in items {
            let keys = normalizedKeys(pointID: item.pointID, name: item.name)
            guard let key = keys.primary ?? keys.fallback else { continue }
            if acknowledgedAlertSignatures[key] != item.violation.signature {
                acknowledgedAlertSignatures[key] = item.violation.signature
                changed = true
            }
        }
        if changed {
            saveAcknowledgedSignaturesToDisk()
        }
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
        guard let range = limit(forPointID: pointID, name: name) else { return nil }
        if range.isDigitalAlarmWatch {
            let numeric: Double? = {
                if let parsed = Self.parseNumericValue(valueText) { return parsed }
                let st = PlantReadingValue.digitalStatus(name: name, value: valueText)
                if st.label == "故障报警" || st.label == "预警" || st.label == "运行" { return 1.0 }
                if st.label == "停止" || st.label == "正常" { return 0.0 }
                return nil
            }()
            guard let numeric else { return nil }
            return range.violation(for: numeric)
        }
        guard !digital, let numeric = Self.parseNumericValue(valueText) else {
            return nil
        }
        return range.violation(for: numeric)
    }

    /// 检测新触发的超限测点并给出单次震动、警示音与独立警戒线报警记录（同测点 5 分钟冷却，不写入数据异常报告）。
    @discardableResult
    func notifyIfNewlyExceeded(_ readings: [(pointID: String, name: String, valueText: String, digital: Bool)], playFeedback: Bool = true) -> Bool {
        guard !limits.isEmpty else { return false }
        let now = nowProvider()
        var pendingCommits: [(key: String, signature: String, item: (pointID: String, name: String, valueText: String, digital: Bool), range: SCADALimitRange, violation: SCADALimitViolation)] = []
        var ackCleared = false
        for item in readings {
            let keys = normalizedKeys(pointID: item.pointID, name: item.name)
            guard let key = keys.primary ?? keys.fallback else { continue }
            if let range = limit(forPointID: item.pointID, name: item.name),
               let violation = evaluate(valueText: item.valueText, digital: item.digital, pointID: item.pointID, name: item.name) {
                if notifiedSignatures[key] != violation.signature {
                    let lastTime = lastNotifiedAt[key] ?? .distantPast
                    if now.timeIntervalSince(lastTime) >= cooldownInterval {
                        pendingCommits.append((key, violation.signature, item, range, violation))
                    } else {
                        notifiedSignatures[key] = violation.signature
                    }
                }
            } else {
                notifiedSignatures.removeValue(forKey: key)
                if acknowledgedAlertSignatures.removeValue(forKey: key) != nil {
                    ackCleared = true
                }
            }
        }
        if ackCleared {
            saveAcknowledgedSignaturesToDisk()
        }
        guard !pendingCommits.isEmpty else { return false }
        guard now.timeIntervalSince(lastAlertSoundDate) >= 3.0 else { return false }
        for entry in pendingCommits {
            notifiedSignatures[entry.key] = entry.signature
            lastNotifiedAt[entry.key] = now
            let meta = pointMeta[entry.key]
            _ = recordAlarmLogIfNew(
                pointID: entry.item.pointID,
                pointName: entry.item.name,
                plantID: meta?.plantID ?? "",
                plantName: meta?.plantName ?? "",
                valueText: entry.item.valueText,
                range: entry.range,
                violation: entry.violation,
                triggeredAt: now
            )
        }
        if let first = pendingCommits.first {
            let extra = pendingCommits.count > 1 ? " 等 \(pendingCommits.count) 项" : ""
            if first.range.isDigitalAlarmWatch {
                latestAlertBanner = AlertBannerEvent(
                    message: "设备故障报警：\(first.item.name)（\(first.violation.detailText)）\(extra)"
                )
            } else {
                let valDisp = PlantReadingValue.displayValue(first.item.valueText)
                latestAlertBanner = AlertBannerEvent(
                    message: "警戒线报警：\(first.item.name) \(valDisp)（\(first.violation.detailText)）\(extra)"
                )
            }
        }
        lastAlertSoundDate = now
        if playFeedback {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            let soundEnabled = UserDefaults.standard.object(forKey: "alarmSoundEnabled") as? Bool ?? false
            if soundEnabled {
                AudioServicesPlaySystemSound(1007)
            }
        }
        return true
    }

    private func loadFromDisk() {
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([String: SCADALimitRange].self, from: data) {
            limits = decoded.filter { Self.isValidRange($0.value) }
        } else {
            limits = [:]
        }
        if let nameData = defaults.data(forKey: namesStorageKey),
           let decodedNames = try? JSONDecoder().decode([String: String].self, from: nameData) {
            pointNames = decodedNames.filter { limits[$0.key] != nil }
        } else {
            pointNames = [:]
        }
        if let metaData = defaults.data(forKey: metaStorageKey),
           let decodedMeta = try? JSONDecoder().decode([String: PointMetadata].self, from: metaData) {
            pointMeta = decodedMeta.filter { limits[$0.key] != nil }
        } else {
            pointMeta = [:]
        }
        if let logData = defaults.data(forKey: alarmLogsStorageKey),
           let decodedLogs = try? JSONDecoder().decode([AlarmLogEntry].self, from: logData) {
            alarmLogs = decodedLogs.sorted { $0.triggeredAt > $1.triggeredAt }
        } else {
            alarmLogs = []
        }
        if let ackData = defaults.data(forKey: ackSignaturesStorageKey),
           let decodedAck = try? JSONDecoder().decode([String: String].self, from: ackData) {
            acknowledgedAlertSignatures = decodedAck.filter { limits[$0.key] != nil }
        } else {
            acknowledgedAlertSignatures = [:]
        }
        // 一次性安全迁移旧版按账号隔离的键（server|userid|id:xxx -> server|id:xxx），切换账号后无需重新设置警戒线
        let migrationFlagKey = storageKey + ".migratedServerWide.v1"
        if !defaults.bool(forKey: migrationFlagKey) {
            let currentNS = normalizedNamespace()
            let activeUserPrefix = Net.shared.userid.isEmpty ? "" : "\(currentNS)|\(Net.shared.userid)|"
            // 优先当前活跃账号，再按字典序确定性迁移，避免随机覆盖
            let sortedKeys = limits.keys.sorted { a, b in
                let aPref = !activeUserPrefix.isEmpty && a.hasPrefix(activeUserPrefix)
                let bPref = !activeUserPrefix.isEmpty && b.hasPrefix(activeUserPrefix)
                if aPref != bPref { return aPref }
                return a < b
            }
            var migrated = false
            for key in sortedKeys {
                guard let range = limits[key] else { continue }
                // 已是当前命名空间的规范键则跳过
                if !currentNS.isEmpty && (key.hasPrefix("\(currentNS)|id:") || key.hasPrefix("\(currentNS)|name:")) {
                    continue
                }
                let searchStart: String.Index
                let canonicalHead: String
                if !currentNS.isEmpty && key.hasPrefix("\(currentNS)|") {
                    searchStart = key.index(key.startIndex, offsetBy: currentNS.count)
                    canonicalHead = currentNS
                } else {
                    searchStart = key.startIndex
                    canonicalHead = ""
                }
                let idRange = key.range(of: "|id:", range: searchStart..<key.endIndex)
                let nameRange = key.range(of: "|name:", range: searchStart..<key.endIndex)
                let chosenMarker: Range<String.Index>? = {
                    switch (idRange, nameRange) {
                    case let (a?, b?): return a.lowerBound <= b.lowerBound ? a : b
                    case let (a?, nil): return a
                    case let (nil, b?): return b
                    case (nil, nil): return nil
                    }
                }()
                guard let markerRange = chosenMarker else { continue }
                let resolvedHead: String
                if !canonicalHead.isEmpty {
                    guard markerRange.lowerBound > searchStart else { continue }
                    resolvedHead = canonicalHead
                } else {
                    let head = String(key[..<markerRange.lowerBound])
                    guard let sepIdx = head.lastIndex(of: "|") else { continue }
                    resolvedHead = String(head[..<sepIdx])
                }
                let canonicalKey = resolvedHead + String(key[markerRange.lowerBound...])
                guard canonicalKey != key else { continue }
                if limits[canonicalKey] == nil {
                    limits[canonicalKey] = range
                    if let nm = pointNames[key] {
                        pointNames[canonicalKey] = nm
                    }
                    if let mt = pointMeta[key] {
                        pointMeta[canonicalKey] = mt
                    }
                }
                limits.removeValue(forKey: key)
                pointNames.removeValue(forKey: key)
                pointMeta.removeValue(forKey: key)
                migrated = true
            }
            defaults.set(true, forKey: migrationFlagKey)
            if migrated {
                saveToDisk()
            }
        }
    }

    private func saveAlarmLogsToDisk() {
        if alarmLogs.isEmpty {
            defaults.removeObject(forKey: alarmLogsStorageKey)
        } else if let data = try? JSONEncoder().encode(alarmLogs) {
            defaults.set(data, forKey: alarmLogsStorageKey)
        }
    }

    private func saveAcknowledgedSignaturesToDisk() {
        if acknowledgedAlertSignatures.isEmpty {
            defaults.removeObject(forKey: ackSignaturesStorageKey)
        } else if let data = try? JSONEncoder().encode(acknowledgedAlertSignatures) {
            defaults.set(data, forKey: ackSignaturesStorageKey)
        }
    }

    private func saveToDisk() {
        if limits.isEmpty {
            defaults.removeObject(forKey: storageKey)
            defaults.removeObject(forKey: namesStorageKey)
            defaults.removeObject(forKey: metaStorageKey)
        } else {
            if let data = try? JSONEncoder().encode(limits) {
                defaults.set(data, forKey: storageKey)
            }
            if let nameData = try? JSONEncoder().encode(pointNames) {
                defaults.set(nameData, forKey: namesStorageKey)
            }
            if let metaData = try? JSONEncoder().encode(pointMeta) {
                defaults.set(metaData, forKey: metaStorageKey)
            }
        }
    }
}

/// 历史曲线达标率与趋势分析模型（支持单测）
struct SCADAComplianceMetrics: Equatable {
    let sampleCount: Int
    let exceededCount: Int
    let episodeCount: Int
    let complianceRate: Double
    let exceededDuration: TimeInterval
    let trendDelta: Double?
    let trendPercent: Double?

    static func compute(samples: [(time: Date, value: Double)], limit: SCADALimitRange?) -> SCADAComplianceMetrics {
        guard !samples.isEmpty else {
            return SCADAComplianceMetrics(
                sampleCount: 0, exceededCount: 0, episodeCount: 0,
                complianceRate: 100, exceededDuration: 0,
                trendDelta: nil, trendPercent: nil
            )
        }
        let delta: Double?
        let percent: Double?
        if samples.count >= 2, let first = samples.first?.value, let last = samples.last?.value {
            let diff = last - first
            delta = diff.isFinite ? diff : nil
            if abs(first) > 1e-9, diff.isFinite {
                let pct = (diff / abs(first)) * 100
                percent = pct.isFinite ? pct : nil
            } else {
                percent = nil
            }
        } else {
            delta = nil
            percent = nil
        }

        guard let limit else {
            return SCADAComplianceMetrics(
                sampleCount: samples.count, exceededCount: 0, episodeCount: 0,
                complianceRate: 100, exceededDuration: 0,
                trendDelta: delta, trendPercent: percent
            )
        }

        var exceededCount = 0
        var episodeCount = 0
        var exceededDuration: TimeInterval = 0
        var prevExceeded = false

        for idx in samples.indices {
            let isBad = limit.isExceeded(by: samples[idx].value)
            if isBad {
                exceededCount += 1
                if !prevExceeded {
                    episodeCount += 1
                }
            }
            if idx > 0 {
                let dt = max(0, samples[idx].time.timeIntervalSince(samples[idx - 1].time))
                if isBad && prevExceeded {
                    exceededDuration += dt
                } else if isBad != prevExceeded {
                    exceededDuration += dt * 0.5
                }
            }
            prevExceeded = isBad
        }

        let compliant = max(0, samples.count - exceededCount)
        let rate = (Double(compliant) / Double(samples.count)) * 100.0
        return SCADAComplianceMetrics(
            sampleCount: samples.count,
            exceededCount: exceededCount,
            episodeCount: episodeCount,
            complianceRate: rate,
            exceededDuration: exceededDuration,
            trendDelta: delta,
            trendPercent: percent
        )
    }

    var formattedRate: String {
        if exceededCount == 0 { return "100%" }
        let clamped = max(0.0, min(99.9, complianceRate.isFinite ? complianceRate : 0.0))
        return String(format: "%.1f%%", locale: Locale(identifier: "en_US_POSIX"), clamped)
    }

    var formattedDuration: String {
        let rawMins = (exceededDuration.isFinite && exceededDuration > 0) ? (exceededDuration / 60.0).rounded() : 0.0
        let totalMinutes = Int(max(0.0, min(Double(Int.max / 2), rawMins)))
        if totalMinutes <= 0 {
            return exceededCount > 0 ? "<1分" : "0分"
        }
        let hours = totalMinutes / 60
        let mins = totalMinutes % 60
        if hours >= 24 {
            let days = hours / 24
            let remH = hours % 24
            return remH > 0 ? "\(days)天\(remH)时" : "\(days)天"
        }
        if hours > 0 {
            return mins > 0 ? "\(hours)时\(mins)分" : "\(hours)小时"
        }
        return "\(mins)分钟"
    }

    var formattedTrend: String {
        guard let delta = trendDelta else { return "—" }
        if abs(delta) < 1e-6 { return "持平" }
        let arrow = delta > 0 ? "↑" : "↓"
        let absText = PlantReadingValue.displayValue(String(abs(delta)))
        if let pct = trendPercent, abs(pct) <= 999 {
            return String(format: "%@%@ (%.0f%%)", locale: Locale(identifier: "en_US_POSIX"), arrow, absText, abs(pct))
        }
        return "\(arrow)\(absText)"
    }
}

/// 全部警戒线集中管理面板（支持单点编辑、单条删除、一键清空）
struct SCADALimitManagerSheet: View {
    @ObservedObject private var limitStore = SCADALimitStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var editingEntry: SCADALimitStore.ManagedLimitEntry?
    @State private var editLower = ""
    @State private var editUpper = ""
    @State private var showClearConfirm = false

    private var entries: [SCADALimitStore.ManagedLimitEntry] {
        limitStore.currentNamespaceEntries
    }

    private static let alarmLogTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(
                title: "全部警戒线管理",
                trailing: entries.isEmpty ? nil : AnyView(
                    Button {
                        showClearConfirm = true
                    } label: {
                        HeaderGlassPill {
                            Text("全部清除")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                        }
                    }
                    .buttonStyle(.plain)
                ),
                back: { dismiss() }
            )
            Group {
                if entries.isEmpty && limitStore.alarmLogs.isEmpty {
                    EmptyHint(
                        text: "当前账号尚未设置任何测点警戒线，可在历史曲线页点击「警戒线」添加",
                        systemImage: "bell.slash"
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        if !limitStore.alarmLogs.isEmpty {
                            Section {
                                ForEach(limitStore.alarmLogs.prefix(30)) { log in
                                    HStack(alignment: .top, spacing: 10) {
                                        PlantReadingIcon(name: log.pointName, size: 28)
                                            .equatable()
                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(spacing: 6) {
                                                Text(log.pointName)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundColor(C.text)
                                                    .lineLimit(1)
                                                if !log.plantName.isEmpty {
                                                    Text(log.plantName)
                                                        .font(.caption2)
                                                        .foregroundColor(C.sub)
                                                        .lineLimit(1)
                                                }
                                                Spacer(minLength: 4)
                                                Text(Self.alarmLogTimeFormatter.string(from: log.triggeredAt))
                                                    .font(.caption2.monospacedDigit())
                                                    .foregroundColor(C.sub)
                                            }
                                            HStack(spacing: 6) {
                                                Text(log.valueText)
                                                    .font(.caption.weight(.semibold).monospacedDigit())
                                                    .foregroundColor(C.dangerRed)
                                                Text(log.detailText)
                                                    .font(.caption)
                                                    .foregroundColor(C.dangerRed)
                                                    .lineLimit(1)
                                                Text("· 警戒 \(log.limitText)")
                                                    .font(.caption2)
                                                    .foregroundColor(C.sub)
                                                    .lineLimit(1)
                                            }
                                        }
                                    }
                                    .padding(.vertical, 2)
                                }
                            } header: {
                                HStack {
                                    Text("近期警戒线报警记录（\(limitStore.alarmLogs.count) 条 · 独立记录不进异常报告）")
                                    Spacer()
                                    Button("清空") {
                                        Haptics.selection()
                                        limitStore.clearAlarmLogs()
                                    }
                                    .font(.caption.weight(.medium))
                                    .foregroundColor(C.barAccent)
                                }
                            }
                            .listRowBackground(C.surface)
                        }
                        if !entries.isEmpty {
                        Section(header: Text("已保存 \(entries.count) 条测点警戒线（重启应用自动保留）")) {
                            ForEach(entries) { entry in
                                Button {
                                    Haptics.selection()
                                    editLower = entry.range.lower.map { SCADALimitRange.fmt($0) } ?? ""
                                    editUpper = entry.range.upper.map { SCADALimitRange.fmt($0) } ?? ""
                                    editingEntry = entry
                                } label: {
                                    HStack(spacing: 10) {
                                        PlantReadingIcon(name: entry.displayName, size: 30)
                                            .equatable()
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(entry.displayName)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundColor(C.text)
                                                .lineLimit(2)
                                            Text(entry.range.badgeText)
                                                .font(.caption.weight(.semibold))
                                                .foregroundColor(C.dangerRed)
                                        }
                                        Spacer(minLength: 8)
                                        Image(systemName: "pencil")
                                            .font(.caption.weight(.semibold))
                                            .foregroundColor(C.barAccent)
                                            .frame(width: 32, height: 32)
                                    }
                                    .padding(.vertical, 2)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        Haptics.selection()
                                        limitStore.removeLimit(forStorageKey: entry.key)
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                            }
                        }
                        .listRowBackground(C.surface)
                        }
                    }
                    .listStyle(.insetGrouped)
                    .hideScrollBackground()
                    .background(C.bg)
                    .compactFormTopPadding(8)
                }
            }
            .background(C.bg)
            .confirmationDialog("确定清除当前账号全部 \(entries.count) 条警戒线吗？", isPresented: $showClearConfirm, titleVisibility: .visible) {
                Button("清除全部警戒线", role: .destructive) {
                    Haptics.selection()
                    limitStore.clearCurrentNamespaceLimits()
                }
                Button("取消", role: .cancel) {}
            }
            .push(item: $editingEntry) { entry in
                editSheet(for: entry)
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
    }

    private func editSheet(for entry: SCADALimitStore.ManagedLimitEntry) -> some View {
        let lowerParsed = PointHistoryScreen.parseCustomBound(editLower)
        let upperParsed = PointHistoryScreen.parseCustomBound(editUpper)
        let validationError: String? = {
            if !upperParsed.valid { return "上限值格式不正确，请输入有效数字" }
            if !lowerParsed.valid { return "下限值格式不正确，请输入有效数字" }
            if let l = lowerParsed.value, let u = upperParsed.value, l >= u {
                return "下限值必须小于上限值"
            }
            return nil
        }()
        let canSave = validationError == nil && (lowerParsed.value != nil || upperParsed.value != nil)

        return VStack(spacing: 0) {
            BlueHeader(
                title: "编辑警戒线",
                trailing: AnyView(
                    Button {
                        guard canSave else { return }
                        limitStore.updateLimit(
                            SCADALimitRange(lower: lowerParsed.value, upper: upperParsed.value, label: "自定义"),
                            forStorageKey: entry.key
                        )
                        Haptics.selection()
                        editingEntry = nil
                    } label: {
                        HeaderGlassPill {
                            Text("保存")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSave)
                ),
                back: { editingEntry = nil }
            )
            Form {
                Section(header: Text("修改「\(entry.displayName)」警戒阈值")) {
                    HStack {
                        Text("上限值")
                        Spacer()
                        TextField("留空不限", text: $editUpper)
                            .keyboardType(.numbersAndPunctuation)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack {
                        Text("下限值")
                        Spacer()
                        TextField("留空不限", text: $editLower)
                            .keyboardType(.numbersAndPunctuation)
                            .multilineTextAlignment(.trailing)
                    }
                    if let validationError {
                        Text(validationError).font(.caption).foregroundColor(C.dangerRed)
                    }
                }
                .listRowBackground(C.surface)

                Section {
                    Button("删除此警戒线", role: .destructive) {
                        Haptics.selection()
                        limitStore.removeLimit(forStorageKey: entry.key)
                        editingEntry = nil
                    }
                }
                .listRowBackground(C.surface)
            }
            .hideScrollBackground()
            .background(C.bg)
            .compactFormTopPadding(8)
            .dismissKeyboardOnDrag()
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
    }
}

/// 可复用的实时警戒线超限报警横幅（用于主页指标卡片与生产监视页顶部）
struct SCADALimitAlarmBanner: View {
    @Environment(\.colorScheme) private var colorScheme
    struct AlertItem: Identifiable, Equatable {
        let id: String
        let pointID: String
        let name: String
        let valueText: String
        let violation: SCADALimitViolation
    }

    let alerts: [AlertItem]
    let onTap: (AlertItem) -> Void
    var onAcknowledge: (() -> Void)? = nil

    var body: some View {
        if !alerts.isEmpty {
            let chipFill = colorScheme == .dark ? C.cardBg : C.surface
            let faultAlertCount = alerts.filter { $0.violation.range.isDigitalAlarmWatch }.count
            let bannerTitle: String = {
                if faultAlertCount == alerts.count {
                    return "设备故障报警（\(alerts.count)项）"
                } else if faultAlertCount > 0 {
                    return "设备故障与超限报警（\(alerts.count)项）"
                }
                return "警戒线超限报警（\(alerts.count)项）"
            }()
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Image(systemName: "bell.badge.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(C.dangerRed)
                    Text(bannerTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(C.dangerRed)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Spacer(minLength: 4)
                    Button {
                        Haptics.selection()
                        withAnimation(.easeOut(duration: 0.2)) {
                            SCADALimitStore.shared.acknowledgeAlerts(alerts)
                            DataAnomalyStore.shared.acknowledgeOngoingExceedances(
                                pointIDs: Set(alerts.map(\.pointID).filter { !$0.isEmpty }),
                                pointNames: Set(alerts.map { DataAnomalyDetector.normalizedPointName($0.name) }.filter { !$0.isEmpty })
                            )
                        }
                        onAcknowledge?()
                    } label: {
                        Text("已知悉")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(C.dangerRed)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(C.dangerRed.opacity(colorScheme == .dark ? 0.22 : 0.14), in: Capsule())
                            .overlay(Capsule().strokeBorder(C.dangerRed.opacity(0.35), lineWidth: 0.8))
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("已知悉，收起本次警戒线超限提醒")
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
                                    if !item.violation.range.isDigitalAlarmWatch {
                                        Text(PlantReadingValue.displayValue(item.valueText))
                                            .font(.caption.weight(.bold).monospacedDigit())
                                            .foregroundColor(C.dangerRed)
                                            .lineLimit(1)
                                    }
                                    Text(item.violation.range.isDigitalAlarmWatch ? item.violation.shortTag : item.violation.detailText)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundColor(.white)
                                        .lineLimit(1)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(C.dangerRedSolid, in: Capsule())
                                }
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .frame(minHeight: 36)
                                .background(chipFill, in: Capsule())
                                .overlay(Capsule().strokeBorder(C.dangerRed.opacity(0.32), lineWidth: 0.9))
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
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
            .background(C.dangerRed.opacity(colorScheme == .dark ? 0.14 : 0.09), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(C.dangerRed.opacity(0.26), lineWidth: 0.9)
            )
        }
    }
}

enum SCADALimitPresets {
    nonisolated static func containsASCIIWord(_ token: String, in lowerText: String) -> Bool {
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
        // 进水数据没有排放超标标准（进水仅关注同值无变化），绝不套用出水一级A预设
        if DataAnomalyDetector.isInflowPoint(pointName) {
            return []
        }
        let lower = pointName.lowercased()
        if lower.contains("cod") || pointName.contains("化学需氧量") {
            return [
                SCADALimitRange(lower: nil, upper: 40, label: "一级A")
            ]
        }
        if pointName.contains("氨氮") || lower.contains("nh3") || lower.contains("nh4") {
            return [
                SCADALimitRange(lower: nil, upper: 5, label: "一级A")
            ]
        }
        if pointName.contains("总磷") || containsASCIIWord("tp", in: lower) {
            return [
                SCADALimitRange(lower: nil, upper: 0.5, label: "一级A")
            ]
        }
        if pointName.contains("总氮") || containsASCIIWord("tn", in: lower) {
            return [
                SCADALimitRange(lower: nil, upper: 15, label: "一级A")
            ]
        }
        if isPHName(pointName) {
            return [
                SCADALimitRange(lower: 6.0, upper: 9.0, label: "国标 pH")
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
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let pointId: String
    let pointName: String
    let unit: String
    let explicitPlantId: String?
    let explicitPlantName: String?
    let isControlOrDigital: Bool

    private var suppressesFlatlineAndLimits: Bool {
        if isControlOrDigital { return true }
        let upper = pointId.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return upper.hasSuffix("_XS") || upper.hasSuffix("_RUN") || upper.hasSuffix("_AM")
    }

    @State private var interval: DateInterval
    @State private var query: DateInterval
    @State private var selectedMonthShortcut = false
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
    @State private var incompleteCompareIDs: Set<String> = []
    @State private var compareRequestID = UUID()
    @State private var loadedCompareWindow: DateInterval?
    @State private var independentAxes = true

    // GB 18918 / Custom threshold state (persisted via SCADALimitStore)
    @ObservedObject private var limitStore = SCADALimitStore.shared
    @State private var activeLimit: SCADALimitRange? = nil
    @State private var customLowerText = ""
    @State private var customUpperText = ""
    @State private var activeSheet: ActiveSheet?
    @State private var datePickerBoundary: DateBoundary?
    @State private var detectedCurveAnomalies: [DataAnomalyRecord] = []

    private enum DateBoundary: String, Identifiable, Hashable {
        case start = "开始时间"
        case end = "结束时间"
        var id: Self { self }
    }

    private enum ActiveSheet: Identifiable {
        case compare
        case customLimit
        case limitManager
        case recordAnomaly

        var id: String {
            switch self {
            case .compare: return "compare"
            case .customLimit: return "customLimit"
            case .limitManager: return "limitManager"
            case .recordAnomaly: return "recordAnomaly"
            }
        }
    }

    nonisolated private static let zone = TimeZone(identifier: "Asia/Shanghai") ?? .current
    nonisolated private static let lockedTimestamp = LockedDateFormatter { f in
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    }
    nonisolated private static let lockedMinuteTimestamp = LockedDateFormatter { f in
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        f.dateFormat = "yyyy-MM-dd HH:mm"
    }
    nonisolated private static let lockedDayTimestamp = LockedDateFormatter { f in
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        f.dateFormat = "yyyy-MM-dd"
    }
    nonisolated private static let lockedUTCFractionalTimestamp = LockedDateFormatter { f in
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZ"
    }
    nonisolated private static let lockedUTCTimestamp = LockedDateFormatter { f in
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
    }
    nonisolated private static let minValidEpoch: TimeInterval = 946_684_800 // 2000-01-01 UTC

    private static func chartColor(light: UInt32, dark: UInt32) -> Color {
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

    private static let seriesPalette: [Color] = [
        chartColor(light: 0x2563EB, dark: 0x5B9BFF), // 主曲线：通透品牌蓝（与顶部栏/指标高亮和谐统一）
        chartColor(light: 0x0F766E, dark: 0x2DD4BF), // 叠加曲线 1：浅色模式深青绿（WCAG AA ≥5.4:1），深色模式明快青绿
        chartColor(light: 0xD97706, dark: 0xFBBF24)  // 叠加曲线 2：浅色模式沉稳琥珀，深色模式亮琥珀橙
    ]

    init(
        pointId: String,
        pointName: String,
        unit: String = "",
        initialInterval: DateInterval? = nil,
        plantId: String? = nil,
        plantName: String? = nil,
        isControlOrDigital: Bool = false
    ) {
        self.pointId = pointId
        self.pointName = pointName
        self.unit = PlantReadingValue.normalizeUnit(PlantReadingValue.clean(unit))
        self.explicitPlantId = plantId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.explicitPlantName = plantName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.isControlOrDigital = isControlOrDigital
        let now = Date()
        let window = initialInterval ?? DateInterval(start: now.addingTimeInterval(-86_400), end: now)
        _interval = State(initialValue: window)
        _query = State(initialValue: window)
        let upperID = pointId.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let suppress = isControlOrDigital || upperID.hasSuffix("_XS") || upperID.hasSuffix("_RUN") || upperID.hasSuffix("_AM")
        _activeLimit = State(initialValue: suppress ? nil : SCADALimitStore.shared.limit(forPointID: pointId, name: pointName))
    }

    private var isNearRealTime: Bool {
        guard let latest = samples.last else { return false }
        return abs(latest.time.timeIntervalSinceNow) <= 3600 && abs(query.end.timeIntervalSinceNow) <= 3600
    }

    private func applyLimit(_ next: SCADALimitRange?) {
        activeLimit = next
        let plant = resolvedCurvePlant
        limitStore.setLimit(
            next,
            forPointID: pointId,
            name: pointName,
            plantID: plant.id,
            plantName: plant.name,
            unit: unit
        )
        if let latest = samples.last, next != nil, isNearRealTime {
            limitStore.notifyIfNewlyExceeded([(pointID: pointId, name: pointName, valueText: String(latest.value), digital: false)])
        }
    }

    private var latestViolation: SCADALimitViolation? {
        guard !suppressesFlatlineAndLimits, let latest = samples.last, let limit = activeLimit else { return nil }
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

    private var complianceMetrics: SCADAComplianceMetrics {
        SCADAComplianceMetrics.compute(
            samples: samples.map { ($0.time, $0.value) },
            limit: suppressesFlatlineAndLimits ? nil : activeLimit
        )
    }

    private var isNextDayDisabled: Bool {
        interval.end >= Date().addingTimeInterval(-60)
    }

    private static var chartCurveSymbol: String {
        if #available(iOS 16.0, *) { return "chart.xyaxis.line" }
        return "chart.line.uptrend.xyaxis"
    }

    private func openCustomLimitEditor() {
        customLowerText = activeLimit?.lower.map { PlantReadingValue.displayValue(String($0)) } ?? ""
        customUpperText = activeLimit?.upper.map { PlantReadingValue.displayValue(String($0)) } ?? ""
        activeSheet = .customLimit
    }

    private var isBinaryDigitalHistory: Bool {
        guard compareTargets.isEmpty,
              !pointName.contains("累计"),
              unit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !samples.isEmpty else {
            return false
        }
        return samples.allSatisfy { abs($0.value) <= 1e-6 || abs($0.value - 1.0) <= 1e-6 }
    }

    private var showsFaultAlarmSwitch: Bool {
        isControlOrDigital || isBinaryDigitalHistory || PlantReadingIcon.isFaultChannel(pointName)
    }

    private var isFaultAlarmWatchEnabled: Bool {
        activeLimit?.isDigitalAlarmWatch == true
    }

    private func toggleFaultAlarmWatch() {
        Haptics.selection()
        if isFaultAlarmWatchEnabled {
            limitStore.setLimit(nil, forPointID: pointId, name: pointName)
            activeLimit = nil
            app.show("已关闭「\(pointName)」故障报警")
        } else {
            let isFaultCh = PlantReadingIcon.isFaultChannel(pointName)
            let watchRange = isFaultCh ? SCADALimitRange.digitalFaultWatch : SCADALimitRange.digitalStopFaultWatch
            let plant = resolvedCurvePlant
            limitStore.setLimit(
                watchRange,
                forPointID: pointId,
                name: pointName,
                plantID: plant.id,
                plantName: plant.name,
                unit: unit
            )
            activeLimit = watchRange
            app.show(isFaultCh ? "已开启首页故障报警，触发故障时将立即报警" : "已开启首页故障报警，设备停机/跳故障时将在首页报警", style: .success)
        }
    }

    private var faultAlarmToggleButton: some View {
        let on = isFaultAlarmWatchEnabled
        return Button {
            toggleFaultAlarmWatch()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: on ? "bell.badge.fill" : "bell")
                    .font(.system(size: 11, weight: .semibold))
                Text(on ? "故障报警 开" : "故障报警")
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundColor(on ? .white : C.dangerRed)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                on ? C.dangerRed : C.dangerRed.opacity(0.11),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(C.dangerRed.opacity(on ? 0 : 0.28), lineWidth: 0.7)
            )
            .frame(minHeight: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
        .accessibilityLabel(on ? "关闭设备故障报警" : "开启设备故障报警")
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(
                title: isBinaryDigitalHistory ? "启停记录" : "历史曲线",
                back: { dismiss() }
            )

            GeometryReader { geo in
                let minFixedHeight: CGFloat = (filtersExpanded ? 690 : 620)
                    + (compareTargets.isEmpty ? 0 : 38)
                    + (latestViolation != nil ? 48 : 0)
                let needsCompactChart = geo.size.height < minFixedHeight || verticalSizeClass == .compact || dynamicTypeSize >= .xxLarge
                let chartMinH: CGFloat = verticalSizeClass == .compact ? 210 : (geo.size.height < 640 ? 250 : 280)
                // Always keep one persistent ScrollView so expanding filters or adding compare targets
                // never recreates HistoryChart and resets zoom/pan/scrub state.
                ScrollView {
                    historyContent(chartMinHeight: needsCompactChart ? chartMinH : nil)
                        .padding(.top, 8)
                        .frame(minHeight: needsCompactChart ? nil : max(1, geo.size.height))
                }
                .softScrollEdges(.bottom)
                .onAppear {
                    if geo.size.height < 640 && filtersExpanded {
                        filtersExpanded = false
                    }
                }
            }
        }
        .environment(\.timeZone, Self.zone)
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .navigationPopGuard(disableContentPop: true)
        .task(id: [reloadCount, app.foregroundRefresh]) {
            let foregroundOnly = app.foregroundRefresh != lastForegroundRefresh && !samples.isEmpty
            lastForegroundRefresh = app.foregroundRefresh
            // Historical closed ranges (ended >5m ago) never change on foreground resume
            if foregroundOnly && query.end < Date().addingTimeInterval(-300) {
                return
            }
            let manualRefresh = reloadCount > 0 || foregroundOnly
            await loadAll(window: query, quiet: foregroundOnly, forceRefresh: manualRefresh)
        }
        .onAppear {
            if verticalSizeClass == .compact {
                filtersExpanded = false
            }
            let stored = limitStore.limit(forPointID: pointId, name: pointName)
            if activeLimit != stored {
                activeLimit = stored
            }
        }
        .onChange(of: verticalSizeClass) { nextClass in
            if nextClass == .compact {
                filtersExpanded = false
            }
        }
        .onChange(of: limitStore.limits) { _ in
            let stored = limitStore.limit(forPointID: pointId, name: pointName)
            if activeLimit != stored {
                activeLimit = stored
            }
        }
        .task(id: "\(samples.count)|\(samples.first?.time.timeIntervalSince1970 ?? 0)|\(samples.last?.time.timeIntervalSince1970 ?? 0)|\(activeLimit?.badgeText ?? "")") {
            await recomputeCurveAnomaliesAsync()
        }
        .businessDatePickerSheet(item: $datePickerBoundary) { boundary in
            BusinessDatePickerSheet(title: "选择" + boundary.rawValue,
                                    date: boundary == .start ? interval.start : interval.end, includesTime: true) {
                updateDate($0, start: boundary == .start)
            }
        }
        .push(item: $activeSheet) { sheet in
            switch sheet {
            case .compare:
                let resolvedID = resolvedCurvePlant.id
                ComparePointPickerSheet(
                    unit: resolvedID.isEmpty ? app.unit : resolvedID,
                    primaryPointID: PlantReadingValue.clean(pointId),
                    selected: $compareTargets,
                    onApply: {
                        autoTuneAxisMode()
                        Task { await loadCompareSeries(window: query) }
                    }
                )
            case .customLimit:
                customLimitEditorSheet
            case .limitManager:
                SCADALimitManagerSheet()
            case .recordAnomaly:
                recordAnomalySheet
            }
        }
    }

    @ViewBuilder
    private func historyContent(chartMinHeight: CGFloat?) -> some View {
        VStack(spacing: 8) {
            VStack(spacing: 7) {
                HStack(spacing: 8) {
                    AdaptiveIconBadge(
                        content: .symbol("waveform.path.ecg"),
                        accent: C.barAccent,
                        size: 28,
                        cornerRatio: 0.28
                    )
                    VStack(alignment: .leading, spacing: 1) {
                        Text(pointName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .layoutPriority(2)
                        if !filtersExpanded {
                            Text("\(HistoryChartMath.axisDateTime.string(from: query.start)) 至 \(HistoryChartMath.axisDateTime.string(from: query.end))")
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(C.sub)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        } else if !unit.isEmpty && !pointName.localizedCaseInsensitiveContains(unit) {
                            Text("单位：\(unit)")
                                .font(.caption2)
                                .foregroundColor(C.sub)
                        }
                    }
                    .layoutPriority(2)
                    Spacer(minLength: 4)
                    if showsFaultAlarmSwitch && dynamicTypeSize < .xxLarge {
                        faultAlarmToggleButton
                    } else if !suppressesFlatlineAndLimits && dynamicTypeSize < .xxLarge {
                        limitMenuButton
                    }
                    Button {
                        Haptics.selection()
                        if reduceMotion {
                            filtersExpanded.toggle()
                        } else {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                filtersExpanded.toggle()
                            }
                        }
                    } label: {
                        Image(systemName: filtersExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(C.sub)
                            .frame(width: 28, height: 28)
                            .background(C.cardBg, in: Circle())
                            .frame(minWidth: 36, minHeight: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, -4)
                    .accessibilityLabel(filtersExpanded ? "收起时间筛选" : "展开时间筛选")
                }

                if showsFaultAlarmSwitch && dynamicTypeSize >= .xxLarge {
                    HStack {
                        faultAlarmToggleButton
                        Spacer(minLength: 0)
                    }
                } else if !suppressesFlatlineAndLimits && dynamicTypeSize >= .xxLarge {
                    HStack {
                        limitMenuButton
                        Spacer(minLength: 0)
                    }
                }

                if filtersExpanded {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            quickRangeChip("近6小时", hours: 6)
                            quickRangeChip("近24小时", hours: 24)
                            quickRangeChip("近3天", hours: 72)
                            quickRangeChip("近7天", hours: 168)
                            thisMonthRangeChip
                        }
                        .padding(.horizontal, 2)
                        .padding(.vertical, 1)
                    }

                    HStack(spacing: 6) {
                        dateControl(.start, date: interval.start)
                        Text("至").font(.caption).foregroundStyle(.secondary)
                        dateControl(.end, date: interval.end)
                    }

                    HStack(spacing: 8) {
                        action("上一天", primary: false) { shift(-1) }
                        action("查询", primary: true) { runQuery() }
                        action("下一天", primary: false, disabled: isNextDayDisabled) { shift(1) }
                    }
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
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
                         ? "实时超限报警：最新值 \(SCADALimitRange.fmt(latest.value))\(unit.isEmpty ? "" : " " + unit) 已\(violation.detailText)"
                         : "时段末值超限：末点值 \(SCADALimitRange.fmt(latest.value))\(unit.isEmpty ? "" : " " + unit) 已\(violation.detailText)")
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
                    unit: unit,
                    activeLimit: suppressesFlatlineAndLimits ? nil : activeLimit,
                    metrics: complianceMetrics,
                    onConfigureLimit: suppressesFlatlineAndLimits ? nil : { openCustomLimitEditor() }
                )
                .padding(.horizontal, 12)

                if !suppressesFlatlineAndLimits {
                    curveAnomalyImportStrip
                        .padding(.horizontal, 12)
                }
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
                    EmptyHint(text: "该时段暂无历史数据", systemImage: Self.chartCurveSymbol)
                } else if isBinaryDigitalHistory {
                    DigitalStartStopLogView(
                        samples: samples,
                        pointName: pointName,
                        isFaultChannel: PlantReadingIcon.isFaultChannel(pointName)
                    )
                } else {
                    HistoryChart(
                        seriesList: chartSeries,
                        primaryUnit: unit,
                        independentAxes: compareTargets.isEmpty ? false : independentAxes,
                        limit: suppressesFlatlineAndLimits ? nil : activeLimit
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
        let managedCount = limitStore.currentNamespaceEntries.count
        let items: [StablePopoverMenuItem] = {
            var list: [StablePopoverMenuItem] = [
                StablePopoverMenuItem(
                    id: "off",
                    title: "关闭警戒线",
                    isSelected: activeLimit == nil,
                    dividerAfter: true
                )
            ]
            for (idx, preset) in availablePresets.enumerated() {
                let menuTitle = preset.label == "一级A" ? "默认限值 \(preset.compactRangeText)" : preset.badgeText
                list.append(StablePopoverMenuItem(
                    id: "preset:\(idx)",
                    title: menuTitle,
                    isSelected: activeLimit == preset,
                    dividerAfter: idx == availablePresets.count - 1
                ))
            }
            list.append(StablePopoverMenuItem(
                id: "custom",
                title: "自定义上下限…",
                isSelected: false,
                systemImage: "slider.horizontal.3"
            ))
            list.append(StablePopoverMenuItem(
                id: "manager",
                title: managedCount > 0 ? "管理全部警戒线（\(managedCount)）" : "管理全部警戒线",
                isSelected: false,
                dividerAfter: true,
                systemImage: "list.bullet.rectangle"
            ))
            list.append(StablePopoverMenuItem(
                id: "recordAnomaly",
                title: "导入曲线异常/恢复数据…",
                isSelected: false,
                systemImage: "doc.badge.plus"
            ))
            return list
        }()
        return StablePopoverMenu(items: items, minWidth: 220, maxWidth: 290) { action in
            if action == "off" {
                applyLimit(nil)
            } else if action.hasPrefix("preset:"), let idx = Int(action.dropFirst(7)), availablePresets.indices.contains(idx) {
                applyLimit(availablePresets[idx])
            } else if action == "custom" {
                openCustomLimitEditor()
            } else if action == "manager" {
                activeSheet = .limitManager
            } else if action == "recordAnomaly" {
                activeSheet = .recordAnomaly
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: activeLimit != nil ? "exclamationmark.triangle.fill" : "line.3.horizontal.decrease")
                    .font(.caption2.weight(.semibold))
                Text(activeLimit?.compactRangeText ?? "警戒线")
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundColor(activeLimit != nil ? C.dangerRed : C.barAccent)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                (activeLimit != nil ? C.dangerRed : C.barAccent).opacity(colorScheme == .dark ? 0.20 : 0.13),
                in: Capsule()
            )
            .frame(minHeight: 34)
            .contentShape(Rectangle())
            .fixedSize(horizontal: true, vertical: false)
        }
        .accessibilityLabel("警戒线设置")
        .accessibilityValue(activeLimit?.badgeText ?? "未开启")
    }

    static func parseCustomBound(_ raw: String) -> (valid: Bool, value: Double?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return (true, nil) }
        guard let val = NumericInputParser.parseSignedBound(trimmed) else { return (false, nil) }
        return (true, val)
    }

    private var customLimitEditorSheet: some View {
        let lowerParsed = Self.parseCustomBound(customLowerText)
        let upperParsed = Self.parseCustomBound(customUpperText)
        let validationError: String? = {
            if !upperParsed.valid { return "上限值格式不正确，请输入有效数字（如 40 或 -10）" }
            if !lowerParsed.valid { return "下限值格式不正确，请输入有效数字（如 6 或 -200）" }
            if let l = lowerParsed.value, let u = upperParsed.value, l >= u {
                return "下限值必须小于上限值"
            }
            return nil
        }()
        let canSave = validationError == nil && (lowerParsed.value != nil || upperParsed.value != nil)

        return VStack(spacing: 0) {
            BlueHeader(
                title: "自定义警戒线",
                trailing: AnyView(
                    Button {
                        guard canSave else { return }
                        applyLimit(SCADALimitRange(lower: lowerParsed.value, upper: upperParsed.value, label: "自定义"))
                        Haptics.selection()
                        activeSheet = nil
                    } label: {
                        HeaderGlassPill {
                            Text("保存")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSave)
                ),
                back: { activeSheet = nil }
            )
            Form {
                Section(header: Text("为「\(pointName)」设置警戒阈值"),
                        footer: Text("警戒线将自动永久保存，重启应用不丢失；首页及生产监视页测点超限时会自动标红报警提醒。")) {
                    HStack {
                        Text("上限值")
                        Spacer()
                        TextField("例如 40（留空不限）", text: $customUpperText)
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
            .compactFormTopPadding(8)
            .dismissKeyboardOnDrag()
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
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
                                Task { await loadCompareSeries(window: query, forceRefresh: true) }
                            } label: {
                                HStack(spacing: 4) {
                                    legendMarker(seriesIndex: idx + 1, color: C.dangerRed)
                                    Text("\(target.name) · 重试")
                                        .font(.caption2.weight(.medium))
                                        .foregroundColor(C.dangerRed)
                                        .lineLimit(1)
                                }
                                .frame(minHeight: 36)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        } else {
                            if isBusy {
                                ProgressView()
                                    .scaleEffect(0.6)
                                    .frame(width: 12, height: 12)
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
                                .frame(minWidth: 40, minHeight: 40)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.vertical, -11)
                        .padding(.trailing, -10)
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
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundColor(C.barAccent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(C.barAccent.opacity(colorScheme == .dark ? 0.20 : 0.13), in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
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

    private var isThisMonthSelected: Bool {
        let now = Date()
        let cal = DateRangeBar.calendar
        guard let monthStart = cal.date(from: cal.dateComponents([.year, .month], from: now)) else { return false }
        guard abs(query.start.timeIntervalSince(monthStart)) < 300,
              abs(query.end.timeIntervalSinceNow) < 900 else {
            return false
        }
        if selectedMonthShortcut { return true }
        let matchesHourPreset = [6.0, 24.0, 72.0, 168.0].contains { abs(query.duration - $0 * 3600) < 300 }
        return !matchesHourPreset
    }

    private var thisMonthRangeChip: some View {
        let isSelected = isThisMonthSelected
        return Button {
            Haptics.selection()
            let now = Date()
            let cal = DateRangeBar.calendar
            let monthStart = cal.date(from: cal.dateComponents([.year, .month], from: now)) ?? now.addingTimeInterval(-86_400)
            let safeEnd = max(monthStart.addingTimeInterval(3600), now)
            selectedMonthShortcut = true
            interval = DateInterval(start: monthStart, end: safeEnd)
            runQuery()
        } label: {
            Text("本月")
                .font(.caption.weight(isSelected ? .semibold : .medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(isSelected ? C.barAccent : C.bodyText)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .frame(minHeight: 30)
                .liquidGlassChip(selected: isSelected, unselectedFill: C.cardBg)
                .frame(minHeight: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private func quickRangeChip(_ title: String, hours: Double) -> some View {
        let targetDuration = hours * 3600
        let isSelected = !selectedMonthShortcut && abs(query.duration - targetDuration) < 300 && abs(query.end.timeIntervalSinceNow) < 900
        return Button {
            Haptics.selection()
            let now = Date()
            selectedMonthShortcut = false
            interval = DateInterval(start: now.addingTimeInterval(-targetDuration), end: now)
            runQuery()
        } label: {
            Text(title)
                .font(.caption.weight(isSelected ? .semibold : .medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(isSelected ? C.barAccent : C.bodyText)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .frame(minHeight: 30)
                .liquidGlassChip(selected: isSelected, unselectedFill: C.cardBg)
                .frame(minHeight: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private func dateControl(_ boundary: DateBoundary, date: Date) -> some View {
        let label = DateRangeBar.display(date, includesTime: true)
        return Button {
            datePickerBoundary = boundary
        } label: {
            Text(label)
                .font(.system(size: 12)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.72)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, minHeight: 36)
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
        selectedMonthShortcut = false
        let span = max(3600, interval.duration)
        if start {
            let newEnd = date < interval.end ? interval.end : min(Date(), date.addingTimeInterval(span))
            let safeEnd = newEnd > date ? newEnd : date.addingTimeInterval(3600)
            interval = DateInterval(start: date, end: safeEnd)
        } else {
            let newStart = date > interval.start ? interval.start : date.addingTimeInterval(-span)
            interval = DateInterval(start: newStart, end: date)
        }
    }

    private func action(_ title: String, primary: Bool, disabled: Bool = false, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(title)
                .font(.system(size: 13.5, weight: primary ? .semibold : .medium))
                .foregroundColor(primary ? .white : (disabled ? C.sub.opacity(0.48) : C.barAccent))
                .frame(maxWidth: .infinity, minHeight: 36)
                .background(
                    primary ? C.bar : (disabled ? C.cardBg : C.barAccent.opacity(colorScheme == .dark ? 0.20 : 0.12)),
                    in: RoundedRectangle(cornerRadius: 8)
                )
                .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private func shift(_ days: Int) {
        selectedMonthShortcut = false
        let seconds = TimeInterval(days) * 86_400
        let duration = max(3600, interval.duration)
        if days > 0 {
            let now = Date()
            let proposedEnd = interval.end.addingTimeInterval(seconds)
            let clampedEnd = min(now, proposedEnd)
            interval = DateInterval(start: clampedEnd.addingTimeInterval(-duration), end: clampedEnd)
        } else {
            interval = DateInterval(start: interval.start.addingTimeInterval(seconds), duration: duration)
        }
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

    private func loadAll(window: DateInterval, quiet: Bool = false, forceRefresh: Bool = false) async {
        async let primary: Void = loadPrimary(window: window, quiet: quiet, forceRefresh: forceRefresh)
        async let compares: Void = loadCompareSeries(window: window, forceRefresh: forceRefresh)
        _ = await (primary, compares)
    }

    private var candidateBizIDs: [String] {
        var ids: [String] = []
        for candidate in [explicitPlantId ?? "", app.unit, Net.shared.bizid] {
            let clean = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && !ids.contains(clean) {
                ids.append(clean)
            }
        }
        return ids
    }

    private final class HistorySeriesMemoryCache: @unchecked Sendable {
        static let shared = HistorySeriesMemoryCache()
        private struct Box {
            let samples: [HistorySample]
            let savedAt: Date
            var lastTouched: TimeInterval
        }
        private let lock = NSLock()
        private var store: [String: Box] = [:]
        private let maxEntries = 24
        nonisolated(unsafe) private var memoryObserver: NSObjectProtocol?

        private init() {
            memoryObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.clear()
            }
        }

        deinit {
            if let memoryObserver {
                NotificationCenter.default.removeObserver(memoryObserver)
            }
        }

        func get(key: String, ttl: TimeInterval) -> [HistorySample]? {
            let now = Date()
            let up = ProcessInfo.processInfo.systemUptime
            lock.lock()
            defer { lock.unlock() }
            guard var box = store[key] else { return nil }
            if now.timeIntervalSince(box.savedAt) > ttl {
                store.removeValue(forKey: key)
                return nil
            }
            box.lastTouched = up
            store[key] = box
            return box.samples
        }

        func set(_ samples: [HistorySample], forKey key: String) {
            let now = Date()
            let up = ProcessInfo.processInfo.systemUptime
            lock.lock()
            store[key] = Box(samples: samples, savedAt: now, lastTouched: up)
            if store.count > maxEntries {
                let overflow = store.count - maxEntries
                for (k, _) in store.sorted(by: { $0.value.lastTouched < $1.value.lastTouched }).prefix(overflow) {
                    store.removeValue(forKey: k)
                }
            }
            lock.unlock()
        }

        func clear() {
            lock.lock()
            store.removeAll()
            lock.unlock()
        }
    }

    static func clearMemoryCaches() {
        HistorySeriesMemoryCache.shared.clear()
    }

    private func loadPrimary(window: DateInterval, quiet: Bool = false, forceRefresh: Bool = false) async {
        let id = PlantReadingValue.clean(pointId)
        guard !id.isEmpty else {
            loading = false
            error = "该测点暂无历史记录编号"
            return
        }
        let bizIDs = candidateBizIDs
        guard !bizIDs.isEmpty else {
            loading = false
            error = "登录信息缺少所属组织，请重新登录"
            return
        }
        guard window.duration > 0 else {
            loading = false
            error = "结束时间需晚于开始时间"
            return
        }
        let cacheKey = Self.seriesCacheKey(pointID: id, bizIDs: bizIDs, window: window)
        let ttl: TimeInterval = window.end < Date().addingTimeInterval(-300) ? 600 : 45
        if !quiet && !forceRefresh, let cached = HistorySeriesMemoryCache.shared.get(key: cacheKey, ttl: ttl) {
            samples = cached
            loading = false
            error = nil
            return
        }
        if !quiet || samples.isEmpty {
            loading = true
            samples = []
        }
        error = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
            let result = try await Self.fetchSeriesDetailed(pointID: id, bizIDs: bizIDs, window: window)
            try Task.checkCancellation()
            if result.isComplete {
                HistorySeriesMemoryCache.shared.set(result.samples, forKey: cacheKey)
            }
            samples = result.samples
            if !suppressesFlatlineAndLimits,
               let latest = result.samples.last,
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

    private func loadCompareSeries(window: DateInterval, forceRefresh: Bool = false) async {
        let reqID = UUID()
        compareRequestID = reqID
        defer {
            if compareRequestID == reqID {
                compareLoading.removeAll()
            }
        }
        let targets = compareTargets
        guard !targets.isEmpty else {
            compareSamples = [:]
            compareLoading = []
            compareErrors = [:]
            loadedCompareWindow = nil
            return
        }
        let bizIDs = candidateBizIDs
        guard !bizIDs.isEmpty, window.duration > 0 else { return }
        let sameWindow = (loadedCompareWindow == window)
        loadedCompareWindow = window
        if !sameWindow {
            incompleteCompareIDs.removeAll()
        }
        let targetIDs = Set(targets.map(\.id))
        // Clean removed compare series without disturbing already-loaded targets for the same window
        for existingID in Array(compareSamples.keys) where !targetIDs.contains(existingID) {
            compareSamples.removeValue(forKey: existingID)
            compareErrors.removeValue(forKey: existingID)
            incompleteCompareIDs.remove(existingID)
        }
        let ttl: TimeInterval = window.end < Date().addingTimeInterval(-300) ? 600 : 45
        var toFetch: [ComparePointOption] = []
        for target in targets {
            if !forceRefresh && sameWindow && compareSamples[target.id] != nil && compareErrors[target.id] == nil && !incompleteCompareIDs.contains(target.id) {
                continue
            }
            let cKey = Self.seriesCacheKey(pointID: target.id, bizIDs: bizIDs, window: window)
            if !forceRefresh, let hit = HistorySeriesMemoryCache.shared.get(key: cKey, ttl: ttl) {
                compareSamples[target.id] = hit
                compareErrors.removeValue(forKey: target.id)
                incompleteCompareIDs.remove(target.id)
                compareLoading.remove(target.id)
                continue
            }
            toFetch.append(target)
        }
        guard !toFetch.isEmpty else {
            compareLoading = []
            return
        }
        let fetchIDs = Set(toFetch.map(\.id))
        compareLoading = fetchIDs
        for id in fetchIDs { compareErrors.removeValue(forKey: id) }

        await withTaskGroup(of: (String, String, Result<(samples: [HistorySample], isComplete: Bool), Error>).self) { group in
            for target in toFetch {
                let cKey = Self.seriesCacheKey(pointID: target.id, bizIDs: bizIDs, window: window)
                group.addTask {
                    do {
                        let res = try await Self.fetchSeriesDetailed(pointID: target.id, bizIDs: bizIDs, window: window)
                        return (target.id, cKey, .success(res))
                    } catch {
                        return (target.id, cKey, .failure(error))
                    }
                }
            }
            for await (id, cKey, outcome) in group {
                guard !Task.isCancelled, compareRequestID == reqID else { continue }
                compareLoading.remove(id)
                guard compareTargets.contains(where: { $0.id == id }) else { continue }
                switch outcome {
                case .success(let res):
                    if res.isComplete {
                        incompleteCompareIDs.remove(id)
                        HistorySeriesMemoryCache.shared.set(res.samples, forKey: cKey)
                    } else {
                        incompleteCompareIDs.insert(id)
                    }
                    compareSamples[id] = res.samples
                    compareErrors.removeValue(forKey: id)
                case .failure(let err):
                    compareSamples[id] = []
                    compareErrors[id] = err.localizedDescription
                }
            }
        }
    }

    nonisolated private static func seriesCacheKey(pointID: String, bizIDs: [String], window: DateInterval) -> String {
        let sRaw = window.start.timeIntervalSince1970 / 60.0
        let eRaw = window.end.timeIntervalSince1970 / 60.0
        let sBucket = sRaw.isFinite ? Int(max(-1e12, min(1e12, sRaw))) : 0
        let eBucket = eRaw.isFinite ? Int(max(-1e12, min(1e12, eRaw))) : 0
        return "\(bizIDs.first ?? "")|\(pointID)|\(sBucket)|\(eBucket)"
    }

    private var resolvedCurvePlant: (id: String, name: String) {
        if let pid = explicitPlantId, !pid.isEmpty {
            let pname = (explicitPlantName?.isEmpty == false ? explicitPlantName! : (app.orgUnits.first(where: { $0.id == pid })?.name ?? app.plants.first(where: { $0.id == pid })?.name ?? ""))
            return (pid, pname == "正在加载…" ? "" : pname)
        }
        let fallbackID = app.isAggregateUnit ? (app.plants.first?.id ?? "") : app.unit
        let rawName = app.isAggregateUnit ? (app.plants.first?.name ?? "") : app.unitName
        return (fallbackID, rawName == "正在加载…" ? "" : rawName)
    }

    private func recomputeCurveAnomaliesAsync() async {
        guard !suppressesFlatlineAndLimits else {
            if !detectedCurveAnomalies.isEmpty { detectedCurveAnomalies = [] }
            return
        }
        let currentSamples = samples
        guard !currentSamples.isEmpty else {
            if !detectedCurveAnomalies.isEmpty { detectedCurveAnomalies = [] }
            return
        }
        let minHours = Double(max(1, DataAnomalyStore.shared.config.flatlineHours))
        let plant = resolvedCurvePlant
        let flowUpper = DataAnomalyStore.shared.config.effectiveOutflowFlowUpperLimit(forPlantID: plant.id)
        let pid = pointId
        let pname = pointName
        let unitText = unit
        let lim = activeLimit
        if lim != nil {
            limitStore.recordPointMetadata(
                forPointID: pid,
                name: pname,
                plantID: plant.id,
                plantName: plant.name,
                unit: unitText
            )
        }
        let op = app.currentUserName
        let computed = await Task.detached(priority: .userInitiated) {
            DataAnomalyDetector.analyzeSeries(
                samples: currentSamples,
                pointID: pid,
                pointName: pname,
                unitText: unitText,
                plantID: plant.id,
                plantName: plant.name,
                customLimit: lim,
                flatlineHours: minHours,
                source: .curveImport,
                operatorName: op,
                outflowFlowUpperLimit: flowUpper,
                includeCompliantPH: true
            )
        }.value
        guard !Task.isCancelled else { return }
        detectedCurveAnomalies = computed
    }

    private var curveAnomalyImportStrip: some View {
        let effectiveList = detectedCurveAnomalies.filter(\.isEffectiveReport)
        let exemptPHList = detectedCurveAnomalies.filter(\.isPHHourlyExempt)
        let count = effectiveList.count
        let first = effectiveList.first
        let firstExempt = exemptPHList.first
        let hasAnomaly = count > 0
        let hasOnlyExemptPH = !hasAnomaly && firstExempt != nil
        let accent: Color = {
            if let first { return first.kind == .exceedance ? C.dangerRed : C.warnOrange }
            if hasOnlyExemptPH { return C.okGreen }
            return C.barAccent
        }()
        let ctaSolidBg: Color = {
            if let first { return first.kind == .exceedance ? C.dangerRedSolid : C.warnOrangeSolid }
            if hasOnlyExemptPH { return C.okGreen }
            return C.bar
        }()
        let ctaBadge = HStack(spacing: 2) {
            Text(hasAnomaly ? "一键导入" : (hasOnlyExemptPH ? "均值达标" : "导入异常/恢复"))
                .font(.caption.weight(.semibold))
                .lineLimit(1)
            if !hasOnlyExemptPH {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9.5, weight: .semibold))
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .foregroundStyle(hasAnomaly || hasOnlyExemptPH ? .white : C.barAccent)
        .padding(.horizontal, hasAnomaly || hasOnlyExemptPH ? 9 : 4)
        .padding(.vertical, hasAnomaly || hasOnlyExemptPH ? 4 : 2)
        .background(hasAnomaly || hasOnlyExemptPH ? ctaSolidBg : Color.clear, in: Capsule())

        let bannerSummaryText: String = {
            if let first {
                let extraPH = first.hourlyAverageDetail.isEmpty ? "" : " · \(first.hourlyAverageDetail)"
                return count == 1 ? "\(first.timelineText)\(extraPH)" : "识别到 \(count) 段异常 · \(first.timelineText)\(extraPH)"
            }
            if let firstExempt {
                return "出水 pH 瞬时波动 · \(firstExempt.hourlyAverageDetail.isEmpty ? "小时均值 6~9 正常" : firstExempt.hourlyAverageDetail)（不计异常）"
            }
            return "后台漏记？可从本曲线导入异常与恢复数据"
        }()

        let bannerIcon: String = {
            if hasAnomaly { return "exclamationmark.triangle.fill" }
            if hasOnlyExemptPH { return "checkmark.seal.fill" }
            return "waveform.path.ecg"
        }()

        return Button {
            Haptics.selection()
            activeSheet = .recordAnomaly
        } label: {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .top, spacing: 7) {
                            Image(systemName: bannerIcon)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(accent)
                                .padding(.top, 2)
                            Text(bannerSummaryText)
                                .font(.caption.weight(hasAnomaly || hasOnlyExemptPH ? .medium : .regular).monospacedDigit())
                                .foregroundStyle(hasAnomaly || hasOnlyExemptPH ? C.text : C.sub)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        HStack {
                            Spacer(minLength: 0)
                            ctaBadge
                        }
                    }
                } else {
                    HStack(spacing: 7) {
                        Image(systemName: bannerIcon)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(accent)
                        Text(bannerSummaryText)
                            .font(.caption.weight(hasAnomaly || hasOnlyExemptPH ? .medium : .regular).monospacedDigit())
                            .foregroundStyle(hasAnomaly || hasOnlyExemptPH ? C.text : C.sub)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        ctaBadge
                    }
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .background(
                (hasAnomaly || hasOnlyExemptPH) ? accent.opacity(colorScheme == .dark ? 0.14 : 0.09) : C.surface,
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder((hasAnomaly || hasOnlyExemptPH) ? accent.opacity(0.28) : C.cardHairline, lineWidth: 0.75)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
    }

    private var recordAnomalySheet: some View {
        let plant = resolvedCurvePlant
        let plantOpts: [(id: String, name: String)] = {
            var map: [String: String] = [:]
            for p in app.plants where !p.id.isEmpty { map[p.id] = p.name }
            if !plant.id.isEmpty, map[plant.id] == nil { map[plant.id] = plant.name.isEmpty ? plant.id : plant.name }
            return map.map { (id: $0.key, name: $0.value) }.sorted { $0.name < $1.name }
        }()
        return CurveAnomalyImportSheet(
            pointID: pointId,
            pointName: pointName,
            unitText: unit,
            plantID: plant.id,
            plantName: plant.name,
            plantOptions: plantOpts,
            samples: samples,
            activeLimit: activeLimit,
            operatorName: app.currentUserName
        )
        .environmentObject(app)
    }

    /// 记忆每个测点实际命中的 bizID，避免每次拖拽/缩放/对比都浪费 1 次无效回退 RTT
    private final class ResolvedBizIDStore: @unchecked Sendable {
        private let lock = NSLock()
        private var map: [String: String] = [:]

        func preferredBizID(for pointID: String) -> String? {
            lock.lock()
            defer { lock.unlock() }
            return map[pointID]
        }

        func record(bizID: String, for pointID: String) {
            guard !pointID.isEmpty, !bizID.isEmpty else { return }
            lock.lock()
            defer { lock.unlock() }
            if map.count > 400 { map.removeAll(keepingCapacity: true) }
            map[pointID] = bizID
        }
    }

    nonisolated private static let resolvedBizIDStore = ResolvedBizIDStore()

    /// 当查询跨度大于 7 天（例如「本月」或整月异常巡检）时自动按 7 天切片，避免后端单次历史接口截断或超时。
    nonisolated static func chunkedWindows(
        for window: DateInterval,
        maxChunkDays: Double = 7
    ) -> [DateInterval] {
        let chunkSpan = max(3600, maxChunkDays * 86_400)
        guard window.duration > chunkSpan + 3600 else { return [window] }
        var chunks: [DateInterval] = []
        var cursor = window.start
        while cursor < window.end {
            let next = min(window.end, cursor.addingTimeInterval(chunkSpan))
            chunks.append(DateInterval(start: cursor, end: next))
            if next >= window.end { break }
            cursor = next
        }
        return chunks
    }

    nonisolated private static func fetchSingleWindowSamples(
        pointID: String,
        orderedBizIDs: [String],
        window: DateInterval,
        background: Bool
    ) async throws -> (samples: [HistorySample], resolvedBizID: String?) {
        var records: [[String: Any]] = []
        var resolvedBizID: String?
        var lastError: Error?
        for candidate in orderedBizIDs {
            do {
                let fetched = try await fetchRecords(bizID: candidate, pointID: pointID, window: window, background: background)
                if !fetched.isEmpty {
                    records = fetched
                    resolvedBizID = candidate
                    resolvedBizIDStore.record(bizID: candidate, for: pointID)
                    break
                }
            } catch {
                if Task.isCancelled || error is CancellationError { throw error }
                if case APIError.authenticationRequired = error { throw error }
                lastError = error
                // Abort fallback loop immediately on network/timeout errors instead of burning a second timeout
                if Net.isUnconfirmedNetworkError(error) { break }
            }
        }
        if records.isEmpty, let lastError {
            throw lastError
        }
        try Task.checkCancellation()
        var decoded: [HistorySample] = []
        decoded.reserveCapacity(records.count)
        // 接口按 order=desc 返回：同时间戳去重优先保留首条（服务器最新记录）
        var seenTimestamps = Set<TimeInterval>()
        seenTimestamps.reserveCapacity(records.count)
        for record in records {
            guard let date = parseDate(record),
                  let value = parseFastSampleValue(record["parmvalue"]),
                  value.isFinite else { continue }
            let ts = date.timeIntervalSince1970
            guard seenTimestamps.insert(ts).inserted else { continue }
            decoded.append(HistorySample(time: date, value: value))
        }
        decoded.sort { $0.time < $1.time }
        try Task.checkCancellation()
        if !records.isEmpty && decoded.isEmpty {
            throw APIError.message("历史数据格式异常，请稍后重试")
        }
        return (decoded, resolvedBizID)
    }

    nonisolated static func fetchSeries(
        pointID: String,
        bizIDs: [String],
        window: DateInterval,
        background: Bool = false,
        maxChunkDays: Int = 7
    ) async throws -> [HistorySample] {
        try await fetchSeriesDetailed(
            pointID: pointID,
            bizIDs: bizIDs,
            window: window,
            background: background,
            maxChunkDays: maxChunkDays
        ).samples
    }

    nonisolated private static func fetchSeriesDetailed(
        pointID: String,
        bizIDs: [String],
        window: DateInterval,
        background: Bool = false,
        maxChunkDays: Int = 7
    ) async throws -> (samples: [HistorySample], isComplete: Bool) {
        var orderedBizIDs = bizIDs
        let cachedPreferred = resolvedBizIDStore.preferredBizID(for: pointID)
        if orderedBizIDs.count > 1,
           let preferred = cachedPreferred,
           let idx = orderedBizIDs.firstIndex(of: preferred),
           idx > 0 {
            orderedBizIDs.remove(at: idx)
            orderedBizIDs.insert(preferred, at: 0)
        }
        let chunks = chunkedWindows(for: window, maxChunkDays: Double(max(1, maxChunkDays)))
        if chunks.count <= 1 {
            let res = try await fetchSingleWindowSamples(
                pointID: pointID,
                orderedBizIDs: orderedBizIDs,
                window: window,
                background: background
            )
            return (res.samples, true)
        }

        var mergedByTimestamp: [TimeInterval: HistorySample] = [:]
        var successCount = 0
        var failedCount = 0
        var firstError: Error?
        var activeBizIDs = orderedBizIDs

        // 单一 bizID 或已记忆命中 bizID 时直接全分段 4 路并发，免去串行 latestChunk 门控 RTT
        let skipSerialProbe = (activeBizIDs.count == 1) || (cachedPreferred != nil && activeBizIDs.first == cachedPreferred)
        let parallelChunks: [DateInterval]
        if skipSerialProbe {
            parallelChunks = Array(chunks.reversed())
        } else {
            if let latestChunk = chunks.last {
                do {
                    let firstResult = try await fetchSingleWindowSamples(
                        pointID: pointID,
                        orderedBizIDs: activeBizIDs,
                        window: latestChunk,
                        background: background
                    )
                    successCount += 1
                    if let hitBiz = firstResult.resolvedBizID {
                        activeBizIDs = [hitBiz]
                    }
                    for sample in firstResult.samples {
                        mergedByTimestamp[sample.time.timeIntervalSince1970] = sample
                    }
                } catch {
                    if Task.isCancelled || error is CancellationError { throw error }
                    if case APIError.authenticationRequired = error { throw error }
                    if Net.isUnconfirmedNetworkError(error) { throw error }
                    failedCount += 1
                    firstError = error
                }
            }
            parallelChunks = Array(chunks.dropLast().reversed())
        }

        if !parallelChunks.isEmpty {
            let chunkConcurrency = min(background ? 1 : 4, parallelChunks.count)
            let bizIDsForChunks = activeBizIDs
            try await withThrowingTaskGroup(of: Result<[HistorySample], Error>.self) { group in
                var nextIdx = 0
                func enqueue() {
                    guard !Task.isCancelled, nextIdx < parallelChunks.count else { return }
                    let slice = parallelChunks[nextIdx]
                    nextIdx += 1
                    group.addTask {
                        do {
                            let res = try await fetchSingleWindowSamples(
                                pointID: pointID,
                                orderedBizIDs: bizIDsForChunks,
                                window: slice,
                                background: background
                            )
                            return .success(res.samples)
                        } catch {
                            return .failure(error)
                        }
                    }
                }
                for _ in 0..<chunkConcurrency { enqueue() }
                for try await result in group {
                    switch result {
                    case .success(let list):
                        successCount += 1
                        for sample in list {
                            let ts = sample.time.timeIntervalSince1970
                            if mergedByTimestamp[ts] == nil {
                                mergedByTimestamp[ts] = sample
                            }
                        }
                    case .failure(let err):
                        if Task.isCancelled || err is CancellationError {
                            group.cancelAll()
                            throw err
                        }
                        if case APIError.authenticationRequired = err {
                            group.cancelAll()
                            throw err
                        }
                        failedCount += 1
                        if firstError == nil { firstError = err }
                        if successCount == 0 && Net.isUnconfirmedNetworkError(err) {
                            group.cancelAll()
                            throw err
                        }
                    }
                    enqueue()
                }
            }
        }

        if successCount == 0, let firstError {
            throw firstError
        }
        try Task.checkCancellation()
        return (mergedByTimestamp.values.sorted { $0.time < $1.time }, failedCount == 0)
    }

    /// Lockless numeric fast-path bypassing NSRegularExpression for 99.9% of SCADA numeric readings.
    nonisolated private static func parseFastSampleValue(_ rawValue: Any?) -> Double? {
        guard let rawValue, !(rawValue is NSNull) else { return nil }
        if let num = rawValue as? NSNumber {
            let d = num.doubleValue
            return d.isFinite ? d : nil
        }
        if let str = rawValue as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return nil }
            if let d = Double(trimmed), d.isFinite { return d }
            return SCADALimitStore.parseNumericValue(trimmed)
        }
        return SCADALimitStore.parseNumericValue(String(describing: rawValue))
    }

    nonisolated private static func fetchRecords(
        bizID: String,
        pointID: String,
        window: DateInterval,
        background: Bool = false
    ) async throws -> [[String: Any]] {
        let raw = try await Net.shared.query(
            "SIPAIIS_DataCenter/work/mpoint/getHistory.do",
            ["bizId": bizID, "ids": pointID, "sort": "insdt", "order": "desc",
             "sdt": lockedTimestamp.string(from: window.start), "edt": lockedTimestamp.string(from: window.end)],
            background: background)
        try Task.checkCancellation()
        guard let records = historyRows(raw) else {
            throw APIError.message(Net.message(raw, fallback: "历史数据查询失败，请重试"))
        }
        return records
    }

    /// Pure Swift UTF-8 civil date parser for Asia/Shanghai (UTC+8, no DST) — 30× faster than DateFormatter + NSLock.
    nonisolated private static func parseFastShanghaiTimestamp(_ raw: String) -> Date? {
        let bytes = Array(raw.utf8)
        let n = bytes.count
        guard n >= 10 else { return nil }
        @inline(__always) func d2(_ i: Int) -> Int? {
            let a = Int(bytes[i]) - 48
            let b = Int(bytes[i + 1]) - 48
            guard a >= 0 && a <= 9 && b >= 0 && b <= 9 else { return nil }
            return a * 10 + b
        }
        guard bytes[4] == 45 && bytes[7] == 45 else { return nil } // '-'
        guard let yHi = d2(0), let yLo = d2(2), let mo = d2(5), let da = d2(8) else { return nil }
        let year = yHi * 100 + yLo
        guard year >= 2000 && year <= 2150 && mo >= 1 && mo <= 12 && da >= 1 && da <= 31 else { return nil }
        var hh = 0, mm = 0, ss = 0
        if n >= 16 {
            let sep = bytes[10]
            guard (sep == 32 || sep == 84), bytes[13] == 58 else { return nil } // ' ' or 'T', ':'
            guard let h = d2(11), let m = d2(14), h < 24, m < 60 else { return nil }
            hh = h; mm = m
            if n >= 19 {
                guard bytes[16] == 58, let s = d2(17), s < 60 else { return nil }
                ss = s
            }
            // Defer explicit timezone suffixes (Z / +08:00) to UTC formatters below
            if n > 19 {
                let tail = bytes[19]
                if tail == 90 || tail == 122 || tail == 43 || tail == 45 { return nil }
                if tail == 46 {
                    // Check if fractional seconds end with Z or offset
                    for idx in 20..<n {
                        let c = bytes[idx]
                        if c == 90 || c == 122 || c == 43 || c == 45 { return nil }
                    }
                }
            }
        }
        // Howard Hinnant civil-to-days algorithm (exact Gregorian days since 1970-01-01)
        let yAdj = year - (mo <= 2 ? 1 : 0)
        let era = (yAdj >= 0 ? yAdj : yAdj - 399) / 400
        let yoe = yAdj - era * 400
        let doy = (153 * (mo + (mo > 2 ? -3 : 9)) + 2) / 5 + da - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        let epochSeconds = Double(days * 86_400 + hh * 3600 + mm * 60 + ss - 28_800) // UTC+8
        guard epochSeconds >= minValidEpoch else { return nil }
        return Date(timeIntervalSince1970: epochSeconds)
    }

    nonisolated static func parseHistoryDateString(_ rawInput: String) -> Date? {
        let raw = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        if let fast = parseFastShanghaiTimestamp(raw) {
            return fast
        }
        if let numeric = Double(raw), numeric.isFinite, numeric > 1_000_000_000 {
            let seconds = numeric > 10_000_000_000 ? numeric / 1000.0 : numeric
            guard seconds >= minValidEpoch && seconds <= 4_102_444_800 else { return nil }
            return Date(timeIntervalSince1970: seconds)
        }
        if raw.contains("T") && (raw.hasSuffix("Z") || raw.range(of: #"[+-]\d{2}:?\d{2}$"#, options: .regularExpression) != nil) {
            if let d = lockedUTCFractionalTimestamp.date(from: raw), d.timeIntervalSince1970 >= minValidEpoch {
                return d
            }
            if let d = lockedUTCTimestamp.date(from: raw), d.timeIntervalSince1970 >= minValidEpoch {
                return d
            }
        }
        let normalized = raw.replacingOccurrences(of: "T", with: " ")
        if normalized.count >= 19, let date = lockedTimestamp.date(from: String(normalized.prefix(19))),
           date.timeIntervalSince1970 >= minValidEpoch {
            return date
        }
        if normalized.count >= 16, let date = lockedMinuteTimestamp.date(from: String(normalized.prefix(16))),
           date.timeIntervalSince1970 >= minValidEpoch {
            return date
        }
        if normalized.count >= 10, let date = lockedDayTimestamp.date(from: String(normalized.prefix(10))),
           date.timeIntervalSince1970 >= minValidEpoch {
            return date
        }
        return nil
    }

    nonisolated private static func parseDate(_ record: [String: Any]) -> Date? {
        for key in ["measuredt", "insdt"] {
            let raw = Net.str(record, key)
            if let date = parseHistoryDateString(raw) {
                return date
            }
        }
        return nil
    }

    nonisolated static func historyRows(_ value: Any) -> [[String: Any]]? {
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

    nonisolated fileprivate static func lockedFormatter(_ pattern: String) -> LockedDateFormatter {
        LockedDateFormatter { formatter in
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = zone
            formatter.dateFormat = pattern
        }
    }

    @MainActor
    static func clearCompareOptionsCache() {
        ComparePointPickerSheet.clearCache()
        HistorySeriesMemoryCache.shared.clear()
    }
}

// MARK: - 叠加对比测点选择器

private struct ComparePointOption: Identifiable, Hashable, Sendable {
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
        VStack(spacing: 0) {
            BlueHeader(
                title: "叠加对比测点",
                trailing: AnyView(
                    Button {
                        selected = draft
                        dismiss()
                        onApply()
                    } label: {
                        HeaderGlassPill {
                            Text("确定")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                        }
                    }
                    .buttonStyle(.plain)
                ),
                back: { dismiss() }
            )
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
                .padding(.leading, 12)
                .padding(.trailing, query.isEmpty ? 12 : 4)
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

                if loading {
                    ProgressView("正在读取本厂测点…")
                        .font(.footnote)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error {
                    EmptyHint(
                        text: error,
                        isError: true,
                        actionTitle: "重试",
                        action: { Task { await loadOptions() } }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if filteredOptions.isEmpty {
                    let emptyChartSymbol: String = {
                        if #available(iOS 16.0, *) { return "chart.xyaxis.line" }
                        return "chart.line.uptrend.xyaxis"
                    }()
                    EmptyHint(
                        text: query.isEmpty ? "暂无可叠加的模拟量测点" : "未找到匹配「\(query)」的测点",
                        systemImage: query.isEmpty ? emptyChartSymbol : "magnifyingglass",
                        actionTitle: query.isEmpty ? nil : "清除筛选",
                        action: query.isEmpty ? nil : { query = "" }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(groupedOptions, id: \.0) { groupName, items in
                            Section(groupName) {
                                ForEach(items) { item in
                                    let isChosen = draft.contains(where: { $0.id == item.id })
                                    let rowDisabled = !isChosen && draft.count >= 2
                                    Button {
                                        toggle(item)
                                    } label: {
                                        HStack(spacing: 10) {
                                            PlantReadingIcon(name: item.name, size: 28).equatable()
                                            Text(item.name)
                                                .font(.subheadline)
                                                .foregroundColor(C.text)
                                            Spacer()
                                            Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                                                .foregroundColor(isChosen ? C.barAccent : C.sub.opacity(0.4))
                                        }
                                        .opacity(rowDisabled ? 0.42 : 1)
                                        .contentShape(Rectangle())
                                    }
                                    .disabled(rowDisabled)
                                }
                            }
                            .listRowBackground(C.surface)
                        }
                    }
                    .listStyle(.insetGrouped)
                    .hideScrollBackground()
                    .background(C.bg)
                    .compactFormTopPadding(6)
                    .dismissKeyboardOnDrag()
                }
            }
            .background(C.bg)
            .onAppear { draft = selected }
            .task { await loadOptions() }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
    }

    private func toggle(_ item: ComparePointOption) {
        Haptics.selection()
        if let idx = draft.firstIndex(where: { $0.id == item.id }) {
            draft.remove(at: idx)
        } else if draft.count < 2 {
            draft.append(item)
        }
    }

    @MainActor
    private static var optionsCache: [String: (options: [ComparePointOption], savedAt: Date)] = [:]

    @MainActor
    static func clearCache() {
        optionsCache.removeAll()
    }

    private func loadOptions() async {
        // Place defer BEFORE all early returns so cache hits or empty unit NEVER leave `loading = true` stuck forever!
        defer { loading = false }
        guard !unit.isEmpty else {
            error = "请先选择具体厂区"
            return
        }
        let cacheKey = "\(Net.server)|\(unit)"
        if let cached = Self.optionsCache[cacheKey], Date().timeIntervalSince(cached.savedAt) < 300 {
            options = cached.options.filter { $0.id != primaryPointID }
            error = nil
            return
        }
        loading = true
        error = nil
        var seen = Set<String>()
        var collected: [ComparePointOption] = []

        // 优先复用首页已拉取的厂区指标单飞/内存缓存，免去重复请求
        let homeReadings = try? await HomePlantReadings.fetchOrCached(unit: unit, maxAge: 300)
        if let homeReadings {
            for category in HomePlantReadings.Category.allCases {
                for r in homeReadings[category] ?? [] {
                    let pid = PlantReadingValue.clean(r.pointId)
                    guard !r.digital, !pid.isEmpty, seen.insert(pid).inserted else { continue }
                    collected.append(ComparePointOption(id: pid, name: r.name, group: category.title))
                }
            }
        }
        guard !Task.isCancelled else { return }

        // 限流 3 路并发走后台连接池补充集控分组测点，不再一口气发 12 路 POST 挤爆主连接池
        if let rawGroups = try? await Net.shared.query(
            "SIPAIIS_DataCenter/work/scadaPic/getlist4Combo.do",
            ["companyId": unit, "type": "1"],
            background: true
        ), !Task.isCancelled, let groupRows = Net.objectRows(rawGroups) {
            let targets: [(idx: Int, id: String, name: String)] = groupRows.prefix(12).enumerated().compactMap { idx, grp in
                let gid = Net.str(grp, "id")
                guard !gid.isEmpty else { return nil }
                return (idx, gid, Net.str(grp, "text"))
            }
            let unitVal = unit
            let net = Net.shared
            var fetchedGroups: [(Int, [ComparePointOption])] = []
            var nextIndex = 0
            let concurrency = min(3, targets.count)
            await withTaskGroup(of: (Int, [ComparePointOption]).self) { group in
                func enqueueNext() {
                    guard !Task.isCancelled, nextIndex < targets.count else { return }
                    let item = targets[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        guard !Task.isCancelled else { return (item.idx, []) }
                        let rawPts = try? await net.query(
                            "SIPAIIS_DataCenter/work/scadaPic/getMPointList.do",
                            ["companyId": unitVal, "pid": item.id],
                            background: true
                        )
                        guard !Task.isCancelled else { return (item.idx, []) }
                        let ptRows = rawPts.flatMap { Net.objectRows($0) } ?? []
                        let groupLabel = item.name.isEmpty ? "集控测点" : item.name
                        var localOptions: [ComparePointOption] = []
                        for row in ptRows {
                            let pt = Net.dict(row["mPoint"])
                            let pid = PlantReadingValue.clean(Net.str(pt, "id"))
                            let pname = Net.str(pt, "parmname").replacingOccurrences(of: "入水", with: "进水")
                            let sig = (Net.str(pt, "signaltype").isEmpty ? Net.str(pt, "signalType") : Net.str(pt, "signaltype")).uppercased()
                            guard sig != "DI", sig != "DO", !pid.isEmpty, !pname.isEmpty,
                                  FormOption.showsProcessItem(pname) else { continue }
                            localOptions.append(ComparePointOption(id: pid, name: pname, group: groupLabel))
                        }
                        return (item.idx, localOptions)
                    }
                }
                for _ in 0..<concurrency { enqueueNext() }
                for await res in group {
                    if Task.isCancelled { break }
                    fetchedGroups.append(res)
                    enqueueNext()
                }
            }
            fetchedGroups.sort { $0.0 < $1.0 }
            guard !Task.isCancelled else { return }
            for (_, localOptions) in fetchedGroups {
                for opt in localOptions where seen.insert(opt.id).inserted {
                    collected.append(opt)
                }
            }
        }
        guard !Task.isCancelled else { return }
        if !collected.isEmpty {
            Self.optionsCache[cacheKey] = (options: collected, savedAt: Date())
        }
        options = collected.filter { $0.id != primaryPointID }
        if options.isEmpty {
            error = "未读取到本厂其他可叠加测点"
        }
    }
}

// MARK: - 统计栏与专业多通道 SCADA 曲线画布

struct HistorySample: Equatable, Sendable {
    let time: Date
    let value: Double
}

struct ChartSeries: Identifiable, Equatable {
    let id: String
    let name: String
    let color: Color
    let samples: [HistorySample]
    let isPrimary: Bool
    let seriesIndex: Int
}

private struct DigitalStartStopLogView: View {
    let samples: [HistorySample]
    let pointName: String
    let isFaultChannel: Bool

    @State private var filterMode = 0 // 0 全部, 1 仅运行/故障, 2 仅停止/正常
    @State private var showAllRuns = false

    private struct RunInterval: Identifiable {
        let id: String
        let isActive: Bool
        let start: Date
        let end: Date
        let isLatest: Bool

        var durationSeconds: TimeInterval {
            max(0, end.timeIntervalSince(start))
        }
    }

    private var runs: [RunInterval] {
        guard !samples.isEmpty else { return [] }
        var result: [RunInterval] = []
        var curActive = samples[0].value >= 0.5
        var curStart = samples[0].time
        var curEnd = samples[0].time

        for idx in 1..<samples.count {
            let s = samples[idx]
            let active = s.value >= 0.5
            if active == curActive {
                curEnd = s.time
            } else {
                result.append(RunInterval(
                    id: "\(curStart.timeIntervalSince1970)-\(curActive ? 1 : 0)-\(result.count)",
                    isActive: curActive,
                    start: curStart,
                    end: s.time,
                    isLatest: false
                ))
                curActive = active
                curStart = s.time
                curEnd = s.time
            }
        }
        result.append(RunInterval(
            id: "\(curStart.timeIntervalSince1970)-\(curActive ? 1 : 0)-last",
            isActive: curActive,
            start: curStart,
            end: curEnd,
            isLatest: true
        ))
        return result.reversed()
    }

    private func formatDuration(_ sec: TimeInterval) -> String {
        let total = Int(sec.rounded())
        if total < 60 { return "\(max(1, total)) 秒" }
        let hours = total / 3600
        let mins = (total % 3600) / 60
        let remSec = total % 60
        if hours > 0 {
            return mins > 0 ? "\(hours) 小时 \(mins) 分" : "\(hours) 小时"
        }
        return remSec > 0 ? "\(mins) 分 \(remSec) 秒" : "\(mins) 分"
    }

    private static let startFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    private static let shortTimeFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private func rangeText(_ run: RunInterval) -> String {
        let s = Self.startFmt.string(from: run.start)
        if run.isLatest {
            return "\(s) → \(Self.shortTimeFmt.string(from: run.end))"
        }
        let sameDay = Calendar(identifier: .gregorian).isDate(run.start, inSameDayAs: run.end)
        let e = sameDay ? Self.shortTimeFmt.string(from: run.end) : Self.startFmt.string(from: run.end)
        return "\(s) → \(e)"
    }

    var body: some View {
        let allRuns = runs
        let activeCount = allRuns.filter(\.isActive).count
        let inactiveCount = allRuns.count - activeCount
        let activeLabel = isFaultChannel ? "故障报警" : "运行"
        let inactiveLabel = isFaultChannel ? "正常" : "停止"
        let filtered: [RunInterval] = {
            switch filterMode {
            case 1: return allRuns.filter(\.isActive)
            case 2: return allRuns.filter { !$0.isActive }
            default: return allRuns
            }
        }()
        let visibleLimit = 80
        let displayed = showAllRuns ? filtered : Array(filtered.prefix(visibleLimit))

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(isFaultChannel ? "状态变更记录" : "启停记录")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(C.text)
                Spacer(minLength: 4)
                Text("共 \(allRuns.count) 段")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(C.sub)
            }

            HStack(spacing: 6) {
                filterPill("全部 (\(allRuns.count))", tag: 0, tint: C.barAccent)
                filterPill("\(activeLabel) (\(activeCount))", tag: 1, tint: isFaultChannel ? C.dangerRed : C.okGreen)
                filterPill("\(inactiveLabel) (\(inactiveCount))", tag: 2, tint: isFaultChannel ? C.okGreen : C.sub)
                Spacer(minLength: 0)
            }

            if displayed.isEmpty {
                Text("当前筛选条件下暂无记录")
                    .font(.footnote)
                    .foregroundColor(C.sub)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(Array(displayed.enumerated()), id: \.element.id) { idx, run in
                        let badgeColor: Color = {
                            if isFaultChannel {
                                return run.isActive ? C.dangerRed : C.okGreen
                            }
                            return run.isActive ? C.okGreen : C.dangerRed
                        }()
                        HStack(spacing: 10) {
                            Circle()
                                .fill(badgeColor)
                                .frame(width: 8, height: 8)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(run.isActive ? activeLabel : inactiveLabel)
                                        .font(.caption.weight(.semibold))
                                        .foregroundColor(badgeColor)
                                    if run.isLatest {
                                        Text("最新")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundColor(C.barAccent)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(C.barAccent.opacity(0.12), in: Capsule())
                                    }
                                }
                                Text(rangeText(run))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(C.sub)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                            }
                            Spacer(minLength: 6)
                            Text(formatDuration(run.durationSeconds))
                                .font(.caption.weight(.medium).monospacedDigit())
                                .foregroundColor(C.bodyText)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.vertical, 9)
                        if idx < displayed.count - 1 {
                            Divider().padding(.leading, 18)
                        }
                    }
                    if !showAllRuns && filtered.count > visibleLimit {
                        Button {
                            Haptics.selection()
                            showAllRuns = true
                        } label: {
                            Text("展开其余 \(filtered.count - visibleLimit) 条记录")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(C.barAccent)
                                .frame(maxWidth: .infinity, minHeight: 40)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(12)
    }

    private func filterPill(_ title: String, tag: Int, tint: Color) -> some View {
        let selected = filterMode == tag
        return Button {
            Haptics.selection()
            filterMode = tag
            showAllRuns = false
        } label: {
            Text(title)
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundColor(selected ? .white : C.sub)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(selected ? tint : C.cardBg, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

private struct HistorySummaryBar: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let samples: [HistorySample]
    let pointName: String
    let unit: String
    let activeLimit: SCADALimitRange?
    let metrics: SCADAComplianceMetrics
    var onConfigureLimit: (() -> Void)? = nil

    private var isCumulative: Bool {
        pointName.contains("累计")
    }

    private func formatted(_ value: Double) -> String {
        PlantReadingValue.displayValue(String(value))
    }

    var body: some View {
        let first = samples.first?.value ?? 0
        let last = samples.last?.value ?? 0
        let (minVal, maxVal, avgVal, peakTime): (Double, Double, Double, Date?) = {
            guard let head = samples.first else { return (0, 0, 0, nil) }
            var lo = head.value
            var hi = head.value
            var hiDate = head.time
            var sum = 0.0
            for s in samples {
                if s.value < lo { lo = s.value }
                if s.value > hi { hi = s.value; hiDate = s.time }
                sum += s.value
            }
            let avg = sum / Double(samples.count)
            return (lo, hi, avg.isFinite ? avg : 0, hiDate)
        }()
        let spanSeconds: TimeInterval = {
            guard let f = samples.first?.time, let l = samples.last?.time else { return 0 }
            return max(0, l.timeIntervalSince(f))
        }()
        let peakTimeText: String = peakTime.map {
            if spanSeconds <= 3600 * 36 {
                return HistoryChartMath.axisShortTime.string(from: $0)
            }
            return HistoryChartMath.formatTimeTick($0, duration: spanSeconds)
        } ?? ""
        let isBinaryDigital: Bool = !isCumulative
            && unit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && samples.count >= 2
            && samples.allSatisfy { abs($0.value) <= 1e-6 || abs($0.value - 1.0) <= 1e-6 }
        let switchTransitions: Int = {
            guard isBinaryDigital else { return 0 }
            var count = 0
            for idx in 1..<samples.count {
                let prevOn = samples[idx - 1].value >= 0.5
                let currOn = samples[idx].value >= 0.5
                if prevOn != currOn { count += 1 }
            }
            return count
        }()
        let runRatioText = String(format: "%.1f%%", max(0, min(1, avgVal)) * 100)
        VStack(spacing: 0) {
            if dynamicTypeSize >= .xxLarge {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    if isBinaryDigital {
                        metric("当前状态", last >= 0.5 ? "运行" : "停止", highlight: last >= 0.5)
                        metric("运行占比", runRatioText, highlight: true)
                        metric("状态切换", "\(switchTransitions) 次")
                        metric("采样点", "\(samples.count)")
                    } else if isCumulative && samples.count >= 2 {
                        let delta = last - first
                        metric("起始", formatted(first))
                        metric("结束", formatted(last))
                        metric("时段累计", delta >= 0 ? formatted(delta) : "表计重置", highlight: delta >= 0)
                        metric("平均", formatted(avgVal))
                    } else {
                        metric("最新", formatted(last), highlight: true)
                        metric(peakTimeText.isEmpty ? "最大" : "峰值 \(peakTimeText)", formatted(maxVal))
                        metric("最小", formatted(minVal))
                        metric("平均", formatted(avgVal))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
            } else {
                HStack(spacing: 0) {
                    if isBinaryDigital {
                        metric("当前状态", last >= 0.5 ? "运行" : "停止", highlight: last >= 0.5)
                        Divider().frame(height: 26)
                        metric("运行占比", runRatioText, highlight: true)
                        Divider().frame(height: 26)
                        metric("状态切换", "\(switchTransitions) 次")
                    } else if isCumulative && samples.count >= 2 {
                        let delta = last - first
                        metric("起始", formatted(first))
                        Divider().frame(height: 26)
                        metric("结束", formatted(last))
                        Divider().frame(height: 26)
                        metric("时段累计", delta >= 0 ? formatted(delta) : "表计重置", highlight: delta >= 0)
                        Divider().frame(height: 26)
                        metric("平均", formatted(avgVal))
                    } else {
                        metric("最新", formatted(last), highlight: true)
                        Divider().frame(height: 26)
                        metric(peakTimeText.isEmpty ? "最大" : "峰值 \(peakTimeText)", formatted(maxVal))
                        Divider().frame(height: 26)
                        metric("最小", formatted(minVal))
                        Divider().frame(height: 26)
                        metric("平均", formatted(avgVal))
                    }
                }
                .padding(.vertical, 6)
            }

            if activeLimit != nil {
                Divider().opacity(0.6)
                if dynamicTypeSize >= .xxLarge {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Image(systemName: metrics.exceededCount > 0 ? "exclamationmark.triangle.fill" : "checkmark.seal.fill")
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(metrics.exceededCount > 0 ? C.dangerRed : C.okGreen)
                            Text("达标率 \(metrics.formattedRate)")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundColor(metrics.exceededCount > 0 ? C.dangerRed : C.okGreen)
                        }
                        if metrics.exceededCount > 0 {
                            Text("超标 \(metrics.exceededCount) 次（\(metrics.episodeCount) 段）· 累计约 \(metrics.formattedDuration)")
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(C.sub)
                        } else {
                            Text("全时段 \(metrics.sampleCount) 个采样点全部达标")
                                .font(.caption2)
                                .foregroundColor(C.sub)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                } else {
                    HStack(spacing: 8) {
                        HStack(spacing: 4) {
                            Image(systemName: metrics.exceededCount > 0 ? "exclamationmark.triangle.fill" : "checkmark.seal.fill")
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(metrics.exceededCount > 0 ? C.dangerRed : C.okGreen)
                            Text("达标率 \(metrics.formattedRate)")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundColor(metrics.exceededCount > 0 ? C.dangerRed : C.okGreen)
                        }
                        Spacer(minLength: 4)
                        if metrics.exceededCount > 0 {
                            Text("超标 \(metrics.exceededCount)次 · \(metrics.formattedDuration)")
                                .font(.caption2.weight(.medium).monospacedDigit())
                                .foregroundColor(C.dangerRed)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        } else {
                            Text("共 \(metrics.sampleCount) 点全达标")
                                .font(.caption2)
                                .foregroundColor(C.sub)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
            } else if let onConfigureLimit {
                Divider().opacity(0.6)
                Button {
                    Haptics.selection()
                    onConfigureLimit()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(C.barAccent)
                        Text("未设限值 · 点此配置警戒线统计达标率")
                            .font(.caption2.weight(.medium))
                            .foregroundColor(C.sub)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                        Spacer(minLength: 4)
                        Text("去设置")
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundColor(C.barAccent)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .background(C.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(C.cardHairline, lineWidth: 0.6))
    }

    private func metric(_ title: String, _ value: String, highlight: Bool = false, customColor: Color? = nil) -> some View {
        VStack(spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundColor(C.sub)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(value)
                .font(.system(size: 13, weight: (highlight || customColor != nil) ? .semibold : .regular))
                .monospacedDigit()
                .foregroundColor(customColor ?? (highlight ? C.barAccent : C.text))
                .lineLimit(1)
                .minimumScaleFactor(0.72)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 4)
    }
}

enum HistoryChartMath {
    static let axisShortTime = PointHistoryScreen.lockedFormatter("HH:mm")
    static let axisDateTime = PointHistoryScreen.lockedFormatter("MM-dd HH:mm")
    static let axisDay = PointHistoryScreen.lockedFormatter("MM-dd")
    static let readingDate = PointHistoryScreen.lockedFormatter("yyyy-MM-dd HH:mm:ss")

    struct AxisRange: Equatable {
        let bottom: Double
        let top: Double
        let steps: Int
        var step: Double {
            guard steps > 0 else { return max(1e-9, top - bottom) }
            return (top - bottom) / Double(steps)
        }
    }

    static func formatTimeTick(_ date: Date, duration: TimeInterval) -> String {
        if duration <= 3600 * 18 {
            return axisShortTime.string(from: date)
        } else if duration <= 86_400 * 4 {
            return axisDateTime.string(from: date)
        } else {
            return axisDay.string(from: date)
        }
    }

    static func plotRect(_ size: CGSize, leftMargin: CGFloat, rightMargin: CGFloat) -> CGRect {
        CGRect(x: leftMargin, y: 26,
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

    static func visibleTimeBounds(fullFirst: Date, fullLast: Date, zoomScale: CGFloat, panFraction: Double) -> (first: Date, last: Date) {
        let total = fullLast.timeIntervalSince(fullFirst)
        guard total > 0, zoomScale > 1.01 else { return (fullFirst, fullLast) }
        let visibleDuration = total / Double(zoomScale)
        let maxShift = max(0, total - visibleDuration)
        let start = fullFirst.addingTimeInterval(maxShift * min(1, max(0, panFraction)))
        return (start, start.addingTimeInterval(visibleDuration))
    }

    static func niceStep(_ rawStep: Double) -> Double {
        guard rawStep.isFinite, rawStep > 0 else { return 1.0 }
        let safe = min(1e15, max(rawStep, 1e-9))
        let exponent = floor(log10(safe))
        guard exponent.isFinite else { return 1.0 }
        let power = pow(10, exponent)
        guard power.isFinite, power > 0 else { return 1.0 }
        let fraction = safe / power
        let niceFraction: Double
        if fraction <= 1.0 { niceFraction = 1.0 }
        else if fraction <= 2.0 { niceFraction = 2.0 }
        else if fraction <= 2.5 { niceFraction = 2.5 }
        else if fraction <= 5.0 { niceFraction = 5.0 }
        else { niceFraction = 10.0 }
        let result = niceFraction * power
        return (result.isFinite && result > 0) ? result : 1.0
    }

    static func computeRange(
        minVal: Double,
        maxVal: Double,
        isPH: Bool,
        includeLimit: SCADALimitRange?,
        fixedSteps: Int? = nil
    ) -> AxisRange {
        let safeMin = minVal.isFinite ? minVal : 0
        let safeMax = maxVal.isFinite ? maxVal : safeMin + 1
        var loVal = min(safeMin, safeMax)
        var hiVal = max(safeMin, safeMax)
        if let u = includeLimit?.upper, u.isFinite { loVal = min(loVal, u); hiVal = max(hiVal, u) }
        if let l = includeLimit?.lower, l.isFinite { loVal = min(loVal, l); hiVal = max(hiVal, l) }
        if isPH && loVal >= 0 && hiVal <= 14 && fixedSteps == nil {
            return AxisRange(bottom: 0, top: 14, steps: 7)
        }
        let span = max(0, hiVal - loVal)
        let magnitude = max(abs(hiVal), abs(loVal))
        let topHeadroom = max(span * 0.08, magnitude * 0.025, span > 0 ? span * 0.05 : (magnitude > 0 ? magnitude * 0.08 : 0.1))
        let low: Double
        let high: Double
        if loVal > 0 && span < hiVal * 0.5 {
            let pad = span > 0 ? span * 0.14 : max(abs(loVal) * 0.06, 1e-4)
            low = max(0, loVal - pad)
            high = hiVal + pad
        } else {
            let hasLowerLimit = includeLimit?.lower != nil
            low = loVal < 0 ? (loVal - topHeadroom) : (hasLowerLimit ? max(0, loVal - topHeadroom) : min(0, loVal))
            high = max(hiVal + topHeadroom, low + max(1e-6, magnitude * 1e-4))
        }
        let targetSteps = max(2, fixedSteps ?? 5)
        var step = niceStep((high - low) / Double(targetSteps))
        var bottom = floor(low / step) * step
        if let fixedSteps {
            let clampedFixed = max(2, min(10, fixedSteps))
            for _ in 0..<6 {
                if bottom + step * Double(clampedFixed) >= high - step * 1e-6 {
                    break
                }
                let nextRaw = max(step * 1.25, (high - bottom) / Double(clampedFixed))
                step = niceStep(nextRaw)
                bottom = floor(low / step) * step
            }
            let top = bottom + step * Double(clampedFixed)
            return AxisRange(bottom: bottom, top: max(top, bottom + step), steps: clampedFixed)
        }
        let rawTop = ceil(high / step) * step
        let top = max(rawTop, bottom + step)
        let stepsFloat = (top - bottom) / step
        let computedSteps = stepsFloat.isFinite ? Int(max(2.0, min(8.0, stepsFloat.rounded()))) : 5
        return AxisRange(bottom: bottom, top: top, steps: computedSteps)
    }

    static func axisRange(for series: ChartSeries, includeLimit: SCADALimitRange?, fixedSteps: Int? = nil) -> AxisRange {
        var minVal = Double.infinity
        var maxVal = -Double.infinity
        for s in series.samples where s.value.isFinite {
            if s.value < minVal { minVal = s.value }
            if s.value > maxVal { maxVal = s.value }
        }
        if !minVal.isFinite || !maxVal.isFinite { minVal = 0; maxVal = 1 }
        return computeRange(minVal: minVal, maxVal: maxVal, isPH: SCADALimitPresets.isPHName(series.name), includeLimit: includeLimit, fixedSteps: fixedSteps)
    }

    static func sharedAxisRange(in seriesList: [ChartSeries], limit: SCADALimitRange?) -> AxisRange {
        var minVal = Double.infinity
        var maxVal = -Double.infinity
        var allPH = !seriesList.isEmpty
        for series in seriesList {
            if allPH && !SCADALimitPresets.isPHName(series.name) { allPH = false }
            for s in series.samples where s.value.isFinite {
                if s.value < minVal { minVal = s.value }
                if s.value > maxVal { maxVal = s.value }
            }
        }
        if !minVal.isFinite || !maxVal.isFinite { minVal = 0; maxVal = 1 }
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

    static func formatAxisValue(_ value: Double, step: Double? = nil) -> String {
        guard value.isFinite else { return "0" }
        let absVal = abs(value)
        if absVal < 1e-9 { return "0" }
        let posix = Locale(identifier: "en_US_POSIX")
        func trim(_ s: String) -> String {
            guard s.contains(".") else { return s }
            var out = s
            while out.hasSuffix("0") { out.removeLast() }
            if out.hasSuffix(".") { out.removeLast() }
            return out
        }
        func decimals(for scaledStep: Double?, defaultDecimals: Int, maxDecimals: Int) -> Int {
            guard let s = scaledStep, s.isFinite, s > 0 else { return defaultDecimals }
            if s >= 1.0 { return 0 }
            let rawNeeded = ceil(-log10(s))
            guard rawNeeded.isFinite else { return maxDecimals }
            let needed = Int(max(0.0, min(Double(maxDecimals), rawNeeded)))
            return min(maxDecimals, max(defaultDecimals, needed))
        }
        if absVal >= 100_000_000, (step ?? 100_000_000) >= 10_000 {
            let scaled = value / 100_000_000
            let d = decimals(for: step.map { $0 / 100_000_000 }, defaultDecimals: abs(scaled) >= 10 ? 1 : 2, maxDecimals: 3)
            return trim(String(format: "%.\(d)f", locale: posix, scaled)) + "亿"
        }
        if absVal >= 10_000, (step ?? 10_000) >= 10 {
            let scaled = value / 10_000
            let d = decimals(for: step.map { $0 / 10_000 }, defaultDecimals: abs(scaled) >= 100 ? 0 : 1, maxDecimals: 3)
            return trim(String(format: "%.\(d)f", locale: posix, scaled)) + "万"
        }
        if absVal >= 1_000 {
            let d = decimals(for: step, defaultDecimals: 0, maxDecimals: 1)
            return trim(String(format: "%.\(d)f", locale: posix, value))
        }
        if absVal >= 10 {
            let d = decimals(for: step, defaultDecimals: 1, maxDecimals: 2)
            return trim(String(format: "%.\(d)f", locale: posix, value))
        }
        if absVal >= 0.001 {
            let d = decimals(for: step, defaultDecimals: absVal >= 0.01 ? 2 : 3, maxDecimals: 4)
            return trim(String(format: "%.\(d)f", locale: posix, value))
        }
        return String(format: "%.3g", locale: posix, value)
    }

    static func nearestSample(in list: [HistorySample], to time: Date, within visibleRange: Range<Int>? = nil) -> HistorySample? {
        guard !list.isEmpty else { return nil }
        let loBound = visibleRange.map { max(0, min($0.lowerBound, list.count - 1)) } ?? 0
        let hiBound = visibleRange.map { max(loBound, min($0.upperBound - 1, list.count - 1)) } ?? (list.count - 1)
        var low = loBound
        var high = hiBound
        while low < high {
            let mid = (low + high) / 2
            if list[mid].time < time { low = mid + 1 }
            else { high = mid }
        }
        if low > loBound {
            let prev = list[low - 1]
            let curr = list[low]
            return abs(prev.time.timeIntervalSince(time)) <= abs(curr.time.timeIntervalSince(time)) ? prev : curr
        }
        return list[low]
    }

    /// Time-column M4 decimation (first / min / max / last per pixel column), preserving exact boundary indices `startIdx` and `endIdx`.
    static func decimateM4(
        samples list: [HistorySample],
        startIdx: Int,
        endIdx: Int,
        first: Date,
        duration: TimeInterval,
        columns: Int
    ) -> [Int] {
        guard startIdx <= endIdx, startIdx >= 0, endIdx < list.count else { return [] }
        let count = endIdx - startIdx + 1
        let safeCols = max(32, columns)
        guard duration > 0, count > safeCols * 4 else {
            return Array(startIdx...endIdx)
        }
        var out: [Int] = []
        out.reserveCapacity(safeCols * 4 + 4)
        var lastAdded = -1
        func appendUnique(_ idx: Int) {
            if idx != lastAdded {
                out.append(idx)
                lastAdded = idx
            }
        }
        appendUnique(startIdx)
        let innerStart = startIdx + 1
        let innerEnd = endIdx - 1
        if innerStart <= innerEnd {
            var bucketFirst = Array(repeating: -1, count: safeCols)
            var bucketLast = Array(repeating: -1, count: safeCols)
            var bucketMin = Array(repeating: -1, count: safeCols)
            var bucketMax = Array(repeating: -1, count: safeCols)
            for i in innerStart...innerEnd {
                let rawFrac = list[i].time.timeIntervalSince(first) / duration
                let frac = rawFrac.isFinite ? max(0.0, min(0.999999, rawFrac)) : 0.0
                let rawCol = Int(floor(frac * Double(safeCols)))
                let col = min(safeCols - 1, max(0, rawCol))
                if bucketFirst[col] == -1 {
                    bucketFirst[col] = i
                    bucketLast[col] = i
                    bucketMin[col] = i
                    bucketMax[col] = i
                } else {
                    bucketLast[col] = i
                    if list[i].value < list[bucketMin[col]].value { bucketMin[col] = i }
                    if list[i].value > list[bucketMax[col]].value { bucketMax[col] = i }
                }
            }
            for col in 0..<safeCols {
                let f = bucketFirst[col]
                guard f != -1 else { continue }
                let mn = bucketMin[col]
                let mx = bucketMax[col]
                let l = bucketLast[col]
                var picks = [f]
                if mn != f { picks.append(mn) }
                if mx != f && mx != mn { picks.append(mx) }
                if l != f && l != mn && l != mx { picks.append(l) }
                picks.sort()
                for idx in picks { appendUnique(idx) }
            }
        }
        appendUnique(endIdx)
        return out
    }
}

/// 预计算图表的坐标范围与边距，彻底消除 120Hz 十字光标拖动期间的 O(N) 扫描。
private struct ChartPreparedMetrics: Equatable {
    let fullFirst: Date
    let fullLast: Date
    let sharedRange: HistoryChartMath.AxisRange
    let primaryRange: HistoryChartMath.AxisRange
    let secondarySeriesID: String?
    let secondaryRange: HistoryChartMath.AxisRange?
    let perSeriesRanges: [String: HistoryChartMath.AxisRange]
    let leftMargin: CGFloat
    let rightMargin: CGFloat

    var hasRightAxis: Bool { secondaryRange != nil }

    static func build(seriesList: [ChartSeries], independentAxes: Bool, limit: SCADALimitRange?) -> ChartPreparedMetrics {
        let (fullFirst, fullLast) = HistoryChartMath.fullTimeBounds(in: seriesList)
        let shared = HistoryChartMath.sharedAxisRange(in: seriesList, limit: limit)
        let primary: HistoryChartMath.AxisRange = {
            if independentAxes, let firstSeries = seriesList.first {
                return HistoryChartMath.axisRange(for: firstSeries, includeLimit: limit)
            }
            return shared
        }()
        let overlaySeries = independentAxes ? Array(seriesList.dropFirst().filter { !$0.samples.isEmpty }) : []
        let secSeries = overlaySeries.first
        let secondary: HistoryChartMath.AxisRange? = {
            guard !overlaySeries.isEmpty else { return nil }
            if overlaySeries.count == 1, let only = overlaySeries.first {
                return HistoryChartMath.axisRange(for: only, includeLimit: nil, fixedSteps: primary.steps)
            }
            // Share right Y-axis honestly across all overlay series so no 3rd curve scales against an invisible axis
            var lo = Double.infinity
            var hi = -Double.infinity
            for s in overlaySeries {
                for p in s.samples where p.value.isFinite {
                    lo = min(lo, p.value)
                    hi = max(hi, p.value)
                }
            }
            guard lo.isFinite, hi.isFinite else { return nil }
            let combined = ChartSeries(
                id: "__secondary__",
                name: "",
                color: secSeries?.color ?? .blue,
                samples: [HistorySample(time: fullFirst, value: lo), HistorySample(time: fullLast, value: hi)],
                isPrimary: false,
                seriesIndex: 1
            )
            return HistoryChartMath.axisRange(for: combined, includeLimit: nil, fixedSteps: primary.steps)
        }()
        var map: [String: HistoryChartMath.AxisRange] = [:]
        for series in seriesList {
            if series.isPrimary {
                map[series.id] = primary
            } else if independentAxes, let secondary {
                map[series.id] = secondary
            } else {
                map[series.id] = shared
            }
        }

        func marginFor(_ range: HistoryChartMath.AxisRange) -> CGFloat {
            let font = UIFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
            let attrs: [NSAttributedString.Key: Any] = [.font: font]
            var maxWidth: CGFloat = 24
            for i in 0...range.steps {
                let val = range.bottom + range.step * Double(i)
                let txt = HistoryChartMath.formatAxisValue(val, step: range.step) as NSString
                maxWidth = max(maxWidth, ceil(txt.size(withAttributes: attrs).width))
            }
            return min(78, max(46, maxWidth + 12))
        }

        let leftMargin = marginFor(primary)
        let rightMargin: CGFloat = secondary.map(marginFor) ?? 14

        return ChartPreparedMetrics(
            fullFirst: fullFirst,
            fullLast: fullLast,
            sharedRange: shared,
            primaryRange: primary,
            secondarySeriesID: secSeries?.id,
            secondaryRange: secondary,
            perSeriesRanges: map,
            leftMargin: leftMargin,
            rightMargin: rightMargin
        )
    }

    func range(for series: ChartSeries) -> HistoryChartMath.AxisRange {
        perSeriesRanges[series.id] ?? sharedRange
    }
}

/// 静态曲线层（Equatable 隔离）：拖动十字光标 120Hz 查值时零重绘、零 O(N) 数组比较。
private struct StaticHistoryChartCanvas: View, Equatable {
    let dataRevision: Int
    let seriesList: [ChartSeries]
    let metrics: ChartPreparedMetrics
    let independentAxes: Bool
    let limit: SCADALimitRange?
    let zoomScale: CGFloat
    let panFraction: Double
    let colorScheme: ColorScheme

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.dataRevision == rhs.dataRevision
            && lhs.metrics == rhs.metrics
            && lhs.independentAxes == rhs.independentAxes
            && lhs.limit == rhs.limit
            && lhs.zoomScale == rhs.zoomScale
            && lhs.panFraction == rhs.panFraction
            && lhs.colorScheme == rhs.colorScheme
    }

    private var secondarySeries: ChartSeries? {
        guard let secID = metrics.secondarySeriesID else { return nil }
        return seriesList.first { $0.id == secID }
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let gridColor = isDark ? Color.white.opacity(0.14) : Color.gray.opacity(0.24)
        let axisColor = isDark ? Color.white.opacity(0.28) : Color.gray.opacity(0.45)
        let primaryRange = metrics.primaryRange
        let secondaryRange = metrics.secondaryRange
        let hasRightAxis = metrics.hasRightAxis

        Canvas { context, size in
            let plot = HistoryChartMath.plotRect(size, leftMargin: metrics.leftMargin, rightMargin: metrics.rightMargin)
            let (first, last) = HistoryChartMath.visibleTimeBounds(
                fullFirst: metrics.fullFirst,
                fullLast: metrics.fullLast,
                zoomScale: zoomScale,
                panFraction: panFraction
            )
            let duration = last.timeIntervalSince(first)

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
                    Text(HistoryChartMath.formatAxisValue(leftVal, step: primaryRange.step))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundColor(seriesList.count > 1 && independentAxes ? seriesList[0].color : C.sub),
                    at: CGPoint(x: plot.minX - 5, y: y),
                    anchor: .trailing
                )
                if let sec = secondaryRange, let secSeries = secondarySeries {
                    let rightVal = sec.bottom + (sec.top - sec.bottom) * fraction
                    context.draw(
                        Text(HistoryChartMath.formatAxisValue(rightVal, step: sec.step))
                            .font(.system(size: 10).monospacedDigit())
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

            // Time X-axis labels (1-point centered; measured spacing guarantees zero overlap between edge & interior ticks)
            if duration == 0 {
                context.draw(
                    Text(HistoryChartMath.axisDateTime.string(from: first)).font(.system(size: 9.5).monospacedDigit()).foregroundColor(C.sub),
                    at: CGPoint(x: plot.midX, y: plot.maxY + 4),
                    anchor: .top
                )
            } else {
                let sampleTick = HistoryChartMath.formatTimeTick(first, duration: duration)
                let sampleResolved = context.resolve(
                    Text(sampleTick).font(.system(size: 9.5).monospacedDigit()).foregroundColor(C.sub)
                )
                let measuredWidth = sampleResolved.measure(in: CGSize(width: 240, height: 24)).width
                // Tick 0 (.topLeading) extends +w inward while tick 1 (.top) extends -w/2, requiring >= 1.5*w + gap.
                let minSpacing = max(sampleTick.count > 6 ? 114 : 68, measuredWidth * 1.55 + 12)
                let rawCount = floor(plot.width / max(1, minSpacing))
                let labelCount = rawCount.isFinite ? Int(max(1.0, min(4.0, rawCount))) : 1
                var lastRightX = -CGFloat.greatestFiniteMagnitude
                for index in 0...labelCount {
                    let fraction = Double(index) / Double(labelCount)
                    let time = first.addingTimeInterval(duration * fraction)
                    let x = plot.minX + plot.width * fraction
                    let anchor: UnitPoint = index == 0 ? .topLeading : index == labelCount ? .topTrailing : .top
                    let tickResolved = context.resolve(
                        Text(HistoryChartMath.formatTimeTick(time, duration: duration))
                            .font(.system(size: 9.5).monospacedDigit())
                            .foregroundColor(C.sub)
                    )
                    let tickW = tickResolved.measure(in: CGSize(width: 240, height: 24)).width
                    let leftX: CGFloat = index == 0 ? x : (index == labelCount ? x - tickW : x - tickW * 0.5)
                    let rightX = leftX + tickW
                    if index > 0 && index < labelCount && leftX < lastRightX + 8 {
                        continue
                    }
                    if index == labelCount && leftX < lastRightX + 6 {
                        continue
                    }
                    context.draw(
                        tickResolved,
                        at: CGPoint(x: x, y: plot.maxY + 4),
                        anchor: anchor
                    )
                    lastRightX = rightX
                }
            }

            // Draw GB / Custom threshold dashed reference lines (badges rendered after curves so lines never cover labels)
            var limitLines: [(value: Double, label: String, isLower: Bool)] = []
            if let upper = limit?.upper, upper.isFinite {
                limitLines.append((upper, "上限 \(PlantReadingValue.displayValue(String(upper)))", false))
            }
            if let lower = limit?.lower, lower.isFinite {
                limitLines.append((lower, "下限 \(PlantReadingValue.displayValue(String(lower)))", true))
            }
            var pendingLimitBadges: [(y: CGFloat, label: String, isLower: Bool)] = []
            for item in limitLines {
                let norm = (item.value - primaryRange.bottom) / max(1e-9, primaryRange.top - primaryRange.bottom)
                guard norm >= 0 && norm <= 1 else { continue }
                let y = plot.maxY - plot.height * norm
                var dash = Path()
                dash.move(to: CGPoint(x: plot.minX, y: y))
                dash.addLine(to: CGPoint(x: plot.maxX, y: y))
                context.stroke(dash, with: .color(C.dangerRed.opacity(0.85)),
                               style: StrokeStyle(lineWidth: 1.1, dash: [5, 3]))
                pendingLimitBadges.append((y, item.label, item.isLower))
            }

            // Draw all curves inside clipped plot area
            context.drawLayer { layer in
                layer.clip(to: Path(plot.insetBy(dx: -1, dy: -2)))

                // Draw overlay series first, primary on top
                let orderedSeries = seriesList.filter { !$0.isPrimary } + seriesList.filter(\.isPrimary)
                for series in orderedSeries {
                    guard !series.samples.isEmpty else { continue }
                    let range = metrics.range(for: series)
                    let ySpan = max(1e-9, range.top - range.bottom)

                    let list = series.samples
                    let loIdx = HistoryChartMath.lowerBoundIndex(in: list, for: first)
                    let hiIdx = HistoryChartMath.upperBoundIndex(in: list, for: last)
                    let startIdx = max(0, min(loIdx - 1, list.count - 1))
                    let endIdx = max(startIdx, min(list.count - 1, hiIdx))
                    let indices = HistoryChartMath.decimateM4(
                        samples: list,
                        startIdx: startIdx,
                        endIdx: endIdx,
                        first: first,
                        duration: duration,
                        columns: max(48, Int(plot.width * 0.75))
                    )
                    var points: [(CGPoint, Double)] = []
                    points.reserveCapacity(indices.count)
                    for idx in indices {
                        let sample = list[idx]
                        let frac = duration > 0 ? sample.time.timeIntervalSince(first) / duration : 0.5
                        let x = plot.minX + plot.width * frac
                        let y = plot.maxY - plot.height * ((sample.value - range.bottom) / ySpan)
                        if x.isFinite && y.isFinite {
                            points.append((CGPoint(x: x, y: y), sample.value))
                        }
                    }
                    guard let firstPt = points.first, let lastPt = points.last else { continue }

                    var line = Path()
                    for (i, item) in points.enumerated() {
                        if i == 0 { line.move(to: item.0) } else { line.addLine(to: item.0) }
                    }

                    // Subtle gradient area under primary curve in single-series mode
                    if series.isPrimary && seriesList.count == 1 && points.count >= 2 {
                        var area = line
                        area.addLine(to: CGPoint(x: lastPt.0.x, y: plot.maxY))
                        area.addLine(to: CGPoint(x: firstPt.0.x, y: plot.maxY))
                        area.closeSubpath()
                        layer.fill(
                            area,
                            with: .linearGradient(
                                Gradient(stops: [
                                    .init(color: series.color.opacity(0.22), location: 0),
                                    .init(color: series.color.opacity(0.06), location: 0.65),
                                    .init(color: series.color.opacity(0.0), location: 1)
                                ]),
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
                                 style: StrokeStyle(lineWidth: series.isPrimary ? 2.2 : 1.7, lineCap: .round, lineJoin: .round, dash: seriesDash))

                    // Exact clipped crimson shading & stroke ONLY in out-of-limit bands (zero bleed into compliant zone)
                    if series.isPrimary, let limit, points.count >= 2 {
                        if let upper = limit.upper, upper.isFinite {
                            let yUpper = plot.maxY - plot.height * ((upper - range.bottom) / ySpan)
                            if yUpper > plot.minY - 2 {
                                let clipRect = CGRect(x: plot.minX - 2, y: plot.minY - 4,
                                                      width: plot.width + 4, height: max(0, yUpper - (plot.minY - 4)))
                                layer.drawLayer { exc in
                                    exc.clip(to: Path(clipRect))
                                    var excArea = line
                                    excArea.addLine(to: CGPoint(x: lastPt.0.x, y: yUpper))
                                    excArea.addLine(to: CGPoint(x: firstPt.0.x, y: yUpper))
                                    excArea.closeSubpath()
                                    exc.fill(excArea, with: .color(C.dangerRed.opacity(0.16)))
                                    exc.stroke(line, with: .color(C.dangerRed),
                                               style: StrokeStyle(lineWidth: 2.7, lineCap: .round, lineJoin: .round))
                                }
                            }
                        }
                        if let lower = limit.lower, lower.isFinite {
                            let yLower = plot.maxY - plot.height * ((lower - range.bottom) / ySpan)
                            if yLower < plot.maxY + 2 {
                                let clipRect = CGRect(x: plot.minX - 2, y: yLower,
                                                      width: plot.width + 4, height: max(0, (plot.maxY + 4) - yLower))
                                layer.drawLayer { exc in
                                    exc.clip(to: Path(clipRect))
                                    var excArea = line
                                    excArea.addLine(to: CGPoint(x: lastPt.0.x, y: yLower))
                                    excArea.addLine(to: CGPoint(x: firstPt.0.x, y: yLower))
                                    excArea.closeSubpath()
                                    exc.fill(excArea, with: .color(C.dangerRed.opacity(0.16)))
                                    exc.stroke(line, with: .color(C.dangerRed),
                                               style: StrokeStyle(lineWidth: 2.7, lineCap: .round, lineJoin: .round))
                                }
                            }
                        }
                    }

                    if points.count == 1 {
                        let p = firstPt.0
                        let isBad = series.isPrimary && (limit?.isExceeded(by: firstPt.1) == true)
                        layer.fill(Path(ellipseIn: CGRect(x: p.x - 3.5, y: p.y - 3.5, width: 7, height: 7)),
                                   with: .color(isBad ? C.dangerRed : series.color))
                    }
                }
            }

            // Draw threshold pill badges on top of curves with bottom-edge upward flip
            var drawnLabelYs: [CGFloat] = []
            for badge in pendingLimitBadges {
                var labelY: CGFloat
                if badge.isLower {
                    labelY = (badge.y + 16 > plot.maxY) ? max(plot.minY + 9, badge.y - 9) : (badge.y + 9)
                } else {
                    labelY = (badge.y - 16 < plot.minY) ? min(plot.maxY - 9, badge.y + 9) : (badge.y - 9)
                }
                if let prevY = drawnLabelYs.first(where: { abs($0 - labelY) < 16 }) {
                    labelY = badge.isLower
                        ? min(plot.maxY - 9, prevY + 18)
                        : max(plot.minY + 9, prevY - 18)
                }
                drawnLabelYs.append(labelY)
                let tag = Text(badge.label).font(.system(size: 9.5, weight: .semibold)).foregroundColor(C.dangerRed)
                let resolved = context.resolve(tag)
                let tagSize = resolved.measure(in: CGSize(width: plot.width, height: 20))
                let pillRect = CGRect(
                    x: plot.maxX - tagSize.width - 10,
                    y: labelY - tagSize.height / 2 - 2,
                    width: tagSize.width + 8,
                    height: tagSize.height + 4
                )
                context.fill(Path(roundedRect: pillRect, cornerRadius: 4), with: .color(C.surface.opacity(0.92)))
                context.stroke(Path(roundedRect: pillRect, cornerRadius: 4), with: .color(C.dangerRed.opacity(0.28)), lineWidth: 0.5)
                context.draw(resolved, at: CGPoint(x: plot.maxX - 6, y: labelY), anchor: .trailing)
            }
        }
    }
}

private struct HistoryChart: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let seriesList: [ChartSeries]
    let primaryUnit: String
    let independentAxes: Bool
    let limit: SCADALimitRange?

    @State private var selectedTime: Date?
    @State private var dragStartedSelectedTime: Date?
    @State private var isScrubbingChart = false
    @State private var committedZoomScale: CGFloat = 1.0
    @State private var panFraction: Double = 0.5 // 0 = leftmost, 0.5 = center, 1 = rightmost of zoomed window
    @State private var cachedMetrics: ChartPreparedMetrics?
    @State private var cachedMetricsKey: String = ""
    @State private var dataRevision: Int = 0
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

    private var metricsCacheKey: String {
        let seriesSig = seriesList.map { s in
            let firstT = s.samples.first?.time.timeIntervalSince1970 ?? 0
            let lastT = s.samples.last?.time.timeIntervalSince1970 ?? 0
            let lastV = s.samples.last?.value ?? 0
            return "\(s.id):\(s.samples.count):\(firstT):\(lastT):\(lastV)"
        }.joined(separator: "|")
        let loStr = limit?.lower.map { "\($0)" } ?? "n"
        let hiStr = limit?.upper.map { "\($0)" } ?? "n"
        let limSig = "\(loStr):\(hiStr)"
        return "\(seriesSig)#\(independentAxes)#\(limSig)"
    }

    private var resolvedMetrics: ChartPreparedMetrics {
        if let cachedMetrics, cachedMetricsKey == metricsCacheKey {
            return cachedMetrics
        }
        return ChartPreparedMetrics.build(seriesList: seriesList, independentAxes: independentAxes, limit: limit)
    }

    private var panStep: Double {
        min(0.5, max(0.08, 0.65 / Double(effectiveZoomScale)))
    }

    private func selectTime(at location: CGPoint, in size: CGSize, metrics: ChartPreparedMetrics) {
        let (first, last) = HistoryChartMath.visibleTimeBounds(
            fullFirst: metrics.fullFirst,
            fullLast: metrics.fullLast,
            zoomScale: effectiveZoomScale,
            panFraction: panFraction
        )
        let duration = last.timeIntervalSince(first)
        let plot = HistoryChartMath.plotRect(size, leftMargin: metrics.leftMargin, rightMargin: metrics.rightMargin)
        let fraction = min(1, max(0, (location.x - plot.minX) / plot.width))
        let targetTime = first.addingTimeInterval(duration * fraction)
        let lo = HistoryChartMath.lowerBoundIndex(in: primarySamples, for: first)
        let hi = HistoryChartMath.upperBoundIndex(in: primarySamples, for: last)
        let visibleSlice: Range<Int>? = lo < hi ? (lo..<hi) : nil
        if let snapped = HistoryChartMath.nearestSample(in: primarySamples, to: targetTime, within: visibleSlice) {
            selectedTime = snapped.time
        } else {
            selectedTime = targetTime
        }
    }

    private func handleTap(at location: CGPoint, in size: CGSize, metrics: ChartPreparedMetrics) {
        guard !isPinching else { return }
        let previous = selectedTime
        selectTime(at: location, in: size, metrics: metrics)
        if let prev = previous, let curr = selectedTime, abs(curr.timeIntervalSince(prev)) < 1.0 {
            selectedTime = nil
        } else if selectedTime != nil {
            Haptics.selection()
        }
    }

    private func markerPath(center: CGPoint, radius: CGFloat, seriesIndex: Int) -> Path {
        switch seriesIndex {
        case 0:
            return Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        case 1:
            var p = Path()
            p.move(to: CGPoint(x: center.x, y: center.y - radius * 1.15))
            p.addLine(to: CGPoint(x: center.x + radius * 1.15, y: center.y))
            p.addLine(to: CGPoint(x: center.x, y: center.y + radius * 1.15))
            p.addLine(to: CGPoint(x: center.x - radius * 1.15, y: center.y))
            p.closeSubpath()
            return p
        default:
            return Path(roundedRect: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2), cornerRadius: 1.5)
        }
    }

    var body: some View {
        let currentKey = metricsCacheKey
        let metrics = resolvedMetrics
        ZStack(alignment: .topTrailing) {
            StaticHistoryChartCanvas(
                dataRevision: currentKey.hashValue,
                seriesList: seriesList,
                metrics: metrics,
                independentAxes: independentAxes,
                limit: limit,
                zoomScale: effectiveZoomScale,
                panFraction: panFraction,
                colorScheme: colorScheme
            )
            .equatable()
            .task(id: currentKey) {
                guard cachedMetricsKey != currentKey else { return }
                cachedMetrics = metrics
                cachedMetricsKey = currentKey
            }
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
                // Lightweight 120Hz crosshair & multi-series SCADA HUD layer (zero O(N) scans!)
                if let activeTime = selectedTime {
                    Canvas { context, size in
                        let plot = HistoryChartMath.plotRect(size, leftMargin: metrics.leftMargin, rightMargin: metrics.rightMargin)
                        let (first, last) = HistoryChartMath.visibleTimeBounds(
                            fullFirst: metrics.fullFirst,
                            fullLast: metrics.fullLast,
                            zoomScale: effectiveZoomScale,
                            panFraction: panFraction
                        )
                        let duration = last.timeIntervalSince(first)
                        let frac = duration > 0 ? activeTime.timeIntervalSince(first) / duration : 0.5
                        guard frac >= 0 && frac <= 1 else { return }

                        let x = plot.minX + plot.width * frac
                        var guide = Path()
                        guide.move(to: CGPoint(x: x, y: plot.minY))
                        guide.addLine(to: CGPoint(x: x, y: plot.maxY))
                        context.stroke(guide, with: .color((seriesList.first?.color ?? C.barAccent).opacity(0.55)),
                                       style: StrokeStyle(lineWidth: 1, dash: [3, 3]))

                        let staleTolerance = min(3600.0, max(900.0, duration * 0.08))
                        var hudRows: [(color: Color, seriesIndex: Int, name: String, valueText: String, exceeded: Bool)] = []
                        var anchorY = plot.midY
                        for series in seriesList {
                            guard let sample = HistoryChartMath.nearestSample(in: series.samples, to: activeTime) else { continue }
                            let isStaleOverlay = !series.isPrimary && duration > 0 && abs(sample.time.timeIntervalSince(activeTime)) > staleTolerance
                            if isStaleOverlay {
                                hudRows.append((color: series.color, seriesIndex: series.seriesIndex, name: series.name, valueText: "—", exceeded: false))
                                continue
                            }
                            let range = metrics.range(for: series)
                            let ySpan = max(1e-9, range.top - range.bottom)
                            let sx = duration > 0 ? plot.minX + plot.width * (sample.time.timeIntervalSince(first) / duration) : x
                            let sy = plot.maxY - plot.height * ((sample.value - range.bottom) / ySpan)
                            let exceeded = series.isPrimary && (limit?.isExceeded(by: sample.value) == true)
                            if sx.isFinite && sy.isFinite && sx >= plot.minX - 2 && sx <= plot.maxX + 2 && sy >= plot.minY - 2 && sy <= plot.maxY + 2 {
                                context.fill(markerPath(center: CGPoint(x: sx, y: sy), radius: 4.8, seriesIndex: series.seriesIndex),
                                             with: .color(.white))
                                context.fill(markerPath(center: CGPoint(x: sx, y: sy), radius: 3.4, seriesIndex: series.seriesIndex),
                                             with: .color(exceeded ? C.dangerRed : series.color))
                            }
                            if series.isPrimary && sy.isFinite { anchorY = sy }
                            let rawVal = PlantReadingValue.displayValue(String(sample.value))
                            let displayVal = (series.isPrimary && !primaryUnit.isEmpty) ? "\(rawVal) \(primaryUnit)" : rawVal
                            let hudAccentColor: Color = {
                                if exceeded { return Color(hex: 0xFCA5A5) }
                                switch series.seriesIndex {
                                case 0: return Color(hex: 0x60A5FA)
                                case 1: return Color(hex: 0x2DD4BF)
                                default: return Color(hex: 0xFBBF24)
                                }
                            }()
                            hudRows.append((
                                color: hudAccentColor,
                                seriesIndex: series.seriesIndex,
                                name: series.name,
                                valueText: displayVal,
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
                            var resolvedRows: [(color: Color, seriesIndex: Int, name: GraphicsContext.ResolvedText?, value: GraphicsContext.ResolvedText)] = []
                            for row in hudRows {
                                let shortName = row.name.count > 8 ? String(row.name.prefix(8)) + "…" : row.name
                                let resolvedName = seriesList.count > 1
                                    ? context.resolve(Text(shortName).font(.system(size: 10.5)).foregroundColor(.white.opacity(0.88)))
                                    : nil
                                let resolvedVal = context.resolve(
                                    Text(row.valueText + (row.exceeded ? " 超限" : ""))
                                        .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                                        .foregroundColor(row.exceeded ? Color(hex: 0xFCA5A5) : .white)
                                )
                                let nameW = resolvedName?.measure(in: CGSize(width: 140, height: 20)).width ?? 0
                                let valW = resolvedVal.measure(in: CGSize(width: 160, height: 20)).width
                                let rowW = 24 + nameW + (resolvedName != nil ? 10 : 0) + valW + 10
                                requiredWidth = max(requiredWidth, rowW)
                                resolvedRows.append((row.color, row.seriesIndex, resolvedName, resolvedVal))
                            }
                            let minBoxW: CGFloat = resolvedRows.count > 1 ? 154 : 132
                            let width = min(max(minBoxW, ceil(requiredWidth)), max(minBoxW, size.width - 16))
                            let height: CGFloat = 24 + CGFloat(resolvedRows.count) * rowH + 6
                            let boxX: CGFloat = x + width + 10 <= size.width - 4
                                ? x + 8
                                : max(4, x - width - 8)
                            let rawBoxY: CGFloat = {
                                if resolvedRows.count > 1 {
                                    // Offset multi-series HUD vertically away from primary marker to avoid hiding curves
                                    if anchorY - height - 10 >= plot.minY { return anchorY - height - 10 }
                                    if anchorY + 12 + height <= plot.maxY { return anchorY + 12 }
                                }
                                return anchorY - height / 2
                            }()
                            let boxY = min(max(rawBoxY, plot.minY), max(plot.minY, plot.maxY - height))
                            let box = CGRect(x: boxX, y: boxY, width: width, height: height)
                            context.fill(Path(roundedRect: box, cornerRadius: 8), with: .color(Color.black.opacity(0.84)))
                            context.stroke(Path(roundedRect: box, cornerRadius: 8), with: .color(Color.white.opacity(0.16)), lineWidth: 0.6)

                            context.draw(dateText, at: CGPoint(x: box.minX + 8, y: box.minY + 12), anchor: .leading)
                            for (i, row) in resolvedRows.enumerated() {
                                let ry = box.minY + 28 + CGFloat(i) * rowH
                                context.fill(markerPath(center: CGPoint(x: box.minX + 11, y: ry), radius: 3.1, seriesIndex: row.seriesIndex),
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
                        .modifier(ChartSpatialTapModifier { location in
                            handleTap(at: location, in: proxy.size, metrics: metrics)
                        })
                        .gesture(
                            DragGesture(minimumDistance: 8, coordinateSpace: .local)
                                .onChanged { value in
                                    guard !isPinching else { return }
                                    // Yield vertical drags to enclosing ScrollView on compact screens (iPhone SE / Landscape).
                                    if !isScrubbingChart {
                                        guard abs(value.translation.width) >= abs(value.translation.height) * 0.85 else { return }
                                        isScrubbingChart = true
                                        dragStartedSelectedTime = selectedTime
                                    }
                                    selectTime(at: value.location, in: proxy.size, metrics: metrics)
                                }
                                .onEnded { value in
                                    let wasScrubbing = isScrubbingChart
                                    let prev = dragStartedSelectedTime
                                    isScrubbingChart = false
                                    dragStartedSelectedTime = nil
                                    guard wasScrubbing, !isPinching, let prev else { return }
                                    let travel = hypot(value.translation.width, value.translation.height)
                                    if travel < 10, let curr = selectedTime, curr == prev {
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
                HStack(spacing: 2) {
                    Button {
                        Haptics.selection()
                        panFraction = max(0, panFraction - panStep)
                    } label: {
                        Image(systemName: "chevron.left").font(.caption2.weight(.semibold))
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(panFraction <= 0.01)
                    .accessibilityLabel("向左平移")

                    Button("重置 \(String(format: "%.1f×", locale: Locale(identifier: "en_US_POSIX"), effectiveZoomScale))") {
                        Haptics.selection()
                        if reduceMotion {
                            committedZoomScale = 1.0
                            panFraction = 0.5
                        } else {
                            withAnimation(.easeOut(duration: 0.18)) {
                                committedZoomScale = 1.0
                                panFraction = 0.5
                            }
                        }
                    }
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 4)
                    .frame(height: 28)

                    Button {
                        Haptics.selection()
                        panFraction = min(1, panFraction + panStep)
                    } label: {
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(panFraction >= 0.99)
                    .accessibilityLabel("向右平移")
                }
                .foregroundColor(C.barAccent)
                .padding(.horizontal, 4)
                .frame(height: 28)
                .background(C.surface.opacity(0.92), in: Capsule())
                .overlay(Capsule().strokeBorder(C.cardHairline, lineWidth: 0.6))
                .padding(.top, 4)
                .padding(.trailing, metrics.hasRightAxis ? metrics.rightMargin + 4 : 12)
            }
        }
    }

    private var readingSummary: String {
        guard let activeTime = selectedTime, let sample = HistoryChartMath.nearestSample(in: primarySamples, to: activeTime) else {
            return "\(primarySamples.count) 条历史读数"
        }
        let unitSuffix = primaryUnit.isEmpty ? "" : " " + primaryUnit
        return PlantReadingValue.displayValue(String(sample.value)) + unitSuffix + "，" + HistoryChartMath.readingDate.string(from: sample.time)
    }
}

/// 跨 iOS 15–27 统一坐标单击识别：iOS 16+ 使用原生 SpatialTapGesture，iOS 15 使用不阻断滚动/拖拽的 UITapGestureRecognizer。
private struct ChartSpatialTapModifier: ViewModifier {
    let onTap: (CGPoint) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.simultaneousGesture(
                SpatialTapGesture(coordinateSpace: .local)
                    .onEnded { value in
                        onTap(value.location)
                    }
            )
        } else {
            content.overlay(
                LegacyChartSpatialTapOverlay(onTap: onTap)
            )
        }
    }
}

private struct LegacyChartSpatialTapOverlay: UIViewRepresentable {
    let onTap: (CGPoint) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onTap: onTap) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onTap = onTap
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onTap: (CGPoint) -> Void
        init(onTap: @escaping (CGPoint) -> Void) { self.onTap = onTap }

        @objc func handleTap(_ gr: UITapGestureRecognizer) {
            guard gr.state == .ended, let view = gr.view else { return }
            onTap(gr.location(in: view))
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }
    }
}
