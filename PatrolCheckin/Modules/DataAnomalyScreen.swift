import AudioToolbox
import Foundation
import SwiftUI
import UIKit

// MARK: - 数据异常档案模型（独立落盘于 Application Support，退出账号/切换账号/清理缓存均永久保留）

struct DataAnomalyRecord: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Identifiable, Sendable {
        case flatline = "flatline"
        case exceedance = "exceedance"
        case manual = "manual"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .flatline: return "数据同值"
            case .exceedance: return "数据超标"
            case .manual: return "手工补录"
            }
        }

        var symbol: String {
            switch self {
            case .flatline: return "clock.fill"
            case .exceedance: return "exclamationmark.triangle.fill"
            case .manual: return "square.and.pencil"
            }
        }
    }

    enum Source: String, Codable, Sendable {
        case autoScan = "autoScan"
        case serverAlarm = "serverAlarm"
        case passiveLive = "passiveLive"
        case curveImport = "curveImport"
        case manual = "manual"

        var title: String {
            switch self {
            case .autoScan: return "自动巡检"
            case .serverAlarm: return "平台报警"
            case .passiveLive: return "实时记录"
            case .curveImport: return "曲线导入"
            case .manual: return "人工登记"
            }
        }
    }

    enum Status: String, Codable, CaseIterable, Identifiable, Sendable {
        case pending = "pending"
        case confirmed = "confirmed"
        case falsePositive = "falsePositive"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .pending: return "待核实"
            case .confirmed: return "已确认"
            case .falsePositive: return "已排除"
            }
        }
    }

    let id: String
    let dedupKey: String
    var kind: Kind
    var source: Source
    var status: Status
    var plantID: String
    var plantName: String
    var pointID: String
    var pointName: String
    var unitText: String
    var startedAt: Date {
        didSet {
            if startedAt != oldValue {
                monthKey = Self.monthKey(for: startedAt)
            }
        }
    }
    var endedAt: Date
    var recoveredAt: Date?
    var recoveredValue: String
    var peakNumeric: Double?
    var violatedUpper: Bool
    var detectedAt: Date
    var durationMinutes: Int
    var sampleCount: Int
    var observedValue: String
    var thresholdText: String
    var reason: String
    var operatorName: String
    /// 缓存月度分组键（yyyy-MM，按 Asia/Shanghai），避免 SwiftUI 每次重绘 O(N) 加锁格式化日期
    private(set) var monthKey: String

    init(
        id: String,
        dedupKey: String,
        kind: Kind,
        source: Source,
        status: Status,
        plantID: String,
        plantName: String,
        pointID: String,
        pointName: String,
        unitText: String,
        startedAt: Date,
        endedAt: Date,
        recoveredAt: Date? = nil,
        recoveredValue: String = "",
        peakNumeric: Double? = nil,
        violatedUpper: Bool = true,
        detectedAt: Date,
        durationMinutes: Int,
        sampleCount: Int,
        observedValue: String,
        thresholdText: String,
        reason: String,
        operatorName: String
    ) {
        self.id = id
        self.dedupKey = dedupKey
        self.kind = kind
        self.source = source
        self.status = status
        self.plantID = plantID
        let cleanPlant = plantName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.plantName = cleanPlant == "正在加载…" ? "" : cleanPlant
        self.pointID = pointID
        self.pointName = pointName
        self.unitText = unitText
        self.startedAt = startedAt
        self.endedAt = max(startedAt, endedAt)
        self.recoveredAt = recoveredAt.map { max(startedAt, $0) }
        self.recoveredValue = recoveredValue
        self.peakNumeric = (peakNumeric?.isFinite == true) ? peakNumeric : nil
        self.violatedUpper = violatedUpper
        self.detectedAt = detectedAt
        self.durationMinutes = max(0, durationMinutes)
        self.sampleCount = max(1, sampleCount)
        self.observedValue = observedValue
        self.thresholdText = thresholdText
        self.reason = reason
        self.operatorName = operatorName
        self.monthKey = Self.monthKey(for: startedAt)
    }

    enum CodingKeys: String, CodingKey {
        case id, dedupKey, kind, source, status
        case plantID, plantName, pointID, pointName, unitText
        case startedAt, endedAt, recoveredAt, recoveredValue, peakNumeric, violatedUpper
        case detectedAt, durationMinutes, sampleCount
        case observedValue, thresholdText, reason, operatorName
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        dedupKey = try c.decode(String.self, forKey: .dedupKey)
        kind = try c.decode(Kind.self, forKey: .kind)
        source = try c.decodeIfPresent(Source.self, forKey: .source) ?? .autoScan
        status = try c.decodeIfPresent(Status.self, forKey: .status) ?? .pending
        plantID = try c.decodeIfPresent(String.self, forKey: .plantID) ?? ""
        let rawPlant = try c.decodeIfPresent(String.self, forKey: .plantName) ?? ""
        plantName = rawPlant == "正在加载…" ? "" : rawPlant
        pointID = try c.decodeIfPresent(String.self, forKey: .pointID) ?? ""
        pointName = try c.decodeIfPresent(String.self, forKey: .pointName) ?? ""
        unitText = try c.decodeIfPresent(String.self, forKey: .unitText) ?? ""
        let decodedStart = try c.decode(Date.self, forKey: .startedAt)
        startedAt = decodedStart
        endedAt = max(decodedStart, try c.decode(Date.self, forKey: .endedAt))
        let decodedRec = try c.decodeIfPresent(Date.self, forKey: .recoveredAt)
        recoveredAt = decodedRec.map { max(decodedStart, $0) }
        recoveredValue = try c.decodeIfPresent(String.self, forKey: .recoveredValue) ?? ""
        let rawPeak = try c.decodeIfPresent(Double.self, forKey: .peakNumeric)
        peakNumeric = (rawPeak?.isFinite == true) ? rawPeak : nil
        violatedUpper = try c.decodeIfPresent(Bool.self, forKey: .violatedUpper) ?? true
        detectedAt = try c.decodeIfPresent(Date.self, forKey: .detectedAt) ?? decodedStart
        durationMinutes = max(0, try c.decodeIfPresent(Int.self, forKey: .durationMinutes) ?? 0)
        sampleCount = max(1, try c.decodeIfPresent(Int.self, forKey: .sampleCount) ?? 1)
        observedValue = try c.decodeIfPresent(String.self, forKey: .observedValue) ?? ""
        thresholdText = try c.decodeIfPresent(String.self, forKey: .thresholdText) ?? ""
        reason = try c.decodeIfPresent(String.self, forKey: .reason) ?? ""
        operatorName = try c.decodeIfPresent(String.self, forKey: .operatorName) ?? ""
        monthKey = Self.monthKey(for: decodedStart)
    }

    var isEffectiveReport: Bool {
        status != .falsePositive
    }

    var isRecovered: Bool {
        recoveredAt != nil
    }

    var effectiveEndDate: Date {
        if let r = recoveredAt { return max(endedAt, r) }
        return max(startedAt, endedAt)
    }

    nonisolated static func monthKey(for date: Date) -> String {
        monthFormatter.string(from: date)
    }

    nonisolated static func monthTitle(for monthKey: String) -> String {
        let parts = monthKey.split(separator: "-")
        guard parts.count == 2, let y = Int(parts[0]), let m = Int(parts[1]) else { return monthKey }
        return "\(y)年\(m)月"
    }

    nonisolated static func shortDateTime(_ date: Date) -> String {
        shortDateTimeFormatter.string(from: date)
    }

    nonisolated static func clockText(_ date: Date) -> String {
        clockFormatter.string(from: date)
    }

    nonisolated static func formatDuration(minutes: Int) -> String {
        let m = max(0, minutes)
        if m == 0 { return "瞬时" }
        let h = m / 60
        let rem = m % 60
        if h == 0 { return "\(rem) 分钟" }
        if rem == 0 { return "\(h) 小时" }
        return "\(h) 小时 \(rem) 分"
    }

    nonisolated static func formatTimeRange(start: Date, end: Date) -> String {
        let s = shortDateTimeFormatter.string(from: start)
        if abs(end.timeIntervalSince(start)) < 60 {
            return s
        }
        let sDay = String(s.prefix(5))
        let eFull = shortDateTimeFormatter.string(from: end)
        let eDay = String(eFull.prefix(5))
        if sDay == eDay {
            return "\(s) ~ \(String(eFull.dropFirst(6)))"
        }
        return "\(s) ~ \(eFull)"
    }

    nonisolated static func compactDurationCN(minutes: Int) -> String {
        let m = max(0, minutes)
        if m == 0 { return "瞬时" }
        let h = m / 60
        let rem = m % 60
        if h == 0 { return "\(rem)分钟" }
        if rem == 0 { return "\(h)小时" }
        return "\(h)小时\(rem)分"
    }

    /// 符合日常微信向领导汇报习惯的时刻：如「12月12日19时」「21时」「12月13日1时30分」
    nonisolated static func cnDateHourText(_ date: Date, sameDayAs reference: Date? = nil) -> String {
        let cal = shanghaiCalendar
        let comps = cal.dateComponents([.month, .day, .hour, .minute], from: date)
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        let hour = comps.hour ?? 0
        let minute = comps.minute ?? 0
        let timePart = minute == 0 ? "\(hour)时" : String(format: "%d时%02d分", hour, minute)
        if let ref = reference, cal.isDate(date, inSameDayAs: ref) {
            return timePart
        }
        return "\(month)月\(day)日\(timePart)"
    }

    /// 将 SCADA 测点名转成给领导汇报的自然中文名（如「出水 TP」→「出水总磷」、「出水 TN」→「出水总氮」、「出水 COD」→「出水COD」）
    nonisolated static func leaderPointName(for rawName: String) -> String {
        var s = rawName.replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
        if s.isEmpty { return "测点" }
        if s.contains("总磷") {
            s = s.replacingOccurrences(of: "(?i)[(（]TP[)）]", with: "", options: .regularExpression)
            s = s.replacingOccurrences(of: "(?i)(?<![A-Za-z])TP(?![A-Za-z])", with: "", options: .regularExpression)
        } else {
            s = s.replacingOccurrences(of: "(?i)(?<![A-Za-z])TP(?![A-Za-z])", with: "总磷", options: .regularExpression)
        }
        if s.contains("总氮") {
            s = s.replacingOccurrences(of: "(?i)[(（]TN[)）]", with: "", options: .regularExpression)
            s = s.replacingOccurrences(of: "(?i)(?<![A-Za-z])TN(?![A-Za-z])", with: "", options: .regularExpression)
        } else {
            s = s.replacingOccurrences(of: "(?i)(?<![A-Za-z])TN(?![A-Za-z])", with: "总氮", options: .regularExpression)
        }
        if s.contains("氨氮") {
            s = s.replacingOccurrences(of: "(?i)[(（]NH3(?:-?N)?[)）]", with: "", options: .regularExpression)
            s = s.replacingOccurrences(of: "(?i)(?<![A-Za-z])NH3(?:-?N)?(?![A-Za-z0-9])", with: "", options: .regularExpression)
        } else {
            s = s.replacingOccurrences(of: "(?i)(?<![A-Za-z])NH3(?:-?N)?(?![A-Za-z0-9])", with: "氨氮", options: .regularExpression)
        }
        s = s.replacingOccurrences(of: "(?i)(?<![A-Za-z])PH(?![A-Za-z])", with: "pH", options: .regularExpression)
        return s.isEmpty ? "测点" : s
    }

    /// 给领导汇报用的自然中文一句话，如：「12月12日19时出水总磷超标，21时恢复正常」
    nonisolated static func safeClampedInt(_ value: Double, min minVal: Int = 0, max maxVal: Int = 52_560_000) -> Int {
        guard value.isFinite else { return minVal }
        let rounded = value.rounded()
        guard rounded.isFinite else { return minVal }
        let clamped = Swift.max(Double(minVal), Swift.min(Double(maxVal), rounded))
        return Int(clamped)
    }

    nonisolated static func safeMinutes(from start: Date, to end: Date) -> Int {
        safeClampedInt(end.timeIntervalSince(start) / 60.0, min: 0)
    }

    nonisolated static func makeLeaderBriefText(
        kind: Kind,
        pointName: String,
        startedAt: Date,
        recoveredAt: Date?,
        durationMinutes: Int
    ) -> String {
        let pt = leaderPointName(for: pointName)
        let startStr = cnDateHourText(startedAt)
        let eventPhrase: String = {
            switch kind {
            case .exceedance:
                return "\(startStr)\(pt)超标"
            case .flatline:
                let spanMin = recoveredAt.map { safeMinutes(from: startedAt, to: $0) } ?? 0
                let durMin = max(durationMinutes, spanMin)
                if durMin >= 1 {
                    return "\(startStr)\(pt)连续\(compactDurationCN(minutes: durMin))同值无变化"
                }
                return "\(startStr)\(pt)数据同值无变化"
            case .manual:
                return "\(startStr)\(pt)数据异常"
            }
        }()
        if let recAt = recoveredAt {
            let recStr = cnDateHourText(recAt, sameDayAs: startedAt)
            return "\(eventPhrase)，\(recStr)恢复正常"
        }
        return "\(eventPhrase)，目前尚未恢复"
    }

    /// 一键发给领导的精简汇报句，如：「12月12日19时出水总磷超标，21时恢复正常」
    var leaderBriefText: String {
        Self.makeLeaderBriefText(
            kind: kind,
            pointName: pointName,
            startedAt: startedAt,
            recoveredAt: recoveredAt,
            durationMinutes: durationMinutes
        )
    }

    /// 附带峰值、恢复读数与备注的详细汇报句
    var leaderDetailText: String {
        var extras: [String] = []
        if !observedValue.isEmpty {
            extras.append(kind == .flatline ? "恒定\(observedValue)" : observedValue)
        }
        if !recoveredValue.isEmpty {
            extras.append("恢复值：\(recoveredValue)")
        }
        if !reason.isEmpty {
            extras.append("备注：\(reason)")
        }
        guard !extras.isEmpty else { return leaderBriefText }
        return "\(leaderBriefText)（\(extras.joined(separator: "，"))）"
    }

    /// 清晰的「超标/同值时间 → 恢复时间」时间轴摘要
    var timelineText: String {
        let startLabel: String = {
            switch kind {
            case .exceedance: return "超标"
            case .flatline: return "同值"
            case .manual: return "异常"
            }
        }()
        let startStr = Self.shortDateTime(startedAt)
        if let recAt = recoveredAt {
            let recFull = Self.shortDateTime(recAt)
            let recDisplay = String(startStr.prefix(5)) == String(recFull.prefix(5))
                ? String(recFull.dropFirst(6))
                : recFull
            let spanMin = Self.safeMinutes(from: startedAt, to: recAt)
            let durMin = max(spanMin, durationMinutes)
            let durSuffix = durMin >= 1 ? "（持续 \(Self.formatDuration(minutes: durMin))）" : ""
            return "\(startLabel) \(startStr) → 恢复 \(recDisplay)\(durSuffix)"
        }
        let durSuffix = durationMinutes >= 5 ? "（已持续 \(Self.formatDuration(minutes: durationMinutes))）" : ""
        return "\(startLabel) \(startStr) → 尚未恢复\(durSuffix)"
    }

    var summaryHeadline: String {
        switch kind {
        case .flatline:
            let dur = Self.formatDuration(minutes: durationMinutes)
            if observedValue.isEmpty {
                return "连续 \(dur) 数据同值无变化"
            }
            return "连续 \(dur) 无变化 · 恒定 \(observedValue)"
        case .exceedance:
            if !observedValue.isEmpty && !thresholdText.isEmpty {
                return "\(observedValue) · 超出 \(thresholdText)"
            }
            if !observedValue.isEmpty {
                return "数据超标 \(observedValue)"
            }
            return thresholdText.isEmpty ? "数据超标异常" : "超出 \(thresholdText)"
        case .manual:
            if !observedValue.isEmpty && !thresholdText.isEmpty {
                return "\(observedValue) · \(thresholdText)"
            }
            if !observedValue.isEmpty { return observedValue }
            return thresholdText.isEmpty ? "现场手工登记数据异常" : thresholdText
        }
    }

    private static let shanghaiCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        cal.locale = Locale(identifier: "zh_CN")
        return cal
    }()

    private static let monthFormatter = LockedDateFormatter { f in
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM"
    }

    private static let shortDateTimeFormatter = LockedDateFormatter { f in
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "MM-dd HH:mm"
    }

    private static let clockFormatter = LockedDateFormatter { f in
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "HH:mm"
    }
}

struct DataAnomalyConfig: Codable, Equatable, Sendable {
    var autoScanEnabled: Bool = true
    var alarmAlertEnabled: Bool = true
    var liveActivityEnabled: Bool = true
    var flatlineHours: Int = 3
    /// 已停用（保留字段仅用于兼容旧版 config_v1.json 解码，不再抓取平台报警日志）
    var syncServerAlarms: Bool = false
    var inflowOutflowOnly: Bool = true
    var ignoreZeroFlowFlatline: Bool = true
    /// 出水流量自定义超标上限（全局默认，nil 表示不报出水流量超标）
    var outflowFlowUpperLimit: Double? = nil
    /// 按厂区独立配置的出水流量超标上限（优先于全局默认）
    var outflowFlowUpperLimitByPlant: [String: Double] = [:]
    var lastAutoScanByPlant: [String: Date] = [:]

    init(
        autoScanEnabled: Bool = true,
        alarmAlertEnabled: Bool = true,
        liveActivityEnabled: Bool = true,
        flatlineHours: Int = 3,
        syncServerAlarms: Bool = false,
        inflowOutflowOnly: Bool = true,
        ignoreZeroFlowFlatline: Bool = true,
        outflowFlowUpperLimit: Double? = nil,
        outflowFlowUpperLimitByPlant: [String: Double] = [:],
        lastAutoScanByPlant: [String: Date] = [:]
    ) {
        self.autoScanEnabled = autoScanEnabled
        self.alarmAlertEnabled = alarmAlertEnabled
        self.liveActivityEnabled = liveActivityEnabled
        self.flatlineHours = flatlineHours
        self.syncServerAlarms = syncServerAlarms
        self.inflowOutflowOnly = inflowOutflowOnly
        self.ignoreZeroFlowFlatline = ignoreZeroFlowFlatline
        self.outflowFlowUpperLimit = outflowFlowUpperLimit
        self.outflowFlowUpperLimitByPlant = outflowFlowUpperLimitByPlant
        self.lastAutoScanByPlant = lastAutoScanByPlant
    }

    enum CodingKeys: String, CodingKey {
        case autoScanEnabled, alarmAlertEnabled, liveActivityEnabled, flatlineHours, syncServerAlarms, inflowOutflowOnly, ignoreZeroFlowFlatline, outflowFlowUpperLimit, outflowFlowUpperLimitByPlant, lastAutoScanByPlant
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        autoScanEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoScanEnabled) ?? true
        alarmAlertEnabled = try c.decodeIfPresent(Bool.self, forKey: .alarmAlertEnabled) ?? true
        liveActivityEnabled = try c.decodeIfPresent(Bool.self, forKey: .liveActivityEnabled) ?? true
        flatlineHours = try c.decodeIfPresent(Int.self, forKey: .flatlineHours) ?? 3
        syncServerAlarms = false
        inflowOutflowOnly = try c.decodeIfPresent(Bool.self, forKey: .inflowOutflowOnly) ?? true
        ignoreZeroFlowFlatline = try c.decodeIfPresent(Bool.self, forKey: .ignoreZeroFlowFlatline) ?? true
        let decodedGlobalFlow = try c.decodeIfPresent(Double.self, forKey: .outflowFlowUpperLimit)
        outflowFlowUpperLimit = (decodedGlobalFlow?.isFinite == true && (decodedGlobalFlow ?? 0) > 0) ? decodedGlobalFlow : nil
        let decodedByPlant = try c.decodeIfPresent([String: Double].self, forKey: .outflowFlowUpperLimitByPlant) ?? [:]
        outflowFlowUpperLimitByPlant = decodedByPlant.filter { !$0.key.isEmpty && $0.value.isFinite && $0.value > 0 }
        lastAutoScanByPlant = try c.decodeIfPresent([String: Date].self, forKey: .lastAutoScanByPlant) ?? [:]
    }

    nonisolated func effectiveOutflowFlowUpperLimit(forPlantID plantID: String) -> Double? {
        if !plantID.isEmpty, let v = outflowFlowUpperLimitByPlant[plantID], v.isFinite, v > 0 {
            return v
        }
        if let v = outflowFlowUpperLimit, v.isFinite, v > 0 {
            return v
        }
        return nil
    }

    mutating func setOutflowFlowUpperLimit(_ value: Double?, forPlantID plantID: String) {
        let clean: Double? = {
            guard let value, value.isFinite, value > 0 else { return nil }
            return value
        }()
        if plantID.isEmpty {
            outflowFlowUpperLimit = clean
        } else if let clean {
            outflowFlowUpperLimitByPlant[plantID] = clean
        } else {
            outflowFlowUpperLimitByPlant.removeValue(forKey: plantID)
        }
    }
}

// MARK: - 进出水数据异常纯函数检测引擎（同值卡死 + 一级A/警戒线超标 + 精确恢复时刻识别）

enum DataAnomalyDetector {
    struct FlatlineEpisode: Equatable, Sendable {
        let value: Double
        let startedAt: Date
        let endedAt: Date
        let recoveredAt: Date?
        let recoveredValue: Double?
        let durationMinutes: Int
        let sampleCount: Int
    }

    struct ExceedanceEpisode: Equatable, Sendable {
        let peakValue: Double
        let startedAt: Date
        let lastExceededAt: Date
        let endedAt: Date
        let recoveredAt: Date?
        let recoveredValue: Double?
        let durationMinutes: Int
        let sampleCount: Int
        let violatedUpper: Bool
    }

    nonisolated private static let excludeTokens = [
        "累计", "总累", "今日", "昨日", "当日", "本月", "日水量", "月水量", "年水量",
        "电流", "电压", "频率", "功率", "液位", "开度",
        "温度", "运行", "故障", "状态", "信号", "通讯", "通道", "试剂",
        "余量", "加药", "压力", "压差", "电量", "电度", "能耗"
    ]

    nonisolated private static let midProcessTokens = [
        "生化", "缺氧", "厌氧", "好氧", "曝气", "氧化沟", "初沉", "二沉",
        "沉淀", "污泥", "回流", "混合液", "mbr", "膜池", "生物池", "反应池",
        "浓缩", "脱水", "配水", "均质"
    ]

    /// 规范化测点名称用于跨页面去重与恢复匹配（去空白、统一「入水→进水」、小写）
    nonisolated static func normalizedPointName(_ name: String) -> String {
        name
            .replacingOccurrences(of: "入水", with: "进水")
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
            .lowercased()
    }

    /// 识别进水/原水类测点（进水指标不按出水一级A判超标，但仍纳入同值监测）
    nonisolated static func isInflowPoint(_ name: String) -> Bool {
        let norm = name.replacingOccurrences(of: "入水", with: "进水").lowercased()
        let inflowTokens = ["进水", "原水", "进口", "进泥", "粗格栅", "细格栅", "进厂", "调节池", "提升泵"]
        return inflowTokens.contains { norm.contains($0) }
    }

    /// 识别出水/总排口达标考核测点（GB 18918 一级A 仅适用于出水排放口）
    nonisolated static func isOutflowPoint(_ name: String) -> Bool {
        let lower = name.lowercased()
        let outflowTokens = ["出水", "总排", "排口", "排放", "尾水", "外排", "巴氏", "明渠"]
        return outflowTokens.contains { lower.contains($0) }
    }

    /// 识别流量/水量测点（乡镇水厂夜间间歇停泵时 0.0 m³/h 属正常工况，默认忽略零流量同值误报）
    nonisolated static func isFlowPoint(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.contains("流量") || lower.contains("水量")
    }

    nonisolated private static let finalDischargeTokens = [
        "总排", "排口", "排放", "尾水", "外排", "总出水", "厂区出水", "净水出水"
    ]

    /// 识别是否属于进出水核心水质/水量在线仪表测点（严格词边界，彻底去除 SS）：
    /// - 出水：覆盖 COD、氨氮、总磷(TP)、总氮(TN)、pH、出水流量（超标 + 同值全覆盖）
    /// - 进水：仅覆盖进水 COD、进水氨氮（只查同值、绝不判超标；进水 pH、进水流量、进水总磷/总氮均不统计）
    nonisolated static func isInflowOutflowMonitoredPoint(_ name: String) -> Bool {
        let norm = name.replacingOccurrences(of: "入水", with: "进水")
        let lower = norm.lowercased()
        if excludeTokens.contains(where: { lower.contains($0) }) { return false }
        let isExplicitInflow = ["进水", "原水", "进厂", "粗格栅", "细格栅"].contains { lower.contains($0) }
        let isIn = isInflowPoint(norm)
        let isOut = isOutflowPoint(norm)
        let isFinalDischarge = finalDischargeTokens.contains { lower.contains($0) }
        if midProcessTokens.contains(where: { lower.contains($0) }) && !isFinalDischarge { return false }

        // 进水测点：仅统计进水 COD 与进水氨氮（进水 pH、进水流量、进水总磷/总氮均不纳入，即使带巴氏/明渠字样）
        if isExplicitInflow || (isIn && !isOut) {
            if lower.contains("cod") || norm.contains("化学需氧量") { return true }
            if norm.contains("氨氮") || lower.contains("nh3") || lower.contains("nh4") { return true }
            return false
        }

        // 出水/总排口核心指标（彻底去除 SS / 悬浮物 与中段溶氧）
        if lower.contains("cod") || norm.contains("化学需氧量") { return true }
        if norm.contains("氨氮") || lower.contains("nh3") || lower.contains("nh4") { return true }
        if norm.contains("总磷") || SCADALimitPresets.containsASCIIWord("tp", in: lower) { return true }
        if norm.contains("总氮") || SCADALimitPresets.containsASCIIWord("tn", in: lower) { return true }
        if SCADALimitPresets.isPHName(norm) { return true }
        if isFlowPoint(norm) { return true }
        return false
    }

    /// 获取测点应执行的超标判定标准：
    /// - 进水数据绝不判超标（进水只记录连续同值，不存在排放超标）；
    /// - 彻底去除 SS / 悬浮物超标判定；
    /// - 出水流量完全由用户自定义上限控制（未设上限时不报超标）；
    /// - 其余出水测点优先用户自定义警戒线，否则按一级A（COD≤40、氨氮≤5、总磷≤0.5、总氮≤15、pH 6~9）判定。
    nonisolated static func effectiveStandardLimit(
        for pointName: String,
        customLimit: SCADALimitRange?,
        outflowFlowUpperLimit: Double? = nil
    ) -> SCADALimitRange? {
        let norm = pointName.replacingOccurrences(of: "入水", with: "进水")
        let lower = norm.lowercased()
        if excludeTokens.contains(where: { lower.contains($0) }) { return nil }
        if isInflowPoint(norm) { return nil }
        if !lower.contains("mlss") && (norm.contains("悬浮物") || SCADALimitPresets.containsASCIIWord("ss", in: lower)) {
            return nil
        }
        if let customLimit { return customLimit }
        guard isOutflowPoint(norm) else { return nil }
        if isFlowPoint(norm) {
            if let flowUpper = outflowFlowUpperLimit, flowUpper.isFinite, flowUpper > 0 {
                return SCADALimitRange(lower: nil, upper: flowUpper, label: "自定义")
            }
            return nil
        }
        let isFinalDischarge = finalDischargeTokens.contains { lower.contains($0) }
        if midProcessTokens.contains(where: { lower.contains($0) }) && !isFinalDischarge { return nil }
        guard let preset = SCADALimitPresets.presets(for: norm).first else { return nil }
        guard preset.label == "一级A" || preset.label == "国标 pH" else { return nil }
        return preset
    }

    /// 过滤非有限数值、按时间升序排列并折叠重复时间戳（同秒保留最后一条）
    nonisolated private static func cleanSortedSamples(_ samples: [HistorySample]) -> [HistorySample] {
        let sorted = samples.filter { $0.value.isFinite }.sorted { $0.time < $1.time }
        guard sorted.count >= 2 else { return sorted }
        var deduped: [HistorySample] = []
        deduped.reserveCapacity(sorted.count)
        for s in sorted {
            if let last = deduped.last, abs(s.time.timeIntervalSince(last.time)) < 0.5 {
                deduped[deduped.count - 1] = s
            } else {
                deduped.append(s)
            }
        }
        return deduped
    }

    /// 检测历史序列中连续 N 小时以上数值不变（同值卡死）的异常区间，并识别何时恢复变化
    nonisolated static func detectFlatlineEpisodes(
        samples: [HistorySample],
        minDurationHours: Double = 3.0,
        epsilon: Double = 1e-4,
        maxSampleGapSeconds: TimeInterval = 4 * 3600,
        ignoreZeroValues: Bool = false
    ) -> [FlatlineEpisode] {
        guard samples.count >= 2, minDurationHours.isFinite, minDurationHours > 0 else { return [] }
        let sorted = cleanSortedSamples(samples)
        guard sorted.count >= 2 else { return [] }
        let minSeconds = minDurationHours * 3600.0
        var episodes: [FlatlineEpisode] = []

        var runStart = 0
        while runStart < sorted.count {
            let anchorVal = sorted[runStart].value
            var runEnd = runStart
            while runEnd + 1 < sorted.count
                && abs(sorted[runEnd + 1].value - anchorVal) <= epsilon
                && sorted[runEnd + 1].time.timeIntervalSince(sorted[runEnd].time) <= maxSampleGapSeconds {
                runEnd += 1
            }
            let count = runEnd - runStart + 1
            let span = sorted[runEnd].time.timeIntervalSince(sorted[runStart].time)
            if count >= 2 && span >= minSeconds && !(ignoreZeroValues && abs(anchorVal) <= epsilon) {
                let candidateNext = (runEnd + 1 < sorted.count) ? sorted[runEnd + 1] : nil
                // 仅当下一变化点与同值末端间隔未超断档上限时，才确认为有效恢复点（避免 12 小时断网膨胀持续时长）
                let recoveredSample: HistorySample? = {
                    guard let next = candidateNext else { return nil }
                    guard abs(next.value - anchorVal) > epsilon else { return nil }
                    guard next.time.timeIntervalSince(sorted[runEnd].time) <= maxSampleGapSeconds else { return nil }
                    return next
                }()
                let endAt = recoveredSample?.time ?? sorted[runEnd].time
                let totalSpan = endAt.timeIntervalSince(sorted[runStart].time)
                episodes.append(FlatlineEpisode(
                    value: anchorVal,
                    startedAt: sorted[runStart].time,
                    endedAt: endAt,
                    recoveredAt: recoveredSample?.time,
                    recoveredValue: recoveredSample?.value,
                    durationMinutes: max(1, DataAnomalyRecord.safeClampedInt(totalSpan / 60.0, min: 1)),
                    sampleCount: count
                ))
            }
            runStart = runEnd + 1
        }
        return episodes
    }

    /// 检测历史序列中超出警戒线/一级A标准的超标区间，精确记录开始时间、峰值、以及首次恢复正常的时刻与数值。
    nonisolated static func detectExceedanceEpisodes(
        samples: [HistorySample],
        limit: SCADALimitRange,
        continuousMaxGapSeconds: TimeInterval = 4 * 3600,
        briefDipMergeSeconds: TimeInterval = 30 * 60
    ) -> [ExceedanceEpisode] {
        guard !samples.isEmpty else { return [] }
        let sorted = cleanSortedSamples(samples)
        guard !sorted.isEmpty else { return [] }
        var episodes: [ExceedanceEpisode] = []

        var activeStart: Date?
        var activeLastExceeded: Date?
        var activeCount = 0
        var activePeak: Double = 0
        var activeViolatedUpper = true
        var pendingRecovery: HistorySample?

        func flush() {
            guard let s = activeStart, let lastEx = activeLastExceeded, activeCount > 0 else { return }
            let recAt = pendingRecovery?.time
            let recVal = pendingRecovery?.value
            let endAt = recAt ?? lastEx
            let durMin = DataAnomalyRecord.safeMinutes(from: s, to: endAt)
            episodes.append(ExceedanceEpisode(
                peakValue: activePeak,
                startedAt: s,
                lastExceededAt: lastEx,
                endedAt: endAt,
                recoveredAt: recAt,
                recoveredValue: recVal,
                durationMinutes: durMin,
                sampleCount: activeCount,
                violatedUpper: activeViolatedUpper
            ))
            activeStart = nil
            activeLastExceeded = nil
            activeCount = 0
            pendingRecovery = nil
        }

        for sample in sorted {
            if limit.isExceeded(by: sample.value) {
                let isUpper: Bool = {
                    if let u = limit.upper, sample.value > u { return true }
                    return false
                }()
                if let lastEx = activeLastExceeded {
                    if isUpper == activeViolatedUpper {
                        let gapFromLastEx = sample.time.timeIntervalSince(lastEx)
                        let canMerge: Bool
                        if let dip = pendingRecovery {
                            canMerge = sample.time.timeIntervalSince(dip.time) <= briefDipMergeSeconds
                                && gapFromLastEx <= continuousMaxGapSeconds
                        } else {
                            canMerge = gapFromLastEx <= continuousMaxGapSeconds
                        }
                        if canMerge {
                            activeLastExceeded = sample.time
                            activeCount += 1
                            pendingRecovery = nil
                            if isUpper {
                                if sample.value > activePeak { activePeak = sample.value }
                            } else {
                                if sample.value < activePeak { activePeak = sample.value }
                            }
                            continue
                        }
                    } else if pendingRecovery == nil {
                        // 直接从下限超标跃迁到上限超标（如 pH 5.5 -> 9.5）：闭合前一段而非永久挂「未恢复」
                        pendingRecovery = sample
                    }
                }
                flush()
                activeStart = sample.time
                activeLastExceeded = sample.time
                activeCount = 1
                activePeak = sample.value
                activeViolatedUpper = isUpper
                pendingRecovery = nil
            } else if activeStart != nil && pendingRecovery == nil {
                pendingRecovery = sample
            }
        }
        flush()
        return episodes
    }

    /// 统一分析单条测点历史曲线，按时间顺序输出带精确发生时间、峰值与恢复时间的异常报告记录
    nonisolated static func analyzeSeries(
        samples: [HistorySample],
        pointID: String,
        pointName: String,
        unitText: String,
        plantID: String,
        plantName: String,
        customLimit: SCADALimitRange?,
        flatlineHours: Double,
        source: DataAnomalyRecord.Source,
        operatorName: String,
        now: Date = Date(),
        ignoreZeroFlowFlatline: Bool = true,
        outflowFlowUpperLimit: Double? = nil
    ) -> [DataAnomalyRecord] {
        guard !samples.isEmpty else { return [] }
        let ptKey = pointID.isEmpty ? normalizedPointName(pointName) : pointID
        var out: [DataAnomalyRecord] = []

        // 1. 同值卡死检测（流量测点夜间停泵 0.0 默认跳过，水质分析仪 0.0 仍判定为断流/4mA 故障）
        let flatlines = detectFlatlineEpisodes(
            samples: samples,
            minDurationHours: flatlineHours,
            ignoreZeroValues: ignoreZeroFlowFlatline && isFlowPoint(pointName)
        )
        for ep in flatlines {
            let slot = minuteBucket(ep.startedAt)
            let dedup = "flatline|\(plantID)|\(ptKey)|\(slot)"
            let obs = formatValue(ep.value, unit: unitText)
            let recValStr = ep.recoveredValue.map { formatValue($0, unit: unitText) } ?? ""
            out.append(DataAnomalyRecord(
                id: UUID().uuidString,
                dedupKey: dedup,
                kind: .flatline,
                source: source,
                status: .pending,
                plantID: plantID,
                plantName: plantName,
                pointID: pointID,
                pointName: pointName,
                unitText: unitText,
                startedAt: ep.startedAt,
                endedAt: ep.endedAt,
                recoveredAt: ep.recoveredAt,
                recoveredValue: recValStr,
                peakNumeric: ep.value,
                violatedUpper: true,
                detectedAt: now,
                durationMinutes: ep.durationMinutes,
                sampleCount: ep.sampleCount,
                observedValue: obs,
                thresholdText: "连续 ≥\(DataAnomalyRecord.safeClampedInt(flatlineHours, min: 1, max: 168)) 小时同值无变化",
                reason: "",
                operatorName: operatorName
            ))
        }

        // 2. 一级A / 自定义警戒线 / 出水流量自定义上限超标检测
        if let limit = effectiveStandardLimit(for: pointName, customLimit: customLimit, outflowFlowUpperLimit: outflowFlowUpperLimit) {
            let exceeds = detectExceedanceEpisodes(samples: samples, limit: limit)
            for ep in exceeds {
                let slot = minuteBucket(ep.startedAt)
                let polarity = ep.violatedUpper ? "hi" : "lo"
                let dedup = "exceed|\(plantID)|\(ptKey)|\(polarity)|\(slot)"
                let peakPrefix = ep.violatedUpper ? "峰值 " : "谷值 "
                let obs = peakPrefix + formatValue(ep.peakValue, unit: unitText)
                let recValStr = ep.recoveredValue.map { formatValue($0, unit: unitText) } ?? ""
                out.append(DataAnomalyRecord(
                    id: UUID().uuidString,
                    dedupKey: dedup,
                    kind: .exceedance,
                    source: source,
                    status: .pending,
                    plantID: plantID,
                    plantName: plantName,
                    pointID: pointID,
                    pointName: pointName,
                    unitText: unitText,
                    startedAt: ep.startedAt,
                    endedAt: ep.endedAt,
                    recoveredAt: ep.recoveredAt,
                    recoveredValue: recValStr,
                    peakNumeric: ep.peakValue,
                    violatedUpper: ep.violatedUpper,
                    detectedAt: now,
                    durationMinutes: ep.durationMinutes,
                    sampleCount: ep.sampleCount,
                    observedValue: obs,
                    thresholdText: limit.badgeText,
                    reason: "",
                    operatorName: operatorName
                ))
            }
        }

        return out.sorted { $0.startedAt > $1.startedAt }
    }

    nonisolated static func formatValue(_ val: Double, unit: String) -> String {
        guard val.isFinite else { return "" }
        let num = PlantReadingValue.displayValue(String(val))
        return unit.isEmpty ? num : "\(num) \(unit)"
    }

    nonisolated static func dayBucket(_ date: Date) -> String {
        dayFormatter.string(from: date)
    }

    nonisolated static func hourBucket(_ date: Date) -> String {
        hourFormatter.string(from: date)
    }

    nonisolated static func minuteBucket(_ date: Date) -> String {
        minuteFormatter.string(from: date)
    }

    private static let dayFormatter = LockedDateFormatter { f in
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd"
    }

    private static let hourFormatter = LockedDateFormatter { f in
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd-HH"
    }

    private static let minuteFormatter = LockedDateFormatter { f in
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd-HHmm"
    }
}

// MARK: - 独立观察通道（隔离巡检进度与顶部 Toast，杜绝后台巡检引发首页/我的/横幅无效重绘）

@MainActor
final class DataAnomalyScanState: ObservableObject {
    @Published fileprivate(set) var isScanning = false
    @Published fileprivate(set) var scanProgressText = ""
    @Published fileprivate(set) var scanProgressFraction: Double = 0
    @Published fileprivate(set) var lastScanAt: Date?
}

@MainActor
final class DataAnomalyAlertChannel: ObservableObject {
    @Published fileprivate(set) var latestAlertEvent: DataAnomalyStore.AlertEvent?
}

// MARK: - 永久本地异常档案仓库（Application Support，退出账号/清理缓存绝不丢失）

@MainActor
final class DataAnomalyStore: ObservableObject {
    static let shared = DataAnomalyStore()

    struct MonthlySummary: Equatable {
        let monthKey: String
        let effectiveTotal: Int
        let ongoingCount: Int
        let flatlineCount: Int
        let exceedanceCount: Int
        let manualCount: Int
        let pendingCount: Int
        let confirmedCount: Int
        let falsePositiveCount: Int
        let topPoints: [(name: String, count: Int)]
        let plantBreakdown: [(plantName: String, count: Int)]

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.monthKey == rhs.monthKey
                && lhs.effectiveTotal == rhs.effectiveTotal
                && lhs.ongoingCount == rhs.ongoingCount
                && lhs.flatlineCount == rhs.flatlineCount
                && lhs.exceedanceCount == rhs.exceedanceCount
                && lhs.manualCount == rhs.manualCount
                && lhs.pendingCount == rhs.pendingCount
                && lhs.confirmedCount == rhs.confirmedCount
                && lhs.falsePositiveCount == rhs.falsePositiveCount
        }
    }

    enum UpsertOutcome {
        case inserted, updated, unchanged
    }

    struct ScanOutcome {
        let scannedPoints: Int
        let insertedCount: Int
        let updatedCount: Int
        let alarmImportedCount: Int
        let errorMessage: String?
        var isCancelled: Bool = false
    }

    struct AlertEvent: Equatable {
        let id = UUID()
        let message: String
    }

    private struct LiveFlatlineAnchor {
        let value: Double
        let firstSeenAt: Date
        var lastSeenAt: Date
        var sampleCount: Int
    }

    @Published private(set) var records: [DataAnomalyRecord] = []
    @Published var config: DataAnomalyConfig {
        didSet {
            if config != oldValue {
                persistConfig()
                if config.alarmAlertEnabled != oldValue.alarmAlertEnabled
                    || config.liveActivityEnabled != oldValue.liveActivityEnabled {
                    if !config.alarmAlertEnabled || !config.liveActivityEnabled {
                        PatrolAlarmLiveActivityManager.shared.endAllImmediately()
                    } else {
                        syncLiveActivity()
                    }
                }
            }
        }
    }
    /// 当前登录账号可见的厂区范围（nil 表示未限定，例如单元测试实例；切换账号时按新账号厂区隔离显示，但永久磁盘档案绝不删除）
    @Published private(set) var authorizedPlantIDs: Set<String>? = nil

    let scanState = DataAnomalyScanState()
    let alertChannel = DataAnomalyAlertChannel()

    var isScanning: Bool { scanState.isScanning }
    var scanProgressText: String { scanState.scanProgressText }
    var scanProgressFraction: Double { scanState.scanProgressFraction }
    var lastScanAt: Date? { scanState.lastScanAt }
    var latestAlertEvent: AlertEvent? { alertChannel.latestAlertEvent }

    private let recordsFileURL: URL
    private let configFileURL: URL
    private let limitStore: SCADALimitStore
    private let ioQueue = DispatchQueue(label: "com.patrol.checkin.dataAnomalyArchive", qos: .utility)
    private var isRecordsLoaded = false
    private var lastAutoScanByPlant: [String: Date] = [:]
    private var scanInFlight = false
    private var activeScanToken = UUID()
    private var activeScanTask: Task<ScanOutcome, Never>?
    private var scheduledAutoScanTask: Task<Void, Never>?
    private var scheduledAutoScanPlantID: String?
    private var liveFlatlineAnchors: [String: LiveFlatlineAnchor] = [:]
    private var alertedRecordIDs: Set<String> = []
    private var lastAlarmFeedbackAt: Date = .distantPast
    private var lastLivePersistNow: Date = .distantPast
    private var hasDeferredPersist = false
    private static let autoScanCooldownSeconds: TimeInterval = 15 * 60

    nonisolated private static func isValidStoredRecord(_ rec: DataAnomalyRecord) -> Bool {
        if rec.source == .serverAlarm { return false }
        let lower = rec.pointName.lowercased()
        if rec.source != .manual
            && !lower.contains("mlss")
            && (rec.pointName.contains("悬浮物") || SCADALimitPresets.containsASCIIWord("ss", in: lower)) {
            return false
        }
        if rec.kind == .exceedance && rec.source != .manual && DataAnomalyDetector.isInflowPoint(rec.pointName) {
            return false
        }
        // 自动巡检/实时监测不再统计进水 pH、进水流量、进水总磷/总氮或非监测点（进水仅统计 COD 与氨氮）
        if (rec.source == .autoScan || rec.source == .passiveLive)
            && !DataAnomalyDetector.isInflowOutflowMonitoredPoint(rec.pointName) {
            return false
        }
        return true
    }

    init(directory: URL? = nil, limitStore: SCADALimitStore? = nil) {
        self.limitStore = limitStore ?? .shared
        let dir: URL
        let loadSync: Bool
        if let directory {
            dir = directory
            loadSync = true
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            dir = appSupport.appendingPathComponent("PatrolDataAnomalyArchive", isDirectory: true)
            loadSync = false
        }
        self.recordsFileURL = dir.appendingPathComponent("records_v1.json")
        self.configFileURL = dir.appendingPathComponent("config_v1.json")

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if let cfgData = try? Data(contentsOf: configFileURL),
           let decodedCfg = try? decoder.decode(DataAnomalyConfig.self, from: cfgData) {
            self.lastAutoScanByPlant = decodedCfg.lastAutoScanByPlant
            var cleanCfg = decodedCfg
            cleanCfg.lastAutoScanByPlant = [:]
            self.config = cleanCfg
            self.scanState.lastScanAt = decodedCfg.lastAutoScanByPlant.values.max()
        } else {
            self.config = DataAnomalyConfig()
        }

        if loadSync {
            if let data = try? Data(contentsOf: recordsFileURL),
               let decoded = try? decoder.decode([DataAnomalyRecord].self, from: data) {
                // 自动清除旧版抓取的「平台报警」及误判的进水超标记录，仅保留真实出水超标/进出水同值/手工报告
                let cleaned = decoded.filter(Self.isValidStoredRecord)
                self.records = cleaned.sorted { $0.startedAt > $1.startedAt }
                self.isRecordsLoaded = true
                if cleaned.count != decoded.count {
                    self.persistRecords()
                }
            } else {
                self.records = []
                self.isRecordsLoaded = true
            }
        } else {
            // 生产环境冷启动异步读盘，零主线程阻塞；读盘完成前写入暂存内存，读完自动合并落盘并自动清理历史「平台报警」
            let url = self.recordsFileURL
            ioQueue.async { [weak self] in
                let bgDecoder = JSONDecoder()
                bgDecoder.dateDecodingStrategy = .iso8601
                let loadResult: (records: [DataAnomalyRecord], purgedLegacyServerAlarms: Bool) = {
                    guard let data = try? Data(contentsOf: url),
                          let decoded = try? bgDecoder.decode([DataAnomalyRecord].self, from: data) else {
                        return ([], false)
                    }
                    let cleaned = decoded.filter(Self.isValidStoredRecord)
                    return (cleaned.sorted { $0.startedAt > $1.startedAt }, cleaned.count != decoded.count)
                }()
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let early = self.records.filter(Self.isValidStoredRecord)
                    self.records = loadResult.records
                    self.isRecordsLoaded = true
                    if !early.isEmpty {
                        for rec in early.sorted(by: { $0.startedAt < $1.startedAt }) {
                            _ = self.upsertReturningRecord(rec, persistImmediately: false)
                        }
                        self.persistRecords()
                    } else if loadResult.purgedLegacyServerAlarms || self.hasDeferredPersist {
                        self.persistRecords()
                    }
                    self.syncLiveActivity()
                }
            }
        }
    }

    func lastAutoScanDate(for plantID: String) -> Date? {
        guard !plantID.isEmpty else { return nil }
        return lastAutoScanByPlant[plantID]
    }

    /// 绑定当前登录账号授权可见厂区集合（隔离不同厂区账号的界面与灵动岛显示，磁盘档案始终永久保留）
    func updateAuthorizedPlants(_ plantIDs: Set<String>) {
        let cleaned = Set(plantIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        guard !cleaned.isEmpty else { return }
        if authorizedPlantIDs != cleaned {
            authorizedPlantIDs = cleaned
            syncLiveActivity()
        }
    }

    private func matchesPlantScope(_ r: DataAnomalyRecord, plantID: String?) -> Bool {
        if let allowed = authorizedPlantIDs, !allowed.contains(r.plantID) {
            return false
        }
        if let plantID {
            if plantID.isEmpty { return false }
            return r.plantID == plantID
        }
        return true
    }

    private static func isStaleHistoricalCurveImport(_ r: DataAnomalyRecord) -> Bool {
        r.source == .curveImport && r.detectedAt.timeIntervalSince(r.effectiveEndDate) > 2 * 3600
    }

    var currentMonthKey: String {
        DataAnomalyRecord.monthKey(for: Date())
    }

    func effectiveCount(forMonth monthKey: String, plantID: String? = nil) -> Int {
        records.reduce(into: 0) { acc, r in
            guard r.monthKey == monthKey, r.isEffectiveReport, matchesPlantScope(r, plantID: plantID) else { return }
            acc += 1
        }
    }

    func ongoingCount(plantID: String? = nil, now: Date? = nil) -> Int {
        records.reduce(into: 0) { acc, r in
            guard r.isEffectiveReport, !r.isRecovered, r.kind != .manual,
                  matchesPlantScope(r, plantID: plantID),
                  !Self.isStaleHistoricalCurveImport(r) else { return }
            if let now {
                let cutoff: TimeInterval = r.source == .curveImport ? (2 * 3600) : (24 * 3600)
                guard now.timeIntervalSince(r.effectiveEndDate) <= cutoff else { return }
            }
            acc += 1
        }
    }

    /// 跨月查询当前仍未恢复的异常（防止月底 23:00 发生、次月 1 日未恢复的异常在点开报告页时消失）
    func allOngoingRecords(plantID: String? = nil) -> [DataAnomalyRecord] {
        records.filter { r in
            r.isEffectiveReport
                && !r.isRecovered
                && r.kind != .manual
                && matchesPlantScope(r, plantID: plantID)
                && !Self.isStaleHistoricalCurveImport(r)
        }
    }

    var availableMonthKeys: [String] {
        var set = Set<String>()
        for r in records where matchesPlantScope(r, plantID: nil) {
            set.insert(r.monthKey)
        }
        set.insert(currentMonthKey)
        return set.sorted(by: >)
    }

    var availablePlants: [(id: String, name: String)] {
        var seen = Set<String>()
        var out: [(id: String, name: String)] = []
        for r in records where !r.plantID.isEmpty && matchesPlantScope(r, plantID: nil) && seen.insert(r.plantID).inserted {
            let label = (r.plantName.isEmpty || r.plantName == "正在加载…") ? r.plantID : r.plantName
            out.append((r.plantID, label))
        }
        return out.sorted { $0.name < $1.name }
    }

    func records(forMonth monthKey: String, plantID: String? = nil) -> [DataAnomalyRecord] {
        records.filter { r in
            r.monthKey == monthKey && matchesPlantScope(r, plantID: plantID)
        }
    }

    func monthlySummary(monthKey: String, plantID: String? = nil) -> MonthlySummary {
        let filtered = records(forMonth: monthKey, plantID: plantID)
        var effectiveTotal = 0
        var ongoingCount = 0
        var flatlineCount = 0
        var exceedanceCount = 0
        var manualCount = 0
        var pendingCount = 0
        var confirmedCount = 0
        var falsePositiveCount = 0
        var pointCounts: [String: Int] = [:]
        var plantCounts: [String: Int] = [:]

        for r in filtered {
            switch r.status {
            case .pending: pendingCount += 1
            case .confirmed: confirmedCount += 1
            case .falsePositive: falsePositiveCount += 1
            }
            guard r.isEffectiveReport else { continue }
            effectiveTotal += 1
            if !r.isRecovered && r.kind != .manual && !Self.isStaleHistoricalCurveImport(r) { ongoingCount += 1 }
            switch r.kind {
            case .flatline: flatlineCount += 1
            case .exceedance: exceedanceCount += 1
            case .manual: manualCount += 1
            }
            let pLabel = r.pointName.isEmpty ? "未命名测点" : r.pointName
            pointCounts[pLabel, default: 0] += 1
            let uLabel = (r.plantName.isEmpty || r.plantName == "正在加载…") ? "当前厂区" : r.plantName
            plantCounts[uLabel, default: 0] += 1
        }

        let topPoints = pointCounts
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(4)
            .map { (name: $0.key, count: $0.value) }
        let plantBreakdown = plantCounts
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .map { (plantName: $0.key, count: $0.value) }

        return MonthlySummary(
            monthKey: monthKey,
            effectiveTotal: effectiveTotal,
            ongoingCount: ongoingCount,
            flatlineCount: flatlineCount,
            exceedanceCount: exceedanceCount,
            manualCount: manualCount,
            pendingCount: pendingCount,
            confirmedCount: confirmedCount,
            falsePositiveCount: falsePositiveCount,
            topPoints: topPoints,
            plantBreakdown: plantBreakdown
        )
    }

    private func samePoint(pointID: String, pointName: String, record: DataAnomalyRecord) -> Bool {
        if !pointID.isEmpty && !record.pointID.isEmpty {
            return pointID == record.pointID
        }
        let n1 = DataAnomalyDetector.normalizedPointName(pointName)
        let n2 = DataAnomalyDetector.normalizedPointName(record.pointName)
        return !n1.isEmpty && n1 == n2
    }

    private func findMatchingRecordIndex(for incoming: DataAnomalyRecord) -> Int? {
        // 手工登记记录永不与自动记录互相吞并
        guard incoming.kind != .manual && incoming.source != .manual else { return nil }

        if let exact = records.firstIndex(where: { existing in
            guard existing.dedupKey == incoming.dedupKey, existing.source != .manual else { return false }
            if let exRec = existing.recoveredAt, incoming.startedAt > exRec.addingTimeInterval(5 * 60) {
                return false
            }
            if let inRec = incoming.recoveredAt, existing.startedAt > inRec.addingTimeInterval(5 * 60) {
                return false
            }
            return true
        }) {
            return exact
        }

        return records.firstIndex { existing in
            guard existing.source != .manual,
                  existing.kind == incoming.kind,
                  existing.plantID == incoming.plantID,
                  samePoint(pointID: incoming.pointID, pointName: incoming.pointName, record: existing) else { return false }

            // 极性检查：下限超标（如 pH<6）与上限超标（如 pH>9）不得误合并
            if incoming.kind == .exceedance,
               existing.peakNumeric != nil, incoming.peakNumeric != nil,
               existing.violatedUpper != incoming.violatedUpper {
                return false
            }

            // 同值事件：不同恒定数值的两段卡死不得误合并
            if incoming.kind == .flatline,
               let exVal = existing.peakNumeric, let inVal = incoming.peakNumeric,
               abs(exVal - inVal) > 1e-4 {
                return false
            }

            // 对称恢复边界保护：已恢复记录之外超过 5 分钟的新/旧事件一律视为独立异常；且未恢复的实时异常绝不吞并进已恢复记录！
            if incoming.source == .passiveLive && incoming.recoveredAt == nil && existing.recoveredAt != nil {
                return false
            }
            if let exRec = existing.recoveredAt,
               incoming.startedAt > exRec.addingTimeInterval(5 * 60) {
                return false
            }
            if let inRec = incoming.recoveredAt,
               existing.startedAt > inRec.addingTimeInterval(5 * 60) {
                return false
            }

            let margin: TimeInterval = 20 * 60
            let exStart = existing.startedAt.addingTimeInterval(-margin)
            let exEnd = existing.effectiveEndDate.addingTimeInterval(margin)
            let inStart = incoming.startedAt
            let inEnd = incoming.effectiveEndDate
            return inStart <= exEnd && inEnd >= exStart
        }
    }

    @discardableResult
    func upsert(_ incoming: DataAnomalyRecord, persistImmediately: Bool = true) -> UpsertOutcome {
        upsertReturningRecord(incoming, persistImmediately: persistImmediately).outcome
    }

    @discardableResult
    private func upsertReturningRecord(
        _ incoming: DataAnomalyRecord,
        persistImmediately: Bool = true
    ) -> (outcome: UpsertOutcome, record: DataAnomalyRecord, reordered: Bool) {
        // 严禁写入「平台报警」日志或进水超标记录，仅保存真实出水超标与进出水同值报告
        guard Self.isValidStoredRecord(incoming) else { return (.unchanged, incoming, false) }
        if let idx = findMatchingRecordIndex(for: incoming) {
            var existing = records[idx]
            let prev = existing

            existing.startedAt = min(existing.startedAt, incoming.startedAt)

            let incomingIsAuthoritativeCurve = (incoming.source == .autoScan || incoming.source == .curveImport)
            var didComputeAuthoritativeRecoverySpan = false

            // 恢复时间与恢复数值合并：优先精确的历史曲线恢复时刻，且纠正 passiveLive 的早退/延迟时间戳
            if let inRec = incoming.recoveredAt {
                if existing.recoveredAt == nil {
                    existing.recoveredAt = max(existing.startedAt, inRec)
                    if incomingIsAuthoritativeCurve {
                        existing.endedAt = max(incoming.endedAt, existing.recoveredAt ?? inRec)
                        existing.durationMinutes = max(0, Int(((existing.recoveredAt ?? inRec).timeIntervalSince(existing.startedAt) / 60.0).rounded()))
                        didComputeAuthoritativeRecoverySpan = true
                    }
                    if !incoming.recoveredValue.isEmpty { existing.recoveredValue = incoming.recoveredValue }
                } else if existing.source == .passiveLive && incomingIsAuthoritativeCurve {
                    existing.recoveredAt = max(existing.startedAt, inRec)
                    existing.endedAt = max(incoming.endedAt, inRec)
                    existing.durationMinutes = max(0, Int((inRec.timeIntervalSince(existing.startedAt) / 60.0).rounded()))
                    didComputeAuthoritativeRecoverySpan = true
                    if !incoming.recoveredValue.isEmpty { existing.recoveredValue = incoming.recoveredValue }
                } else if existing.recoveredValue.isEmpty && !incoming.recoveredValue.isEmpty {
                    existing.recoveredValue = incoming.recoveredValue
                }
            } else if existing.source == .passiveLive,
                      incomingIsAuthoritativeCurve,
                      let exRec = existing.recoveredAt,
                      incoming.endedAt > exRec {
                // passiveLive 在短暂抖动时误标恢复，而权威历史曲线表明仍在持续异常 -> 清除误标恢复
                existing.recoveredAt = nil
                existing.recoveredValue = ""
            }

            if !didComputeAuthoritativeRecoverySpan {
                let mergedEnd = max(existing.endedAt, incoming.endedAt, existing.recoveredAt ?? .distantPast)
                existing.endedAt = mergedEnd
                let spanMin = max(0, Int((existing.effectiveEndDate.timeIntervalSince(existing.startedAt) / 60.0).rounded()))
                existing.durationMinutes = max(existing.durationMinutes, incoming.durationMinutes, spanMin)
            }

            let incomingHasMoreContext = incoming.sampleCount >= existing.sampleCount
            existing.sampleCount = max(existing.sampleCount, incoming.sampleCount)

            if existing.source == .passiveLive && incomingIsAuthoritativeCurve {
                existing.source = incoming.source
            }

            // 仅超标类型执行峰值/谷值极值比较；同值类型保留自身恒定值
            if existing.kind == .exceedance {
                if let inPeak = incoming.peakNumeric, inPeak.isFinite {
                    if let exPeak = existing.peakNumeric, exPeak.isFinite {
                        let isMoreExtreme = existing.violatedUpper ? (inPeak > exPeak) : (inPeak < exPeak)
                        if isMoreExtreme {
                            existing.peakNumeric = inPeak
                            if !incoming.observedValue.isEmpty { existing.observedValue = incoming.observedValue }
                        } else if existing.observedValue.isEmpty && !incoming.observedValue.isEmpty {
                            existing.observedValue = incoming.observedValue
                        }
                    } else {
                        existing.peakNumeric = inPeak
                        existing.violatedUpper = incoming.violatedUpper
                        if !incoming.observedValue.isEmpty {
                            existing.observedValue = incoming.observedValue
                        }
                    }
                } else if !incoming.observedValue.isEmpty && (existing.observedValue.isEmpty || incomingHasMoreContext) {
                    existing.observedValue = incoming.observedValue
                }
            } else if !incoming.observedValue.isEmpty && existing.observedValue.isEmpty {
                existing.observedValue = incoming.observedValue
                if existing.peakNumeric == nil, let inVal = incoming.peakNumeric, inVal.isFinite {
                    existing.peakNumeric = inVal
                }
            }

            if !incoming.thresholdText.isEmpty && existing.thresholdText.isEmpty {
                existing.thresholdText = incoming.thresholdText
            }
            if (existing.plantName.isEmpty || existing.plantName == "正在加载…")
                && !incoming.plantName.isEmpty && incoming.plantName != "正在加载…" {
                existing.plantName = incoming.plantName
            }
            if existing.pointID.isEmpty && !incoming.pointID.isEmpty {
                existing.pointID = incoming.pointID
            }
            if existing.unitText.isEmpty && !incoming.unitText.isEmpty {
                existing.unitText = incoming.unitText
            }
            if existing.reason.isEmpty && !incoming.reason.isEmpty {
                existing.reason = incoming.reason
            }

            if existing == prev { return (.unchanged, existing, false) }
            records[idx] = existing
            var didReorder = false
            if existing.startedAt != prev.startedAt {
                records.sort { $0.startedAt > $1.startedAt }
                didReorder = true
            }
            if persistImmediately { persistRecords() }
            return (.updated, existing, didReorder)
        }

        records.insert(incoming, at: 0)
        records.sort { $0.startedAt > $1.startedAt }
        if records.count > 2000 {
            records = Array(records.prefix(2000))
        }
        if persistImmediately { persistRecords() }
        return (.inserted, incoming, true)
    }

    @discardableResult
    func importCurveRecords(_ incoming: [DataAnomalyRecord]) -> (inserted: Int, updated: Int) {
        var ins = 0
        var upd = 0
        var justRecovered: DataAnomalyRecord? = nil
        for rec in incoming.sorted(by: { $0.startedAt < $1.startedAt }) {
            let res = upsertReturningRecord(rec, persistImmediately: false)
            switch res.outcome {
            case .inserted: ins += 1
            case .updated:
                upd += 1
                if res.record.isRecovered { justRecovered = res.record }
            case .unchanged: break
            }
        }
        if ins > 0 || upd > 0 {
            persistRecords()
            syncLiveActivity(latestRecovered: justRecovered)
        }
        return (ins, upd)
    }

    func updateRecord(
        id: String,
        status: DataAnomalyRecord.Status,
        reason: String,
        recoveredAt: Date?? = nil,
        recoveredValue: String? = nil
    ) {
        guard let idx = records.firstIndex(where: { $0.id == id }) else { return }
        let wasUnrecovered = records[idx].recoveredAt == nil
        records[idx].status = status
        records[idx].reason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        if let wrappedRecovery = recoveredAt {
            records[idx].recoveredAt = wrappedRecovery.map { max(records[idx].startedAt, $0) }
            if let recAt = records[idx].recoveredAt {
                records[idx].endedAt = max(records[idx].endedAt, recAt)
                let dur = max(0, Int((recAt.timeIntervalSince(records[idx].startedAt) / 60.0).rounded()))
                records[idx].durationMinutes = dur
            }
        }
        if let recoveredValue {
            records[idx].recoveredValue = recoveredValue.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if records[idx].isRecovered || !records[idx].isEffectiveReport {
            alertedRecordIDs.remove(records[idx].id)
        }
        let justRec = (wasUnrecovered && records[idx].recoveredAt != nil) ? records[idx] : nil
        persistRecords()
        syncLiveActivity(latestRecovered: justRec)
    }

    func deleteRecord(id: String) {
        let before = records.count
        records.removeAll { $0.id == id }
        alertedRecordIDs.remove(id)
        if records.count != before {
            persistRecords()
            syncLiveActivity()
        }
    }

    /// 退出账号或会话切换时仅取消在途巡检、清空内存临时锚点并收紧账号视图隔离，永久异常档案文件绝对保留
    func resetSessionTransientState() {
        cancelScan()
        scheduledAutoScanTask?.cancel()
        scheduledAutoScanTask = nil
        scheduledAutoScanPlantID = nil
        liveFlatlineAnchors.removeAll()
        alertedRecordIDs.removeAll()
        alertChannel.latestAlertEvent = nil
        if self === Self.shared {
            authorizedPlantIDs = []
            PatrolAlarmLiveActivityManager.shared.sync(ongoingAlarms: [], latestRecovered: nil, enabled: false)
        }
        if hasDeferredPersist {
            persistRecords()
        }
    }

    /// 退入后台时立即中止未完成的静默自动巡检并将延迟写入安全刷盘，节省电量且零丢记录
    func handleAppBackgrounded() {
        scheduledAutoScanTask?.cancel()
        scheduledAutoScanTask = nil
        scheduledAutoScanPlantID = nil
        if scanInFlight && !scanState.isScanning {
            cancelScan()
        }
        if hasDeferredPersist {
            persistRecords()
        }
    }

    /// 同步当前未恢复异常状态到系统灵动岛与锁屏实时活动（仅全局单例且完成读盘后触发，隔离单元测试实例）
    func syncLiveActivity(latestRecovered: DataAnomalyRecord? = nil, activePlantID: String? = nil) {
        guard self === Self.shared, isRecordsLoaded else { return }
        let enabled = config.alarmAlertEnabled && config.liveActivityEnabled
        PatrolAlarmLiveActivityManager.shared.sync(
            ongoingAlarms: activeOngoingAlarms(plantID: activePlantID),
            latestRecovered: latestRecovered,
            enabled: enabled
        )
    }

    /// 获取当前仍未恢复的实时报警列表（同时覆盖「同值超时未变」与「数据超标」；自动去重避免与警戒线横幅重复显示）
    func activeOngoingAlarms(
        plantID: String? = nil,
        excludingExceedancePointIDs: Set<String> = [],
        excludingExceedancePointNames: Set<String> = [],
        now: Date = Date()
    ) -> [DataAnomalyRecord] {
        guard config.alarmAlertEnabled else { return [] }
        return records.filter { r in
            guard r.isEffectiveReport, !r.isRecovered, r.kind != .manual,
                  matchesPlantScope(r, plantID: plantID),
                  !Self.isStaleHistoricalCurveImport(r) else { return false }
            let cutoff: TimeInterval = r.source == .curveImport ? (2 * 3600) : (24 * 3600)
            guard now.timeIntervalSince(r.effectiveEndDate) <= cutoff else { return false }
            if r.kind == .exceedance {
                if !r.pointID.isEmpty && excludingExceedancePointIDs.contains(r.pointID) {
                    return false
                }
                if !excludingExceedancePointNames.isEmpty {
                    let normName = DataAnomalyDetector.normalizedPointName(r.pointName)
                    if !normName.isEmpty && excludingExceedancePointNames.contains(normName) {
                        return false
                    }
                }
            }
            return true
        }
    }

    /// 新发现「未恢复」同值或超标异常时触发声音、震动与顶部报警提示（按 canonical record.id 去重，已排除/已恢复项绝不误响）
    @discardableResult
    func triggerOngoingAlarmIfNeeded(
        _ candidates: [DataAnomalyRecord],
        now: Date = Date(),
        playFeedback: Bool = true
    ) -> Bool {
        guard config.alarmAlertEnabled else { return false }
        let fresh = candidates.filter { r in
            guard r.isEffectiveReport, !r.isRecovered, r.kind != .manual else { return false }
            guard now.timeIntervalSince(r.effectiveEndDate) <= 6 * 3600 else { return false }
            return !alertedRecordIDs.contains(r.id)
        }
        guard !fresh.isEmpty else { return false }
        for r in fresh { alertedRecordIDs.insert(r.id) }
        pruneAlertedIDs()

        let primary = fresh.first(where: { $0.kind == .exceedance }) ?? fresh[0]
        let extra = fresh.count > 1 ? " 等 \(fresh.count) 项" : ""
        let msg: String = {
            if primary.kind == .flatline {
                let dur = DataAnomalyRecord.formatDuration(minutes: max(primary.durationMinutes, config.flatlineHours * 60))
                return "同值报警：\(primary.pointName) 已连续 \(dur) 无变化\(extra)"
            }
            return "超标报警：\(primary.pointName) \(primary.observedValue)\(extra)"
        }()
        alertChannel.latestAlertEvent = AlertEvent(message: msg)

        if playFeedback && now.timeIntervalSince(lastAlarmFeedbackAt) >= 5.0 {
            lastAlarmFeedbackAt = now
            Haptics.warning()
            let soundEnabled = UserDefaults.standard.object(forKey: "alarmSoundEnabled") as? Bool ?? true
            if soundEnabled {
                AudioServicesPlaySystemSound(1007)
            }
        }
        return true
    }

    private func pruneAlertedIDs() {
        guard alertedRecordIDs.count > 100 else { return }
        let activeIDs = Set(records.filter { $0.isEffectiveReport && !$0.isRecovered }.map(\.id))
        alertedRecordIDs = alertedRecordIDs.intersection(activeIDs)
    }

    /// 首页/生产监视实时数据刷新时自动监测：
    /// 1) 测点超标 -> 立即建档、更新峰值并声音/横幅/灵动岛报警；回落正常 -> 自动盖戳恢复时间与恢复读数；
    /// 2) 测点持续同值超过设定小时数 -> 自动建档并同值报警；数值重新变化 -> 自动盖戳恢复时间与恢复读数！
    func observeLiveReadings(
        plantID: String,
        plantName: String,
        readings: [(pointID: String, name: String, valueText: String, digital: Bool)],
        operatorName: String,
        now: Date = Date(),
        playFeedback: Bool = true
    ) {
        guard !plantID.isEmpty, !readings.isEmpty else { return }
        let minFlatlineSeconds = Double(max(1, config.flatlineHours)) * 3600.0
        let onlyInOut = config.inflowOutflowOnly
        let skipZeroFlow = config.ignoreZeroFlowFlatline
        let flowUpperLimit = config.effectiveOutflowFlowUpperLimit(forPlantID: plantID)
        let safePlantName = plantName == "正在加载…" ? "" : plantName
        var changed = false
        var needsSort = false
        var urgentPersist = false
        var newlyTriggeredOngoing: [DataAnomalyRecord] = []
        var latestRecoveredRecord: DataAnomalyRecord? = nil
        var seenPointKeys = Set<String>()

        // 预筛当前厂区未恢复记录索引（O(R) 一次，避免 30s 轮询内 O(R×N) 全表扫描）
        var openExceedIndices: [Int] = []
        var openFlatlineIndices: [Int] = []
        for idx in records.indices {
            let r = records[idx]
            guard r.source != .manual, r.recoveredAt == nil, r.plantID == plantID,
                  now.timeIntervalSince(r.startedAt) <= 72 * 3600 else { continue }
            if r.kind == .exceedance {
                openExceedIndices.append(idx)
            } else if r.kind == .flatline {
                openFlatlineIndices.append(idx)
            }
        }

        for item in readings where !item.digital {
            guard let numeric = SCADALimitStore.parseNumericValue(item.valueText), numeric.isFinite else { continue }
            let normName = DataAnomalyDetector.normalizedPointName(item.name)
            let ptKey = item.pointID.isEmpty ? normName : item.pointID
            guard !ptKey.isEmpty, seenPointKeys.insert(ptKey).inserted else { continue }

            // 仅在真正写入/更新文本时惰性解析单位与数值字符串，消除常规轮询的无效字符串分配
            var cachedUnit: String?
            var cachedFormatted: String?
            func resolveUnit() -> String {
                if let cachedUnit { return cachedUnit }
                let u = PlantReadingValue.splitNumberAndUnit(PlantReadingValue.displayValue(item.valueText)).unit
                cachedUnit = u
                return u
            }
            func resolveFormatted() -> String {
                if let cachedFormatted { return cachedFormatted }
                let f = DataAnomalyDetector.formatValue(numeric, unit: resolveUnit())
                cachedFormatted = f
                return f
            }

            // A. 超标实时建档 / 峰值更新 / 恢复盖戳
            let custom = limitStore.limit(forPointID: item.pointID, name: item.name)
            var standard = DataAnomalyDetector.effectiveStandardLimit(
                for: item.name,
                customLimit: custom,
                outflowFlowUpperLimit: flowUpperLimit
            )
            if standard == nil && !item.pointID.isEmpty {
                // 跨页测点名称缺方向前缀（如生产监视裸名「COD」对应首页「出水COD」同 pointID）时仍沿用未恢复记录的判定标准做恢复盖戳
                if let matchedOpenIdx = openExceedIndices.first(where: { records[$0].pointID == item.pointID }) {
                    standard = DataAnomalyDetector.effectiveStandardLimit(
                        for: records[matchedOpenIdx].pointName,
                        customLimit: custom,
                        outflowFlowUpperLimit: flowUpperLimit
                    )
                }
            }
            if let standard {
                if standard.isExceeded(by: numeric) {
                    let isUpper = (standard.upper != nil && numeric > (standard.upper ?? .infinity))
                    if let openIdx = openExceedIndices.first(where: { idx in
                        let r = records[idx]
                        return r.recoveredAt == nil
                            && samePoint(pointID: item.pointID, pointName: item.name, record: r)
                            && (r.peakNumeric == nil || r.violatedUpper == isUpper)
                            && now.timeIntervalSince(r.startedAt) >= -300
                            && now.timeIntervalSince(r.startedAt) <= 48 * 3600
                    }) {
                        var existing = records[openIdx]
                        let prev = existing
                        let shouldUpdatePeak: Bool = {
                            guard let prevPeak = existing.peakNumeric else { return true }
                            return isUpper ? (numeric > prevPeak) : (numeric < prevPeak)
                        }()
                        let heartbeatDue = now.timeIntervalSince(existing.endedAt) >= 300
                        if existing.pointID.isEmpty && !item.pointID.isEmpty {
                            existing.pointID = item.pointID
                            urgentPersist = true
                        }
                        if existing.plantName.isEmpty && !safePlantName.isEmpty {
                            existing.plantName = safePlantName
                        }
                        if shouldUpdatePeak {
                            existing.peakNumeric = numeric
                            existing.violatedUpper = isUpper
                            existing.observedValue = (isUpper ? "峰值 " : "谷值 ") + resolveFormatted()
                            existing.endedAt = max(existing.endedAt, now)
                            existing.durationMinutes = max(existing.durationMinutes, max(0, Int((existing.endedAt.timeIntervalSince(existing.startedAt) / 60.0).rounded())))
                            existing.sampleCount += 1
                            urgentPersist = true
                        } else if heartbeatDue {
                            existing.endedAt = max(existing.endedAt, now)
                            existing.durationMinutes = max(existing.durationMinutes, max(0, Int((existing.endedAt.timeIntervalSince(existing.startedAt) / 60.0).rounded())))
                            existing.sampleCount += 1
                        }
                        if existing != prev {
                            records[openIdx] = existing
                            changed = true
                        }
                    } else {
                        let polarity = isUpper ? "hi" : "lo"
                        let dedup = "exceed|\(plantID)|\(ptKey)|\(polarity)|\(DataAnomalyDetector.minuteBucket(now))"
                        let rec = DataAnomalyRecord(
                            id: UUID().uuidString,
                            dedupKey: dedup,
                            kind: .exceedance,
                            source: .passiveLive,
                            status: .pending,
                            plantID: plantID,
                            plantName: safePlantName,
                            pointID: item.pointID,
                            pointName: item.name,
                            unitText: resolveUnit(),
                            startedAt: now,
                            endedAt: now,
                            recoveredAt: nil,
                            recoveredValue: "",
                            peakNumeric: numeric,
                            violatedUpper: isUpper,
                            detectedAt: now,
                            durationMinutes: 0,
                            sampleCount: 1,
                            observedValue: (isUpper ? "峰值 " : "谷值 ") + resolveFormatted(),
                            thresholdText: standard.badgeText,
                            reason: "",
                            operatorName: operatorName
                        )
                        let res = upsertReturningRecord(rec, persistImmediately: false)
                        if res.outcome != .unchanged {
                            changed = true
                            urgentPersist = true
                            if res.reordered {
                                needsSort = true
                                openExceedIndices = records.indices.filter {
                                    let r = records[$0]
                                    return r.kind == .exceedance && r.source != .manual && r.recoveredAt == nil
                                        && r.plantID == plantID && now.timeIntervalSince(r.startedAt) <= 72 * 3600
                                }
                                openFlatlineIndices = records.indices.filter {
                                    let r = records[$0]
                                    return r.kind == .flatline && r.source != .manual && r.recoveredAt == nil
                                        && r.plantID == plantID && now.timeIntervalSince(r.startedAt) <= 72 * 3600
                                }
                            }
                        }
                        if res.record.isEffectiveReport && !res.record.isRecovered {
                            newlyTriggeredOngoing.append(res.record)
                        }
                    }
                } else {
                    for idx in openExceedIndices {
                        let r = records[idx]
                        guard r.recoveredAt == nil,
                              samePoint(pointID: item.pointID, pointName: item.name, record: r),
                              now > r.startedAt else { continue }
                        let recAt = max(r.endedAt, now)
                        if records[idx].pointID.isEmpty && !item.pointID.isEmpty {
                            records[idx].pointID = item.pointID
                        }
                        records[idx].recoveredAt = recAt
                        records[idx].endedAt = recAt
                        records[idx].recoveredValue = resolveFormatted()
                        records[idx].durationMinutes = max(r.durationMinutes, max(1, Int((recAt.timeIntervalSince(r.startedAt) / 60.0).rounded())))
                        alertedRecordIDs.remove(records[idx].id)
                        latestRecoveredRecord = records[idx]
                        changed = true
                        urgentPersist = true
                    }
                }
            }

            // B1. 同值（连续多小时无变化）实时恢复盖戳与保活
            var matchedOpenFlatline = false
            for idx in openFlatlineIndices {
                let r = records[idx]
                guard r.recoveredAt == nil,
                      samePoint(pointID: item.pointID, pointName: item.name, record: r),
                      now > r.startedAt else { continue }
                matchedOpenFlatline = true
                if records[idx].pointID.isEmpty && !item.pointID.isEmpty {
                    records[idx].pointID = item.pointID
                    changed = true
                    urgentPersist = true
                }
                if let stuckVal = r.peakNumeric {
                    if abs(numeric - stuckVal) > 1e-4 {
                        let recAt = max(r.endedAt, now)
                        records[idx].recoveredAt = recAt
                        records[idx].endedAt = recAt
                        records[idx].recoveredValue = resolveFormatted()
                        records[idx].durationMinutes = max(r.durationMinutes, max(1, Int((recAt.timeIntervalSince(r.startedAt) / 60.0).rounded())))
                        alertedRecordIDs.remove(records[idx].id)
                        latestRecoveredRecord = records[idx]
                        changed = true
                        urgentPersist = true
                    } else if now.timeIntervalSince(r.endedAt) >= 300 {
                        records[idx].endedAt = now
                        records[idx].durationMinutes = max(r.durationMinutes, Int((now.timeIntervalSince(r.startedAt) / 60.0).rounded()))
                        changed = true
                    }
                } else {
                    // 平台报警导入的无 peakNumeric 同值记录：首次观测到当前值时建立参考基线，后续变化即可自动盖戳恢复
                    records[idx].peakNumeric = numeric
                    if records[idx].observedValue.isEmpty {
                        records[idx].observedValue = resolveFormatted()
                    }
                    changed = true
                }
            }

            // B2. 连续监测同值锚点（35 分钟内连续读到同一数值且持续达到 flatlineHours -> 立即记录并报警；进水仅统计 COD 与氨氮）
            let isExcludedInflow = DataAnomalyDetector.isInflowPoint(item.name) && !DataAnomalyDetector.isInflowOutflowMonitoredPoint(item.name)
            if !isExcludedInflow && (!onlyInOut || DataAnomalyDetector.isInflowOutflowMonitoredPoint(item.name)) {
                let anchorKey = "\(plantID)|\(ptKey)"
                let ignoreZero = skipZeroFlow && DataAnomalyDetector.isFlowPoint(item.name) && abs(numeric) <= 1e-4
                if ignoreZero {
                    liveFlatlineAnchors.removeValue(forKey: anchorKey)
                } else if var anchor = liveFlatlineAnchors[anchorKey],
                          anchor.lastSeenAt.timeIntervalSince(now) <= 60,
                          now.timeIntervalSince(anchor.lastSeenAt) <= 35 * 60,
                          abs(numeric - anchor.value) <= 1e-4 {
                    anchor.lastSeenAt = max(anchor.lastSeenAt, now)
                    anchor.sampleCount += 1
                    liveFlatlineAnchors[anchorKey] = anchor
                    let span = anchor.lastSeenAt.timeIntervalSince(anchor.firstSeenAt)
                    if !matchedOpenFlatline && anchor.sampleCount >= 2 && span >= minFlatlineSeconds {
                        let durMin = max(1, Int((span / 60.0).rounded()))
                        let dedup = "flatline|\(plantID)|\(ptKey)|\(DataAnomalyDetector.minuteBucket(anchor.firstSeenAt))"
                        let rec = DataAnomalyRecord(
                            id: UUID().uuidString,
                            dedupKey: dedup,
                            kind: .flatline,
                            source: .passiveLive,
                            status: .pending,
                            plantID: plantID,
                            plantName: safePlantName,
                            pointID: item.pointID,
                            pointName: item.name,
                            unitText: resolveUnit(),
                            startedAt: anchor.firstSeenAt,
                            endedAt: anchor.lastSeenAt,
                            recoveredAt: nil,
                            recoveredValue: "",
                            peakNumeric: anchor.value,
                            violatedUpper: true,
                            detectedAt: now,
                            durationMinutes: durMin,
                            sampleCount: anchor.sampleCount,
                            observedValue: resolveFormatted(),
                            thresholdText: "连续 ≥\(config.flatlineHours) 小时同值无变化",
                            reason: "",
                            operatorName: operatorName
                        )
                        let res = upsertReturningRecord(rec, persistImmediately: false)
                        if res.outcome != .unchanged {
                            changed = true
                            if res.outcome == .inserted { urgentPersist = true }
                            if res.reordered {
                                needsSort = true
                                openExceedIndices = records.indices.filter {
                                    let r = records[$0]
                                    return r.kind == .exceedance && r.source != .manual && r.recoveredAt == nil
                                        && r.plantID == plantID && now.timeIntervalSince(r.startedAt) <= 72 * 3600
                                }
                                openFlatlineIndices = records.indices.filter {
                                    let r = records[$0]
                                    return r.kind == .flatline && r.source != .manual && r.recoveredAt == nil
                                        && r.plantID == plantID && now.timeIntervalSince(r.startedAt) <= 72 * 3600
                                }
                            }
                        }
                        if res.record.isEffectiveReport && !res.record.isRecovered {
                            newlyTriggeredOngoing.append(res.record)
                        }
                    }
                } else {
                    liveFlatlineAnchors[anchorKey] = LiveFlatlineAnchor(
                        value: numeric,
                        firstSeenAt: now,
                        lastSeenAt: now,
                        sampleCount: 1
                    )
                }
            }
        }

        // 定期淘汰过期实时锚点（> 40 分钟未刷新），杜绝内存增长
        if liveFlatlineAnchors.count > 80 {
            liveFlatlineAnchors = liveFlatlineAnchors.filter { now.timeIntervalSince($0.value.lastSeenAt) <= 40 * 60 }
        }

        if changed {
            if needsSort {
                records.sort { $0.startedAt > $1.startedAt }
            }
            if urgentPersist || abs(now.timeIntervalSince(lastLivePersistNow)) >= 120 {
                lastLivePersistNow = now
                persistRecords()
            } else {
                hasDeferredPersist = true
            }
            if urgentPersist || latestRecoveredRecord != nil {
                syncLiveActivity(latestRecovered: latestRecoveredRecord, activePlantID: plantID)
            }
        }
        if !newlyTriggeredOngoing.isEmpty {
            triggerOngoingAlarmIfNeeded(newlyTriggeredOngoing, now: now, playFeedback: playFeedback)
        }
    }

    func recordPassiveExceedances(
        plantID: String,
        plantName: String,
        readings: [(pointID: String, name: String, valueText: String, digital: Bool)],
        operatorName: String
    ) {
        observeLiveReadings(plantID: plantID, plantName: plantName, readings: readings, operatorName: operatorName)
    }

    private static var isCameraVideoBusy: Bool {
        CameraAudioSessionCoordinator.shared.hasActivePlayback
            || FloatingCameraPIPManager.shared.activeStream != nil
            || FloatingCameraPIPManager.shared.returnTarget != nil
    }

    /// 静默后台巡检必须避让所有前台页面加载、图片下载与监控探活，绝不与用户操作争抢慢服务器带宽
    private static var shouldYieldBackgroundScan: Bool {
        isCameraVideoBusy
            || Net.shared.hasActiveForegroundTraffic
            || AttachmentMediaCache.shared.hasActiveUserDownload
            || CameraReachabilityStore.shared.isProbing
    }

    /// 静默自动巡检调度器：在进入 App / 切回前台 / 切换厂区后延迟 22 秒低优空闲执行，15 分钟内同厂去重，绝不抢占前台带宽
    func scheduleAutoScanIfNeeded(
        plantID: String,
        plantName: String,
        operatorName: String,
        orgUnits: [OrgUnit],
        isAggregate: Bool
    ) {
        guard config.autoScanEnabled, !isAggregate, !plantID.isEmpty, !scanInFlight else { return }
        if let last = lastAutoScanByPlant[plantID],
           Date().timeIntervalSince(last) < Self.autoScanCooldownSeconds {
            return
        }
        let info = ProcessInfo.processInfo
        if info.isLowPowerModeEnabled || info.thermalState == .serious || info.thermalState == .critical {
            return
        }
        if Self.isCameraVideoBusy {
            return
        }
        if scheduledAutoScanTask != nil && scheduledAutoScanPlantID == plantID {
            return
        }

        scheduledAutoScanTask?.cancel()
        scheduledAutoScanPlantID = plantID
        scheduledAutoScanTask = Task { @MainActor [weak self] in
            defer {
                if self?.scheduledAutoScanPlantID == plantID {
                    self?.scheduledAutoScanTask = nil
                    self?.scheduledAutoScanPlantID = nil
                }
            }
            try? await Task.sleep(nanoseconds: 22_000_000_000)
            guard !Task.isCancelled, let self else { return }
            // 若用户仍在看图/探活/加载业务页面，再顺延等待最多 2 轮（每次 15 秒）直至网络真正空闲
            for _ in 0..<2 {
                guard Self.shouldYieldBackgroundScan else { break }
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled else { return }
            }
            guard self.config.autoScanEnabled, !self.scanInFlight else { return }
            if Self.shouldYieldBackgroundScan { return }
            if let last = self.lastAutoScanByPlant[plantID],
               Date().timeIntervalSince(last) < Self.autoScanCooldownSeconds {
                return
            }
            let lookbackHours: Double = {
                guard let prev = self.lastAutoScanByPlant[plantID] else { return 12 }
                let gapHours = Date().timeIntervalSince(prev) / 3600.0
                return min(24, max(8, gapHours + 2))
            }()
            _ = await self.scanPlant(
                plantID: plantID,
                plantName: plantName,
                operatorName: operatorName,
                orgUnits: orgUnits,
                isAggregate: isAggregate,
                lookbackHours: lookbackHours,
                silentBackground: true
            )
        }
    }

    func cancelScan() {
        scheduledAutoScanTask?.cancel()
        scheduledAutoScanTask = nil
        activeScanToken = UUID()
        activeScanTask?.cancel()
        activeScanTask = nil
        scanInFlight = false
        if scanState.isScanning { scanState.isScanning = false }
        if !scanState.scanProgressText.isEmpty { scanState.scanProgressText = "" }
        if scanState.scanProgressFraction != 0 { scanState.scanProgressFraction = 0 }
    }

    /// 扫描指定厂区进出水历史数据（同值卡死 + 一级A/警戒线超标 + 精确恢复时刻）并可选合并后台近 7 天异常报警
    func scanPlant(
        plantID: String,
        plantName: String,
        operatorName: String,
        orgUnits: [OrgUnit],
        isAggregate: Bool,
        lookbackHours: Double = 24,
        silentBackground: Bool = false
    ) async -> ScanOutcome {
        if scanInFlight {
            return ScanOutcome(scannedPoints: 0, insertedCount: 0, updatedCount: 0, alarmImportedCount: 0, errorMessage: nil)
        }
        guard !plantID.isEmpty else {
            return ScanOutcome(scannedPoints: 0, insertedCount: 0, updatedCount: 0, alarmImportedCount: 0, errorMessage: "请先选择具体厂区")
        }

        // 同步抢占扫描锁并签发独立 token，杜绝双入竞态与旧任务 defer 误伤新任务
        let token = UUID()
        activeScanToken = token
        scanInFlight = true
        if !silentBackground {
            scanState.isScanning = true
            scanState.scanProgressText = "正在读取厂区进出水测点…"
            scanState.scanProgressFraction = 0.08
        }

        let safePlantName = plantName == "正在加载…" ? "" : plantName

        let task = Task<ScanOutcome, Never> { @MainActor in
            defer {
                if activeScanToken == token {
                    scanInFlight = false
                    if scanState.isScanning { scanState.isScanning = false }
                    if !scanState.scanProgressText.isEmpty { scanState.scanProgressText = "" }
                    if scanState.scanProgressFraction != 0 { scanState.scanProgressFraction = 0 }
                    activeScanTask = nil
                }
            }

            let now = Date()
            let clampedHours = min(168, max(6, lookbackHours))
            let window = DateInterval(start: now.addingTimeInterval(-clampedHours * 3600), end: now)
            let flatlineHours = Double(max(1, config.flatlineHours))
            let onlyInOut = config.inflowOutflowOnly
            let skipZeroFlow = config.ignoreZeroFlowFlatline
            var inserted = 0
            var updated = 0
            var scannedCount = 0
            var firstError: String?
            var abortedForCamera = false
            var newlyDetectedOngoing: [DataAnomalyRecord] = []

            // 1. 拉取厂区实际进出水实时测点清单（严格基于真实曲线数值判定一级A超标与连续同值，绝不抓取平台报警日志）
            let plantsToScan: [(id: String, name: String)] = {
                if !isAggregate {
                    return [(plantID, safePlantName)]
                }
                // 静默后台巡检不在汇总层级全厂并发拉曲线，仅在用户手动点击「立即巡检」时逐厂巡检
                if silentBackground { return [] }
                return orgUnits.filter(\.isPlant).map { ($0.id, $0.name) }
            }()

            var targetPoints: [(plantID: String, plantName: String, id: String, name: String, unit: String, customLimit: SCADALimitRange?)] = []
            for plant in plantsToScan {
                if Task.isCancelled || activeScanToken != token { break }
                if silentBackground && Self.shouldYieldBackgroundScan {
                    abortedForCamera = true
                    break
                }
                if !silentBackground && plantsToScan.count > 1 {
                    scanState.scanProgressText = "正在读取 \(plant.name) 进出水测点…"
                }
                do {
                    let grouped = try await HomePlantReadings.fetchOrCached(
                        unit: plant.id,
                        maxAge: 180,
                        background: silentBackground
                    )
                    var candidates: [HomePlantReadings.Reading] = grouped[.quality] ?? []
                    candidates.append(contentsOf: grouped[.flow] ?? [])
                    if onlyInOut {
                        candidates.append(contentsOf: grouped[.instrument] ?? [])
                    }
                    var seenIDs = Set<String>()
                    for row in candidates where !row.digital && !row.pointId.isEmpty {
                        guard seenIDs.insert(row.pointId).inserted else { continue }
                        if onlyInOut && !DataAnomalyDetector.isInflowOutflowMonitoredPoint(row.name) { continue }
                        // 即使关闭「仅检测进出水核心测点」，进水也仅统计 COD 与氨氮（跳过进水 pH、进水流量、进水 TN/TP）
                        if DataAnomalyDetector.isInflowPoint(row.name) && !DataAnomalyDetector.isInflowOutflowMonitoredPoint(row.name) {
                            continue
                        }
                        let unitStr = PlantReadingValue.splitNumberAndUnit(PlantReadingValue.displayValue(row.value)).unit
                        let custom = limitStore.limit(forPointID: row.pointId, name: row.name)
                        targetPoints.append((plant.id, plant.name, row.pointId, row.name, unitStr, custom))
                    }
                } catch {
                    if !(error is CancellationError) && firstError == nil {
                        firstError = error.localizedDescription
                    }
                }
            }

            if Task.isCancelled || activeScanToken != token {
                return ScanOutcome(scannedPoints: 0, insertedCount: 0, updatedCount: 0, alarmImportedCount: 0, errorMessage: nil, isCancelled: true)
            }
            if abortedForCamera || (silentBackground && Self.shouldYieldBackgroundScan) {
                return ScanOutcome(scannedPoints: 0, insertedCount: 0, updatedCount: 0, alarmImportedCount: 0, errorMessage: nil, isCancelled: true)
            }

            // 2. 并发拉取各测点历史曲线并在子任务后台线程完成实际数值超标与同值识别（静默后台限单路轻节奏，零前台抢占）
            let defaultBizID = Net.shared.bizid
            let totalWork = max(1, targetPoints.count)
            var completedWork = 0

            if !targetPoints.isEmpty {
                let concurrency = min(silentBackground ? 1 : 4, targetPoints.count)
                var nextIdx = 0

                await withTaskGroup(of: (Int, String, Result<[DataAnomalyRecord], Error>).self) { group in
                    @MainActor func enqueueNext() {
                        guard !Task.isCancelled, nextIdx < targetPoints.count else { return }
                        if silentBackground && Self.shouldYieldBackgroundScan {
                            abortedForCamera = true
                            return
                        }
                        let idx = nextIdx
                        let pt = targetPoints[idx]
                        let bizIDs: [String] = {
                            if silentBackground || pt.plantID == defaultBizID || defaultBizID.isEmpty {
                                return [pt.plantID]
                            }
                            return [pt.plantID, defaultBizID]
                        }()
                        let plantFlowUpper = config.effectiveOutflowFlowUpperLimit(forPlantID: pt.plantID)
                        let shouldPace = silentBackground && idx > 0
                        nextIdx += 1
                        group.addTask(priority: silentBackground ? .utility : .userInitiated) {
                            do {
                                if shouldPace {
                                    try await Task.sleep(nanoseconds: 250_000_000)
                                }
                                let list = try await PointHistoryScreen.fetchSeries(
                                    pointID: pt.id,
                                    bizIDs: bizIDs,
                                    window: window,
                                    background: silentBackground
                                )
                                let detected = DataAnomalyDetector.analyzeSeries(
                                    samples: list,
                                    pointID: pt.id,
                                    pointName: pt.name,
                                    unitText: pt.unit,
                                    plantID: pt.plantID,
                                    plantName: pt.plantName,
                                    customLimit: pt.customLimit,
                                    flatlineHours: flatlineHours,
                                    source: .autoScan,
                                    operatorName: operatorName,
                                    now: now,
                                    ignoreZeroFlowFlatline: skipZeroFlow,
                                    outflowFlowUpperLimit: plantFlowUpper
                                )
                                return (idx, pt.name, .success(detected))
                            } catch {
                                return (idx, pt.name, .failure(error))
                            }
                        }
                    }

                    for _ in 0..<concurrency { enqueueNext() }

                    for await (_, ptName, res) in group {
                        if Task.isCancelled || activeScanToken != token {
                            group.cancelAll()
                            break
                        }
                        if silentBackground && Self.shouldYieldBackgroundScan {
                            abortedForCamera = true
                            group.cancelAll()
                            break
                        }
                        completedWork += 1
                        if !silentBackground && activeScanToken == token {
                            scanState.scanProgressFraction = min(0.96, Double(completedWork) / Double(totalWork))
                            scanState.scanProgressText = "正在检测 \(completedWork)/\(targetPoints.count) · \(ptName)"
                        }

                        switch res {
                        case .success(let detected):
                            scannedCount += 1
                            // 按时间正序写入，确保早晚独立事件不互相错配
                            for rec in detected.reversed() {
                                let res = upsertReturningRecord(rec, persistImmediately: false)
                                switch res.outcome {
                                case .inserted:
                                    inserted += 1
                                    if res.record.isEffectiveReport && !res.record.isRecovered {
                                        newlyDetectedOngoing.append(res.record)
                                    }
                                case .updated:
                                    updated += 1
                                    if res.record.isEffectiveReport && !res.record.isRecovered {
                                        newlyDetectedOngoing.append(res.record)
                                    }
                                case .unchanged: break
                                }
                            }
                        case .failure(let err):
                            if firstError == nil && !(err is CancellationError) {
                                firstError = err.localizedDescription
                            }
                        }
                        enqueueNext()
                    }
                }
            }

            if inserted > 0 || updated > 0 {
                persistRecords()
            }
            if !newlyDetectedOngoing.isEmpty && !Task.isCancelled && activeScanToken == token {
                triggerOngoingAlarmIfNeeded(newlyDetectedOngoing, now: Date())
            }
            if !abortedForCamera && !Task.isCancelled && activeScanToken == token {
                syncLiveActivity(activePlantID: isAggregate ? nil : plantID)
                if scannedCount > 0 || firstError == nil {
                    let finishedAt = Date()
                    scanState.lastScanAt = finishedAt
                    lastAutoScanByPlant[plantID] = finishedAt
                    // 清理 30 天以上的旧厂区扫描时间戳
                    if lastAutoScanByPlant.count > 30 {
                        lastAutoScanByPlant = lastAutoScanByPlant.filter {
                            finishedAt.timeIntervalSince($0.value) <= 30 * 86_400
                        }
                    }
                    persistConfig()
                }
            }
            let wasStopped = abortedForCamera || Task.isCancelled || activeScanToken != token
            return ScanOutcome(
                scannedPoints: scannedCount,
                insertedCount: inserted,
                updatedCount: updated,
                alarmImportedCount: 0,
                errorMessage: scannedCount == 0 ? firstError : nil,
                isCancelled: wasStopped
            )
        }
        activeScanTask = task
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// 格式化发给领导的精简汇报清单（逐条「12月12日19时出水总磷超标，21时恢复正常」，按时间正序）
    func formatLeaderBriefListText(monthKey: String, plantID: String?, plantLabel: String) -> String {
        let items = records(forMonth: monthKey, plantID: plantID)
            .filter(\.isEffectiveReport)
            .sorted { $0.startedAt < $1.startedAt }
        if items.isEmpty {
            let plantPart = (plantLabel.isEmpty || plantLabel == "全部厂区") ? "" : " \(plantLabel)"
            return "\(DataAnomalyRecord.monthTitle(for: monthKey))\(plantPart) 无数据超标或同值异常"
        }
        let distinctPlants = Set(items.compactMap { $0.plantName.isEmpty ? nil : $0.plantName })
        let showPlantPrefix = (plantID == nil && distinctPlants.count > 1)
        if items.count == 1, let only = items.first {
            let prefix = (showPlantPrefix && !only.plantName.isEmpty) ? "[\(only.plantName)] " : ""
            return "\(prefix)\(only.leaderBriefText)"
        }
        return items.enumerated().map { idx, r in
            let prefix = (showPlantPrefix && !r.plantName.isEmpty) ? "[\(r.plantName)] " : ""
            return "\(idx + 1). \(prefix)\(r.leaderBriefText)"
        }.joined(separator: "\n")
    }

    /// 格式化单月异常报告纯文字汇总（含异常时间、恢复时间与恢复值，可直接复制发微信群/留档）
    func formatMonthlyReportText(monthKey: String, plantID: String?, plantLabel: String) -> String {
        let summary = monthlySummary(monthKey: monthKey, plantID: plantID)
        let items = records(forMonth: monthKey, plantID: plantID).filter(\.isEffectiveReport)
        let title = DataAnomalyRecord.monthTitle(for: monthKey)
        var lines: [String] = []
        lines.append("【\(title) \(plantLabel) 数据异常统计报告】")
        lines.append("有效异常报告总计：\(summary.effectiveTotal) 份（数据同值 \(summary.flatlineCount) 份｜数据超标 \(summary.exceedanceCount) 份\(summary.manualCount > 0 ? "｜手工补录 \(summary.manualCount) 份" : "")）")
        let ongoingPart = summary.ongoingCount > 0 ? "｜未恢复 \(summary.ongoingCount) 份" : ""
        lines.append("处理进度：已确认 \(summary.confirmedCount) 份｜待核实 \(summary.pendingCount) 份\(ongoingPart)\(summary.falsePositiveCount > 0 ? "（另已排除误报 \(summary.falsePositiveCount) 份）" : "")")
        if !summary.topPoints.isEmpty {
            let topLine = summary.topPoints.prefix(3).map { "\($0.name)（\($0.count)次）" }.joined(separator: "、")
            lines.append("高频异常测点：\(topLine)")
        }
        if !items.isEmpty {
            lines.append("—— 异常与恢复明细（共 \(items.count) 份）——")
            for (idx, r) in items.enumerated() {
                let plantPrefix = plantID == nil && !r.plantName.isEmpty ? "[\(r.plantName)] " : ""
                lines.append("\(idx + 1). \(plantPrefix)\(r.leaderDetailText)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private func persistRecords() {
        guard isRecordsLoaded else {
            hasDeferredPersist = true
            return
        }
        hasDeferredPersist = false
        let snapshot = records.map { r -> DataAnomalyRecord in
            if let p = r.peakNumeric, !p.isFinite {
                var clean = r
                clean.peakNumeric = nil
                return clean
            }
            return r
        }
        let url = recordsFileURL
        ioQueue.async {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(snapshot) else { return }
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    func flushPendingWritesForTesting() {
        if hasDeferredPersist {
            persistRecords()
        }
        ioQueue.sync {}
    }

    private func persistConfig() {
        var snapshot = config
        snapshot.lastAutoScanByPlant = lastAutoScanByPlant
        let url = configFileURL
        ioQueue.async {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(snapshot) else { return }
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
}

// MARK: - 数据异常检测与月度报告主界面

struct DataAnomalyScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject private var store = DataAnomalyStore.shared

    @State private var selectedMonthKey: String = DataAnomalyRecord.monthKey(for: Date())
    @State private var plantFilterID: String = "" // "" = 全部厂区
    @State private var filterTag: FilterTag = .all
    @State private var activeSheet: ActiveSheet?
    @State private var pendingDelete: DataAnomalyRecord?
    @State private var selectedPointHistory: HistoryTarget?

    private static var chartCurveSymbol: String {
        if #available(iOS 16.0, *) { return "chart.xyaxis.line" }
        return "chart.line.uptrend.xyaxis"
    }

    private enum FilterTag: String, CaseIterable, Identifiable {
        case all = "全部"
        case ongoing = "未恢复"
        case exceedance = "数据超标"
        case flatline = "数据同值"
        case pending = "待核实"
        case excluded = "已排除"
        var id: String { rawValue }
    }

    private enum ActiveSheet: Identifiable {
        case addManual
        case settings
        case edit(DataAnomalyRecord)
        case share(String)
        var id: String {
            switch self {
            case .addManual: return "add"
            case .settings: return "settings"
            case .edit(let r): return "edit-\(r.id)"
            case .share: return "share"
            }
        }
    }

    private struct HistoryTarget: Identifiable {
        let id = UUID()
        let pointID: String
        let name: String
        let unit: String
        let plantID: String
        let plantName: String
        let interval: DateInterval
    }

    private var effectivePlantFilter: String? {
        plantFilterID.isEmpty ? nil : plantFilterID
    }

    private var activePlantFilterLabel: String {
        if plantFilterID.isEmpty { return "全部厂区" }
        if let org = app.orgUnits.first(where: { $0.id == plantFilterID }) { return org.name }
        if let saved = store.availablePlants.first(where: { $0.id == plantFilterID }) { return saved.name }
        if app.unit == plantFilterID && app.unitName != "正在加载…" { return app.unitName }
        return "当前厂区"
    }

    private var monthRecords: [DataAnomalyRecord] {
        store.records(forMonth: selectedMonthKey, plantID: effectivePlantFilter)
    }

    private var visibleRecords: [DataAnomalyRecord] {
        switch filterTag {
        case .all:
            return monthRecords.filter(\.isEffectiveReport)
        case .ongoing:
            return store.allOngoingRecords(plantID: effectivePlantFilter)
        case .flatline:
            return monthRecords.filter { $0.isEffectiveReport && $0.kind == .flatline }
        case .exceedance:
            return monthRecords.filter { $0.isEffectiveReport && $0.kind == .exceedance }
        case .pending:
            return monthRecords.filter { $0.status == .pending }
        case .excluded:
            return monthRecords.filter { $0.status == .falsePositive }
        }
    }

    private var plantFilterOptions: [(id: String, name: String)] {
        var map: [String: String] = [:]
        for p in app.plants where !p.id.isEmpty {
            map[p.id] = p.name
        }
        if !app.isAggregateUnit && !app.unit.isEmpty && app.unitName != "正在加载…" {
            map[app.unit] = app.unitName
        }
        for p in store.availablePlants {
            if map[p.id] == nil { map[p.id] = p.name }
        }
        return map.map { (id: $0.key, name: $0.value) }.sorted { $0.name < $1.name }
    }

    var body: some View {
        let summary = store.monthlySummary(monthKey: selectedMonthKey, plantID: effectivePlantFilter)
        let displayed = visibleRecords

        VStack(spacing: 0) {
            BlueHeader(
                title: "数据异常报告",
                trailing: AnyView(
                    HStack(spacing: 4) {
                        HeaderGlassCircleButton(systemName: "plus", accessibilityLabel: "手工登记异常", fontSize: 15, hitWidth: 40) {
                            Haptics.selection()
                            activeSheet = .addManual
                        }
                        HeaderGlassCircleButton(systemName: "slider.horizontal.3", accessibilityLabel: "检测规则设置", fontSize: 14, hitWidth: 40) {
                            Haptics.selection()
                            activeSheet = .settings
                        }
                    }
                ),
                back: {
                    if store.scanState.isScanning {
                        store.cancelScan()
                    }
                    dismiss()
                }
            )

            ScrollView {
                VStack(spacing: 12) {
                    // 1. 月份切换 & 厂区筛选
                    monthAndPlantBar

                    // 2. 月度异常报告统计总卡
                    monthlySummaryCard(summary: summary)

                    // 3. 自动记录状态与一键巡检条（独立观察 scanState，避免巡检进度更新触发整表重绘）
                    DataAnomalyScanControlCard(
                        store: store,
                        scanTargetID: effectivePlantFilter ?? app.unit,
                        scanTargetName: {
                            let rawName = effectivePlantFilter != nil ? activePlantFilterLabel : app.unitName
                            return (rawName.isEmpty || rawName == "正在加载…") ? "当前厂区" : rawName
                        }(),
                        onRunScan: { Task { await runScan() } }
                    )

                    // 4. 类型/恢复状态快筛胶囊
                    filterChipsStrip(summary: summary)

                    // 5. 异常与恢复报告明细列表
                    if displayed.isEmpty {
                        EmptyHint(
                            text: emptyHintText,
                            systemImage: filterTag == .excluded || filterTag == .ongoing ? "checkmark.circle" : "waveform.path.ecg",
                            actionTitle: filterTag == .all && !app.unit.isEmpty ? "立即巡检一次" : nil,
                            action: filterTag == .all && !app.unit.isEmpty ? {
                                guard !store.scanState.isScanning else { return }
                                Task { await runScan() }
                            } : nil
                        )
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 26)
                        .elevatedCard(cornerRadius: 14, shadowRadius: 4)
                    } else {
                        LazyVStack(spacing: 10) {
                            ForEach(displayed) { record in
                                recordCard(record)
                            }
                        }
                    }

                    // 永久存档说明脚注
                    HStack(spacing: 5) {
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                        Text("异常与恢复时间由后台自动记录并永久保存，退出/切换账号或清理缓存均不丢失；漏记也可在历史曲线一键导入。")
                            .font(.caption2)
                    }
                    .foregroundStyle(C.sub)
                    .padding(.top, 2)
                    .padding(.bottom, 16)
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
            }
            .softScrollEdges(.bottom)
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .onAppear {
            if !app.unit.isEmpty && (!app.orgUnits.isEmpty || !app.plants.isEmpty) {
                store.scheduleAutoScanIfNeeded(
                    plantID: app.unit,
                    plantName: app.unitName == "正在加载…" ? "" : app.unitName,
                    operatorName: app.currentUserName,
                    orgUnits: app.orgUnits,
                    isAggregate: app.isAggregateUnit
                )
            }
        }
        .push(item: $selectedPointHistory) { target in
            PointHistoryScreen(
                pointId: target.pointID,
                pointName: target.name,
                unit: target.unit,
                initialInterval: target.interval,
                plantId: target.plantID,
                plantName: target.plantName
            )
            .environmentObject(app)
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .addManual:
                AddManualAnomalySheet(
                    defaultPlantID: app.isAggregateUnit ? (app.plants.first?.id ?? "") : app.unit,
                    defaultPlantName: app.isAggregateUnit ? (app.plants.first?.name ?? "") : (app.unitName == "正在加载…" ? "" : app.unitName),
                    plantOptions: plantFilterOptions,
                    operatorName: app.currentUserName
                )
                .environmentObject(app)
            case .settings:
                let settingsPlantID = effectivePlantFilter ?? (app.isAggregateUnit ? "" : app.unit)
                let settingsPlantName: String = {
                    if effectivePlantFilter != nil { return activePlantFilterLabel }
                    if app.isAggregateUnit { return "全部厂区" }
                    return (app.unitName.isEmpty || app.unitName == "正在加载…") ? "当前厂区" : app.unitName
                }()
                DataAnomalySettingsSheet(
                    store: store,
                    plantID: settingsPlantID,
                    plantName: settingsPlantName
                )
                .environmentObject(app)
            case .edit(let record):
                EditDataAnomalySheet(record: record) { status, reason, recoveredAt, recoveredValue in
                    store.updateRecord(
                        id: record.id,
                        status: status,
                        reason: reason,
                        recoveredAt: .some(recoveredAt),
                        recoveredValue: recoveredValue
                    )
                    Haptics.success()
                    app.show("异常报告已更新")
                } onDelete: {
                    store.deleteRecord(id: record.id)
                    Haptics.light()
                    app.show("已删除该份异常报告")
                }
            case .share(let text):
                AnomalyShareSheet(items: [text])
            }
        }
        .alert(item: $pendingDelete) { target in
            Alert(
                title: Text("删除异常报告？"),
                message: Text("将永久删除「\(target.pointName)」的该条记录，并从月度统计中移除。"),
                primaryButton: .destructive(Text("删除")) {
                    store.deleteRecord(id: target.id)
                    Haptics.light()
                    app.show("已删除异常报告")
                },
                secondaryButton: .cancel(Text("取消"))
            )
        }
    }

    private var emptyHintText: String {
        switch filterTag {
        case .all:
            return "\(DataAnomalyRecord.monthTitle(for: selectedMonthKey)) 暂无有效数据异常报告；超标/同值会自动记录，也可在任意测点历史曲线导入"
        case .ongoing:
            return "当前没有未恢复的数据异常"
        case .flatline:
            return "本月暂无「数据同值（恒值）」异常记录"
        case .exceedance:
            return "本月暂无「数据超标」异常记录"
        case .pending:
            return "本月暂无待核实的异常报告"
        case .excluded:
            return "本月暂无已排除的误报记录"
        }
    }

    // MARK: - 1. 月份与厂区条

    private var monthAndPlantBar: some View {
        let monthStepper = HStack(spacing: 2) {
            Button {
                Haptics.selection()
                stepMonth(by: -1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(C.barAccent)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("上一个月")

            Menu {
                ForEach(store.availableMonthKeys, id: \.self) { mk in
                    Button {
                        Haptics.selection()
                        selectedMonthKey = mk
                    } label: {
                        let c = store.effectiveCount(forMonth: mk, plantID: effectivePlantFilter)
                        let text = "\(DataAnomalyRecord.monthTitle(for: mk))（\(c) 份）"
                        if mk == selectedMonthKey { Label(text, systemImage: "checkmark") }
                        else { Text(text) }
                    }
                }
            } label: {
                Text(DataAnomalyRecord.monthTitle(for: selectedMonthKey))
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(C.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(minWidth: 86, minHeight: 44)
                    .contentShape(Rectangle())
            }

            let isCurrentMonth = selectedMonthKey >= store.currentMonthKey
            Button {
                guard !isCurrentMonth else { return }
                Haptics.selection()
                stepMonth(by: 1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isCurrentMonth ? C.sub.opacity(0.35) : C.barAccent)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isCurrentMonth)
            .accessibilityLabel("下一个月")
        }
        .padding(.horizontal, 2)
        .adaptiveInputControl(in: Capsule(), legacyCornerRadius: 10)

        let plantMenu = Menu {
            Button {
                Haptics.selection()
                plantFilterID = ""
            } label: {
                if plantFilterID.isEmpty { Label("全部厂区", systemImage: "checkmark") }
                else { Text("全部厂区") }
            }
            ForEach(plantFilterOptions, id: \.id) { opt in
                Button {
                    Haptics.selection()
                    plantFilterID = opt.id
                } label: {
                    if plantFilterID == opt.id { Label(opt.name, systemImage: "checkmark") }
                    else { Text(opt.name) }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "building.2")
                    .font(.system(size: 11, weight: .semibold))
                Text(activePlantFilterLabel)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(C.barAccent)
            .padding(.horizontal, 11)
            .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : 132, minHeight: 44)
            .adaptiveInputControl(in: Capsule(), legacyCornerRadius: 10)
            .contentShape(Capsule())
        }

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    monthStepper
                    plantMenu
                }
            } else {
                HStack(spacing: 8) {
                    monthStepper
                    Spacer(minLength: 4)
                    plantMenu
                }
            }
        }
    }

    private func stepMonth(by delta: Int) {
        let parts = selectedMonthKey.split(separator: "-")
        guard parts.count == 2, let y = Int(parts[0]), let m = Int(parts[1]) else { return }
        var comps = DateComponents()
        comps.year = y
        comps.month = m
        comps.day = 15
        guard let base = DateRangeBar.calendar.date(from: comps),
              let next = DateRangeBar.calendar.date(byAdding: .month, value: delta, to: base) else { return }
        let nextKey = DataAnomalyRecord.monthKey(for: next)
        if nextKey <= store.currentMonthKey {
            selectedMonthKey = nextKey
        }
    }

    // MARK: - 2. 月度统计总卡（375pt 窄屏防换行溢出版式）

    private func monthlySummaryCard(summary: DataAnomalyStore.MonthlySummary) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                Text("\(DataAnomalyRecord.monthTitle(for: selectedMonthKey)) 异常报告统计")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(C.sub)
                    .lineLimit(1)
                Spacer(minLength: 4)
                HStack(spacing: 6) {
                    Menu {
                        Button {
                            let text = store.formatLeaderBriefListText(
                                monthKey: selectedMonthKey,
                                plantID: effectivePlantFilter,
                                plantLabel: activePlantFilterLabel
                            )
                            UIPasteboard.general.string = text
                            Haptics.success()
                            app.show("已复制领导简报，可直接发微信")
                        } label: {
                            Label("复制发领导简报", systemImage: "doc.on.doc")
                        }
                        Button {
                            let text = store.formatMonthlyReportText(
                                monthKey: selectedMonthKey,
                                plantID: effectivePlantFilter,
                                plantLabel: activePlantFilterLabel
                            )
                            UIPasteboard.general.string = text
                            Haptics.success()
                            app.show("已复制完整月度统计报告")
                        } label: {
                            Label("复制完整月度统计", systemImage: "list.bullet.rectangle")
                        }
                    } label: {
                        Label("复制月报", systemImage: "doc.on.doc")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(C.barAccent)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 34)
                            .background(C.barAccent.opacity(colorScheme == .dark ? 0.20 : 0.12), in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }

                    Menu {
                        Button {
                            let text = store.formatLeaderBriefListText(
                                monthKey: selectedMonthKey,
                                plantID: effectivePlantFilter,
                                plantLabel: activePlantFilterLabel
                            )
                            Haptics.selection()
                            activeSheet = .share(text)
                        } label: {
                            Label("分享发领导简报", systemImage: "paperplane")
                        }
                        Button {
                            let text = store.formatMonthlyReportText(
                                monthKey: selectedMonthKey,
                                plantID: effectivePlantFilter,
                                plantLabel: activePlantFilterLabel
                            )
                            Haptics.selection()
                            activeSheet = .share(text)
                        } label: {
                            Label("分享完整月度统计", systemImage: "doc.text")
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(C.barAccent)
                            .frame(width: 34, height: 34)
                            .background(C.barAccent.opacity(colorScheme == .dark ? 0.20 : 0.12), in: Circle())
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .padding(.trailing, -5)
                    .accessibilityLabel("分享本月异常报告")
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(summary.effectiveTotal)")
                    .font(.system(size: 30, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(summary.effectiveTotal > 0 ? C.text : C.sub)
                Text("份有效报告")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(C.sub)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if summary.ongoingCount > 0 {
                    Text("\(summary.ongoingCount) 份未恢复")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(C.dangerRedSolid, in: Capsule())
                }
                Spacer(minLength: 0)
            }

            let tiles = Group {
                summaryMetricTile(
                    title: "数据超标",
                    value: "\(summary.exceedanceCount) 份",
                    accent: summary.exceedanceCount > 0 ? C.dangerRed : C.sub
                )
                summaryMetricTile(
                    title: "数据同值",
                    value: "\(summary.flatlineCount) 份",
                    accent: summary.flatlineCount > 0 ? C.warnOrange : C.sub
                )
                summaryMetricTile(
                    title: "已确认 / 待核实",
                    value: "\(summary.confirmedCount) / \(summary.pendingCount)",
                    accent: C.barAccent
                )
            }
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 8) { tiles }
            } else {
                HStack(spacing: 8) { tiles }
            }

            if !summary.topPoints.isEmpty {
                Divider()
                HStack(alignment: .top, spacing: 6) {
                    Text("高频测点")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(C.sub)
                        .padding(.top, 2)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(summary.topPoints, id: \.name) { pt in
                                Text("\(pt.name) \(pt.count)次")
                                    .font(.caption2.weight(.medium).monospacedDigit())
                                    .foregroundStyle(C.bodyText)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(C.cardBg, in: Capsule())
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .elevatedCard(cornerRadius: 14, shadowRadius: 5)
    }

    private func summaryMetricTile(title: String, value: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(C.sub)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 15, weight: .bold).monospacedDigit())
                .foregroundStyle(accent)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(C.cardBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func runScan(lookbackHours: Double = 72) async {
        let targetID = effectivePlantFilter ?? app.unit
        let rawName = effectivePlantFilter != nil ? activePlantFilterLabel : app.unitName
        let targetName = rawName == "正在加载…" ? "" : rawName
        let isAgg = (targetID == app.unit && app.isAggregateUnit)
        let outcome = await store.scanPlant(
            plantID: targetID,
            plantName: targetName,
            operatorName: app.currentUserName,
            orgUnits: app.orgUnits,
            isAggregate: isAgg,
            lookbackHours: lookbackHours,
            silentBackground: false
        )
        let windowLabel = lookbackHours >= 168 ? "近 7 天" : "近 \(DataAnomalyRecord.safeClampedInt(lookbackHours, min: 1, max: 168)) 小时"
        if outcome.isCancelled {
            app.show("已停止巡检")
        } else if let err = outcome.errorMessage {
            Haptics.error()
            app.show("巡检未完成：\(err)", style: .error)
        } else if outcome.insertedCount > 0 {
            Haptics.success()
            selectedMonthKey = store.currentMonthKey
            let updPart = outcome.updatedCount > 0 ? "，更新恢复 \(outcome.updatedCount) 份" : ""
            app.show("巡检完成：新增 \(outcome.insertedCount) 份真实数据异常\(updPart)", style: .success)
        } else if outcome.updatedCount > 0 {
            Haptics.light()
            app.show("已更新 \(outcome.updatedCount) 份异常的峰值/恢复时间")
        } else {
            Haptics.success()
            let suffix = outcome.scannedPoints > 0 ? "（已巡检 \(outcome.scannedPoints) 个进出水测点）" : ""
            app.show("\(windowLabel)全部达标且无同值卡死\(suffix)", style: .success)
        }
    }

    // MARK: - 4. 快筛胶囊

    private func filterChipsStrip(summary: DataAnomalyStore.MonthlySummary) -> some View {
        let totalOngoing = store.allOngoingRecords(plantID: effectivePlantFilter).count
        let counts: [FilterTag: Int] = [
            .all: summary.effectiveTotal,
            .ongoing: totalOngoing,
            .exceedance: summary.exceedanceCount,
            .flatline: summary.flatlineCount,
            .pending: summary.pendingCount,
            .excluded: summary.falsePositiveCount
        ]
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ForEach(FilterTag.allCases) { tag in
                    let selected = filterTag == tag
                    let count = counts[tag] ?? 0
                    Button {
                        Haptics.selection()
                        filterTag = tag
                    } label: {
                        HStack(spacing: 4) {
                            Text(tag.rawValue)
                                .font(.caption.weight(selected ? .semibold : .medium))
                            Text("\(count)")
                                .font(.caption2.weight(.bold).monospacedDigit())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    selected ? Color.white.opacity(0.24) : C.barAccent.opacity(0.12),
                                    in: Capsule()
                                )
                        }
                        .foregroundStyle(selected ? .white : C.text)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .frame(minHeight: 36)
                        .liquidGlassChip(
                            selected: selected,
                            tint: (tag == .exceedance || tag == .ongoing) ? C.dangerRedSolid : C.bar
                        )
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                    .accessibilityAddTraits(selected ? [.isSelected] : [])
                }
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: - 5. 异常与恢复报告卡片

    private func recordCard(_ record: DataAnomalyRecord) -> some View {
        let accent: Color = {
            switch record.kind {
            case .flatline: return C.warnOrange
            case .exceedance: return C.dangerRed
            case .manual: return C.barAccent
            }
        }()
        let recoveryBadgeColor: Color = {
            if record.status == .falsePositive { return C.sub }
            if record.isRecovered { return C.okGreen }
            return record.kind == .exceedance ? C.dangerRed : C.warnOrange
        }()
        let recoveryBadgeTitle: String = {
            if record.status == .falsePositive { return "已排除" }
            if record.isRecovered { return "已恢复" }
            return record.kind == .manual ? record.status.title : "未恢复"
        }()

        let detailMeta: [String] = {
            var parts: [String] = []
            let spanMin: Int = {
                if let recAt = record.recoveredAt {
                    return max(record.durationMinutes, DataAnomalyRecord.safeMinutes(from: record.startedAt, to: recAt))
                }
                return record.durationMinutes
            }()
            if spanMin >= 1 && record.kind != .flatline {
                parts.append(record.isRecovered ? "持续 \(DataAnomalyRecord.formatDuration(minutes: spanMin))" : "已持续 \(DataAnomalyRecord.formatDuration(minutes: spanMin))")
            }
            if !record.recoveredValue.isEmpty {
                parts.append("恢复读数 \(record.recoveredValue)")
            }
            return parts
        }()

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                AdaptiveIconBadge(
                    content: .symbol(record.kind.symbol),
                    accent: accent,
                    size: 36
                )
                VStack(alignment: .leading, spacing: 5) {
                    if dynamicTypeSize >= .xLarge {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(record.pointName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(C.text)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 6) {
                                StatusPill(text: record.kind.title, color: accent)
                                StatusPill(text: recoveryBadgeTitle, color: recoveryBadgeColor)
                            }
                        }
                    } else {
                        HStack(alignment: .top, spacing: 6) {
                            Text(record.pointName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(C.text)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                            StatusPill(text: record.kind.title, color: accent)
                            Spacer(minLength: 4)
                            StatusPill(text: recoveryBadgeTitle, color: recoveryBadgeColor)
                        }
                    }

                    if record.kind == .exceedance && !record.observedValue.isEmpty {
                        Text(record.observedValue)
                            .font(.system(size: 16.5, weight: .bold).monospacedDigit())
                            .foregroundStyle(C.dangerRed)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if record.kind == .flatline && !record.observedValue.isEmpty {
                        if dynamicTypeSize >= .xLarge {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("恒定 \(record.observedValue)")
                                    .font(.system(size: 15.5, weight: .bold).monospacedDigit())
                                    .foregroundStyle(C.warnOrange)
                                    .lineLimit(2)
                                Text("连续 \(DataAnomalyRecord.formatDuration(minutes: record.durationMinutes)) 无变化")
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(C.sub)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(C.cardBg, in: Capsule())
                            }
                        } else {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("恒定 \(record.observedValue)")
                                    .font(.system(size: 15.5, weight: .bold).monospacedDigit())
                                    .foregroundStyle(C.warnOrange)
                                    .lineLimit(1)
                                Text("连续 \(DataAnomalyRecord.formatDuration(minutes: record.durationMinutes)) 无变化")
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(C.sub)
                                    .lineLimit(1)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(C.cardBg, in: Capsule())
                            }
                        }
                    } else {
                        Text(record.summaryHeadline)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(record.kind == .exceedance ? C.dangerRed : C.bodyText)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    // 一句话汇报预览（直接呈现「12月12日19时出水总磷超标，21时恢复正常」+ 持续时长/恢复读数）
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .top, spacing: 5) {
                            Image(systemName: record.isRecovered ? "checkmark.circle.fill" : "clock.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(record.isRecovered ? C.okGreen : (record.kind == .exceedance ? C.dangerRed : C.warnOrange))
                                .padding(.top, 2)
                            Text(record.leaderBriefText)
                                .font(.caption.weight(.medium).monospacedDigit())
                                .foregroundStyle(C.text)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !detailMeta.isEmpty {
                            Text(detailMeta.joined(separator: " · "))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(record.isRecovered ? C.okGreen : C.sub)
                                .padding(.leading, 16)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(C.cardBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                    HStack(spacing: 8) {
                        if !record.plantName.isEmpty {
                            Label(record.plantName, systemImage: "building.2.fill")
                                .font(.caption2)
                                .foregroundStyle(C.barAccent)
                                .lineLimit(1)
                        }
                        Text(record.source.title)
                            .font(.caption2)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(C.sub)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(C.cardBg, in: Capsule())
                        if record.status != .falsePositive {
                            Text(record.status.title)
                                .font(.caption2.weight(.medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(record.status == .confirmed ? C.okGreen : C.sub)
                        }
                    }

                    if !record.reason.isEmpty {
                        Text("原因/备注：\(record.reason)")
                            .font(.caption)
                            .foregroundStyle(C.sub)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(C.cardBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }

            Divider()

            recordCardActionBar(record)
        }
        .padding(12)
        .elevatedCard(
            cornerRadius: 14,
            borderColor: !record.isRecovered && record.isEffectiveReport && record.kind == .exceedance ? C.dangerRed.opacity(0.36) : C.cardHairline,
            borderWidth: 0.75
        )
        .contextMenu {
            Button {
                UIPasteboard.general.string = record.leaderBriefText
                Haptics.success()
                app.show("已复制汇报，可直接粘贴发给领导")
            } label: {
                Label("复制精简汇报（发领导）", systemImage: "doc.on.doc")
            }
            Button {
                UIPasteboard.general.string = record.leaderDetailText
                Haptics.success()
                app.show("已复制详细汇报（含数值）")
            } label: {
                Label("复制详细汇报（含数值）", systemImage: "doc.text")
            }
            Button {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    activeSheet = .edit(record)
                }
            } label: {
                Label("核实 / 补录恢复时间", systemImage: "square.and.pencil")
            }
            Button(role: .destructive) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    pendingDelete = record
                }
            } label: {
                Label("删除记录", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func recordCardActionBar(_ record: DataAnomalyRecord) -> some View {
        let copyButton = Button {
            UIPasteboard.general.string = record.leaderBriefText
            Haptics.success()
            app.show("已复制汇报，可直接粘贴发给领导")
        } label: {
            Label("复制汇报", systemImage: "doc.on.doc")
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(C.barAccent)
                .padding(.horizontal, 10)
                .frame(minHeight: 34)
                .background(C.barAccent.opacity(colorScheme == .dark ? 0.20 : 0.11), in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))

        let curveButton = Group {
            if !record.pointID.isEmpty {
                Button {
                    Haptics.selection()
                    let pad: TimeInterval = 2 * 3600
                    let start = record.startedAt.addingTimeInterval(-pad)
                    let end = min(Date(), max(record.effectiveEndDate.addingTimeInterval(pad), record.startedAt.addingTimeInterval(4 * 3600)))
                    selectedPointHistory = HistoryTarget(
                        pointID: record.pointID,
                        name: record.pointName,
                        unit: record.unitText,
                        plantID: record.plantID,
                        plantName: record.plantName,
                        interval: DateInterval(start: start, end: max(start.addingTimeInterval(3600), end))
                    )
                } label: {
                    Label("看曲线", systemImage: Self.chartCurveSymbol)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(C.text)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 34)
                        .background(C.cardBg, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
            }
        }

        let editButton = Button {
            Haptics.selection()
            activeSheet = .edit(record)
        } label: {
            Label(record.isRecovered ? "核实" : "补录恢复", systemImage: "checkmark.circle")
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(C.text)
                .padding(.horizontal, 10)
                .frame(minHeight: 34)
                .background(C.cardBg, in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))

        let deleteButton = Button {
            Haptics.selection()
            pendingDelete = record
        } label: {
            Image(systemName: "trash")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 34, height: 34)
                .background(C.cardBg, in: Circle())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
        .padding(.trailing, -5)
        .accessibilityLabel("删除该份异常报告")

        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    copyButton
                    curveButton
                }
                HStack(spacing: 6) {
                    editButton
                    Spacer(minLength: 4)
                    deleteButton
                }
            }
        } else {
            HStack(spacing: 6) {
                copyButton
                curveButton
                editButton
                Spacer(minLength: 4)
                deleteButton
            }
        }
    }
}

private struct DataAnomalyScanControlCard: View {
    @ObservedObject var store: DataAnomalyStore
    @ObservedObject private var scanState = DataAnomalyStore.shared.scanState
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let scanTargetID: String
    let scanTargetName: String
    let onRunScan: () -> Void

    var body: some View {
        let lastPlantScan = store.lastAutoScanDate(for: scanTargetID) ?? scanState.lastScanAt
        let statusLine: String = {
            if !store.config.autoScanEnabled {
                return "自动巡检已关闭 · 可点右上角设置开启"
            }
            if let lastPlantScan {
                return "自动记录已开启 · 上次巡检 \(DataAnomalyRecord.clockText(lastPlantScan)) · 同值 ≥\(store.config.flatlineHours)h"
            }
            return "自动记录已开启 · 实时捕捉超标/同值与恢复 · 同值 ≥\(store.config.flatlineHours)h"
        }()

        let actionButton = Group {
            if scanState.isScanning {
                Button {
                    Haptics.selection()
                    store.cancelScan()
                } label: {
                    Text("停止")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(C.dangerRed)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 36)
                        .background(C.dangerRed.opacity(0.14), in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
            } else {
                Button {
                    Haptics.selection()
                    onRunScan()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption2.weight(.semibold))
                        Text("立即巡检")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 36)
                    .background(C.bar, in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                .disabled(scanTargetID.isEmpty)
            }
        }

        VStack(alignment: .leading, spacing: 8) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        AdaptiveIconBadge(
                            content: .symbol("waveform.path.ecg"),
                            accent: store.config.autoScanEnabled ? C.barAccent : C.sub,
                            size: 34,
                            cornerRatio: 0.28
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text("自动监测 · \(scanTargetName)")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(C.text)
                                .lineLimit(2)
                            Text(statusLine)
                                .font(.caption2)
                                .foregroundStyle(C.sub)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    actionButton
                }
            } else {
                HStack(spacing: 10) {
                    AdaptiveIconBadge(
                        content: .symbol("waveform.path.ecg"),
                        accent: store.config.autoScanEnabled ? C.barAccent : C.sub,
                        size: 34,
                        cornerRatio: 0.28
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text("自动监测 · \(scanTargetName)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(C.text)
                            .lineLimit(1)
                        Text(statusLine)
                            .font(.caption2)
                            .foregroundStyle(C.sub)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    actionButton
                }
            }

            if scanState.isScanning {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: max(0.05, scanState.scanProgressFraction))
                        .tint(C.barAccent)
                    Text(scanState.scanProgressText)
                        .font(.caption2)
                        .foregroundStyle(C.sub)
                        .lineLimit(1)
                }
            }
        }
        .padding(12)
        .elevatedCard(cornerRadius: 14, shadowRadius: 4)
    }
}

// MARK: - 核实 / 补录恢复时间与备注弹窗

private struct EditDataAnomalySheet: View {
    let record: DataAnomalyRecord
    let onSave: (DataAnomalyRecord.Status, String, Date?, String) -> Void
    let onDelete: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var status: DataAnomalyRecord.Status
    @State private var reason: String
    @State private var hasRecovered: Bool
    @State private var recoveredAt: Date
    @State private var recoveredValue: String
    @State private var copiedBrief: Bool = false

    private let quickReasons = ["仪表清洗/校准", "水样管路堵塞", "数采通讯中断", "进水冲击超标", "停水/设备检修", "传感器漂移待修"]

    init(
        record: DataAnomalyRecord,
        onSave: @escaping (DataAnomalyRecord.Status, String, Date?, String) -> Void,
        onDelete: @escaping () -> Void
    ) {
        self.record = record
        self.onSave = onSave
        self.onDelete = onDelete
        _status = State(initialValue: record.status)
        _reason = State(initialValue: record.reason)
        _hasRecovered = State(initialValue: record.recoveredAt != nil)
        _recoveredAt = State(initialValue: record.recoveredAt ?? max(record.endedAt, record.startedAt))
        _recoveredValue = State(initialValue: record.recoveredValue)
    }

    var body: some View {
        StackNavigation(lightStatusBar: false) {
            Form {
                Section("异常摘要") {
                    workOrderValue("所属厂区", record.plantName.isEmpty ? "当前厂区" : record.plantName)
                    workOrderValue("测点名称", record.pointName)
                    workOrderValue("异常类型", record.kind.title)
                    workOrderValue(record.kind == .exceedance ? "超标时间" : (record.kind == .flatline ? "同值起始" : "发生时间"), DataAnomalyRecord.shortDateTime(record.startedAt))
                    if !record.observedValue.isEmpty {
                        workOrderValue(record.kind == .flatline ? "恒定读数" : "超标读数", record.observedValue)
                    }
                    let liveBrief = DataAnomalyRecord.makeLeaderBriefText(
                        kind: record.kind,
                        pointName: record.pointName,
                        startedAt: record.startedAt,
                        recoveredAt: hasRecovered ? max(record.startedAt, recoveredAt) : nil,
                        durationMinutes: record.durationMinutes
                    )
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("汇报文案预览")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(C.sub)
                            Spacer()
                            Button {
                                UIPasteboard.general.string = liveBrief
                                Haptics.success()
                                copiedBrief = true
                                Task { @MainActor in
                                    try? await Task.sleep(nanoseconds: 1_600_000_000)
                                    copiedBrief = false
                                }
                            } label: {
                                Label(copiedBrief ? "已复制" : "复制发领导", systemImage: copiedBrief ? "checkmark" : "doc.on.doc")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(copiedBrief ? C.okGreen : C.barAccent)
                            }
                            .buttonStyle(.borderless)
                        }
                        Text(liveBrief)
                            .font(.subheadline.weight(.medium).monospacedDigit())
                            .foregroundStyle(C.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 2)
                }
                .listRowBackground(C.surface)

                Section(header: Text("恢复情况"), footer: Text("若后台已自动监测到恢复会自动填好；也可在此手动补录或修正恢复时刻与读数。")) {
                    Toggle("已恢复正常", isOn: $hasRecovered)
                        .tint(C.bar)
                    if hasRecovered {
                        DatePicker("恢复时间", selection: $recoveredAt, in: record.startedAt..., displayedComponents: [.date, .hourAndMinute])
                        TextField("恢复读数（选填，如 13.8 mg/L）", text: $recoveredValue)
                    }
                }
                .listRowBackground(C.surface)

                Section(header: Text("核实结论"), footer: Text("选择「已排除」后该条不计入本月有效异常报告总份数。")) {
                    Picker("状态", selection: $status) {
                        ForEach(DataAnomalyRecord.Status.allCases) { st in
                            Text(st.title).tag(st)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: status) { _ in Haptics.selection() }
                }
                .listRowBackground(C.surface)

                Section("异常原因与处理备注") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(quickReasons, id: \.self) { tag in
                                Button {
                                    Haptics.selection()
                                    if reason.isEmpty { reason = tag }
                                    else if !reason.contains(tag) { reason += "；\(tag)" }
                                } label: {
                                    Text(tag)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(C.barAccent)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(C.barAccent.opacity(0.12), in: Capsule())
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $reason)
                            .frame(minHeight: 88)
                            .hideScrollBackground()
                        if reason.isEmpty {
                            Text("可填写排查原因、仪表维护记录或上报情况…")
                                .font(.body)
                                .foregroundStyle(C.sub)
                                .padding(.top, 8)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                    }
                }
                .listRowBackground(C.surface)

                Section {
                    Button("删除此份异常报告", role: .destructive) {
                        onDelete()
                        dismiss()
                    }
                }
                .listRowBackground(C.surface)
            }
            .hideScrollBackground()
            .background(C.bg)
            .environment(\.locale, Locale(identifier: "zh_CN"))
            .environment(\.timeZone, DateRangeBar.zone)
            .keyboardDoneToolbar()
            .dismissKeyboardOnDrag()
            .navigationTitle("核实与恢复记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(status, reason, hasRecovered ? max(record.startedAt, recoveredAt) : nil, hasRecovered ? recoveredValue : "")
                        dismiss()
                    }
                    .font(.body.weight(.semibold))
                }
            }
        }
    }
}

// MARK: - 历史曲线页一键导入异常与恢复数据弹窗（后台漏记时直接从曲线导入！）

struct CurveAnomalyImportSheet: View {
    let pointID: String
    let pointName: String
    let unitText: String
    let plantID: String
    let plantName: String
    let plantOptions: [(id: String, name: String)]
    let samples: [HistorySample]
    let pickableSamples: [HistorySample]
    let activeLimit: SCADALimitRange?
    let operatorName: String

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var app: AppState

    @State private var selectedPlantID: String
    @State private var detectedRecords: [DataAnomalyRecord]
    @State private var selectedIDs: Set<String>
    @State private var mode: ImportMode
    @State private var manualKind: DataAnomalyRecord.Kind = .exceedance
    @State private var startSampleIndex: Int = 0
    @State private var hasRecoverySample: Bool = false
    @State private var recoverSampleIndex: Int = 0
    @State private var manualReason: String = ""

    private enum ImportMode: String, CaseIterable, Identifiable {
        case auto = "自动识别导入"
        case pickPoints = "曲线选点导入"
        var id: String { rawValue }
    }

    init(
        pointID: String,
        pointName: String,
        unitText: String,
        plantID: String,
        plantName: String,
        plantOptions: [(id: String, name: String)] = [],
        samples: [HistorySample],
        activeLimit: SCADALimitRange?,
        operatorName: String
    ) {
        self.pointID = pointID
        self.pointName = pointName
        self.unitText = unitText
        let resolvedInitialPlantID: String = {
            if plantOptions.contains(where: { $0.id == plantID }) { return plantID }
            if !plantID.isEmpty { return plantID }
            return plantOptions.first?.id ?? ""
        }()
        let resolvedInitialPlantName: String = {
            if let hit = plantOptions.first(where: { $0.id == resolvedInitialPlantID })?.name, !hit.isEmpty { return hit }
            return plantName == "正在加载…" ? "" : plantName
        }()
        self.plantID = resolvedInitialPlantID
        self.plantName = resolvedInitialPlantName
        self.plantOptions = plantOptions
        let sorted = samples.filter { $0.value.isFinite }.sorted { $0.time < $1.time }
        self.samples = sorted
        let flowUpperForPick = DataAnomalyStore.shared.config.effectiveOutflowFlowUpperLimit(forPlantID: resolvedInitialPlantID)
        let effLimitForPick = DataAnomalyDetector.effectiveStandardLimit(
            for: pointName,
            customLimit: activeLimit,
            outflowFlowUpperLimit: flowUpperForPick
        )
        let pickable = Self.buildPickableSamples(from: sorted, limit: effLimitForPick, maxCount: 120)
        self.pickableSamples = pickable
        self.activeLimit = activeLimit
        self.operatorName = operatorName
        _selectedPlantID = State(initialValue: resolvedInitialPlantID)

        let minHours = Double(max(1, DataAnomalyStore.shared.config.flatlineHours))
        let found = DataAnomalyDetector.analyzeSeries(
            samples: sorted,
            pointID: pointID,
            pointName: pointName,
            unitText: unitText,
            plantID: resolvedInitialPlantID,
            plantName: resolvedInitialPlantName,
            customLimit: activeLimit,
            flatlineHours: minHours,
            source: .curveImport,
            operatorName: operatorName,
            outflowFlowUpperLimit: flowUpperForPick
        )
        _detectedRecords = State(initialValue: found)
        _selectedIDs = State(initialValue: Set(found.map(\.id)))
        _mode = State(initialValue: found.isEmpty ? .pickPoints : .auto)
        _manualKind = State(initialValue: DataAnomalyDetector.isInflowPoint(pointName) ? .flatline : .exceedance)

        if !pickable.isEmpty {
            let defaultStart: Int = {
                if let lim = effLimitForPick, let firstEx = pickable.firstIndex(where: { lim.isExceeded(by: $0.value) }) {
                    return firstEx
                }
                if let maxIdx = pickable.indices.max(by: { pickable[$0].value < pickable[$1].value }) {
                    return maxIdx
                }
                return 0
            }()
            let nextRecovery: Int? = {
                guard defaultStart + 1 < pickable.count else { return nil }
                if let lim = effLimitForPick,
                   let firstNormal = pickable[(defaultStart + 1)...].firstIndex(where: { !lim.isExceeded(by: $0.value) }) {
                    return firstNormal
                }
                return defaultStart + 1
            }()
            _startSampleIndex = State(initialValue: defaultStart)
            _recoverSampleIndex = State(initialValue: nextRecovery ?? defaultStart)
            _hasRecoverySample = State(initialValue: nextRecovery != nil)
        }
    }

    nonisolated static func buildPickableSamples(
        from sorted: [HistorySample],
        limit: SCADALimitRange?,
        maxCount: Int
    ) -> [HistorySample] {
        guard sorted.count > maxCount, maxCount >= 8 else { return sorted }
        var kept = Set<Int>()
        kept.insert(0)
        kept.insert(sorted.count - 1)
        if let maxIdx = sorted.indices.max(by: { sorted[$0].value < sorted[$1].value }) { kept.insert(maxIdx) }
        if let minIdx = sorted.indices.min(by: { sorted[$0].value < sorted[$1].value }) { kept.insert(minIdx) }
        if let limit {
            // 为高频抖动曲线设置交叉点上限（保留至少 25% 预算给全局均匀采样，严格遵守 maxCount）
            let crossingCap = max(4, (maxCount * 3) / 4)
            var prevExceeded = limit.isExceeded(by: sorted[0].value)
            for i in 1..<sorted.count {
                let cur = limit.isExceeded(by: sorted[i].value)
                if cur != prevExceeded {
                    prevExceeded = cur
                    if kept.count + 2 <= crossingCap {
                        kept.insert(i - 1)
                        kept.insert(i)
                    }
                }
            }
        }
        let remaining = maxCount - kept.count
        if remaining > 0 {
            let lastIdx = Double(sorted.count - 1)
            for step in 1...remaining {
                guard kept.count < maxCount else { break }
                let pos = Int((Double(step) * lastIdx / Double(remaining + 1)).rounded())
                let clamped = min(max(0, pos), sorted.count - 1)
                kept.insert(clamped)
            }
        }
        return kept.sorted().prefix(maxCount).map { sorted[$0] }
    }

    private var effectivePlantID: String {
        selectedPlantID.isEmpty ? plantID : selectedPlantID
    }

    private var effectivePlantName: String {
        if let hit = plantOptions.first(where: { $0.id == effectivePlantID })?.name, !hit.isEmpty {
            return hit
        }
        return plantName.isEmpty ? "当前厂区" : plantName
    }

    private var safeStartIndex: Int {
        guard !pickableSamples.isEmpty else { return 0 }
        return min(max(0, startSampleIndex), pickableSamples.count - 1)
    }

    private var canPickRecoverySample: Bool {
        safeStartIndex + 1 < pickableSamples.count
    }

    private var safeRecoverIndex: Int {
        guard canPickRecoverySample else { return safeStartIndex }
        return min(max(safeStartIndex + 1, recoverSampleIndex), pickableSamples.count - 1)
    }

    private var startPickerBinding: Binding<Int> {
        Binding(
            get: { safeStartIndex },
            set: { next in
                let clamped = pickableSamples.isEmpty ? 0 : min(max(0, next), pickableSamples.count - 1)
                startSampleIndex = clamped
                if clamped + 1 < pickableSamples.count {
                    if recoverSampleIndex <= clamped || recoverSampleIndex >= pickableSamples.count {
                        recoverSampleIndex = clamped + 1
                    }
                } else {
                    hasRecoverySample = false
                    recoverSampleIndex = clamped
                }
            }
        )
    }

    private var recoverPickerBinding: Binding<Int> {
        Binding(
            get: { safeRecoverIndex },
            set: { next in
                guard canPickRecoverySample else { return }
                recoverSampleIndex = min(max(safeStartIndex + 1, next), pickableSamples.count - 1)
            }
        )
    }

    private func sampleLabel(at idx: Int) -> String {
        guard pickableSamples.indices.contains(idx) else { return "—" }
        let s = pickableSamples[idx]
        return "\(DataAnomalyRecord.shortDateTime(s.time))（\(DataAnomalyDetector.formatValue(s.value, unit: unitText))）"
    }

    var body: some View {
        StackNavigation(lightStatusBar: false) {
            Form {
                Section {
                    workOrderValue("测点", pointName)
                    if plantOptions.count > 1 {
                        Picker("所属厂区", selection: $selectedPlantID) {
                            ForEach(plantOptions, id: \.id) { opt in
                                Text(opt.name).tag(opt.id)
                            }
                        }
                        .pickerStyle(.menu)
                        .onChange(of: selectedPlantID) { _ in
                            let targetPlantID = effectivePlantID
                            let targetPlantName = effectivePlantName
                            let flowUpper = DataAnomalyStore.shared.config.effectiveOutflowFlowUpperLimit(forPlantID: targetPlantID)
                            let minHours = Double(max(1, DataAnomalyStore.shared.config.flatlineHours))
                            let updated = DataAnomalyDetector.analyzeSeries(
                                samples: samples,
                                pointID: pointID,
                                pointName: pointName,
                                unitText: unitText,
                                plantID: targetPlantID,
                                plantName: targetPlantName,
                                customLimit: activeLimit,
                                flatlineHours: minHours,
                                source: .curveImport,
                                operatorName: operatorName,
                                outflowFlowUpperLimit: flowUpper
                            )
                            detectedRecords = updated
                            selectedIDs = Set(updated.map(\.id))
                        }
                    } else if !effectivePlantName.isEmpty {
                        workOrderValue("所属厂区", effectivePlantName)
                    }
                    Picker("导入方式", selection: $mode) {
                        ForEach(ImportMode.allCases) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: mode) { _ in Haptics.selection() }
                }
                .listRowBackground(C.surface)

                if mode == .auto {
                    if detectedRecords.isEmpty {
                        Section {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("当前时段曲线未自动检出超标或连续同值")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(C.text)
                                Text("可切换到上方「曲线选点导入」，直接从当前曲线的采样时刻中指定异常发生点与恢复正常点导入报告。")
                                    .font(.caption)
                                    .foregroundStyle(C.sub)
                            }
                            .padding(.vertical, 4)
                        }
                        .listRowBackground(C.surface)
                    } else {
                        Section(
                            header: Text("已识别 \(detectedRecords.count) 段异常与恢复（勾选导入）"),
                            footer: Text("若后台之前已记录了异常但缺少恢复时间，导入后会自动合并补齐恢复时间与恢复数值，不会重复计份。")
                        ) {
                            ForEach(detectedRecords) { rec in
                                let checked = selectedIDs.contains(rec.id)
                                Button {
                                    Haptics.selection()
                                    if checked { selectedIDs.remove(rec.id) }
                                    else { selectedIDs.insert(rec.id) }
                                } label: {
                                    HStack(alignment: .top, spacing: 10) {
                                        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                            .font(.system(size: 19, weight: .semibold))
                                            .foregroundStyle(checked ? C.barAccent : C.sub)
                                            .padding(.top, 2)
                                        VStack(alignment: .leading, spacing: 4) {
                                            HStack(spacing: 6) {
                                                Text(rec.kind.title)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(rec.kind == .exceedance ? C.dangerRed : C.warnOrange)
                                                StatusPill(
                                                    text: rec.isRecovered ? "已识别恢复" : "尚未恢复",
                                                    color: rec.isRecovered ? C.okGreen : C.dangerRed
                                                )
                                            }
                                            Text(rec.leaderBriefText)
                                                .font(.caption.weight(.medium).monospacedDigit())
                                                .foregroundStyle(C.text)
                                            if !rec.observedValue.isEmpty {
                                                Text(rec.kind == .flatline ? "恒定 \(rec.observedValue)" : rec.observedValue)
                                                    .font(.caption.weight(.semibold).monospacedDigit())
                                                    .foregroundStyle(rec.kind == .exceedance ? C.dangerRed : C.warnOrange)
                                            }
                                            if !rec.recoveredValue.isEmpty {
                                                Text("恢复读数：\(rec.recoveredValue)")
                                                    .font(.caption2.monospacedDigit())
                                                    .foregroundStyle(C.okGreen)
                                            }
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .listRowBackground(C.surface)
                    }
                } else {
                    if pickableSamples.isEmpty {
                        Section {
                            Text("当前曲线暂无采样点，请先查询包含数据的时段。")
                                .font(.footnote)
                                .foregroundStyle(C.sub)
                        }
                        .listRowBackground(C.surface)
                    } else {
                        Section(
                            header: Text("从当前曲线选点导入（共 \(pickableSamples.count) 个关键点）"),
                            footer: Text("直接选择曲线上的「异常发生时刻」与「恢复正常时刻」，系统自动计算峰值、恢复读数与持续时长并写入月度异常报告。")
                        ) {
                            if DataAnomalyDetector.isInflowPoint(pointName) {
                                workOrderValue("异常类型", "数据同值（进水不判超标）")
                            } else {
                                Picker("异常类型", selection: $manualKind) {
                                    Text("数据超标").tag(DataAnomalyRecord.Kind.exceedance)
                                    Text("数据同值").tag(DataAnomalyRecord.Kind.flatline)
                                }
                                .pickerStyle(.segmented)
                                .onChange(of: manualKind) { _ in Haptics.selection() }
                            }

                            Picker("异常发生点", selection: startPickerBinding) {
                                ForEach(Array(pickableSamples.indices), id: \.self) { idx in
                                    Text(sampleLabel(at: idx)).tag(idx)
                                }
                            }
                            .pickerStyle(.menu)

                            if canPickRecoverySample {
                                Toggle("同时导入恢复数据点", isOn: $hasRecoverySample)
                                    .tint(C.bar)

                                if hasRecoverySample {
                                    Picker("恢复正常点", selection: recoverPickerBinding) {
                                        ForEach(Array((safeStartIndex + 1)..<pickableSamples.count), id: \.self) { idx in
                                            Text(sampleLabel(at: idx)).tag(idx)
                                        }
                                    }
                                    .pickerStyle(.menu)
                                }
                            } else {
                                Text("当前已选曲线最后一个采样点，将按「尚未恢复」导入。")
                                    .font(.caption)
                                    .foregroundStyle(C.sub)
                            }
                        }
                        .listRowBackground(C.surface)

                        Section("备注说明（选填）") {
                            TextField("如：12月12日19时出水总磷超标，21时恢复正常", text: $manualReason)
                        }
                        .listRowBackground(C.surface)
                    }
                }
            }
            .hideScrollBackground()
            .background(C.bg)
            .keyboardDoneToolbar()
            .dismissKeyboardOnDrag()
            .navigationTitle("导入曲线异常与恢复")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirmTitle) {
                        performImport()
                    }
                    .font(.body.weight(.semibold))
                    .disabled(!canConfirm)
                }
            }
        }
    }

    private var confirmTitle: String {
        if mode == .auto {
            return selectedIDs.isEmpty ? "导入" : "导入(\(selectedIDs.count))"
        }
        return "导入报告"
    }

    private var canConfirm: Bool {
        if mode == .auto {
            return !selectedIDs.isEmpty
        }
        return !pickableSamples.isEmpty && pickableSamples.indices.contains(safeStartIndex)
    }

    private func performImport() {
        let targetPlantID = effectivePlantID
        let targetPlantName = effectivePlantName

        if mode == .auto {
            let chosen = detectedRecords
                .filter { selectedIDs.contains($0.id) }
                .map { rec -> DataAnomalyRecord in
                    var patched = rec
                    if !targetPlantID.isEmpty {
                        patched.plantID = targetPlantID
                        patched.plantName = targetPlantName
                    }
                    return patched
                }
            guard !chosen.isEmpty else { return }
            let res = DataAnomalyStore.shared.importCurveRecords(chosen)
            Haptics.success()
            if res.inserted > 0 && res.updated > 0 {
                app.show("已导入 \(res.inserted) 份异常报告，并补齐 \(res.updated) 份恢复记录", style: .success)
            } else if res.inserted > 0 {
                app.show("已导入 \(res.inserted) 份曲线异常报告", style: .success)
            } else if res.updated > 0 {
                app.show("已更新 \(res.updated) 份报告的恢复时间与读数", style: .success)
            } else {
                app.show("该时段异常报告已存在，无需重复导入")
            }
            dismiss()
            return
        }

        let startIdx = safeStartIndex
        guard pickableSamples.indices.contains(startIdx) else { return }
        let startSample = pickableSamples[startIdx]
        let recIdx = safeRecoverIndex
        let recSample: HistorySample? = (hasRecoverySample && canPickRecoverySample && recIdx > startIdx && pickableSamples.indices.contains(recIdx))
            ? pickableSamples[recIdx]
            : nil
        let rawSlice: [HistorySample] = {
            if let recSample {
                let s = samples.filter { $0.time >= startSample.time && $0.time < recSample.time }
                return s.isEmpty ? [startSample] : s
            }
            let s = samples.filter { $0.time >= startSample.time }
            return s.isEmpty ? [startSample] : s
        }()
        let endTime = recSample?.time ?? rawSlice.last?.time ?? startSample.time
        let flowUpper = DataAnomalyStore.shared.config.effectiveOutflowFlowUpperLimit(forPlantID: targetPlantID)
        let effLimit = DataAnomalyDetector.effectiveStandardLimit(
            for: pointName,
            customLimit: activeLimit,
            outflowFlowUpperLimit: flowUpper
        )

        let isUpper: Bool = {
            if effLimit?.lower != nil, effLimit?.upper == nil { return false }
            let sliceMin = rawSlice.map(\.value).min() ?? startSample.value
            let sliceMax = rawSlice.map(\.value).max() ?? startSample.value
            let hasLower = effLimit?.lower.map { sliceMin < $0 } ?? false
            let hasUpper = effLimit?.upper.map { sliceMax > $0 } ?? false
            if hasLower && !hasUpper { return false }
            if hasLower && hasUpper, let l = effLimit?.lower, startSample.value < l { return false }
            return true
        }()
        let peakVal: Double = {
            if manualKind == .flatline { return startSample.value }
            if isUpper { return rawSlice.map(\.value).max() ?? startSample.value }
            return rawSlice.map(\.value).min() ?? startSample.value
        }()

        let durMin = DataAnomalyRecord.safeMinutes(from: startSample.time, to: endTime)
        let ptKey = pointID.isEmpty ? pointName : pointID
        let dedupPrefix = manualKind == .flatline ? "flatline" : "exceed"
        let polarityPart = manualKind == .exceedance ? "|\(isUpper ? "hi" : "lo")" : ""
        let dedup = "\(dedupPrefix)|\(targetPlantID)|\(ptKey)\(polarityPart)|\(DataAnomalyDetector.minuteBucket(startSample.time))"
        let obsText = manualKind == .flatline
            ? DataAnomalyDetector.formatValue(peakVal, unit: unitText)
            : ((isUpper ? "峰值 " : "谷值 ") + DataAnomalyDetector.formatValue(peakVal, unit: unitText))
        let thresholdStr = manualKind == .flatline
            ? "曲线导入同值异常"
            : (effLimit?.badgeText ?? "曲线导入超标异常")

        let rec = DataAnomalyRecord(
            id: UUID().uuidString,
            dedupKey: dedup,
            kind: manualKind,
            source: .curveImport,
            status: .confirmed,
            plantID: targetPlantID,
            plantName: targetPlantName,
            pointID: pointID,
            pointName: pointName,
            unitText: unitText,
            startedAt: startSample.time,
            endedAt: endTime,
            recoveredAt: recSample?.time,
            recoveredValue: recSample.map { DataAnomalyDetector.formatValue($0.value, unit: unitText) } ?? "",
            peakNumeric: peakVal,
            violatedUpper: isUpper,
            detectedAt: Date(),
            durationMinutes: durMin,
            sampleCount: max(1, rawSlice.count),
            observedValue: obsText,
            thresholdText: thresholdStr,
            reason: manualReason.trimmingCharacters(in: .whitespacesAndNewlines),
            operatorName: operatorName
        )
        let res = DataAnomalyStore.shared.importCurveRecords([rec])
        Haptics.success()
        if res.inserted > 0 {
            app.show("已从曲线导入异常与恢复报告", style: .success)
        } else if res.updated > 0 {
            app.show("已合并补齐该异常的恢复时间与读数", style: .success)
        } else {
            app.show("该异常报告已在档案中")
        }
        dismiss()
    }
}

// MARK: - 手工登记数据异常报告弹窗

struct AddManualAnomalySheet: View {
    let defaultPlantID: String
    let defaultPlantName: String
    let plantOptions: [(id: String, name: String)]
    let operatorName: String
    var initialPointID: String = ""
    var initialPointName: String = ""
    var initialUnitText: String = ""
    var initialKind: DataAnomalyRecord.Kind = .flatline
    var initialStart: Date = Date().addingTimeInterval(-3 * 3600)
    var initialEnd: Date = Date()
    var initialObservedValue: String = ""
    var initialThresholdText: String = ""

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var app: AppState

    @State private var plantID: String
    @State private var kind: DataAnomalyRecord.Kind
    @State private var pointName: String
    @State private var startDate: Date
    @State private var hasRecovered: Bool = true
    @State private var endDate: Date
    @State private var observedValue: String
    @State private var recoveredValue: String = ""
    @State private var thresholdText: String
    @State private var reason = ""

    private let commonPoints = ["出水 COD", "出水氨氮", "出水总磷", "出水总氮", "出水 pH", "出水流量", "进水 COD", "进水氨氮"]

    init(
        defaultPlantID: String,
        defaultPlantName: String,
        plantOptions: [(id: String, name: String)],
        operatorName: String,
        initialPointID: String = "",
        initialPointName: String = "",
        initialUnitText: String = "",
        initialKind: DataAnomalyRecord.Kind = .flatline,
        initialStart: Date = Date().addingTimeInterval(-3 * 3600),
        initialEnd: Date = Date(),
        initialObservedValue: String = "",
        initialThresholdText: String = ""
    ) {
        self.defaultPlantID = defaultPlantID
        self.defaultPlantName = defaultPlantName
        self.plantOptions = plantOptions
        self.operatorName = operatorName
        self.initialPointID = initialPointID
        self.initialPointName = initialPointName
        self.initialUnitText = initialUnitText
        self.initialKind = initialKind
        self.initialStart = initialStart
        self.initialEnd = initialEnd
        self.initialObservedValue = initialObservedValue
        self.initialThresholdText = initialThresholdText
        let validPlantID = plantOptions.contains(where: { $0.id == defaultPlantID })
            ? defaultPlantID
            : (plantOptions.first?.id ?? defaultPlantID)
        _plantID = State(initialValue: validPlantID)
        _kind = State(initialValue: initialKind)
        _pointName = State(initialValue: initialPointName)
        _startDate = State(initialValue: initialStart)
        _endDate = State(initialValue: max(initialStart, initialEnd))
        _observedValue = State(initialValue: initialObservedValue)
        _thresholdText = State(initialValue: initialThresholdText)
    }

    private var resolvedPlantName: String {
        plantOptions.first(where: { $0.id == plantID })?.name
            ?? ((defaultPlantName.isEmpty || defaultPlantName == "正在加载…") ? "当前厂区" : defaultPlantName)
    }

    private var canSave: Bool {
        !pointName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (!hasRecovered || endDate >= startDate)
    }

    var body: some View {
        StackNavigation(lightStatusBar: false) {
            Form {
                Section("异常基本信息") {
                    if plantOptions.count > 1 {
                        Picker("所属厂区", selection: $plantID) {
                            ForEach(plantOptions, id: \.id) { opt in
                                Text(opt.name).tag(opt.id)
                            }
                        }
                        .pickerStyle(.menu)
                    } else {
                        workOrderValue("所属厂区", resolvedPlantName)
                    }

                    let isInflow = DataAnomalyDetector.isInflowPoint(pointName)
                    let allowedKinds: [DataAnomalyRecord.Kind] = isInflow
                        ? [.flatline, .manual]
                        : DataAnomalyRecord.Kind.allCases
                    Picker("异常类型", selection: $kind) {
                        ForEach(allowedKinds) { k in
                            Text(k.title).tag(k)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: kind) { newKind in
                        Haptics.selection()
                        if DataAnomalyDetector.isInflowPoint(pointName) && newKind == .exceedance {
                            kind = .flatline
                        }
                    }

                    TextField("测点名称（如 出水总氮、出水 COD）", text: $pointName)
                        .onChange(of: pointName) { newName in
                            if DataAnomalyDetector.isInflowPoint(newName) && kind == .exceedance {
                                kind = .flatline
                            }
                        }
                    if isInflow {
                        Text("进水仅统计同值异常（进水 COD / 氨氮），不判超标。")
                            .font(.caption)
                            .foregroundStyle(C.sub)
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(commonPoints, id: \.self) { pt in
                                Button {
                                    Haptics.selection()
                                    pointName = pt
                                    if DataAnomalyDetector.isInflowPoint(pt) && kind == .exceedance {
                                        kind = .flatline
                                    }
                                } label: {
                                    Text(pt)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(pointName == pt ? .white : C.barAccent)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 5)
                                        .background(pointName == pt ? C.bar : C.barAccent.opacity(0.12), in: Capsule())
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
                .listRowBackground(C.surface)

                Section("异常与恢复时间") {
                    DatePicker("发生时间", selection: $startDate, displayedComponents: [.date, .hourAndMinute])
                        .onChange(of: startDate) { next in
                            if endDate < next { endDate = next }
                        }
                    Toggle("已恢复正常", isOn: $hasRecovered)
                        .tint(C.bar)
                    if hasRecovered {
                        DatePicker("恢复时间", selection: $endDate, in: startDate..., displayedComponents: [.date, .hourAndMinute])
                        TextField("恢复读数（选填，如 13.8 mg/L）", text: $recoveredValue)
                    }
                    TextField(kind == .flatline ? "恒定数值（如 18.4 mg/L）" : "超标峰值（如 0.62 mg/L）", text: $observedValue)
                    TextField(kind == .flatline ? "说明（如 连续 4 小时无变化）" : "限值说明（选填，如 ≤0.5 mg/L）", text: $thresholdText)
                }
                .listRowBackground(C.surface)

                Section("原因与处理备注") {
                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $reason)
                            .frame(minHeight: 80)
                            .hideScrollBackground()
                        if reason.isEmpty {
                            Text("选填：仪表故障、校准、管路堵塞、工艺异常等说明…")
                                .font(.body)
                                .foregroundStyle(C.sub)
                                .padding(.top, 8)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                    }
                }
                .listRowBackground(C.surface)
            }
            .hideScrollBackground()
            .background(C.bg)
            .environment(\.locale, Locale(identifier: "zh_CN"))
            .environment(\.timeZone, DateRangeBar.zone)
            .keyboardDoneToolbar()
            .dismissKeyboardOnDrag()
            .navigationTitle("登记数据异常报告")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        saveManual()
                    }
                    .font(.body.weight(.semibold))
                    .disabled(!canSave)
                }
            }
        }
    }

    private func saveManual() {
        let trimmedPoint = pointName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPoint.isEmpty else { return }
        let effectiveKind: DataAnomalyRecord.Kind = (DataAnomalyDetector.isInflowPoint(trimmedPoint) && kind == .exceedance) ? .flatline : kind
        let effectiveEnd = hasRecovered ? max(startDate, endDate) : startDate
        let dur = DataAnomalyRecord.safeMinutes(from: startDate, to: effectiveEnd)
        let now = Date()
        let rec = DataAnomalyRecord(
            id: UUID().uuidString,
            dedupKey: "manual|\(UUID().uuidString)",
            kind: effectiveKind,
            source: .manual,
            status: .confirmed,
            plantID: plantID.isEmpty ? defaultPlantID : plantID,
            plantName: resolvedPlantName,
            pointID: initialPointID,
            pointName: trimmedPoint,
            unitText: initialUnitText,
            startedAt: startDate,
            endedAt: effectiveEnd,
            recoveredAt: hasRecovered ? effectiveEnd : nil,
            recoveredValue: hasRecovered ? recoveredValue.trimmingCharacters(in: .whitespacesAndNewlines) : "",
            detectedAt: now,
            durationMinutes: dur,
            sampleCount: 1,
            observedValue: observedValue.trimmingCharacters(in: .whitespacesAndNewlines),
            thresholdText: thresholdText.trimmingCharacters(in: .whitespacesAndNewlines),
            reason: reason.trimmingCharacters(in: .whitespacesAndNewlines),
            operatorName: operatorName
        )
        DataAnomalyStore.shared.upsert(rec)
        Haptics.success()
        app.show("已记入数据异常月报", style: .success)
        dismiss()
    }
}

// MARK: - 检测规则与标准设置弹窗

private struct DataAnomalySettingsSheet: View {
    @ObservedObject var store: DataAnomalyStore
    let plantID: String
    let plantName: String
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var demoNotice: (text: String, isWarning: Bool)?
    @State private var flowLimitText: String
    @State private var flowValidationError: String?
    private let hourChoices = [2, 3, 4, 6]

    init(store: DataAnomalyStore, plantID: String, plantName: String) {
        self.store = store
        self.plantID = plantID
        self.plantName = plantName
        let initial: Double? = plantID.isEmpty
            ? store.config.outflowFlowUpperLimit
            : store.config.outflowFlowUpperLimitByPlant[plantID]
        _flowLimitText = State(initialValue: initial.map { SCADALimitRange.fmt($0) } ?? "")
    }

    private var flowPlaceholder: String {
        if !plantID.isEmpty, let global = store.config.outflowFlowUpperLimit, global.isFinite, global > 0 {
            return "沿用全局 \(SCADALimitRange.fmt(global))"
        }
        return "留空不报超标"
    }

    private var flowSectionFooter: String {
        if plantID.isEmpty {
            return "输入数值后，各厂区出水流量超过该值即自动记录超标、触发报警并追踪恢复时间；各厂区也可切到单厂后单独设置。留空则仅查同值、不报流量超标。"
        }
        if let global = store.config.outflowFlowUpperLimit, global.isFinite, global > 0 {
            return "专用于「\(plantName)」的出水流量超标上限：超过该值即自动记入超标报告并报警，回落至上限以内自动记录恢复时间；留空则沿用全局默认上限（\(SCADALimitRange.fmt(global)) m³/h）。"
        }
        return "专用于「\(plantName)」的出水流量超标上限：超过该值即自动记入超标报告并报警，回落至上限以内自动记录恢复时间；留空则不报流量超标。"
    }

    private func applyFlowLimitInput(_ raw: String) {
        let normalized = raw
            .replacingOccurrences(of: "。", with: ".")
            .replacingOccurrences(of: "，", with: ".")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.isEmpty {
            flowValidationError = nil
            store.config.setOutflowFlowUpperLimit(nil, forPlantID: plantID)
            return
        }
        if let val = Double(normalized), val.isFinite, val > 0 {
            flowValidationError = nil
            store.config.setOutflowFlowUpperLimit(val, forPlantID: plantID)
        } else {
            flowValidationError = "请输入大于 0 的数字（例如 120）"
        }
    }

    var body: some View {
        StackNavigation(lightStatusBar: false) {
            Form {
                Section(
                    header: Text("全自动记录与报警"),
                    footer: Text("开启后，进入应用、回前台及切换厂区时会自动低优巡检近 24~72 小时进出水曲线；遇到「超标」或「同值超过设定小时数未变」时自动建档、记录恢复时间，并在 App 内及灵动岛/锁屏实时报警。")
                ) {
                    Toggle("自动巡检并记录异常与恢复", isOn: $store.config.autoScanEnabled)
                        .tint(C.bar)
                    Toggle("同值 / 超标实时声音与横幅报警", isOn: $store.config.alarmAlertEnabled)
                        .tint(C.bar)
                    if PatrolAlarmLiveActivityManager.isOSCapable {
                        Toggle("灵动岛 / 锁屏实时报警", isOn: $store.config.liveActivityEnabled)
                            .tint(C.bar)
                            .disabled(!store.config.alarmAlertEnabled)
                        Button {
                            Haptics.selection()
                            let plantLabel = app.unitName == "正在加载…" ? "" : app.unitName
                            if PatrolAlarmLiveActivityManager.shared.startDemoPreview(plantName: plantLabel) {
                                demoNotice = ("灵动岛已亮起！现在切回桌面或锁屏即可查看，10 秒后将自动演示恢复正常。", false)
                            } else {
                                demoNotice = ("无法启动灵动岛，请先在手机「设置 → 运营管理 → 实时活动」中开启权限。", true)
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "sparkles")
                                    .foregroundStyle(store.config.alarmAlertEnabled && store.config.liveActivityEnabled ? C.barAccent : C.sub)
                                Text("测试灵动岛报警效果（15 秒演示）")
                                    .foregroundStyle(store.config.alarmAlertEnabled && store.config.liveActivityEnabled ? C.barAccent : C.sub)
                            }
                        }
                        .disabled(!store.config.alarmAlertEnabled || !store.config.liveActivityEnabled)
                        if let notice = demoNotice {
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: notice.isWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(notice.isWarning ? C.warnOrange : C.okGreen)
                                    .padding(.top, 1)
                                Text(notice.text)
                                    .font(.caption)
                                    .foregroundStyle(notice.isWarning ? C.warnOrange : C.okGreen)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                .listRowBackground(C.surface)

                Section(
                    header: Text("数据同值（恒值）报警时长"),
                    footer: Text("当进出水在线仪表在设定时长内连续采样数值完全无变化时，自动记为「数据同值」异常报告并触发报警，待数值恢复变化后自动记录恢复时刻与读数。")
                ) {
                    Picker("连续同值时长", selection: $store.config.flatlineHours) {
                        ForEach(hourChoices, id: \.self) { h in
                            Text("连续 \(h) 小时同值无变化").tag(h)
                        }
                    }
                    .pickerStyle(.menu)
                }
                .listRowBackground(C.surface)

                Section(
                    header: Text("自动检测范围"),
                    footer: Text("完整覆盖出入水数据：出水同步监测超标与连续同值，进水不判超标、仅统计进水 COD 与进水氨氮同值（不统计进水 pH 与进水流量）；绝不抓取平台普通内部报警日志。")
                ) {
                    Toggle("仅检测进出水核心测点", isOn: $store.config.inflowOutflowOnly)
                        .tint(C.bar)
                    Toggle("夜间停泵零流量忽略同值误报", isOn: $store.config.ignoreZeroFlowFlatline)
                        .tint(C.bar)
                }
                .listRowBackground(C.surface)

                Section(
                    header: Text("出水流量超标上限（自定义）"),
                    footer: Text(flowSectionFooter)
                ) {
                    HStack(spacing: 8) {
                        Text(plantID.isEmpty ? "全局默认上限" : "\(plantName) 上限")
                            .foregroundStyle(C.text)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        TextField(flowPlaceholder, text: $flowLimitText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 120)
                            .onChange(of: flowLimitText) { applyFlowLimitInput($0) }
                        Text("m³/h")
                            .font(.subheadline)
                            .foregroundStyle(C.sub)
                        if !flowLimitText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Button {
                                Haptics.selection()
                                flowLimitText = ""
                                flowValidationError = nil
                                store.config.setOutflowFlowUpperLimit(nil, forPlantID: plantID)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .padding(.trailing, -10)
                            .accessibilityLabel("清除出水流量上限")
                        }
                    }
                    if let flowValidationError {
                        Text(flowValidationError)
                            .font(.caption)
                            .foregroundStyle(C.dangerRed)
                    }
                }
                .listRowBackground(C.surface)

                Section("出水监测项（超标 + 同值）") {
                    workOrderValue("出水 COD（化学需氧量）", "≤ 40 mg/L · 查同值")
                    workOrderValue("出水氨氮（NH3-N）", "≤ 5 mg/L · 查同值")
                    workOrderValue("出水总磷（TP）", "≤ 0.5 mg/L · 查同值")
                    workOrderValue("出水总氮（TN）", "≤ 15 mg/L · 查同值")
                    workOrderValue("出水酸碱度（pH）", "6.0 ~ 9.0 · 查同值")
                    let activeFlowUpper = store.config.effectiveOutflowFlowUpperLimit(forPlantID: plantID)
                    workOrderValue(
                        "出水流量",
                        activeFlowUpper.map { "> \(SCADALimitRange.fmt($0)) m³/h 超标 · 查同值" } ?? "未设上限 · 仅查同值"
                    )
                }
                .listRowBackground(C.surface)

                Section("进水监测项（仅查同值，不判超标）") {
                    workOrderValue("进水 COD", "仅查同值")
                    workOrderValue("进水氨氮", "仅查同值")
                }
                .listRowBackground(C.surface)

                Section("数据持久保存") {
                    Text("所有异常报告与月度统计独立保存在本机 Application Support 档案目录，退出登录、切换账号或清理缓存均不会清除。")
                        .font(.footnote)
                        .foregroundStyle(C.sub)
                }
                .listRowBackground(C.surface)
            }
            .hideScrollBackground()
            .background(C.bg)
            .keyboardDoneToolbar()
            .dismissKeyboardOnDrag()
            .navigationTitle("异常检测规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .font(.body.weight(.semibold))
                }
            }
        }
    }
}

private struct AnomalyShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            let activeWindow = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
                .first(where: \.isKeyWindow)
            let anchorView = activeWindow?.rootViewController?.view ?? controller.view
            popover.sourceView = anchorView
            popover.sourceRect = CGRect(
                x: anchorView?.bounds.midX ?? 0,
                y: anchorView?.bounds.midY ?? 0,
                width: 1,
                height: 1
            )
            popover.permittedArrowDirections = []
        }
        return controller
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - 同值 / 超标未恢复实时报警横幅（独立观察 DataAnomalyStore，正常时 0pt 隐藏）

struct DataAnomalyOngoingBanner: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject private var store = DataAnomalyStore.shared
    let plantID: String?
    var excludingExceedancePointIDs: Set<String> = []
    var excludingExceedancePointNames: Set<String> = []
    let onTapRecord: (DataAnomalyRecord) -> Void
    let onOpenReport: () -> Void

    var body: some View {
        let alarms = store.activeOngoingAlarms(
            plantID: plantID,
            excludingExceedancePointIDs: excludingExceedancePointIDs,
            excludingExceedancePointNames: excludingExceedancePointNames
        )
        if !alarms.isEmpty {
            let hasExceed = alarms.contains { $0.kind == .exceedance }
            let accent = hasExceed ? C.dangerRed : C.warnOrange
            let chipFill = colorScheme == .dark ? C.cardBg : C.surface
            let openReportBtn = Button {
                Haptics.selection()
                onOpenReport()
            } label: {
                HStack(spacing: 2) {
                    Text("查看报告")
                        .font(.caption2.weight(.semibold))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                }
                .foregroundStyle(accent)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 6)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 6) {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Image(systemName: "bell.badge.fill")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(accent)
                            Text("数据异常报警（\(alarms.count)项未恢复）")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(accent)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        openReportBtn
                    }
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "bell.badge.fill")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(accent)
                        Text("数据异常报警（\(alarms.count)项未恢复）")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(accent)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        openReportBtn
                    }
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(alarms) { item in
                            let isFlat = item.kind == .flatline
                            let tagBg = isFlat ? C.warnOrangeSolid : C.dangerRedSolid
                            let tagText: String = {
                                if isFlat {
                                    let mins = max(item.durationMinutes, DataAnomalyRecord.safeMinutes(from: item.startedAt, to: Date()))
                                    return "同值 \(DataAnomalyRecord.formatDuration(minutes: max(1, mins)))"
                                }
                                return item.observedValue.isEmpty ? "超标未恢复" : item.observedValue
                            }()

                            Button {
                                Haptics.selection()
                                onTapRecord(item)
                            } label: {
                                HStack(spacing: 5) {
                                    Text(item.pointName)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(C.text)
                                        .lineLimit(1)
                                    if isFlat && !item.observedValue.isEmpty {
                                        Text(item.observedValue)
                                            .font(.caption.weight(.bold).monospacedDigit())
                                            .foregroundStyle(C.warnOrange)
                                    }
                                    Text(tagText)
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 6.5)
                                        .padding(.vertical, 2)
                                        .background(tagBg, in: Capsule())
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .frame(minHeight: 36)
                                .background(chipFill, in: Capsule())
                                .overlay(Capsule().strokeBorder(accent.opacity(0.32), lineWidth: 0.9))
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                        }
                    }
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .background(accent.opacity(colorScheme == .dark ? 0.14 : 0.09), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(accent.opacity(0.26), lineWidth: 0.9)
            )
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
    }
}

/// 零尺寸独立观察器：仅观察独立 alertChannel，绝不因巡检或记录更新引发 MainTabView 重绘
struct DataAnomalyAlertToastBridge: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject private var alertChannel = DataAnomalyStore.shared.alertChannel

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: alertChannel.latestAlertEvent?.id) { _ in
                guard app.loggedIn, let event = alertChannel.latestAlertEvent else { return }
                app.show(event.message, style: .warning)
            }
    }
}
