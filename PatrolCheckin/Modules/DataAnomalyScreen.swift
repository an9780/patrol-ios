import AudioToolbox
import CryptoKit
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
    /// 标记恢复时刻是否由前台实时监测按当前墙钟临时盖戳（后续权威历史曲线巡检到来时可自动纠正为精确恢复时刻）
    var recoveryStampedByLive: Bool?
    var peakNumeric: Double?
    var violatedUpper: Bool
    /// 出水 pH 专属：受影响自然小时中最差的小时均值（如 5.44 或 6.68）
    var hourlyAverage: Double?
    /// 出水 pH 专属：所有受影响自然小时均值是否均在 6~9 达标范围内（true = 瞬时异常但小时均值正常免报，false = 小时均值超标需汇报，nil = 非 pH 或当前小时监测中）
    var hourlyAverageCompliant: Bool?
    /// 出水 pH 专属：自然小时均值明细说明（如「15时均值 5.44（超标）· 16时均值 6.18（达标）」）
    var hourlyAverageDetail: String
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
        recoveryStampedByLive: Bool? = nil,
        peakNumeric: Double? = nil,
        violatedUpper: Bool = true,
        hourlyAverage: Double? = nil,
        hourlyAverageCompliant: Bool? = nil,
        hourlyAverageDetail: String = "",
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
        self.recoveryStampedByLive = recoveryStampedByLive
        self.peakNumeric = (peakNumeric?.isFinite == true) ? peakNumeric : nil
        self.violatedUpper = violatedUpper
        self.hourlyAverage = (hourlyAverage?.isFinite == true) ? hourlyAverage : nil
        self.hourlyAverageCompliant = hourlyAverageCompliant
        self.hourlyAverageDetail = hourlyAverageDetail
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
        case startedAt, endedAt, recoveredAt, recoveredValue, recoveryStampedByLive, peakNumeric, violatedUpper
        case hourlyAverage, hourlyAverageCompliant, hourlyAverageDetail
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
        recoveryStampedByLive = try c.decodeIfPresent(Bool.self, forKey: .recoveryStampedByLive)
        let rawPeak = try c.decodeIfPresent(Double.self, forKey: .peakNumeric)
        peakNumeric = (rawPeak?.isFinite == true) ? rawPeak : nil
        violatedUpper = try c.decodeIfPresent(Bool.self, forKey: .violatedUpper) ?? true
        let rawHourlyAvg = try c.decodeIfPresent(Double.self, forKey: .hourlyAverage)
        hourlyAverage = (rawHourlyAvg?.isFinite == true) ? rawHourlyAvg : nil
        hourlyAverageCompliant = try c.decodeIfPresent(Bool.self, forKey: .hourlyAverageCompliant)
        hourlyAverageDetail = try c.decodeIfPresent(String.self, forKey: .hourlyAverageDetail) ?? ""
        detectedAt = try c.decodeIfPresent(Date.self, forKey: .detectedAt) ?? decodedStart
        durationMinutes = max(0, try c.decodeIfPresent(Int.self, forKey: .durationMinutes) ?? 0)
        sampleCount = max(1, try c.decodeIfPresent(Int.self, forKey: .sampleCount) ?? 1)
        observedValue = try c.decodeIfPresent(String.self, forKey: .observedValue) ?? ""
        thresholdText = try c.decodeIfPresent(String.self, forKey: .thresholdText) ?? ""
        reason = try c.decodeIfPresent(String.self, forKey: .reason) ?? ""
        operatorName = try c.decodeIfPresent(String.self, forKey: .operatorName) ?? ""
        monthKey = Self.monthKey(for: decodedStart)
    }

    /// 出水 pH 瞬时跌落/飙高但自然小时均值达标（6~9 内）且未被人工强行确认：向操作员透明展示均值，但不计入正式异常报告份数与领导排名
    var isPHHourlyExempt: Bool {
        kind == .exceedance && status != .confirmed && hourlyAverageCompliant == true
    }

    var isEffectiveReport: Bool {
        status != .falsePositive && !isPHHourlyExempt
    }

    var isRecovered: Bool {
        recoveredAt != nil
    }

    var effectiveEndDate: Date {
        if let r = recoveredAt { return max(endedAt, r) }
        return max(startedAt, endedAt)
    }

    /// 同值持续时长（分钟）：取记录时长与起止跨度中的较大值，用于严格核验是否达到设定的小时门槛
    var effectiveFlatlineMinutes: Int {
        let spanMin = Self.safeMinutes(from: startedAt, to: recoveredAt ?? endedAt)
        return max(durationMinutes, spanMin)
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

    /// 符合日常微信向领导汇报习惯的时刻：如「12月12日19时」「21时」「12月1日01时52分」「03时53分」（凌晨补零为 00–09 时）
    nonisolated static func cnDateHourText(_ date: Date, sameDayAs reference: Date? = nil) -> String {
        let cal = shanghaiCalendar
        let comps = cal.dateComponents([.month, .day, .hour, .minute], from: date)
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        let hour = comps.hour ?? 0
        let minute = comps.minute ?? 0
        let timePart = minute == 0 ? String(format: "%02d时", hour) : String(format: "%02d时%02d分", hour, minute)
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
        if !hourlyAverageDetail.isEmpty {
            extras.append(hourlyAverageDetail)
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

    nonisolated static let shanghaiCalendar: Calendar = {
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
    static let currentConfigVersion = 2

    var autoScanEnabled: Bool = true
    var alarmAlertEnabled: Bool = true
    var liveActivityEnabled: Bool = true
    var flatlineHours: Int = 6
    /// 配置架构版本号：用于将旧版（< v1.46）自动落盘的默认 3 小时平滑升级为 6 小时，之后保留用户手动选择
    var configVersion: Int = DataAnomalyConfig.currentConfigVersion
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
        flatlineHours: Int = 6,
        configVersion: Int = DataAnomalyConfig.currentConfigVersion,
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
        self.configVersion = configVersion
        self.syncServerAlarms = syncServerAlarms
        self.inflowOutflowOnly = inflowOutflowOnly
        self.ignoreZeroFlowFlatline = ignoreZeroFlowFlatline
        self.outflowFlowUpperLimit = outflowFlowUpperLimit
        self.outflowFlowUpperLimitByPlant = outflowFlowUpperLimitByPlant
        self.lastAutoScanByPlant = lastAutoScanByPlant
    }

    enum CodingKeys: String, CodingKey {
        case autoScanEnabled, alarmAlertEnabled, liveActivityEnabled, flatlineHours, configVersion, syncServerAlarms, inflowOutflowOnly, ignoreZeroFlowFlatline, outflowFlowUpperLimit, outflowFlowUpperLimitByPlant, lastAutoScanByPlant
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        autoScanEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoScanEnabled) ?? true
        alarmAlertEnabled = try c.decodeIfPresent(Bool.self, forKey: .alarmAlertEnabled) ?? true
        liveActivityEnabled = try c.decodeIfPresent(Bool.self, forKey: .liveActivityEnabled) ?? true
        let decodedVersion = try c.decodeIfPresent(Int.self, forKey: .configVersion) ?? 1
        let rawFlatline = try c.decodeIfPresent(Int.self, forKey: .flatlineHours) ?? 6
        if decodedVersion < Self.currentConfigVersion && rawFlatline == 3 {
            flatlineHours = 6
        } else {
            flatlineHours = max(1, min(168, rawFlatline))
        }
        configVersion = Self.currentConfigVersion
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

    nonisolated private static let cumulativeFlowTokens = [
        "累计", "累积", "总累", "总量", "总流量", "总水量",
        "累计量", "累积量", "日累", "月累", "年累", "上月", "本年", "total"
    ]

    nonisolated private static let excludeTokens = [
        "累计", "累积", "总累", "总量", "总流量", "总水量",
        "累计量", "累积量", "日累", "月累", "年累", "上月", "本年", "total",
        "今日", "昨日", "当日", "本月", "日水量", "月水量", "年水量",
        "电流", "电压", "频率", "功率", "液位", "开度",
        "温度", "运行", "故障", "状态", "信号", "通讯", "通道", "试剂",
        "余量", "加药", "压力", "压差", "电量", "电度", "能耗"
    ]

    nonisolated private static let midProcessTokens = [
        "生化", "缺氧", "厌氧", "好氧", "曝气", "氧化沟", "初沉", "二沉",
        "沉淀", "污泥", "回流", "混合液", "mbr", "膜池", "生物池", "反应池",
        "浓缩", "脱水", "配水", "均质"
    ]

    /// 识别累计/累积总量表（如「出水流量累积」「累计出水流量」「日水量」等），绝不纳入瞬时流量超标与同值报警
    nonisolated static func isCumulativeFlowName(_ name: String) -> Bool {
        let lower = name.lowercased()
        if cumulativeFlowTokens.contains(where: { lower.contains($0) }) { return true }
        let periodVolumeTokens = ["日水量", "月水量", "年水量", "今日", "昨日", "当日", "本月"]
        return periodVolumeTokens.contains(where: { lower.contains($0) })
    }

    /// 识别纯体积总量单位（如 `m³`、`m3`、`立方米`、`吨`、`t`，不含 `/h`、`/s`、`/min`、`/d` 等瞬时速率分母）
    nonisolated static func isCumulativeVolumeUnit(_ unitText: String) -> Bool {
        let cleaned = unitText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "每", with: "/")
        guard !cleaned.isEmpty else { return false }
        if cleaned.contains("/") { return false }
        let pureVolumeUnits: Set<String> = [
            "m³", "m3", "m^3", "立方", "立方米", "方", "吨", "t", "kt", "万吨", "万m³", "万m3", "l", "升"
        ]
        return pureVolumeUnits.contains(cleaned)
    }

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

    /// 识别瞬时流量测点（严格排除累计/累积流量表；乡镇水厂夜间间歇停泵时 0.0 m³/h 属正常工况，默认忽略零流量同值误报）
    nonisolated static func isFlowPoint(_ name: String) -> Bool {
        guard !isCumulativeFlowName(name) else { return false }
        let lower = name.lowercased()
        return lower.contains("流量") || lower.contains("水量")
    }

    nonisolated private static let finalDischargeTokens = [
        "总排", "排口", "排放", "尾水", "外排", "总出水", "厂区出水", "净水出水"
    ]

    /// 识别是否属于进出水核心水质/水量在线仪表测点（严格词边界，彻底去除 SS 与累计流量）：
    /// - 出水：覆盖 COD、氨氮、总磷(TP)、总氮(TN)、pH、出水瞬时流量（超标 + 同值全覆盖，严格排除累计/累积流量）
    /// - 进水：仅覆盖进水 COD、进水氨氮（只查同值、绝不判超标；进水 pH、进水流量、进水总磷/总氮均不统计）
    nonisolated static func isInflowOutflowMonitoredPoint(_ name: String, unitText: String = "") -> Bool {
        let norm = name.replacingOccurrences(of: "入水", with: "进水")
        let lower = norm.lowercased()
        if isCumulativeFlowName(norm) { return false }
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

        // 出水/总排口核心指标（彻底去除 SS / 悬浮物、累计水量与中段溶氧）
        if lower.contains("cod") || norm.contains("化学需氧量") { return true }
        if norm.contains("氨氮") || lower.contains("nh3") || lower.contains("nh4") { return true }
        if norm.contains("总磷") || SCADALimitPresets.containsASCIIWord("tp", in: lower) { return true }
        if norm.contains("总氮") || SCADALimitPresets.containsASCIIWord("tn", in: lower) { return true }
        if SCADALimitPresets.isPHName(norm) { return true }
        if isFlowPoint(norm) {
            if isCumulativeVolumeUnit(unitText) { return false }
            return true
        }
        return false
    }

    /// 获取测点应执行的超标判定标准：
    /// - 累计/累积流量表（名称含累计/累积，或单位为纯体积 m³/吨）绝不判超标；
    /// - 进水数据绝不判超标（进水只记录连续同值，不存在排放超标）；
    /// - 彻底去除 SS / 悬浮物超标判定；
    /// - 出水瞬时流量（m³/h）完全由用户自定义上限控制（未设上限时不报超标）；
    /// - 其余出水测点优先用户自定义警戒线，否则按一级A（COD≤40、氨氮≤5、总磷≤0.5、总氮≤15、pH 6~9）判定。
    nonisolated static func effectiveStandardLimit(
        for pointName: String,
        customLimit: SCADALimitRange?,
        outflowFlowUpperLimit: Double? = nil,
        unitText: String = ""
    ) -> SCADALimitRange? {
        let norm = pointName.replacingOccurrences(of: "入水", with: "进水")
        let lower = norm.lowercased()
        if isCumulativeFlowName(norm) { return nil }
        if excludeTokens.contains(where: { lower.contains($0) }) { return nil }
        if isInflowPoint(norm) { return nil }
        if !lower.contains("mlss") && (norm.contains("悬浮物") || SCADALimitPresets.containsASCIIWord("ss", in: lower)) {
            return nil
        }
        if isFlowPoint(norm) && isCumulativeVolumeUnit(unitText) {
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

    /// 计算工业仪表同值容差（0.2% 相对容差 + 0.0005 量化底限）：
    /// - 精准捕获真实卡死同值及 4–20mA 极微弱采样噪声（如出水 TN 10.5768↔10.5758↔10.5903，抖动 0.14% ≤ 0.2%）
    /// - 绝不误报现场正常运行的低幅波动（如实测总氮 3.137→3.115→3.153→3.172、总磷 0.113→0.107→0.101→0.095、氨氮 0.0868→0.0723→0.0694）
    nonisolated static func flatlineTolerance(
        for anchor: Double,
        pointName: String = "",
        baseEpsilon: Double = 1e-4
    ) -> Double {
        let rel = abs(anchor) * 0.002
        return max(baseEpsilon, max(0.0005, rel))
    }

    /// 检测历史序列中连续 N 小时以上数值不变（或仅存在极细微 4–20mA 噪声漂移）的同值卡死异常区间，并识别何时恢复变化
    nonisolated static func detectFlatlineEpisodes(
        samples: [HistorySample],
        minDurationHours: Double = 6.0,
        epsilon: Double = 1e-4,
        maxSampleGapSeconds: TimeInterval = 4 * 3600,
        ignoreZeroValues: Bool = false,
        pointName: String = "",
        now: Date? = nil
    ) -> [FlatlineEpisode] {
        guard samples.count >= 2, minDurationHours.isFinite, minDurationHours > 0 else { return [] }
        let sorted = cleanSortedSamples(samples)
        guard sorted.count >= 2 else { return [] }
        let minSeconds = minDurationHours * 3600.0
        var episodes: [FlatlineEpisode] = []

        var runStart = 0
        while runStart < sorted.count {
            let anchorVal = sorted[runStart].value
            let tol = flatlineTolerance(for: anchorVal, pointName: pointName, baseEpsilon: epsilon)
            var runMin = anchorVal
            var runMax = anchorVal
            var runEnd = runStart
            while runEnd + 1 < sorted.count
                && sorted[runEnd + 1].time.timeIntervalSince(sorted[runEnd].time) <= maxSampleGapSeconds {
                let nextVal = sorted[runEnd + 1].value
                let candMin = min(runMin, nextVal)
                let candMax = max(runMax, nextVal)
                // 同时要求相对起点与整个区间极差都在极细微容差内，防止缓慢单调爬坡被误判为同值
                guard abs(nextVal - anchorVal) <= tol && (candMax - candMin) <= tol * 1.5 else { break }
                runMin = candMin
                runMax = candMax
                runEnd += 1
            }
            let count = runEnd - runStart + 1
            let span = sorted[runEnd].time.timeIntervalSince(sorted[runStart].time)
            if count >= 2 && span >= minSeconds && !(ignoreZeroValues && abs(anchorVal) <= tol) {
                let candidateNext = (runEnd + 1 < sorted.count) ? sorted[runEnd + 1] : nil
                // 仅当下一变化点与同值末端间隔未超断档上限时，才确认为精确恢复点（避免断网膨胀持续时长）
                let recoveredSample: HistorySample? = {
                    guard let next = candidateNext else { return nil }
                    let breaksBand = abs(next.value - anchorVal) > tol
                        || (max(runMax, next.value) - min(runMin, next.value)) > tol * 1.5
                    guard breaksBand else { return nil }
                    guard next.time.timeIntervalSince(sorted[runEnd].time) <= maxSampleGapSeconds else { return nil }
                    return next
                }()
                // 若后方存在断档后的新采样，或该段同值已属于 >6 小时前的历史曲线，必须就地以末端时刻闭合，
                // 绝不遗留 recoveredAt == nil 导致数月后被实时监测误盖戳膨胀成数千小时！
                let isStaleHistorical = now.map { $0.timeIntervalSince(sorted[runEnd].time) > 6 * 3600 } ?? false
                let isHistoricalClosed = recoveredSample == nil && (
                    candidateNext != nil || isStaleHistorical
                )
                let resolvedRecoveredAt: Date? = recoveredSample?.time ?? (isHistoricalClosed ? sorted[runEnd].time : nil)
                let endAt = recoveredSample?.time ?? sorted[runEnd].time
                let totalSpan = endAt.timeIntervalSince(sorted[runStart].time)
                episodes.append(FlatlineEpisode(
                    value: anchorVal,
                    startedAt: sorted[runStart].time,
                    endedAt: endAt,
                    recoveredAt: resolvedRecoveredAt,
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
        briefDipMergeSeconds: TimeInterval = 30 * 60,
        now: Date? = nil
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
        var closedWithoutNormalSample = false

        func flush() {
            guard let s = activeStart, let lastEx = activeLastExceeded, activeCount > 0 else { return }
            let isStaleHistorical = now.map { $0.timeIntervalSince(lastEx) > 6 * 3600 } ?? false
            let isHistoricalClosed = pendingRecovery == nil && (
                closedWithoutNormalSample || isStaleHistorical
            )
            let recAt: Date? = pendingRecovery?.time ?? (isHistoricalClosed ? lastEx : nil)
            let recVal: Double? = pendingRecovery?.value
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
            closedWithoutNormalSample = false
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
                            closedWithoutNormalSample = false
                            if isUpper {
                                if sample.value > activePeak { activePeak = sample.value }
                            } else {
                                if sample.value < activePeak { activePeak = sample.value }
                            }
                            continue
                        }
                        if pendingRecovery == nil {
                            closedWithoutNormalSample = true
                        }
                    } else if pendingRecovery == nil {
                        // 直接从下限超标跃迁到上限超标（如 5.5 -> 9.5）：闭合前一段但绝不把相反超标值写为「恢复读数」
                        closedWithoutNormalSample = true
                    }
                }
                flush()
                activeStart = sample.time
                activeLastExceeded = sample.time
                activeCount = 1
                activePeak = sample.value
                activeViolatedUpper = isUpper
                pendingRecovery = nil
                closedWithoutNormalSample = false
            } else if activeStart != nil && pendingRecovery == nil {
                if let lastEx = activeLastExceeded, sample.time.timeIntervalSince(lastEx) <= continuousMaxGapSeconds {
                    pendingRecovery = sample
                } else {
                    closedWithoutNormalSample = true
                    flush()
                }
            }
        }
        flush()
        return episodes
    }

    struct PHHourlySlot: Equatable, Sendable {
        let hourStart: Date
        let hourNumber: Int
        let average: Double
        let violated: Bool
    }

    struct PHHourlyEvaluation: Equatable, Sendable {
        let worstAverage: Double
        /// `true` = 所有受影响自然小时均值均达标（6~9内）可免报；`false` = 至少一个小时均值超标需汇报；`nil` = 当前小时未结束且暂未超标
        let isCompliant: Bool?
        let detailText: String
        let slots: [PHHourlySlot]
    }

    /// 计算出水 pH 异常跨越的所有自然小时（按 Asia/Shanghai 整点如 15:00–16:00）时间加权平均值。
    /// - 既适配等间隔 SCADA（每 1/5/10 分钟采样），也适配变化上报 SCADA（仅在数值跳变时落库），确保几分钟 pH=0 瞬时回零能准确算出 1 小时真实均值。
    nonisolated static func evaluatePHHourlyAverages(
        samples: [HistorySample],
        startedAt: Date,
        endedAt: Date,
        isRecovered: Bool,
        violatedUpper: Bool,
        limit: SCADALimitRange,
        now: Date = Date()
    ) -> PHHourlyEvaluation? {
        let sorted = cleanSortedSamples(samples)
        guard !sorted.isEmpty else { return nil }
        let cal = DataAnomalyRecord.shanghaiCalendar

        func floorToHour(_ date: Date) -> Date {
            let comps = cal.dateComponents([.year, .month, .day, .hour], from: date)
            return cal.date(from: comps) ?? date
        }

        let firstHourStart = floorToHour(startedAt)
        // 若在整点（如 16:00:00）恰好恢复正常，该恢复点属于上一小时闭合，不误计下一小时
        let effectiveEndForHour = (isRecovered && endedAt > startedAt) ? endedAt.addingTimeInterval(-1) : endedAt
        let lastHourStart = max(firstHourStart, floorToHour(effectiveEndForHour))
        let seriesLastTime = sorted.last?.time ?? endedAt

        var slots: [PHHourlySlot] = []
        var cursor = firstHourStart
        var guardCount = 0
        while cursor <= lastHourStart && guardCount < 48 {
            guardCount += 1
            let hStart = cursor
            let hEnd = hStart.addingTimeInterval(3600)
            let evalEnd: Date = (hEnd <= seriesLastTime) ? hEnd : min(hEnd, max(seriesLastTime, endedAt))

            let prevSample = sorted.last(where: { $0.time < hStart && hStart.timeIntervalSince($0.time) <= 4 * 3600 })
            let inHour = sorted.filter { $0.time >= hStart && $0.time <= evalEnd }

            var pts: [(t: TimeInterval, v: Double)] = []
            if let prev = prevSample {
                pts.append((hStart.timeIntervalSince1970, prev.value))
            }
            for s in inHour {
                let ts = s.time.timeIntervalSince1970
                if let last = pts.last, abs(ts - last.t) < 0.5 {
                    pts[pts.count - 1] = (ts, s.value)
                } else {
                    pts.append((ts, s.value))
                }
            }

            if !pts.isEmpty {
                let avg: Double
                if pts.count == 1 {
                    avg = pts[0].v
                } else {
                    var weightedSum = 0.0
                    var totalDur = 0.0
                    for i in 0..<(pts.count - 1) {
                        let dt = max(0, pts[i + 1].t - pts[i].t)
                        weightedSum += pts[i].v * dt
                        totalDur += dt
                    }
                    let tailDt = max(0, min(3600, evalEnd.timeIntervalSince1970 - pts[pts.count - 1].t))
                    if tailDt > 0 {
                        weightedSum += pts[pts.count - 1].v * tailDt
                        totalDur += tailDt
                    }
                    if totalDur > 0 {
                        avg = weightedSum / totalDur
                    } else {
                        avg = pts.reduce(0.0) { $0 + $1.v } / Double(pts.count)
                    }
                }
                if avg.isFinite {
                    let hrNum = cal.component(.hour, from: hStart)
                    slots.append(PHHourlySlot(
                        hourStart: hStart,
                        hourNumber: hrNum,
                        average: avg,
                        violated: limit.isExceeded(by: avg)
                    ))
                }
            }
            cursor = hEnd
        }

        guard !slots.isEmpty else { return nil }
        let anyViolated = slots.contains { $0.violated }
        let lastHourEnd = lastHourStart.addingTimeInterval(3600)
        let isOngoingUnfinishedHour = !isRecovered && lastHourEnd > now
        let isCompliant: Bool? = {
            if anyViolated { return false }
            if isOngoingUnfinishedHour { return nil }
            return true
        }()

        let worstSlot: PHHourlySlot = {
            let candidates = anyViolated ? slots.filter(\.violated) : slots
            if violatedUpper {
                return candidates.max(by: { $0.average < $1.average }) ?? slots[0]
            }
            return candidates.min(by: { $0.average < $1.average }) ?? slots[0]
        }()

        let detailText: String = {
            if slots.count == 1, let only = slots.first {
                let hrStr = String(format: "%02d时", only.hourNumber)
                let valStr = String(format: "%.2f", only.average)
                if only.violated {
                    let dir = (limit.lower != nil && only.average < (limit.lower ?? 6.0))
                        ? "<\(SCADALimitRange.fmt(limit.lower ?? 6.0))"
                        : ">\(SCADALimitRange.fmt(limit.upper ?? 9.0))"
                    return "\(hrStr)均值 \(valStr)（\(dir) 超标需汇报）"
                }
                if isCompliant == nil {
                    return "\(hrStr)当前均值 \(valStr)（监测中）"
                }
                return "\(hrStr)均值 \(valStr)（正常，免报）"
            }
            if slots.count <= 3 {
                return slots.map { s in
                    let hrStr = String(format: "%02d时", s.hourNumber)
                    let valStr = String(format: "%.2f", s.average)
                    let tag = s.violated ? "超标" : "正常"
                    return "\(hrStr)均值 \(valStr)(\(tag))"
                }.joined(separator: " · ")
            }
            let worstHr = String(format: "%02d时", worstSlot.hourNumber)
            let worstVal = String(format: "%.2f", worstSlot.average)
            let suffix = anyViolated ? "超标需汇报" : (isCompliant == nil ? "监测中" : "均正常免报")
            return "跨\(slots.count)小时，最差\(worstHr)均值 \(worstVal)（\(suffix)）"
        }()

        return PHHourlyEvaluation(
            worstAverage: worstSlot.average,
            isCompliant: isCompliant,
            detailText: detailText,
            slots: slots
        )
    }

    struct PHHourlyEpisode: Equatable, Sendable {
        let startedAt: Date
        let endedAt: Date
        let recoveredAt: Date?
        let recoveredValue: Double?
        let durationMinutes: Int
        let sampleCount: Int
        let worstAverage: Double
        let violatedUpper: Bool
        let detailText: String
        let firstHourStart: Date
    }

    /// 出水 pH 专属自然小时均值超标引擎：
    /// 严格按自然整点小时（Asia/Shanghai `[HH:00, HH+1:00)`）计算时间加权小时均值，
    /// 仅当某自然小时均值 `< 6` 或 `> 9` 时才判定为超标，并将相邻超标小时合并为单份异常报告；
    /// 彻底杜绝电极剧烈抖动（如 14.81 -> 0 -> 10.84 -> 0）被拆成多张互相矛盾的废卡或将 `0`/`10.84` 误标为「恢复读数」。
    nonisolated static func detectPHHourlyExceedanceEpisodes(
        samples: [HistorySample],
        limit: SCADALimitRange,
        maxSampleGapSeconds: TimeInterval = 4 * 3600,
        now: Date = Date()
    ) -> [PHHourlyEpisode] {
        let sorted = cleanSortedSamples(samples)
        guard let firstTime = sorted.first?.time, let lastTime = sorted.last?.time else { return [] }
        let cal = DataAnomalyRecord.shanghaiCalendar
        let lower = limit.lower ?? 6.0
        let upper = limit.upper ?? 9.0

        func floorToHour(_ date: Date) -> Date {
            let comps = cal.dateComponents([.year, .month, .day, .hour], from: date)
            return cal.date(from: comps) ?? date
        }

        let startHour = floorToHour(firstTime)
        let endHour = floorToHour(lastTime)
        let seriesLastTime = lastTime

        struct ViolatedHour {
            let hourStart: Date
            let hourNumber: Int
            let average: Double
            let firstExceedTime: Date
            let lastSampleTime: Date
            let sampleCount: Int
        }

        var violatedHours: [ViolatedHour] = []
        var cursor = startHour
        var guardCount = 0
        while cursor <= endHour && guardCount < 2000 {
            guardCount += 1
            let hStart = cursor
            let hEnd = hStart.addingTimeInterval(3600)
            let evalEnd = min(hEnd, max(seriesLastTime, hStart.addingTimeInterval(1)))

            let prevSample = sorted.last(where: { $0.time <= hStart })
            let inHour = sorted.filter { $0.time > hStart && $0.time <= evalEnd }

            var pts: [(t: TimeInterval, v: Double)] = []
            if let prev = prevSample, hStart.timeIntervalSince(prev.time) <= maxSampleGapSeconds {
                pts.append((hStart.timeIntervalSince1970, prev.value))
            }
            for s in inHour {
                let ts = s.time.timeIntervalSince1970
                if let last = pts.last, abs(ts - last.t) < 0.5 {
                    pts[pts.count - 1] = (ts, s.value)
                } else {
                    pts.append((ts, s.value))
                }
            }

            // 必须有实际采样（含 4h 内连续延续），跳过长时间断网空白小时
            if !pts.isEmpty && (!inHour.isEmpty || (prevSample != nil && hStart.timeIntervalSince(prevSample!.time) <= maxSampleGapSeconds && seriesLastTime >= hEnd)) {
                let avg: Double
                if pts.count == 1 {
                    avg = pts[0].v
                } else {
                    var weightedSum = 0.0
                    var totalDur = 0.0
                    for i in 0..<(pts.count - 1) {
                        let dt = max(0, pts[i + 1].t - pts[i].t)
                        weightedSum += pts[i].v * dt
                        totalDur += dt
                    }
                    let tailDt = max(0, min(3600, evalEnd.timeIntervalSince1970 - pts[pts.count - 1].t))
                    if tailDt > 0 {
                        weightedSum += pts[pts.count - 1].v * tailDt
                        totalDur += tailDt
                    }
                    avg = totalDur > 0 ? (weightedSum / totalDur) : (pts.reduce(0.0) { $0 + $1.v } / Double(pts.count))
                }

                if avg.isFinite && limit.isExceeded(by: avg) {
                    let hrNum = cal.component(.hour, from: hStart)
                    let firstExInHour = inHour.first(where: { limit.isExceeded(by: $0.value) })?.time
                        ?? ((prevSample != nil && limit.isExceeded(by: prevSample!.value)) ? hStart : (inHour.first?.time ?? hStart))
                    let lastInHour = inHour.last?.time ?? evalEnd
                    violatedHours.append(ViolatedHour(
                        hourStart: hStart,
                        hourNumber: hrNum,
                        average: avg,
                        firstExceedTime: firstExInHour,
                        lastSampleTime: lastInHour,
                        sampleCount: max(1, inHour.count)
                    ))
                }
            }
            cursor = hEnd
        }

        guard !violatedHours.isEmpty else { return [] }

        // 将相邻超标自然小时合并为同一事件（间隔 <= 1 小时即连续；中间一旦出现达标自然小时即视为已恢复）
        var groups: [[ViolatedHour]] = []
        for vh in violatedHours {
            if let lastGroup = groups.last, let prev = lastGroup.last,
               vh.hourStart.timeIntervalSince(prev.hourStart) <= 3600 + 1 {
                groups[groups.count - 1].append(vh)
            } else {
                groups.append([vh])
            }
        }

        var episodes: [PHHourlyEpisode] = []
        for grp in groups {
            guard let firstVH = grp.first, let lastVH = grp.last else { continue }
            let startedAt = firstVH.firstExceedTime
            let lastHourEnd = lastVH.hourStart.addingTimeInterval(3600)
            let lastOutOfRangeInGroup = sorted.last(where: {
                $0.time >= startedAt && $0.time <= lastHourEnd && limit.isExceeded(by: $0.value)
            })?.time ?? startedAt

            // 恢复读数必须严格落在 6~9 正常范围内，绝不把 0 或 10.84 等超标值当成恢复！
            let normalRecoverySample: HistorySample? = sorted.first(where: {
                $0.time > lastOutOfRangeInGroup
                    && !limit.isExceeded(by: $0.value)
                    && $0.time.timeIntervalSince(lastOutOfRangeInGroup) <= maxSampleGapSeconds
            })
            let nextNormalHourExists = (seriesLastTime >= lastHourEnd.addingTimeInterval(60))
                && !violatedHours.contains(where: { $0.hourStart == lastHourEnd })
            let isHistoricalClosed = normalRecoverySample == nil && (
                nextNormalHourExists || now.timeIntervalSince(lastHourEnd) > 2 * 3600
            )
            let recoveredAt: Date? = normalRecoverySample?.time ?? (isHistoricalClosed ? max(startedAt, lastOutOfRangeInGroup) : nil)
            let recoveredValue: Double? = normalRecoverySample?.value
            let endedAt = recoveredAt ?? max(startedAt, lastVH.lastSampleTime)
            let durMin = max(1, DataAnomalyRecord.safeMinutes(from: startedAt, to: endedAt))
            let totalSamples = grp.reduce(0) { $0 + $1.sampleCount }

            // 选取偏离 6~9 最严重的超标小时作为代表均值与极性
            let worstVH = grp.max(by: { a, b in
                let devA = a.average < lower ? (lower - a.average) : (a.average - upper)
                let devB = b.average < lower ? (lower - b.average) : (b.average - upper)
                return devA < devB
            }) ?? firstVH
            let violatedUpper = worstVH.average > upper

            let detailText: String = {
                if grp.count == 1 {
                    let hrStr = String(format: "%02d时", worstVH.hourNumber)
                    let valStr = String(format: "%.2f", worstVH.average)
                    let dir = worstVH.average < lower
                        ? "<\(SCADALimitRange.fmt(lower))"
                        : ">\(SCADALimitRange.fmt(upper))"
                    return "\(hrStr)均值 \(valStr)（\(dir) 超标需汇报）"
                }
                if grp.count <= 3 {
                    return grp.map { s in
                        let hrStr = String(format: "%02d时", s.hourNumber)
                        let valStr = String(format: "%.2f", s.average)
                        return "\(hrStr)均值 \(valStr)(超标)"
                    }.joined(separator: " · ")
                }
                let worstHr = String(format: "%02d时", worstVH.hourNumber)
                let worstVal = String(format: "%.2f", worstVH.average)
                return "连续\(grp.count)小时超标，最差\(worstHr)均值 \(worstVal)（超标需汇报）"
            }()

            episodes.append(PHHourlyEpisode(
                startedAt: startedAt,
                endedAt: endedAt,
                recoveredAt: recoveredAt,
                recoveredValue: recoveredValue,
                durationMinutes: durMin,
                sampleCount: max(1, totalSamples),
                worstAverage: worstVH.average,
                violatedUpper: violatedUpper,
                detailText: detailText,
                firstHourStart: firstVH.hourStart
            ))
        }
        return episodes
    }

    /// 统一分析单条测点历史曲线，按时间顺序输出带精确发生时间、峰值与恢复时间的异常报告记录
    /// - Parameter includeCompliantPH: 默认 `false`（出水 pH 仅在自然小时均值 < 6 或 > 9 时记录异常）；仅历史曲线页查看时传 `true` 用于绿标提示均值正常。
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
        outflowFlowUpperLimit: Double? = nil,
        includeCompliantPH: Bool = false
    ) -> [DataAnomalyRecord] {
        guard !samples.isEmpty else { return [] }
        // 累计/累积流量表（或纯体积 m³/吨 单位的流量表）绝不生成超标/同值异常
        if isCumulativeFlowName(pointName) || (isFlowPoint(pointName) && isCumulativeVolumeUnit(unitText)) {
            return []
        }
        let isPHPoint = SCADALimitPresets.isPHName(pointName)
        let ptKey = pointID.isEmpty ? normalizedPointName(pointName) : pointID
        var out: [DataAnomalyRecord] = []

        // 1. 同值卡死检测（出水 pH 按规则不查同值；瞬时流量测点夜间停泵 0.0 默认跳过，水质分析仪 0.0 仍判定为断流/4mA 故障）
        if !isPHPoint {
            let flatlines = detectFlatlineEpisodes(
                samples: samples,
                minDurationHours: flatlineHours,
                ignoreZeroValues: ignoreZeroFlowFlatline && isFlowPoint(pointName),
                pointName: pointName,
                now: now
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
        }

        // 2. 一级A / 自定义警戒线 / 出水瞬时流量自定义上限超标检测
        //    出水 pH 走专属「自然小时均值」引擎（小时均值 <6 或 >9 才记录异常，绝不拆分抖动或错写异常恢复值）
        if let limit = effectiveStandardLimit(
            for: pointName,
            customLimit: customLimit,
            outflowFlowUpperLimit: outflowFlowUpperLimit,
            unitText: unitText
        ) {
            if isPHPoint {
                let phEpisodes = detectPHHourlyExceedanceEpisodes(samples: samples, limit: limit, now: now)
                for ep in phEpisodes {
                    let slot = minuteBucket(ep.firstHourStart)
                    let dedup = "exceed|\(plantID)|\(ptKey)|ph|\(slot)"
                    let obsPrefix = ep.violatedUpper ? "最高时均 " : "最低时均 "
                    let obs = obsPrefix + String(format: "%.2f", ep.worstAverage)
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
                        peakNumeric: ep.worstAverage,
                        violatedUpper: ep.violatedUpper,
                        hourlyAverage: ep.worstAverage,
                        hourlyAverageCompliant: false,
                        hourlyAverageDetail: ep.detailText,
                        detectedAt: now,
                        durationMinutes: ep.durationMinutes,
                        sampleCount: ep.sampleCount,
                        observedValue: obs,
                        thresholdText: limit.badgeText,
                        reason: "",
                        operatorName: operatorName
                    ))
                }
                // 仅历史曲线页查看（includeCompliantPH == true）且无正式超标小时时，提示瞬时波动但小时均值 6~9 正常
                if includeCompliantPH && phEpisodes.isEmpty {
                    let rawExceeds = detectExceedanceEpisodes(samples: samples, limit: limit, now: now)
                    if let firstRaw = rawExceeds.first,
                       let phEval = evaluatePHHourlyAverages(
                           samples: samples,
                           startedAt: firstRaw.startedAt,
                           endedAt: firstRaw.endedAt,
                           isRecovered: firstRaw.recoveredAt != nil,
                           violatedUpper: firstRaw.violatedUpper,
                           limit: limit,
                           now: now
                       ),
                       phEval.isCompliant == true {
                        let slot = minuteBucket(firstRaw.startedAt)
                        out.append(DataAnomalyRecord(
                            id: UUID().uuidString,
                            dedupKey: "exceed|\(plantID)|\(ptKey)|phok|\(slot)",
                            kind: .exceedance,
                            source: source,
                            status: .pending,
                            plantID: plantID,
                            plantName: plantName,
                            pointID: pointID,
                            pointName: pointName,
                            unitText: unitText,
                            startedAt: firstRaw.startedAt,
                            endedAt: firstRaw.endedAt,
                            recoveredAt: firstRaw.recoveredAt,
                            recoveredValue: firstRaw.recoveredValue.map { formatValue($0, unit: unitText) } ?? "",
                            peakNumeric: firstRaw.peakValue,
                            violatedUpper: firstRaw.violatedUpper,
                            hourlyAverage: phEval.worstAverage,
                            hourlyAverageCompliant: true,
                            hourlyAverageDetail: phEval.detailText,
                            detectedAt: now,
                            durationMinutes: firstRaw.durationMinutes,
                            sampleCount: firstRaw.sampleCount,
                            observedValue: (firstRaw.violatedUpper ? "峰值 " : "谷值 ") + formatValue(firstRaw.peakValue, unit: unitText),
                            thresholdText: limit.badgeText,
                            reason: "",
                            operatorName: operatorName
                        ))
                    }
                }
            } else {
                let exceeds = detectExceedanceEpisodes(samples: samples, limit: limit, now: now)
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

    struct PlantRankItem: Equatable, Identifiable {
        let plantID: String
        let plantName: String
        let sectorName: String
        let total: Int
        let exceedanceCount: Int
        let flatlineCount: Int
        let manualCount: Int
        let ongoingCount: Int
        let totalDurationMinutes: Int
        let topPointName: String
        let topPointCount: Int
        let shareRatio: Double

        var id: String { plantID.isEmpty ? plantName : plantID }
    }

    struct SectorRankItem: Equatable, Identifiable {
        let id: String
        let name: String
        let shortName: String
        let totalPlants: Int
        let affectedPlants: Int
        let totalReports: Int
        let exceedanceCount: Int
        let flatlineCount: Int
        let ongoingCount: Int
        let shareRatio: Double
        let avgPerPlant: Double
        let topPlantName: String
        let topPlantCount: Int
        let topPointName: String
    }

    struct MetricRankItem: Equatable, Identifiable {
        let name: String
        let total: Int
        let exceedanceCount: Int
        let flatlineCount: Int
        let shareRatio: Double

        var id: String { name }
    }

    struct ZeroAnomalyPlant: Equatable, Identifiable {
        let id: String
        let name: String
        let sectorShortName: String
    }

    struct RankingAnalytics: Equatable {
        let effectiveTotal: Int
        let previousPeriodTotal: Int?
        let exceedanceCount: Int
        let flatlineCount: Int
        let manualCount: Int
        let ongoingCount: Int
        let pendingCount: Int
        let confirmedCount: Int
        let phExemptCount: Int
        let totalPlantsInScope: Int
        let affectedPlantCount: Int
        let zeroAnomalyPlants: [ZeroAnomalyPlant]
        let sectorBreakdown: [SectorRankItem]
        let plantRanking: [PlantRankItem]
        let metricBreakdown: [MetricRankItem]
        let monthlyLeaders: [YearlyMonthItem]
    }

    struct YearlyMonthItem: Equatable, Identifiable {
        let month: Int
        let monthKey: String
        let total: Int
        let exceedanceCount: Int
        let flatlineCount: Int
        let topPlantID: String?
        let topPlantName: String?
        let topPlantCount: Int

        var id: String { monthKey }
    }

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
        let phExemptCount: Int
        let topPoints: [(name: String, count: Int)]
        let plantBreakdown: [(plantName: String, count: Int)]
        let plantRanking: [PlantRankItem]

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
                && lhs.phExemptCount == rhs.phExemptCount
                && lhs.plantRanking == rhs.plantRanking
        }
    }

    struct YearlySummary: Equatable {
        let year: Int
        let effectiveTotal: Int
        let ongoingCount: Int
        let flatlineCount: Int
        let exceedanceCount: Int
        let manualCount: Int
        let pendingCount: Int
        let confirmedCount: Int
        let falsePositiveCount: Int
        let phExemptCount: Int
        let topPoints: [(name: String, count: Int)]
        let plantRanking: [PlantRankItem]
        let monthlyItems: [YearlyMonthItem]

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.year == rhs.year
                && lhs.effectiveTotal == rhs.effectiveTotal
                && lhs.ongoingCount == rhs.ongoingCount
                && lhs.flatlineCount == rhs.flatlineCount
                && lhs.exceedanceCount == rhs.exceedanceCount
                && lhs.manualCount == rhs.manualCount
                && lhs.pendingCount == rhs.pendingCount
                && lhs.confirmedCount == rhs.confirmedCount
                && lhs.falsePositiveCount == rhs.falsePositiveCount
                && lhs.phExemptCount == rhs.phExemptCount
                && lhs.plantRanking == rhs.plantRanking
                && lhs.monthlyItems == rhs.monthlyItems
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
        var minValue: Double
        var maxValue: Double
        let firstSeenAt: Date
        var lastSeenAt: Date
        var sampleCount: Int
    }

    @Published private(set) var records: [DataAnomalyRecord] = [] {
        didSet { sameDayCountCache = nil }
    }
    private var sameDayCountCache: [String: Int]? = nil
    private(set) var lastAutoPurgedShortFlatlineCount: Int = 0
    @Published var config: DataAnomalyConfig {
        didSet {
            if config != oldValue {
                persistConfig()
                if !suppressConfigPersist && config.flatlineHours > oldValue.flatlineHours {
                    lastAutoPurgedShortFlatlineCount = purgeFlatlineShorterThan(hours: config.flatlineHours, plantIDs: nil)
                } else {
                    lastAutoPurgedShortFlatlineCount = 0
                }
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
    /// 当前登录账号可见的厂区范围（生产单例初始化为空集拒绝全部访问，直至账号会话绑定；单元测试隔离实例默认为 nil）
    @Published private(set) var authorizedPlantIDs: Set<String>? = nil
    /// 当前登录账号是否具备多厂区领导查看权限
    @Published private(set) var isMultiPlantLeader: Bool = false
    /// 当前绑定的账号隔离命名空间（`server|userid`），空字符串表示未登录或单元测试 legacy 单文件模式
    @Published private(set) var activeAccountKey: String = ""
    /// 用户点过「知道了」的未恢复报警记录 ID（仅静音首页横幅、弹窗与灵动岛，不删除异常报告记录；随账号独立持久化）
    @Published private(set) var acknowledgedAlarmIDs: Set<String> = []
    private var pendingAcknowledgeAllOngoingAfterLoad = false

    let scanState = DataAnomalyScanState()
    let alertChannel = DataAnomalyAlertChannel()

    var isScanning: Bool { scanState.isScanning }
    var scanProgressText: String { scanState.scanProgressText }
    var scanProgressFraction: Double { scanState.scanProgressFraction }
    var lastScanAt: Date? { scanState.lastScanAt }
    var latestAlertEvent: AlertEvent? { alertChannel.latestAlertEvent }

    private struct DeletedRecordTombstone: Codable, Equatable, Sendable {
        let dedupKey: String
        let plantID: String
        let pointID: String?
        let pointKey: String
        let kind: DataAnomalyRecord.Kind
        let startedAt: Date
        let endedAt: Date
        let monthKey: String
    }

    /// 算法版本号：同值/超标判定规则升级时递增，自动令历史已扫月份缓存失效以便按新算法重新扫描
    private static let detectorAlgorithmVersion = 2

    private let rootDirectory: URL
    private let legacyRecordsFileURL: URL
    private let legacyConfigFileURL: URL
    private let isIsolatedTestInstance: Bool
    private let limitStore: SCADALimitStore
    private var deletedTombstones: [DeletedRecordTombstone] = []
    /// 已完整扫描过的历史过去月份缓存（`plantID|yyyy-MM -> scanSignature`），随账号独立隔离并随配置/警戒线/算法自动失效
    private var completedPastMonthSignatures: [String: String] = [:]

    private var activeTombstonesFileURL: URL {
        let dir = activeAccountKey.isEmpty
            ? rootDirectory
            : Self.accountDirectoryURL(root: rootDirectory, accountKey: activeAccountKey)
        return dir.appendingPathComponent("deleted_tombstones_v1.json")
    }

    private var activeScannedMonthsFileURL: URL {
        let dir = activeAccountKey.isEmpty
            ? rootDirectory
            : Self.accountDirectoryURL(root: rootDirectory, accountKey: activeAccountKey)
        return dir.appendingPathComponent("scanned_months_v2.json")
    }

    private var activeAcknowledgedAlarmsFileURL: URL {
        let dir = activeAccountKey.isEmpty
            ? rootDirectory
            : Self.accountDirectoryURL(root: rootDirectory, accountKey: activeAccountKey)
        return dir.appendingPathComponent("acknowledged_alarms_v1.json")
    }

    private func reloadAccountSidecarCaches() {
        let tDecoder = JSONDecoder()
        tDecoder.dateDecodingStrategy = .iso8601
        if let tData = try? Data(contentsOf: activeTombstonesFileURL),
           let decodedT = try? tDecoder.decode([DeletedRecordTombstone].self, from: tData) {
            deletedTombstones = decodedT
        } else {
            deletedTombstones = []
        }
        if let mData = try? Data(contentsOf: activeScannedMonthsFileURL),
           let decodedM = try? JSONDecoder().decode([String: String].self, from: mData) {
            completedPastMonthSignatures = decodedM
        } else {
            completedPastMonthSignatures = [:]
        }
        if let aData = try? Data(contentsOf: activeAcknowledgedAlarmsFileURL),
           let decodedA = try? JSONDecoder().decode([String].self, from: aData) {
            acknowledgedAlarmIDs = Set(decodedA)
        } else {
            acknowledgedAlarmIDs = []
        }
    }

    private func scanSignature(forPlantID plantID: String) -> String {
        let flowCap = config.effectiveOutflowFlowUpperLimit(forPlantID: plantID).map { String(format: "%.4f", $0) } ?? "nil"
        let limitSig = limitStore.currentNamespaceEntries
            .map { e in
                let lo = e.range.lower.map { String(format: "%.4f", $0) } ?? ""
                let hi = e.range.upper.map { String(format: "%.4f", $0) } ?? ""
                return "\(e.key)=\(lo):\(hi)"
            }
            .joined(separator: ",")
        return "v\(Self.detectorAlgorithmVersion)|fh\(config.flatlineHours)|io\(config.inflowOutflowOnly ? 1 : 0)|zf\(config.ignoreZeroFlowFlatline ? 1 : 0)|fc\(flowCap)|\(limitSig)"
    }
    private let ioQueue = DispatchQueue(label: "com.patrol.checkin.dataAnomalyArchive", qos: .utility)
    private var isRecordsLoaded = false
    private var pendingPlantLoads = 0
    private var loadedFromLegacyConfigInSession = false
    private var sessionEpoch: UInt64 = 0
    private var loadedPlantIDsInSession: Set<String> = []
    private var activePlantFileNamesOnDisk: Set<String> = []
    private var suppressConfigPersist = false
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

    nonisolated static func sha256Prefix(_ raw: String, length: Int = 24) -> String {
        let digest = SHA256.hash(data: Data(raw.utf8))
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(length))
    }

    nonisolated static func accountDirectoryURL(root: URL, accountKey: String) -> URL {
        root.appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent(sha256Prefix(accountKey, length: 24), isDirectory: true)
    }

    nonisolated static func plantFileName(for plantID: String) -> String {
        "\(sha256Prefix(plantID, length: 24)).json"
    }

    /// 返回该测点按规则被排除的原因（返回 nil 表示允许建档）
    nonisolated static func exclusionReason(
        kind: DataAnomalyRecord.Kind,
        source: DataAnomalyRecord.Source,
        pointName: String,
        unitText: String,
        inflowOutflowOnly: Bool = true,
        hasCustomLimit: Bool = false
    ) -> String? {
        if source == .serverAlarm { return "平台普通内部报警不计入超标/同值档案" }
        let lower = pointName.lowercased()
        if source != .manual {
            if DataAnomalyDetector.isCumulativeFlowName(pointName) {
                return "累计/累积流量表不参与超标统计（仅监测瞬时流量）"
            }
            if DataAnomalyDetector.isFlowPoint(pointName) && DataAnomalyDetector.isCumulativeVolumeUnit(unitText) {
                return "累计水量（\(unitText)）不参与超标统计（仅监测瞬时流量）"
            }
            if kind == .exceedance && DataAnomalyDetector.isCumulativeVolumeUnit(unitText) {
                return "累计体积读数（\(unitText)）不参与超标统计"
            }
            if kind == .flatline && SCADALimitPresets.isPHName(pointName) {
                return "出水 pH 按规则不统计数据同值"
            }
            if !lower.contains("mlss")
                && (pointName.contains("悬浮物") || SCADALimitPresets.containsASCIIWord("ss", in: lower)) {
                return "悬浮物 (SS) 已按规则排除统计"
            }
            if kind == .exceedance && DataAnomalyDetector.isInflowPoint(pointName) {
                return "进水测点不判超标，仅统计进水 COD 与氨氮同值"
            }
            if DataAnomalyDetector.isInflowPoint(pointName)
                && !DataAnomalyDetector.isInflowOutflowMonitoredPoint(pointName, unitText: unitText) {
                return "进水仅统计进水 COD 与进水氨氮，不包含进水 pH/流量/总磷/总氮"
            }
        }
        if (source == .autoScan || source == .passiveLive)
            && inflowOutflowOnly
            && !hasCustomLimit
            && !DataAnomalyDetector.isInflowOutflowMonitoredPoint(pointName, unitText: unitText) {
            return "当前已开启「仅检测进出水核心测点」"
        }
        return nil
    }

    nonisolated private static func isValidStoredRecord(
        _ rec: DataAnomalyRecord,
        inflowOutflowOnly: Bool,
        hasCustomLimit: Bool = false,
        minFlatlineMinutes: Int? = nil
    ) -> Bool {
        guard exclusionReason(
            kind: rec.kind,
            source: rec.source,
            pointName: rec.pointName,
            unitText: rec.unitText,
            inflowOutflowOnly: inflowOutflowOnly,
            hasCustomLimit: hasCustomLimit
        ) == nil else {
            return false
        }
        // 严格执行「连续同值时长」门槛：低于设定小时数（默认 6 小时 = 360 分钟）的非手工同值记录一律不保留、不记录
        if let minMin = minFlatlineMinutes,
           minMin > 0,
           rec.kind == .flatline,
           rec.source != .manual,
           rec.effectiveFlatlineMinutes < minMin {
            return false
        }
        // 自动清理旧版被实时监测跨数月误盖戳膨胀的异常记录（如 4月11日被盖戳成 12月16日 恢复、长达数千小时且仅寥寥几个采样点）
        if (rec.source == .autoScan || rec.source == .curveImport),
           rec.recoveredAt != nil,
           rec.effectiveFlatlineMinutes > max(72 * 60, (rec.sampleCount + 2) * 300) {
            return false
        }
        // 出水 pH 仅当自然小时均值 < 6 或 > 9（hourlyAverageCompliant == false）时才记录异常，
        // 同时自动清除旧版误把 0 / 10.84 写成「恢复读数」、极性互相矛盾（如峰值 >9 却标均值 <6）或 0 分钟自恢复的坏记录
        if rec.kind == .exceedance,
           rec.source != .manual,
           SCADALimitPresets.isPHName(rec.pointName) {
            if rec.hourlyAverageCompliant != false {
                return false
            }
            if !rec.recoveredValue.isEmpty,
               let recNum = SCADALimitStore.parseNumericValue(rec.recoveredValue),
               recNum.isFinite,
               (recNum < 6.0 || recNum > 9.0) {
                return false
            }
            if let avg = rec.hourlyAverage, avg.isFinite {
                if (rec.violatedUpper && avg < 6.0) || (!rec.violatedUpper && avg > 9.0) {
                    return false
                }
            }
            if let recAt = rec.recoveredAt, recAt <= rec.startedAt, rec.durationMinutes == 0 {
                return false
            }
        }
        return true
    }

    func isRecordAccepted(_ rec: DataAnomalyRecord) -> Bool {
        if let allowed = authorizedPlantIDs {
            let pid = rec.plantID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pid.isEmpty, allowed.contains(pid) else { return false }
        }
        let hasCustom = limitStore.limit(forPointID: rec.pointID, name: rec.pointName) != nil
        let minFlatlineMin = max(1, config.flatlineHours) * 60
        return Self.isValidStoredRecord(
            rec,
            inflowOutflowOnly: config.inflowOutflowOnly,
            hasCustomLimit: hasCustom,
            minFlatlineMinutes: minFlatlineMin
        )
    }

    private func customLimitMatcherSnapshot() -> @Sendable (DataAnomalyRecord) -> Bool {
        let entries = limitStore.currentNamespaceEntries
        let pointIDs = Set(entries.compactMap(\.pointID).filter { !$0.isEmpty })
        let normNames = Set(entries.map { DataAnomalyDetector.normalizedPointName($0.displayName) }.filter { !$0.isEmpty })
        return { rec in
            if !rec.pointID.isEmpty, pointIDs.contains(rec.pointID) {
                return true
            }
            let norm = DataAnomalyDetector.normalizedPointName(rec.pointName)
            if !norm.isEmpty && normNames.contains(norm) {
                return true
            }
            return false
        }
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
        self.rootDirectory = dir
        self.legacyRecordsFileURL = dir.appendingPathComponent("records_v1.json")
        self.legacyConfigFileURL = dir.appendingPathComponent("config_v1.json")
        self.isIsolatedTestInstance = loadSync

        if loadSync {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let cfgData = try? Data(contentsOf: legacyConfigFileURL),
               let decodedCfg = try? decoder.decode(DataAnomalyConfig.self, from: cfgData) {
                self.lastAutoScanByPlant = decodedCfg.lastAutoScanByPlant
                var cleanCfg = decodedCfg
                cleanCfg.lastAutoScanByPlant = [:]
                self.config = cleanCfg
                self.scanState.lastScanAt = decodedCfg.lastAutoScanByPlant.values.max()
            } else {
                self.config = DataAnomalyConfig()
            }
            let initOnlyInOut = self.config.inflowOutflowOnly
            let initMinFlatlineMin = max(1, self.config.flatlineHours) * 60
            let hasCustomLimitSnapshot = self.customLimitMatcherSnapshot()
            if let data = try? Data(contentsOf: legacyRecordsFileURL),
               let decoded = try? decoder.decode([DataAnomalyRecord].self, from: data) {
                // 自动清除旧版抓取的「平台报警」、低于当前同值时长门槛的短同值、小时均值正常的 pH 波动及误判的进水/累计流量记录
                let cleaned = decoded.filter {
                    Self.isValidStoredRecord(
                        $0,
                        inflowOutflowOnly: initOnlyInOut,
                        hasCustomLimit: hasCustomLimitSnapshot($0),
                        minFlatlineMinutes: initMinFlatlineMin
                    )
                }
                self.records = cleaned.sorted { $0.startedAt > $1.startedAt }
                self.isRecordsLoaded = true
                if cleaned.count != decoded.count {
                    self.persistRecords()
                }
            } else {
                self.records = []
                self.isRecordsLoaded = true
            }
            self.reloadAccountSidecarCaches()
        } else {
            // 生产环境严格按「账号 + 厂区」分目录、分文件独立隔离：未绑定账号会话前内存保持空集，绝不读取任何其他账号或厂区的历史档案
            self.config = DataAnomalyConfig()
            self.authorizedPlantIDs = []
            self.records = []
            self.isRecordsLoaded = false
        }
    }

    func lastAutoScanDate(for plantID: String) -> Date? {
        guard !plantID.isEmpty else { return nil }
        return lastAutoScanByPlant[plantID]
    }

    /// 绑定当前登录账号的独立档案空间与授权厂区集合：
    /// - 每个账号拥有独立目录 `accounts/<hash(server|userid)>/` 与独立配置；
    /// - 每个厂区单独保存于 `plants/<hash(plantID)>.json`，普通厂区账号仅加载本厂文件，绝不可见他厂档案；
    /// - 高权限领导账号自动加载所辖全部厂区文件，可汇总查看全部厂区或按单厂筛选。
    func bindAccountSession(
        server: String,
        userID: String,
        authorizedPlantIDs plantIDs: Set<String>,
        isMultiPlantLeader: Bool,
        loadSynchronously: Bool = false
    ) {
        let uid = userID.trimmingCharacters(in: .whitespacesAndNewlines)
        let srv = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedPlants = Set(plantIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        guard !uid.isEmpty, !cleanedPlants.isEmpty else { return }
        let nextAccountKey = "\(srv)|\(uid)"

        if activeAccountKey != nextAccountKey {
            if !activeAccountKey.isEmpty && hasDeferredPersist {
                persistRecords()
            }
            cancelScan()
            scheduledAutoScanTask?.cancel()
            scheduledAutoScanTask = nil
            scheduledAutoScanPlantID = nil
            liveFlatlineAnchors.removeAll()
            alertedRecordIDs.removeAll()
            acknowledgedAlarmIDs = []
            pendingAcknowledgeAllOngoingAfterLoad = false
            alertChannel.latestAlertEvent = nil
            lastAutoScanByPlant.removeAll()
            deletedTombstones.removeAll()
            completedPastMonthSignatures.removeAll()
            scanState.lastScanAt = nil

            sessionEpoch &+= 1
            let epoch = sessionEpoch
            activeAccountKey = nextAccountKey
            authorizedPlantIDs = cleanedPlants
            self.isMultiPlantLeader = isMultiPlantLeader
            records = []
            loadedPlantIDsInSession = []
            activePlantFileNamesOnDisk = []
            pendingPlantLoads = 0
            loadedFromLegacyConfigInSession = false
            isRecordsLoaded = false
            hasDeferredPersist = false

            // 读取当前账号独立配置（首次升级时仅从旧配置继承通用规则及属于本账号权限内的流量上限，绝不串入他厂配置）
            let acctDir = Self.accountDirectoryURL(root: rootDirectory, accountKey: nextAccountKey)
            let acctConfigURL = acctDir.appendingPathComponent("config_v1.json")
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let loadedCfg: DataAnomalyConfig
            let loadedScans: [String: Date]
            var needsPersistMigratedConfig = false
            if let data = try? Data(contentsOf: acctConfigURL),
               let decoded = try? decoder.decode(DataAnomalyConfig.self, from: data) {
                // 保留完整厂区扫描时间戳，避免登录初期 orgUnits 未到达前裁掉领导名下其余厂区的扫描记录
                loadedScans = decoded.lastAutoScanByPlant
                var clean = decoded
                clean.lastAutoScanByPlant = [:]
                loadedCfg = clean
                if !String(decoding: data, as: UTF8.self).contains("\"configVersion\"") {
                    needsPersistMigratedConfig = true
                }
            } else if let legacyData = try? Data(contentsOf: legacyConfigFileURL),
                      let decoded = try? decoder.decode(DataAnomalyConfig.self, from: legacyData) {
                loadedFromLegacyConfigInSession = true
                loadedScans = decoded.lastAutoScanByPlant.filter { cleanedPlants.contains($0.key) }
                var clean = decoded
                clean.lastAutoScanByPlant = [:]
                clean.outflowFlowUpperLimitByPlant = decoded.outflowFlowUpperLimitByPlant.filter { cleanedPlants.contains($0.key) }
                if !isMultiPlantLeader {
                    clean.outflowFlowUpperLimit = nil
                }
                loadedCfg = clean
            } else {
                loadedScans = [:]
                loadedCfg = DataAnomalyConfig()
            }
            suppressConfigPersist = true
            self.config = loadedCfg
            suppressConfigPersist = false
            self.lastAutoScanByPlant = loadedScans
            self.scanState.lastScanAt = loadedScans.filter { cleanedPlants.contains($0.key) }.values.max()
            if needsPersistMigratedConfig {
                self.persistConfig()
            }
            reloadAccountSidecarCaches()

            loadAccountPlantFiles(
                accountKey: nextAccountKey,
                plantIDsToLoad: cleanedPlants,
                epoch: epoch,
                synchronous: loadSynchronously || isIsolatedTestInstance
            )
            return
        }

        // 同一账号权限树更新（例如登录后 200ms 组织树到达，补全领导下辖全部厂区）
        let prevAllowed = authorizedPlantIDs ?? []
        let prevLeader = self.isMultiPlantLeader
        self.isMultiPlantLeader = isMultiPlantLeader
        if prevAllowed != cleanedPlants || prevLeader != isMultiPlantLeader {
            let expandedPlants = cleanedPlants.subtracting(prevAllowed)
            if loadedFromLegacyConfigInSession && (!expandedPlants.isEmpty || (!prevLeader && isMultiPlantLeader)) {
                let acctConfigURL = Self.accountDirectoryURL(root: rootDirectory, accountKey: nextAccountKey)
                    .appendingPathComponent("config_v1.json")
                if !FileManager.default.fileExists(atPath: acctConfigURL.path),
                   let legacyData = try? Data(contentsOf: legacyConfigFileURL) {
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .iso8601
                    if let decoded = try? decoder.decode(DataAnomalyConfig.self, from: legacyData) {
                        var mergedCfg = self.config
                        var cfgChanged = false
                        for pid in expandedPlants {
                            if mergedCfg.outflowFlowUpperLimitByPlant[pid] == nil,
                               let legacyLimit = decoded.outflowFlowUpperLimitByPlant[pid] {
                                mergedCfg.outflowFlowUpperLimitByPlant[pid] = legacyLimit
                                cfgChanged = true
                            }
                            if self.lastAutoScanByPlant[pid] == nil,
                               let legacyScan = decoded.lastAutoScanByPlant[pid] {
                                self.lastAutoScanByPlant[pid] = legacyScan
                            }
                        }
                        if isMultiPlantLeader && mergedCfg.outflowFlowUpperLimit == nil,
                           let legacyGlobal = decoded.outflowFlowUpperLimit {
                            mergedCfg.outflowFlowUpperLimit = legacyGlobal
                            cfgChanged = true
                        }
                        if cfgChanged {
                            suppressConfigPersist = true
                            self.config = mergedCfg
                            suppressConfigPersist = false
                        }
                    }
                }
            }
            self.scanState.lastScanAt = self.lastAutoScanByPlant.filter { cleanedPlants.contains($0.key) }.values.max()
        }
        if prevAllowed != cleanedPlants {
            authorizedPlantIDs = cleanedPlants
            let removed = prevAllowed.subtracting(cleanedPlants)
            if !removed.isEmpty {
                loadedPlantIDsInSession.subtract(removed)
                activePlantFileNamesOnDisk.subtract(removed.map(Self.plantFileName(for:)))
            }
            let filtered = records.filter { cleanedPlants.contains($0.plantID) }
            if filtered.count != records.count {
                records = filtered
            }
            let newlyAdded = cleanedPlants.subtracting(loadedPlantIDsInSession)
            if !newlyAdded.isEmpty {
                loadAccountPlantFiles(
                    accountKey: nextAccountKey,
                    plantIDsToLoad: newlyAdded,
                    epoch: sessionEpoch,
                    synchronous: loadSynchronously || isIsolatedTestInstance
                )
            } else {
                syncLiveActivity()
            }
        } else if prevLeader != isMultiPlantLeader {
            syncLiveActivity()
        }
    }

    private struct PlantFileLoadResult: Sendable {
        let records: [DataAnomalyRecord]
        let existingFiles: Set<String>
        let cleanedAny: Bool
    }

    private func applyLoadedPlantFiles(
        _ result: PlantFileLoadResult,
        accountKey: String,
        plantIDsLoaded: Set<String>,
        epoch: UInt64
    ) {
        guard self.sessionEpoch == epoch, self.activeAccountKey == accountKey else { return }
        self.pendingPlantLoads = max(0, self.pendingPlantLoads - 1)
        let allowed = self.authorizedPlantIDs ?? []
        let validLoadedPlants = plantIDsLoaded.intersection(allowed)
        self.loadedPlantIDsInSession.formUnion(validLoadedPlants)
        let allowedFileNames = Set(allowed.map(Self.plantFileName(for:)))
        self.activePlantFileNamesOnDisk.formUnion(result.existingFiles.intersection(allowedFileNames))

        // 保留其他已加载厂区记录 + 合并当前批次磁盘历史与读盘前到达的实时记录（走 upsert 模糊去重避免同一事件重复）
        let otherPlantRecords = self.records.filter { allowed.contains($0.plantID) && !validLoadedPlants.contains($0.plantID) }
        let earlyForLoaded = self.records.filter { validLoadedPlants.contains($0.plantID) && self.isRecordAccepted($0) }
        var base = otherPlantRecords + result.records.filter { validLoadedPlants.contains($0.plantID) }
        base.sort { $0.startedAt > $1.startedAt }
        self.records = base

        var mergedEarly = false
        for rec in earlyForLoaded.sorted(by: { $0.startedAt < $1.startedAt }) {
            let outcome = self.upsertReturningRecord(rec, persistImmediately: false).outcome
            if outcome != .unchanged {
                mergedEarly = true
            }
        }
        if result.cleanedAny || mergedEarly {
            self.hasDeferredPersist = true
        }
        self.isRecordsLoaded = (self.pendingPlantLoads == 0)
        if self.isRecordsLoaded && self.hasDeferredPersist {
            self.persistRecords()
        }
        if self.isRecordsLoaded && self.pendingAcknowledgeAllOngoingAfterLoad {
            self.pendingAcknowledgeAllOngoingAfterLoad = false
            self.acknowledgeAllOngoingAlarms()
        } else {
            self.syncLiveActivity()
        }
    }

    private func loadAccountPlantFiles(
        accountKey: String,
        plantIDsToLoad: Set<String>,
        epoch: UInt64,
        synchronous: Bool
    ) {
        pendingPlantLoads += 1
        isRecordsLoaded = false
        let root = rootDirectory
        let legacyURL = legacyRecordsFileURL
        let onlyInOut = config.inflowOutflowOnly
        let minFlatlineMin = max(1, config.flatlineHours) * 60
        let hasCustomLimitSnapshot = customLimitMatcherSnapshot()

        let readWork: @Sendable () -> PlantFileLoadResult = {
            let fm = FileManager.default
            let acctDir = Self.accountDirectoryURL(root: root, accountKey: accountKey)
            let plantsDir = acctDir.appendingPathComponent("plants", isDirectory: true)
            let migratedURL = acctDir.appendingPathComponent("migrated_plants_v2.json")
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601

            var migratedPlants: Set<String> = {
                guard let data = try? Data(contentsOf: migratedURL),
                      let set = try? JSONDecoder().decode(Set<String>.self, from: data) else {
                    return []
                }
                return set
            }()

            var perPlant: [String: [DataAnomalyRecord]] = [:]
            var existingFiles = Set<String>()
            var cleanedAny = false

            for pid in plantIDsToLoad {
                let fileName = Self.plantFileName(for: pid)
                let fileURL = plantsDir.appendingPathComponent(fileName)
                guard let data = try? Data(contentsOf: fileURL),
                      let decoded = try? decoder.decode([DataAnomalyRecord].self, from: data) else {
                    continue
                }
                existingFiles.insert(fileName)
                let cleaned = decoded.filter {
                    $0.plantID == pid
                        && Self.isValidStoredRecord(
                            $0,
                            inflowOutflowOnly: onlyInOut,
                            hasCustomLimit: hasCustomLimitSnapshot($0),
                            minFlatlineMinutes: minFlatlineMin
                        )
                }
                if cleaned.count != decoded.count {
                    cleanedAny = true
                }
                perPlant[pid] = cleaned
            }

            // 一次性安全迁移旧版单文件 records_v1.json：严格仅提取属于当前授权厂区的记录写入各自独立厂区文件，绝不串厂
            let unmigrated = plantIDsToLoad.subtracting(migratedPlants)
            if !unmigrated.isEmpty {
                if let legacyData = try? Data(contentsOf: legacyURL),
                   let legacyDecoded = try? decoder.decode([DataAnomalyRecord].self, from: legacyData) {
                    var migratedChanged = false
                    for pid in unmigrated {
                        let matching = legacyDecoded.filter {
                            $0.plantID == pid
                                && Self.isValidStoredRecord(
                                    $0,
                                    inflowOutflowOnly: onlyInOut,
                                    hasCustomLimit: hasCustomLimitSnapshot($0),
                                    minFlatlineMinutes: minFlatlineMin
                                )
                        }
                        guard !matching.isEmpty else { continue }
                        var merged = perPlant[pid] ?? []
                        var seenIDs = Set(merged.map(\.id))
                        var seenDedup = Set(merged.map(\.dedupKey))
                        for rec in matching {
                            if seenIDs.insert(rec.id).inserted && seenDedup.insert(rec.dedupKey).inserted {
                                merged.append(rec)
                            }
                        }
                        merged.sort { $0.startedAt > $1.startedAt }
                        perPlant[pid] = Array(merged.prefix(2000))
                        let fileName = Self.plantFileName(for: pid)
                        let fileURL = plantsDir.appendingPathComponent(fileName)
                        if let encoded = try? encoder.encode(perPlant[pid]) {
                            try? fm.createDirectory(at: plantsDir, withIntermediateDirectories: true)
                            try? encoded.write(to: fileURL, options: .atomic)
                            existingFiles.insert(fileName)
                            migratedChanged = true
                        }
                    }
                    if migratedChanged { cleanedAny = true }
                }
                migratedPlants.formUnion(unmigrated)
                if let mData = try? JSONEncoder().encode(migratedPlants) {
                    try? fm.createDirectory(at: acctDir, withIntermediateDirectories: true)
                    try? mData.write(to: migratedURL, options: .atomic)
                }
            }

            var allLoaded: [DataAnomalyRecord] = []
            for list in perPlant.values {
                allLoaded.append(contentsOf: list)
            }
            allLoaded.sort { $0.startedAt > $1.startedAt }
            return PlantFileLoadResult(records: allLoaded, existingFiles: existingFiles, cleanedAny: cleanedAny)
        }

        if synchronous {
            let result = readWork()
            applyLoadedPlantFiles(result, accountKey: accountKey, plantIDsLoaded: plantIDsToLoad, epoch: epoch)
        } else {
            ioQueue.async { [weak self] in
                let result = readWork()
                Task { @MainActor [weak self] in
                    self?.applyLoadedPlantFiles(result, accountKey: accountKey, plantIDsLoaded: plantIDsToLoad, epoch: epoch)
                }
            }
        }
    }

    /// 绑定当前登录账号授权可见厂区集合（兼容单元测试直接调用；生产代码优先使用 `bindAccountSession`）
    func updateAuthorizedPlants(_ plantIDs: Set<String>) {
        let cleaned = Set(plantIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        guard !cleaned.isEmpty else { return }
        if authorizedPlantIDs != cleaned {
            authorizedPlantIDs = cleaned
            isMultiPlantLeader = cleaned.count > 1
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

    private func matchesPlantScope(_ r: DataAnomalyRecord, plantIDs: Set<String>?) -> Bool {
        if let allowed = authorizedPlantIDs, !allowed.contains(r.plantID) {
            return false
        }
        if let plantIDs {
            return plantIDs.contains(r.plantID)
        }
        return true
    }

    private static func isStaleHistoricalCurveImport(_ r: DataAnomalyRecord) -> Bool {
        r.source == .curveImport && r.detectedAt.timeIntervalSince(r.effectiveEndDate) > 2 * 3600
    }

    var currentMonthKey: String {
        DataAnomalyRecord.monthKey(for: Date())
    }

    var currentYear: Int {
        Int(currentMonthKey.prefix(4)) ?? DataAnomalyRecord.shanghaiCalendar.component(.year, from: Date())
    }

    var availableYears: [Int] {
        var set = Set<Int>()
        for r in records where matchesPlantScope(r, plantID: nil) {
            if let y = Int(r.monthKey.prefix(4)), y >= 2020 {
                set.insert(y)
            }
        }
        set.insert(currentYear)
        return set.sorted(by: >)
    }

    func effectiveCount(forMonth monthKey: String, plantID: String? = nil) -> Int {
        effectiveCount(forMonth: monthKey, plantIDs: plantID.map { [$0] })
    }

    func effectiveCount(forMonth monthKey: String, plantIDs: Set<String>?) -> Int {
        records.reduce(into: 0) { acc, r in
            guard r.monthKey == monthKey, r.isEffectiveReport, matchesPlantScope(r, plantIDs: plantIDs) else { return }
            acc += 1
        }
    }

    func records(forYear year: Int, plantID: String? = nil) -> [DataAnomalyRecord] {
        records(forYear: year, plantIDs: plantID.map { [$0] })
    }

    func records(forYear year: Int, plantIDs: Set<String>?) -> [DataAnomalyRecord] {
        let prefix = "\(year)-"
        return records.filter { r in
            r.monthKey.hasPrefix(prefix) && matchesPlantScope(r, plantIDs: plantIDs)
        }
    }

    func effectiveCount(forYear year: Int, plantID: String? = nil) -> Int {
        effectiveCount(forYear: year, plantIDs: plantID.map { [$0] })
    }

    func effectiveCount(forYear year: Int, plantIDs: Set<String>?) -> Int {
        let prefix = "\(year)-"
        return records.reduce(into: 0) { acc, r in
            guard r.monthKey.hasPrefix(prefix), r.isEffectiveReport, matchesPlantScope(r, plantIDs: plantIDs) else { return }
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
        allOngoingRecords(plantIDs: plantID.map { [$0] })
    }

    func allOngoingRecords(plantIDs: Set<String>?) -> [DataAnomalyRecord] {
        records.filter { r in
            r.isEffectiveReport
                && !r.isRecovered
                && r.kind != .manual
                && matchesPlantScope(r, plantIDs: plantIDs)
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
        records(forMonth: monthKey, plantIDs: plantID.map { [$0] })
    }

    func records(forMonth monthKey: String, plantIDs: Set<String>?) -> [DataAnomalyRecord] {
        records.filter { r in
            r.monthKey == monthKey && matchesPlantScope(r, plantIDs: plantIDs)
        }
    }

    private static func buildPlantRanking(
        from effectiveRecords: [DataAnomalyRecord],
        sectorByPlantID: [String: String] = [:]
    ) -> [PlantRankItem] {
        struct Acc {
            var plantID: String
            var plantName: String
            var total: Int = 0
            var exceedance: Int = 0
            var flatline: Int = 0
            var manual: Int = 0
            var ongoing: Int = 0
            var totalDurationMinutes: Int = 0
            var pointCounts: [String: Int] = [:]
        }
        var map: [String: Acc] = [:]
        let grandTotal = max(1, effectiveRecords.count)
        for r in effectiveRecords {
            let pid = r.plantID.trimmingCharacters(in: .whitespacesAndNewlines)
            let pName = (r.plantName.isEmpty || r.plantName == "正在加载…") ? (pid.isEmpty ? "当前厂区" : pid) : r.plantName
            let key = pid.isEmpty ? pName : pid
            var entry = map[key] ?? Acc(plantID: pid, plantName: pName)
            if (entry.plantName == entry.plantID || entry.plantName == "当前厂区") && pName != entry.plantID {
                entry.plantName = pName
            }
            entry.total += 1
            switch r.kind {
            case .exceedance: entry.exceedance += 1
            case .flatline: entry.flatline += 1
            case .manual: entry.manual += 1
            }
            if !r.isRecovered && r.kind != .manual && !Self.isStaleHistoricalCurveImport(r) {
                entry.ongoing += 1
            }
            let spanMin: Int = {
                if let recAt = r.recoveredAt {
                    return max(r.durationMinutes, DataAnomalyRecord.safeMinutes(from: r.startedAt, to: recAt))
                }
                return r.durationMinutes
            }()
            entry.totalDurationMinutes += max(0, spanMin)
            let ptLabel = r.pointName.isEmpty ? "未命名测点" : r.pointName
            entry.pointCounts[ptLabel, default: 0] += 1
            map[key] = entry
        }
        return map.values
            .sorted { a, b in
                if a.total != b.total { return a.total > b.total }
                if a.exceedance != b.exceedance { return a.exceedance > b.exceedance }
                if a.ongoing != b.ongoing { return a.ongoing > b.ongoing }
                return a.plantName < b.plantName
            }
            .map { acc in
                let topPt = acc.pointCounts.max { lhs, rhs in
                    lhs.value != rhs.value ? lhs.value < rhs.value : lhs.key > rhs.key
                }
                return PlantRankItem(
                    plantID: acc.plantID,
                    plantName: acc.plantName,
                    sectorName: sectorByPlantID[acc.plantID] ?? "",
                    total: acc.total,
                    exceedanceCount: acc.exceedance,
                    flatlineCount: acc.flatline,
                    manualCount: acc.manual,
                    ongoingCount: acc.ongoing,
                    totalDurationMinutes: acc.totalDurationMinutes,
                    topPointName: topPt?.key ?? "",
                    topPointCount: topPt?.value ?? 0,
                    shareRatio: Double(acc.total) / Double(grandTotal)
                )
            }
    }

    func monthlySummary(monthKey: String, plantID: String? = nil) -> MonthlySummary {
        monthlySummary(monthKey: monthKey, plantIDs: plantID.map { [$0] }, sectorByPlantID: [:])
    }

    func monthlySummary(
        monthKey: String,
        plantIDs: Set<String>?,
        sectorByPlantID: [String: String] = [:]
    ) -> MonthlySummary {
        let filtered = records(forMonth: monthKey, plantIDs: plantIDs)
        var effectiveTotal = 0
        var ongoingCount = 0
        var flatlineCount = 0
        var exceedanceCount = 0
        var manualCount = 0
        var pendingCount = 0
        var confirmedCount = 0
        var falsePositiveCount = 0
        var phExemptCount = 0
        var pointCounts: [String: Int] = [:]
        var effectiveRecords: [DataAnomalyRecord] = []

        for r in filtered {
            if r.isPHHourlyExempt {
                phExemptCount += 1
                continue
            }
            switch r.status {
            case .pending: pendingCount += 1
            case .confirmed: confirmedCount += 1
            case .falsePositive: falsePositiveCount += 1
            }
            guard r.isEffectiveReport else { continue }
            effectiveRecords.append(r)
            effectiveTotal += 1
            if !r.isRecovered && r.kind != .manual && !Self.isStaleHistoricalCurveImport(r) { ongoingCount += 1 }
            switch r.kind {
            case .flatline: flatlineCount += 1
            case .exceedance: exceedanceCount += 1
            case .manual: manualCount += 1
            }
            let pLabel = r.pointName.isEmpty ? "未命名测点" : r.pointName
            pointCounts[pLabel, default: 0] += 1
        }

        let topPoints = pointCounts
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(8)
            .map { (name: $0.key, count: $0.value) }
        let plantRanking = Self.buildPlantRanking(from: effectiveRecords, sectorByPlantID: sectorByPlantID)
        let plantBreakdown = plantRanking.map { (plantName: $0.plantName, count: $0.total) }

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
            phExemptCount: phExemptCount,
            topPoints: topPoints,
            plantBreakdown: plantBreakdown,
            plantRanking: plantRanking
        )
    }

    func yearlySummary(year: Int, plantID: String? = nil) -> YearlySummary {
        yearlySummary(year: year, plantIDs: plantID.map { [$0] }, sectorByPlantID: [:])
    }

    func yearlySummary(
        year: Int,
        plantIDs: Set<String>?,
        sectorByPlantID: [String: String] = [:]
    ) -> YearlySummary {
        let filtered = records(forYear: year, plantIDs: plantIDs)
        var effectiveTotal = 0
        var ongoingCount = 0
        var flatlineCount = 0
        var exceedanceCount = 0
        var manualCount = 0
        var pendingCount = 0
        var confirmedCount = 0
        var falsePositiveCount = 0
        var phExemptCount = 0
        var pointCounts: [String: Int] = [:]
        var effectiveRecords: [DataAnomalyRecord] = []
        var effectiveByMonth: [Int: [DataAnomalyRecord]] = [:]

        for r in filtered {
            if r.isPHHourlyExempt {
                phExemptCount += 1
                continue
            }
            switch r.status {
            case .pending: pendingCount += 1
            case .confirmed: confirmedCount += 1
            case .falsePositive: falsePositiveCount += 1
            }
            guard r.isEffectiveReport else { continue }
            effectiveRecords.append(r)
            effectiveTotal += 1
            if !r.isRecovered && r.kind != .manual && !Self.isStaleHistoricalCurveImport(r) { ongoingCount += 1 }
            switch r.kind {
            case .flatline: flatlineCount += 1
            case .exceedance: exceedanceCount += 1
            case .manual: manualCount += 1
            }
            let pLabel = r.pointName.isEmpty ? "未命名测点" : r.pointName
            pointCounts[pLabel, default: 0] += 1
            let parts = r.monthKey.split(separator: "-")
            if parts.count == 2, let m = Int(parts[1]), (1...12).contains(m) {
                effectiveByMonth[m, default: []].append(r)
            }
        }

        let topPoints = pointCounts
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(8)
            .map { (name: $0.key, count: $0.value) }
        let plantRanking = Self.buildPlantRanking(from: effectiveRecords, sectorByPlantID: sectorByPlantID)

        let maxMonth: Int = {
            if year < currentYear { return 12 }
            let curMonth = DataAnomalyRecord.shanghaiCalendar.component(.month, from: Date())
            return max(curMonth, effectiveByMonth.keys.max() ?? curMonth)
        }()
        let monthlyItems: [YearlyMonthItem] = (1...max(1, min(12, maxMonth))).map { m in
            let mk = String(format: "%04d-%02d", year, m)
            let list = effectiveByMonth[m] ?? []
            let exc = list.reduce(0) { $0 + ($1.kind == .exceedance ? 1 : 0) }
            let flt = list.reduce(0) { $0 + ($1.kind == .flatline ? 1 : 0) }
            let topPlant = Self.buildPlantRanking(from: list, sectorByPlantID: sectorByPlantID).first
            return YearlyMonthItem(
                month: m,
                monthKey: mk,
                total: list.count,
                exceedanceCount: exc,
                flatlineCount: flt,
                topPlantID: topPlant?.plantID,
                topPlantName: topPlant?.plantName,
                topPlantCount: topPlant?.total ?? 0
            )
        }

        return YearlySummary(
            year: year,
            effectiveTotal: effectiveTotal,
            ongoingCount: ongoingCount,
            flatlineCount: flatlineCount,
            exceedanceCount: exceedanceCount,
            manualCount: manualCount,
            pendingCount: pendingCount,
            confirmedCount: confirmedCount,
            falsePositiveCount: falsePositiveCount,
            phExemptCount: phExemptCount,
            topPoints: topPoints,
            plantRanking: plantRanking,
            monthlyItems: monthlyItems
        )
    }

    /// 领导多厂/分板块深度排名统计分析（支持「全部厂区」及任意「板块」单月/全年对比、高频指标、厂均异常与零异常达标厂区）
    func rankingAnalytics(
        isYearly: Bool,
        monthKey: String,
        year: Int,
        scopePlantIDs: Set<String>?,
        allPlantsInScope: [(id: String, name: String)],
        sectors: [OrgUnit.SectorGroup]
    ) -> RankingAnalytics {
        var sectorShortByPlant: [String: String] = [:]
        for sec in sectors {
            for pid in sec.plantIDs {
                sectorShortByPlant[pid] = sec.shortName
            }
        }

        let periodRecs = isYearly
            ? records(forYear: year, plantIDs: scopePlantIDs)
            : records(forMonth: monthKey, plantIDs: scopePlantIDs)

        let prevTotal: Int? = {
            if isYearly {
                let prevYear = year - 1
                let count = effectiveCount(forYear: prevYear, plantIDs: scopePlantIDs)
                return count > 0 ? count : nil
            }
            let parts = monthKey.split(separator: "-")
            guard parts.count == 2, let y = Int(parts[0]), let m = Int(parts[1]) else { return nil }
            let prevY = m == 1 ? y - 1 : y
            let prevM = m == 1 ? 12 : m - 1
            let prevKey = String(format: "%04d-%02d", prevY, prevM)
            let count = effectiveCount(forMonth: prevKey, plantIDs: scopePlantIDs)
            return count > 0 ? count : nil
        }()

        var effectiveRecords: [DataAnomalyRecord] = []
        var exceedanceCount = 0
        var flatlineCount = 0
        var manualCount = 0
        var ongoingCount = 0
        var pendingCount = 0
        var confirmedCount = 0
        var phExemptCount = 0
        var metricMap: [String: (total: Int, exc: Int, flt: Int)] = [:]

        for r in periodRecs {
            if r.isPHHourlyExempt {
                phExemptCount += 1
                continue
            }
            if r.status == .pending { pendingCount += 1 }
            else if r.status == .confirmed { confirmedCount += 1 }
            guard r.isEffectiveReport else { continue }
            effectiveRecords.append(r)
            switch r.kind {
            case .exceedance: exceedanceCount += 1
            case .flatline: flatlineCount += 1
            case .manual: manualCount += 1
            }
            if !r.isRecovered && r.kind != .manual && !Self.isStaleHistoricalCurveImport(r) {
                ongoingCount += 1
            }
            let mName = r.pointName.isEmpty ? "未命名测点" : r.pointName
            var cur = metricMap[mName] ?? (0, 0, 0)
            cur.total += 1
            if r.kind == .exceedance { cur.exc += 1 }
            else if r.kind == .flatline { cur.flt += 1 }
            metricMap[mName] = cur
        }

        let effectiveTotal = effectiveRecords.count
        let plantRanking = Self.buildPlantRanking(from: effectiveRecords, sectorByPlantID: sectorShortByPlant)
        let affectedIDs = Set(plantRanking.map(\.plantID).filter { !$0.isEmpty })
        let affectedNames = Set(plantRanking.map(\.plantName))

        let scopedPlants: [(id: String, name: String)] = {
            if let scopePlantIDs {
                return allPlantsInScope.filter { scopePlantIDs.contains($0.id) }
            }
            return allPlantsInScope
        }()
        let totalPlantsInScope = max(scopedPlants.count, plantRanking.count)
        let zeroPlants: [ZeroAnomalyPlant] = scopedPlants
            .filter { !affectedIDs.contains($0.id) && !affectedNames.contains($0.name) }
            .sorted { $0.name < $1.name }
            .map { ZeroAnomalyPlant(id: $0.id, name: $0.name, sectorShortName: sectorShortByPlant[$0.id] ?? "") }

        let metricBreakdown: [MetricRankItem] = metricMap
            .sorted { $0.value.total != $1.value.total ? $0.value.total > $1.value.total : $0.key < $1.key }
            .prefix(6)
            .map { k, v in
                MetricRankItem(
                    name: k,
                    total: v.total,
                    exceedanceCount: v.exc,
                    flatlineCount: v.flt,
                    shareRatio: effectiveTotal > 0 ? Double(v.total) / Double(effectiveTotal) : 0
                )
            }

        // 各板块对比（仅查看全部厂区且存在 >=2 个板块时有意义）
        let sectorBreakdown: [SectorRankItem] = {
            guard scopePlantIDs == nil, sectors.count >= 2 else { return [] }
            let totalAll = max(1, effectiveTotal)
            return sectors.map { sec in
                let secRecs = effectiveRecords.filter { sec.plantIDs.contains($0.plantID) }
                let exc = secRecs.reduce(0) { $0 + ($1.kind == .exceedance ? 1 : 0) }
                let flt = secRecs.reduce(0) { $0 + ($1.kind == .flatline ? 1 : 0) }
                let ong = secRecs.reduce(0) { $0 + ((!$1.isRecovered && $1.kind != .manual && !Self.isStaleHistoricalCurveImport($1)) ? 1 : 0) }
                let secPlantRanks = Self.buildPlantRanking(from: secRecs, sectorByPlantID: sectorShortByPlant)
                let topPlant = secPlantRanks.first
                var ptCounts: [String: Int] = [:]
                for r in secRecs {
                    let pt = r.pointName.isEmpty ? "未命名测点" : r.pointName
                    ptCounts[pt, default: 0] += 1
                }
                let topPt = ptCounts.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key ?? ""
                let plantCount = max(1, sec.plantIDs.count)
                return SectorRankItem(
                    id: sec.id,
                    name: sec.name,
                    shortName: sec.shortName,
                    totalPlants: sec.plantIDs.count,
                    affectedPlants: secPlantRanks.count,
                    totalReports: secRecs.count,
                    exceedanceCount: exc,
                    flatlineCount: flt,
                    ongoingCount: ong,
                    shareRatio: effectiveTotal > 0 ? Double(secRecs.count) / Double(totalAll) : 0,
                    avgPerPlant: Double(secRecs.count) / Double(plantCount),
                    topPlantName: topPlant?.plantName ?? "",
                    topPlantCount: topPlant?.total ?? 0,
                    topPointName: topPt
                )
            }
            .sorted { a, b in
                if a.totalReports != b.totalReports { return a.totalReports > b.totalReports }
                return a.totalPlants > b.totalPlants
            }
        }()

        let monthlyLeaders: [YearlyMonthItem] = isYearly
            ? yearlySummary(year: year, plantIDs: scopePlantIDs, sectorByPlantID: sectorShortByPlant)
                .monthlyItems
                .filter { $0.total > 0 && ($0.topPlantName?.isEmpty == false) }
            : []

        return RankingAnalytics(
            effectiveTotal: effectiveTotal,
            previousPeriodTotal: prevTotal,
            exceedanceCount: exceedanceCount,
            flatlineCount: flatlineCount,
            manualCount: manualCount,
            ongoingCount: ongoingCount,
            pendingCount: pendingCount,
            confirmedCount: confirmedCount,
            phExemptCount: phExemptCount,
            totalPlantsInScope: totalPlantsInScope,
            affectedPlantCount: plantRanking.count,
            zeroAnomalyPlants: zeroPlants,
            sectorBreakdown: sectorBreakdown,
            plantRanking: plantRanking,
            metricBreakdown: metricBreakdown,
            monthlyLeaders: monthlyLeaders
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

            // 同值事件：不同恒定数值的两段卡死不得误合并（使用与检测器一致的对称 1.5x 工业同值容差）
            if incoming.kind == .flatline,
               let exVal = existing.peakNumeric, let inVal = incoming.peakNumeric {
                let matchTol = max(
                    DataAnomalyDetector.flatlineTolerance(for: exVal, pointName: existing.pointName),
                    DataAnomalyDetector.flatlineTolerance(for: inVal, pointName: incoming.pointName)
                ) * 1.5
                if abs(exVal - inVal) > matchTol {
                    return false
                }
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
    private func isSuppressedByDeletedTombstone(_ incoming: DataAnomalyRecord) -> Bool {
        guard incoming.source != .manual, !deletedTombstones.isEmpty else { return false }
        let inPtKey = DataAnomalyDetector.normalizedPointName(incoming.pointName)
        let margin: TimeInterval = 20 * 60
        let inStart = incoming.startedAt
        let inEnd = incoming.effectiveEndDate
        return deletedTombstones.contains { tomb in
            if !incoming.dedupKey.isEmpty && tomb.dedupKey == incoming.dedupKey {
                return true
            }
            guard tomb.kind == incoming.kind,
                  tomb.plantID == incoming.plantID else { return false }
            let samePt = (!incoming.pointID.isEmpty && tomb.pointID == incoming.pointID)
                || (!inPtKey.isEmpty && tomb.pointKey == inPtKey)
            guard samePt else { return false }
            let tStart = tomb.startedAt.addingTimeInterval(-margin)
            let tEnd = tomb.endedAt.addingTimeInterval(margin)
            return inStart <= tEnd && inEnd >= tStart
        }
    }

    private func persistTombstones() {
        let snapshot = deletedTombstones
        let url = activeTombstonesFileURL
        let dir = url.deletingLastPathComponent()
        Task.detached(priority: .utility) {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(snapshot)
                try data.write(to: url, options: .atomic)
            } catch {}
        }
    }

    private func persistScannedMonths() {
        let snapshot = completedPastMonthSignatures
        let url = activeScannedMonthsFileURL
        let dir = url.deletingLastPathComponent()
        Task.detached(priority: .utility) {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(snapshot)
                try data.write(to: url, options: .atomic)
            } catch {}
        }
    }

    private func persistAcknowledgedAlarms() {
        if acknowledgedAlarmIDs.count > 400 {
            let activeIDs = Set(records.filter { $0.isEffectiveReport && !$0.isRecovered }.map(\.id))
            acknowledgedAlarmIDs = acknowledgedAlarmIDs.intersection(activeIDs)
        }
        guard !activeAccountKey.isEmpty || isIsolatedTestInstance else { return }
        let snapshot = Array(acknowledgedAlarmIDs).sorted()
        let url = activeAcknowledgedAlarmsFileURL
        let dir = url.deletingLastPathComponent()
        ioQueue.async {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(snapshot)
                try data.write(to: url, options: .atomic)
            } catch {}
        }
    }

    private func upsertReturningRecord(
        _ incoming: DataAnomalyRecord,
        persistImmediately: Bool = true
    ) -> (outcome: UpsertOutcome, record: DataAnomalyRecord, reordered: Bool) {
        // 严禁写入「平台报警」日志或进水超标/累计流量记录；当关闭「仅检测进出水核心测点」或配置了自定义警戒线时允许保留非核心测点
        guard isRecordAccepted(incoming), !isSuppressedByDeletedTombstone(incoming) else {
            return (.unchanged, incoming, false)
        }
        if let idx = findMatchingRecordIndex(for: incoming) {
            var existing = records[idx]
            let prev = existing

            existing.startedAt = min(existing.startedAt, incoming.startedAt)

            let incomingIsAuthoritativeCurve = (incoming.source == .autoScan || incoming.source == .curveImport)
            var didComputeAuthoritativeRecoverySpan = false

            // 恢复时间与恢复数值合并：优先精确的历史曲线恢复时刻，自动纠正实时监测滞后盖戳（即使原记录来源是 autoScan）
            if let inRec = incoming.recoveredAt {
                if existing.recoveredAt == nil {
                    existing.recoveredAt = max(existing.startedAt, inRec)
                    existing.recoveryStampedByLive = (incoming.source == .passiveLive)
                    if incomingIsAuthoritativeCurve {
                        existing.endedAt = max(incoming.endedAt, existing.recoveredAt ?? inRec)
                        existing.durationMinutes = max(0, Int(((existing.recoveredAt ?? inRec).timeIntervalSince(existing.startedAt) / 60.0).rounded()))
                        didComputeAuthoritativeRecoverySpan = true
                    }
                    if !incoming.recoveredValue.isEmpty { existing.recoveredValue = incoming.recoveredValue }
                } else if incomingIsAuthoritativeCurve
                            && existing.source != .manual
                            && !existing.reason.hasPrefix("同日合并")
                            && (
                                existing.source == .passiveLive
                                || existing.recoveryStampedByLive == true
                                || (existing.status != .confirmed && existing.recoveredAt.map { inRec < $0.addingTimeInterval(-60) } == true)
                            ) {
                    let correctedRec = max(existing.startedAt, inRec)
                    existing.recoveredAt = correctedRec
                    existing.recoveryStampedByLive = false
                    existing.endedAt = max(incoming.endedAt, correctedRec)
                    existing.durationMinutes = max(0, Int((correctedRec.timeIntervalSince(existing.startedAt) / 60.0).rounded()))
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
                existing.recoveryStampedByLive = false
                existing.recoveredValue = ""
            }

            if !didComputeAuthoritativeRecoverySpan {
                let mergedEnd = max(existing.endedAt, incoming.endedAt, existing.recoveredAt ?? .distantPast)
                existing.endedAt = mergedEnd
                if existing.reason.hasPrefix("同日合并") {
                    existing.durationMinutes = max(existing.durationMinutes, incoming.durationMinutes)
                } else {
                    let spanMin = max(0, Int((existing.effectiveEndDate.timeIntervalSince(existing.startedAt) / 60.0).rounded()))
                    existing.durationMinutes = max(existing.durationMinutes, incoming.durationMinutes, spanMin)
                }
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
            // 出水 pH 自然小时均值同步：权威曲线扫描结果优先更新已有记录的小时均值与达标免报判定
            if let inAvg = incoming.hourlyAverage, inAvg.isFinite,
               (existing.hourlyAverage == nil || incomingIsAuthoritativeCurve) {
                existing.hourlyAverage = inAvg
                existing.hourlyAverageCompliant = incoming.hourlyAverageCompliant
                if !incoming.hourlyAverageDetail.isEmpty {
                    existing.hourlyAverageDetail = incoming.hourlyAverageDetail
                }
                if existing.isPHHourlyExempt {
                    alertedRecordIDs.remove(existing.id)
                    if acknowledgedAlarmIDs.remove(existing.id) != nil {
                        persistAcknowledgedAlarms()
                    }
                }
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
        // 按单厂上限 2000 条独立裁剪，避免领导账号多厂汇总时误截断其他厂区历史档案
        let targetPlantID = incoming.plantID
        var plantCount = 0
        records.removeAll { rec in
            guard rec.plantID == targetPlantID else { return false }
            plantCount += 1
            return plantCount > 2000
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
            records[idx].recoveryStampedByLive = false
            if let recAt = records[idx].recoveredAt {
                records[idx].endedAt = recAt
                let dur = max(0, Int((recAt.timeIntervalSince(records[idx].startedAt) / 60.0).rounded()))
                records[idx].durationMinutes = dur
            } else if !wasUnrecovered {
                records[idx].endedAt = records[idx].startedAt
                records[idx].durationMinutes = 0
                records[idx].recoveredValue = ""
            }
        }
        if let recoveredValue {
            records[idx].recoveredValue = recoveredValue.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let wasAcknowledged = acknowledgedAlarmIDs.contains(records[idx].id)
        if records[idx].isRecovered || !records[idx].isEffectiveReport {
            alertedRecordIDs.remove(records[idx].id)
            if acknowledgedAlarmIDs.remove(records[idx].id) != nil {
                persistAcknowledgedAlarms()
            }
        }
        let justRec = (wasUnrecovered && records[idx].recoveredAt != nil && !wasAcknowledged) ? records[idx] : nil
        persistRecords()
        syncLiveActivity(latestRecovered: justRec)
    }

    func deleteRecord(id: String) {
        let deletedItems = records.filter { $0.id == id }
        let before = records.count
        records.removeAll { $0.id == id }
        alertedRecordIDs.remove(id)
        if acknowledgedAlarmIDs.remove(id) != nil {
            persistAcknowledgedAlarms()
        }
        if !deletedItems.isEmpty {
            for item in deletedItems where item.source != .manual {
                let ptKey = DataAnomalyDetector.normalizedPointName(item.pointName)
                let tomb = DeletedRecordTombstone(
                    dedupKey: item.dedupKey,
                    plantID: item.plantID,
                    pointID: item.pointID.isEmpty ? nil : item.pointID,
                    pointKey: ptKey,
                    kind: item.kind,
                    startedAt: item.startedAt,
                    endedAt: item.effectiveEndDate,
                    monthKey: item.monthKey
                )
                if !deletedTombstones.contains(tomb) {
                    deletedTombstones.append(tomb)
                }
            }
            if deletedTombstones.count > 600 {
                deletedTombstones.removeFirst(deletedTombstones.count - 600)
            }
            persistTombstones()
        }
        if records.count != before {
            persistRecords()
            syncLiveActivity()
        }
    }

    // MARK: - 同日同测点异常合并为一份报告

    nonisolated static func sameDayGroupKey(for record: DataAnomalyRecord) -> String? {
        guard record.source != .manual, record.status != .falsePositive, !record.isPHHourlyExempt else { return nil }
        let plantKey = record.plantID.isEmpty ? record.plantName : record.plantID
        let ptKey = DataAnomalyDetector.normalizedPointName(record.pointName)
        guard !ptKey.isEmpty else { return nil }
        let day = DataAnomalyDetector.dayBucket(record.startedAt)
        let polarity = record.kind == .exceedance ? (record.violatedUpper ? "|hi" : "|lo") : ""
        return "\(plantKey)|\(ptKey)|\(record.kind.rawValue)\(polarity)|\(day)"
    }

    /// O(1) 查询同日同测点异常条数（惰性构建一次 O(N) 计数表，杜绝列表滚动时 O(N²) 主线程卡顿）
    func sameDaySiblingCount(for record: DataAnomalyRecord) -> Int {
        guard let key = Self.sameDayGroupKey(for: record) else { return 0 }
        if let cache = sameDayCountCache {
            return cache[key] ?? 0
        }
        var hist: [String: Int] = [:]
        hist.reserveCapacity(records.count)
        for r in records {
            if let k = Self.sameDayGroupKey(for: r) {
                hist[k, default: 0] += 1
            }
        }
        sameDayCountCache = hist
        return hist[key] ?? 0
    }

    func sameDaySiblings(for record: DataAnomalyRecord) -> [DataAnomalyRecord] {
        guard let key = Self.sameDayGroupKey(for: record) else { return [] }
        return records
            .filter { Self.sameDayGroupKey(for: $0) == key }
            .sorted { $0.startedAt < $1.startedAt }
    }

    /// 将同厂区、同测点、同日、同类型的多条异常记录合并为 1 份报告，并在备注中完整保留每次起止时段。
    @discardableResult
    func mergeSameDayRecords(for anchorRecord: DataAnomalyRecord) -> DataAnomalyRecord? {
        let siblings = sameDaySiblings(for: anchorRecord)
        guard siblings.count >= 2, let first = siblings.first else { return nil }
        let siblingIDs = Set(siblings.map(\.id))

        let earliestStart = siblings.map(\.startedAt).min() ?? first.startedAt
        let latestEnd = siblings.map(\.endedAt).max() ?? first.endedAt
        let anyUnrecovered = siblings.contains { $0.recoveredAt == nil }
        let mergedRecoveredAt: Date? = anyUnrecovered ? nil : siblings.compactMap(\.recoveredAt).max()
        let mergedRecoveredValue: String = {
            guard !anyUnrecovered else { return "" }
            return siblings.reversed().first(where: { !$0.recoveredValue.isEmpty })?.recoveredValue ?? ""
        }()

        // 峰值/谷值按超标方向取最严重值（上限超标取最大，下限超标如 pH<6 取最小）
        let isLower = first.kind == .exceedance && !first.violatedUpper
        let peakWinner: DataAnomalyRecord = {
            if isLower {
                return siblings.min { a, b in
                    (a.peakNumeric ?? Double.greatestFiniteMagnitude) < (b.peakNumeric ?? Double.greatestFiniteMagnitude)
                } ?? first
            }
            return siblings.max { a, b in
                (a.peakNumeric ?? -Double.greatestFiniteMagnitude) < (b.peakNumeric ?? -Double.greatestFiniteMagnitude)
            } ?? first
        }()
        let mergedPeak = peakWinner.peakNumeric ?? (isLower ? siblings.compactMap(\.peakNumeric).min() : siblings.compactMap(\.peakNumeric).max())
        let mergedObserved = !peakWinner.observedValue.isEmpty
            ? peakWinner.observedValue
            : (siblings.first(where: { !$0.observedValue.isEmpty })?.observedValue ?? "")
        let mergedThreshold = siblings.first(where: { !$0.thresholdText.isEmpty })?.thresholdText ?? first.thresholdText
        let mergedDuration = max(1, siblings.reduce(0) { $0 + max(1, $1.durationMinutes) })

        let circled = ["①", "②", "③", "④", "⑤", "⑥", "⑦", "⑧", "⑨", "⑩"]
        let segmentLines: [String] = siblings.enumerated().map { idx, item in
            let prefix = idx < circled.count ? circled[idx] : "(\(idx + 1))"
            return "\(prefix) \(item.leaderBriefText)"
        }
        let existingManualNotes = siblings
            .map { $0.reason.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("同日合并") }
        var reasonParts = ["同日合并（共 \(siblings.count) 次）：" + segmentLines.joined(separator: "；")]
        if !existingManualNotes.isEmpty {
            reasonParts.append("原备注：" + Array(NSOrderedSet(array: existingManualNotes)).compactMap { $0 as? String }.joined(separator: "；"))
        }

        var merged = first
        merged.startedAt = earliestStart
        merged.endedAt = latestEnd
        merged.recoveredAt = mergedRecoveredAt
        merged.recoveredValue = mergedRecoveredValue
        merged.durationMinutes = mergedDuration
        merged.peakNumeric = mergedPeak
        merged.observedValue = mergedObserved
        merged.thresholdText = mergedThreshold
        merged.reason = reasonParts.joined(separator: "\n")
        if siblings.contains(where: { $0.source == .autoScan }) {
            merged.source = .autoScan
        } else if siblings.contains(where: { $0.source == .curveImport }) {
            merged.source = .curveImport
        }
        merged.status = siblings.contains(where: { $0.status == .confirmed }) ? .confirmed : first.status

        guard let keepIdx = records.firstIndex(where: { $0.id == first.id }) else { return nil }
        records[keepIdx] = merged
        let dropIDs = siblingIDs.subtracting([first.id])
        // 已恢复且被合入的兄弟记录登记墓碑，防止重扫时因数值不同（如两段不同同值）再次复活成重复卡片
        var addedMergedTomb = false
        for item in siblings where dropIDs.contains(item.id) && item.source != .manual && item.isRecovered {
            let ptKey = DataAnomalyDetector.normalizedPointName(item.pointName)
            let tomb = DeletedRecordTombstone(
                dedupKey: item.dedupKey,
                plantID: item.plantID,
                pointID: item.pointID.isEmpty ? nil : item.pointID,
                pointKey: ptKey,
                kind: item.kind,
                startedAt: item.startedAt,
                endedAt: item.effectiveEndDate,
                monthKey: item.monthKey
            )
            if !deletedTombstones.contains(tomb) {
                deletedTombstones.append(tomb)
                addedMergedTomb = true
            }
        }
        if addedMergedTomb {
            if deletedTombstones.count > 600 {
                deletedTombstones.removeFirst(deletedTombstones.count - 600)
            }
            persistTombstones()
        }
        records.removeAll { dropIDs.contains($0.id) }
        alertedRecordIDs.subtract(dropIDs)
        let beforeAckMerge = acknowledgedAlarmIDs.count
        acknowledgedAlarmIDs.subtract(dropIDs)
        if acknowledgedAlarmIDs.count != beforeAckMerge {
            persistAcknowledgedAlarms()
        }
        persistRecords()
        syncLiveActivity()
        return merged
    }

    // MARK: - 数据清理（严格遵循当前账号授权厂区隔离边界，绝不越权误删他厂）

    func countFlatlineShorterThan(hours: Int, plantIDs: Set<String>? = nil) -> Int {
        let minMinutes = max(1, hours) * 60
        return records.reduce(into: 0) { acc, r in
            guard r.kind == .flatline, r.source != .manual,
                  matchesPlantScope(r, plantIDs: plantIDs),
                  r.effectiveFlatlineMinutes < minMinutes else { return }
            acc += 1
        }
    }

    @discardableResult
    func purgeFlatlineShorterThan(hours: Int, plantIDs: Set<String>? = nil) -> Int {
        let minMinutes = max(1, hours) * 60
        var removedIDs: [String] = []
        records.removeAll { r in
            let shouldDrop = r.kind == .flatline
                && r.source != .manual
                && matchesPlantScope(r, plantIDs: plantIDs)
                && r.effectiveFlatlineMinutes < minMinutes
            if shouldDrop { removedIDs.append(r.id) }
            return shouldDrop
        }
        if !removedIDs.isEmpty {
            alertedRecordIDs.subtract(removedIDs)
            let beforeAck = acknowledgedAlarmIDs.count
            acknowledgedAlarmIDs.subtract(removedIDs)
            if acknowledgedAlarmIDs.count != beforeAck {
                persistAcknowledgedAlarms()
            }
            persistRecords()
            syncLiveActivity()
        }
        return removedIDs.count
    }

    func countRecords(forMonth monthKey: String, plantIDs: Set<String>? = nil) -> Int {
        records.reduce(into: 0) { acc, r in
            guard r.monthKey == monthKey, matchesPlantScope(r, plantIDs: plantIDs) else { return }
            acc += 1
        }
    }

    @discardableResult
    func clearRecords(forMonth monthKey: String, plantIDs: Set<String>? = nil) -> Int {
        var removedIDs: [String] = []
        records.removeAll { r in
            let shouldDrop = r.monthKey == monthKey && matchesPlantScope(r, plantIDs: plantIDs)
            if shouldDrop { removedIDs.append(r.id) }
            return shouldDrop
        }
        if !removedIDs.isEmpty {
            alertedRecordIDs.subtract(removedIDs)
            let beforeAck = acknowledgedAlarmIDs.count
            acknowledgedAlarmIDs.subtract(removedIDs)
            if acknowledgedAlarmIDs.count != beforeAck {
                persistAcknowledgedAlarms()
            }
            persistRecords()
            syncLiveActivity()
        }
        let beforeTomb = deletedTombstones.count
        deletedTombstones.removeAll { t in
            t.monthKey == monthKey && (plantIDs == nil || plantIDs?.contains(t.plantID) == true)
        }
        if deletedTombstones.count != beforeTomb {
            persistTombstones()
        }
        let beforeScanned = completedPastMonthSignatures.count
        completedPastMonthSignatures = completedPastMonthSignatures.filter { key, _ in
            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return true }
            let matchMonth = parts[1] == monthKey
            let matchPlant = plantIDs == nil || plantIDs?.contains(parts[0]) == true
            return !(matchMonth && matchPlant)
        }
        if completedPastMonthSignatures.count != beforeScanned {
            persistScannedMonths()
        }
        return removedIDs.count
    }

    func countRecords(plantIDs: Set<String>? = nil) -> Int {
        records.reduce(into: 0) { acc, r in
            guard matchesPlantScope(r, plantIDs: plantIDs) else { return }
            acc += 1
        }
    }

    @discardableResult
    func clearAllRecords(plantIDs: Set<String>? = nil) -> Int {
        var removedIDs: [String] = []
        var clearedPlants = Set<String>()
        records.removeAll { r in
            let shouldDrop = matchesPlantScope(r, plantIDs: plantIDs)
            if shouldDrop {
                removedIDs.append(r.id)
                if !r.plantID.isEmpty { clearedPlants.insert(r.plantID) }
            }
            return shouldDrop
        }
        if !removedIDs.isEmpty {
            alertedRecordIDs.subtract(removedIDs)
            let beforeAck = acknowledgedAlarmIDs.count
            acknowledgedAlarmIDs.subtract(removedIDs)
            if acknowledgedAlarmIDs.count != beforeAck {
                persistAcknowledgedAlarms()
            }
            if let plantIDs {
                for pid in plantIDs {
                    lastAutoScanByPlant.removeValue(forKey: pid)
                    liveFlatlineAnchors = liveFlatlineAnchors.filter { !$0.key.hasPrefix("\(pid)|") }
                }
            } else {
                for pid in clearedPlants {
                    lastAutoScanByPlant.removeValue(forKey: pid)
                }
                liveFlatlineAnchors.removeAll()
            }
            persistRecords()
            persistConfig()
            syncLiveActivity()
        }
        let beforeTomb = deletedTombstones.count
        if let plantIDs {
            deletedTombstones.removeAll { plantIDs.contains($0.plantID) }
        } else {
            deletedTombstones.removeAll()
        }
        if deletedTombstones.count != beforeTomb {
            persistTombstones()
        }
        let beforeScanned = completedPastMonthSignatures.count
        if let plantIDs {
            completedPastMonthSignatures = completedPastMonthSignatures.filter { key, _ in
                let pid = key.split(separator: "|", maxSplits: 1).first.map(String.init) ?? ""
                return !plantIDs.contains(pid)
            }
        } else {
            completedPastMonthSignatures.removeAll()
        }
        if completedPastMonthSignatures.count != beforeScanned {
            persistScannedMonths()
        }
        return removedIDs.count
    }

    /// 退出账号或会话切换时：先将当前账号延迟修改安全刷盘，再彻底卸载内存档案并清空权限，确保切换至其他厂区账号时零泄漏、各自档案永久保留
    func resetSessionTransientState() {
        if hasDeferredPersist {
            persistRecords()
        }
        cancelScan()
        scheduledAutoScanTask?.cancel()
        scheduledAutoScanTask = nil
        scheduledAutoScanPlantID = nil
        liveFlatlineAnchors.removeAll()
        alertedRecordIDs.removeAll()
        acknowledgedAlarmIDs = []
        pendingAcknowledgeAllOngoingAfterLoad = false
        alertChannel.latestAlertEvent = nil
        if self === Self.shared || !activeAccountKey.isEmpty {
            sessionEpoch &+= 1
            records = []
            loadedPlantIDsInSession = []
            activePlantFileNamesOnDisk = []
            pendingPlantLoads = 0
            loadedFromLegacyConfigInSession = false
            activeAccountKey = ""
            authorizedPlantIDs = []
            isMultiPlantLeader = false
            isRecordsLoaded = false
            hasDeferredPersist = false
            lastAutoScanByPlant.removeAll()
            deletedTombstones.removeAll()
            completedPastMonthSignatures.removeAll()
            scanState.lastScanAt = nil
            suppressConfigPersist = true
            config = DataAnomalyConfig()
            suppressConfigPersist = false
        }
        if self === Self.shared {
            PatrolAlarmLiveActivityManager.shared.endAllImmediately()
        }
    }

    /// 退入后台时立即中止未完成的静默自动巡检并将延迟写入安全刷盘，节省电量且零丢记录
    func handleAppBackgrounded() {
        scheduledAutoScanTask?.cancel()
        scheduledAutoScanTask = nil
        scheduledAutoScanPlantID = nil
        SCADALimitStore.shared.cancelOffHomePolling()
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

    /// 标记指定未恢复报警为「知道了」（仅静音横幅、弹窗与灵动岛，完整保留异常报告档案）
    func acknowledgeOngoingAlarms(_ recordIDs: [String]) {
        var inserted = false
        for id in recordIDs where !id.isEmpty {
            if acknowledgedAlarmIDs.insert(id).inserted {
                inserted = true
            }
        }
        if inserted {
            persistAcknowledgedAlarms()
            syncLiveActivity(activePlantID: nil)
        }
    }

    /// 一键收起当前全部未恢复报警提醒与灵动岛（如从灵动岛/锁屏直接点击「知道了」）
    func acknowledgeAllOngoingAlarms() {
        if self === Self.shared {
            PatrolAlarmLiveActivityManager.shared.endAllImmediately()
        }
        if !isRecordsLoaded && !isIsolatedTestInstance && !activeAccountKey.isEmpty {
            pendingAcknowledgeAllOngoingAfterLoad = true
            return
        }
        let ids = activeOngoingAlarms(plantID: nil).map(\.id)
        if !ids.isEmpty {
            acknowledgeOngoingAlarms(ids)
        }
    }

    /// 当用户在首页警戒线超限横幅点击「知道了」时，同步静音对应的未恢复超标报警与灵动岛
    func acknowledgeOngoingExceedances(pointIDs: Set<String>, pointNames: Set<String>) {
        guard !pointIDs.isEmpty || !pointNames.isEmpty else { return }
        let matchedIDs = activeOngoingAlarms(plantID: nil).compactMap { r -> String? in
            guard r.kind == .exceedance else { return nil }
            if !r.pointID.isEmpty && pointIDs.contains(r.pointID) { return r.id }
            let norm = DataAnomalyDetector.normalizedPointName(r.pointName)
            if !norm.isEmpty && pointNames.contains(norm) { return r.id }
            return nil
        }
        if !matchedIDs.isEmpty {
            acknowledgeOngoingAlarms(matchedIDs)
        }
    }

    /// 获取当前仍未恢复的实时报警列表（同时覆盖「同值超时未变」与「数据超标」；自动去重避免与警戒线横幅重复显示，并过滤已点「知道了」项）
    func activeOngoingAlarms(
        plantID: String? = nil,
        excludingExceedancePointIDs: Set<String> = [],
        excludingExceedancePointNames: Set<String> = [],
        now: Date = Date()
    ) -> [DataAnomalyRecord] {
        guard config.alarmAlertEnabled else { return [] }
        return records.filter { r in
            guard r.isEffectiveReport, !r.isRecovered, r.kind != .manual,
                  !acknowledgedAlarmIDs.contains(r.id),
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
            guard !acknowledgedAlarmIDs.contains(r.id) else { return false }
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
            let soundEnabled = UserDefaults.standard.object(forKey: "alarmSoundEnabled") as? Bool ?? false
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
        if let allowed = authorizedPlantIDs, !allowed.contains(plantID) { return }
        let minFlatlineSeconds = Double(max(1, config.flatlineHours)) * 3600.0
        let onlyInOut = config.inflowOutflowOnly
        let skipZeroFlow = config.ignoreZeroFlowFlatline
        let flowUpperLimit = config.effectiveOutflowFlowUpperLimit(forPlantID: plantID)
        let safePlantName = plantName == "正在加载…" ? "" : plantName
        var changed = false
        var needsSort = false
        var urgentPersist = false
        var removedAck = false
        var newlyTriggeredOngoing: [DataAnomalyRecord] = []
        var latestRecoveredRecord: DataAnomalyRecord? = nil
        var seenPointKeys = Set<String>()

        // 预筛当前厂区近期活跃的未恢复记录索引：
        // - `.autoScan` / `.curveImport` 仅匹配 endedAt 距今 <= 6 小时内的活跃事件，彻底杜绝把数月前的历史档案误盖戳成今天（5979 小时错乱）；
        // - `.passiveLive` 允许最长 7 天内跨天续接并自动盖戳恢复。
        func isLiveEligibleOpenRecord(_ r: DataAnomalyRecord) -> Bool {
            guard r.source != .manual, r.recoveredAt == nil, r.plantID == plantID else { return false }
            let staleGap = now.timeIntervalSince(r.endedAt)
            guard staleGap >= -300 else { return false }
            let maxGap: TimeInterval = (r.source == .passiveLive) ? (7 * 86_400) : (6 * 3600)
            return staleGap <= maxGap
        }
        var openExceedIndices: [Int] = []
        var openFlatlineIndices: [Int] = []
        for idx in records.indices {
            let r = records[idx]
            guard isLiveEligibleOpenRecord(r) else { continue }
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

            // 跳过累计/累积水量表（如「出水流量累积」）及纯体积单位（m³/吨）的流量点
            if DataAnomalyDetector.isCumulativeFlowName(item.name) { continue }
            let unitForFlowCheck = DataAnomalyDetector.isFlowPoint(item.name) ? resolveUnit() : ""
            if DataAnomalyDetector.isFlowPoint(item.name) && DataAnomalyDetector.isCumulativeVolumeUnit(unitForFlowCheck) {
                continue
            }

            let isPHPoint = SCADALimitPresets.isPHName(item.name)
            // A. 超标实时建档 / 峰值更新 / 恢复盖戳
            // 注：出水 pH 须按 1 小时均值判定是否真超标，瞬时实时读数不直接触发误报建档，仅对已有未恢复记录执行恢复盖戳
            let custom = limitStore.limit(forPointID: item.pointID, name: item.name)
            var standard = DataAnomalyDetector.effectiveStandardLimit(
                for: item.name,
                customLimit: custom,
                outflowFlowUpperLimit: flowUpperLimit,
                unitText: unitForFlowCheck
            )
            if standard == nil && !item.pointID.isEmpty {
                // 跨页测点名称缺方向前缀（如生产监视裸名「COD」对应首页「出水COD」同 pointID）时仍沿用未恢复记录的判定标准做恢复盖戳
                if let matchedOpenIdx = openExceedIndices.first(where: { records[$0].pointID == item.pointID }) {
                    let matchedRecord = records[matchedOpenIdx]
                    standard = DataAnomalyDetector.effectiveStandardLimit(
                        for: matchedRecord.pointName,
                        customLimit: custom,
                        outflowFlowUpperLimit: flowUpperLimit,
                        unitText: matchedRecord.unitText.isEmpty ? unitForFlowCheck : matchedRecord.unitText
                    )
                }
            }
            if let standard {
                if standard.isExceeded(by: numeric) {
                    if !isPHPoint {
                        let isUpper = (standard.upper != nil && numeric > (standard.upper ?? .infinity))
                        if let openIdx = openExceedIndices.first(where: { idx in
                            let r = records[idx]
                            return r.recoveredAt == nil
                                && samePoint(pointID: item.pointID, pointName: item.name, record: r)
                                && (r.peakNumeric == nil || r.violatedUpper == isUpper)
                                && now.timeIntervalSince(r.startedAt) >= -300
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
                                        return r.kind == .exceedance && isLiveEligibleOpenRecord(r)
                                    }
                                    openFlatlineIndices = records.indices.filter {
                                        let r = records[$0]
                                        return r.kind == .flatline && isLiveEligibleOpenRecord(r)
                                    }
                                }
                            }
                            if res.record.isEffectiveReport && !res.record.isRecovered {
                                newlyTriggeredOngoing.append(res.record)
                            }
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
                        records[idx].recoveryStampedByLive = true
                        records[idx].endedAt = recAt
                        records[idx].recoveredValue = resolveFormatted()
                        records[idx].durationMinutes = max(r.durationMinutes, max(1, Int((recAt.timeIntervalSince(r.startedAt) / 60.0).rounded())))
                        alertedRecordIDs.remove(records[idx].id)
                        let wasAck = acknowledgedAlarmIDs.remove(records[idx].id) != nil
                        if wasAck { removedAck = true } else { latestRecoveredRecord = records[idx] }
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
                    let liveTol = DataAnomalyDetector.flatlineTolerance(for: stuckVal, pointName: item.name)
                    if abs(numeric - stuckVal) > liveTol {
                        let recAt = max(r.endedAt, now)
                        records[idx].recoveredAt = recAt
                        records[idx].recoveryStampedByLive = true
                        records[idx].endedAt = recAt
                        records[idx].recoveredValue = resolveFormatted()
                        records[idx].durationMinutes = max(r.durationMinutes, max(1, Int((recAt.timeIntervalSince(r.startedAt) / 60.0).rounded())))
                        alertedRecordIDs.remove(records[idx].id)
                        let wasAck = acknowledgedAlarmIDs.remove(records[idx].id) != nil
                        if wasAck { removedAck = true } else { latestRecoveredRecord = records[idx] }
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

            // B2. 连续监测同值锚点（35 分钟内连续读到同一数值且持续达到 flatlineHours -> 立即记录并报警；进水仅统计 COD 与氨氮；出水 pH 不查同值）
            let isExcludedInflow = DataAnomalyDetector.isInflowPoint(item.name) && !DataAnomalyDetector.isInflowOutflowMonitoredPoint(item.name, unitText: unitForFlowCheck)
            if !isPHPoint && !isExcludedInflow && (!onlyInOut || DataAnomalyDetector.isInflowOutflowMonitoredPoint(item.name, unitText: unitForFlowCheck)) {
                let anchorKey = "\(plantID)|\(ptKey)"
                let ignoreZero = skipZeroFlow && DataAnomalyDetector.isFlowPoint(item.name)
                    && abs(numeric) <= DataAnomalyDetector.flatlineTolerance(for: 0, pointName: item.name)
                if ignoreZero {
                    liveFlatlineAnchors.removeValue(forKey: anchorKey)
                } else if var anchor = liveFlatlineAnchors[anchorKey],
                          anchor.lastSeenAt.timeIntervalSince(now) <= 60,
                          now.timeIntervalSince(anchor.lastSeenAt) <= 35 * 60,
                          {
                              let tol = DataAnomalyDetector.flatlineTolerance(for: anchor.value, pointName: item.name)
                              let candMin = min(anchor.minValue, numeric)
                              let candMax = max(anchor.maxValue, numeric)
                              return abs(numeric - anchor.value) <= tol && (candMax - candMin) <= tol * 1.5
                          }() {
                    anchor.minValue = min(anchor.minValue, numeric)
                    anchor.maxValue = max(anchor.maxValue, numeric)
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
                                    return r.kind == .exceedance && isLiveEligibleOpenRecord(r)
                                }
                                openFlatlineIndices = records.indices.filter {
                                    let r = records[$0]
                                    return r.kind == .flatline && isLiveEligibleOpenRecord(r)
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
                        minValue: numeric,
                        maxValue: numeric,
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

        if removedAck {
            persistAcknowledgedAlarms()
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
                syncLiveActivity(latestRecovered: latestRecoveredRecord, activePlantID: nil)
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

    /// 扫描指定厂区/板块进出水历史数据（同值卡死 + 一级A/警戒线/瞬时流量上限超标 + 出水 pH 自然小时均值核验 + 精确恢复时刻）
    /// 支持通过 `customWindow` 扫描任意区间（如本月异常/整月历史月报），支持通过 `targetPlantIDs` 定向扫描单个板块。
    func scanPlant(
        plantID: String,
        plantName: String,
        operatorName: String,
        orgUnits: [OrgUnit],
        isAggregate: Bool,
        lookbackHours: Double = 24,
        customWindow: DateInterval? = nil,
        targetPlantIDs: Set<String>? = nil,
        silentBackground: Bool = false
    ) async -> ScanOutcome {
        if scanInFlight {
            if !silentBackground && !scanState.isScanning {
                // 用户手动发起巡检（如本月巡检）优先抢占正在后台低优执行的静默巡检，避免返回空结果误弹绿条
                cancelScan()
            } else {
                return ScanOutcome(scannedPoints: 0, insertedCount: 0, updatedCount: 0, alarmImportedCount: 0, errorMessage: nil, isCancelled: true)
            }
        }
        guard !plantID.isEmpty || (targetPlantIDs?.isEmpty == false) else {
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

        let scanEpoch = sessionEpoch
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
            let window: DateInterval = {
                if let customWindow, customWindow.duration > 0 {
                    return customWindow
                }
                let clampedHours = min(168, max(6, lookbackHours))
                return DateInterval(start: now.addingTimeInterval(-clampedHours * 3600), end: now)
            }()
            let isLongRangeScan = window.duration > 7 * 86_400 + 3600
            let flatlineHours = Double(max(1, config.flatlineHours))
            let onlyInOut = config.inflowOutflowOnly
            let skipZeroFlow = config.ignoreZeroFlowFlatline
            var inserted = 0
            var updated = 0
            var scannedCount = 0
            var firstError: String?
            var abortedForCamera = false
            var newlyDetectedOngoing: [DataAnomalyRecord] = []

            // 1. 拉取厂区实际进出水实时测点清单（严格按当前账号授权厂区过滤，绝不越权扫描他厂）
            let allowedPlants = authorizedPlantIDs
            let plantsToScan: [(id: String, name: String)] = {
                if let targetPlantIDs, !targetPlantIDs.isEmpty {
                    let leaf = orgUnits.filter(\.isPlant).map { ($0.id, $0.name) }
                    var seen = Set<String>()
                    var out: [(id: String, name: String)] = []
                    for item in leaf where targetPlantIDs.contains(item.0) && (allowedPlants == nil || allowedPlants?.contains(item.0) == true) {
                        if seen.insert(item.0).inserted { out.append(item) }
                    }
                    if !out.isEmpty { return out }
                }
                if !isAggregate {
                    if let allowedPlants, !allowedPlants.contains(plantID) { return [] }
                    return [(plantID, safePlantName)]
                }
                // 静默后台巡检不在汇总层级全厂并发拉曲线，仅在用户手动点击「开始巡检」时逐厂巡检
                if silentBackground { return [] }
                let leaf = orgUnits.filter(\.isPlant).map { ($0.id, $0.name) }
                let filtered = leaf.filter { allowedPlants == nil || allowedPlants?.contains($0.0) == true }
                if !filtered.isEmpty { return filtered }
                if !plantID.isEmpty, allowedPlants == nil || allowedPlants?.contains(plantID) == true {
                    return [(plantID, safePlantName)]
                }
                return []
            }()

            if plantsToScan.isEmpty {
                return ScanOutcome(
                    scannedPoints: 0,
                    insertedCount: 0,
                    updatedCount: 0,
                    alarmImportedCount: 0,
                    errorMessage: silentBackground ? nil : "未找到可巡检的授权厂区",
                    isCancelled: silentBackground
                )
            }

            var failedPlantIDs = Set<String>()
            var targetPoints: [(plantID: String, plantName: String, id: String, name: String, unit: String, customLimit: SCADALimitRange?)] = []
            let discoveryConcurrency = min(silentBackground ? 1 : 6, plantsToScan.count)
            var nextPlantIdx = 0
            var discoveredPlantsCount = 0
            await withTaskGroup(of: (String, String, Result<[HomePlantReadings.Category: [HomePlantReadings.Reading]], Error>).self) { group in
                @MainActor func enqueuePlant() {
                    guard !Task.isCancelled, activeScanToken == token, nextPlantIdx < plantsToScan.count else { return }
                    if silentBackground && Self.shouldYieldBackgroundScan {
                        abortedForCamera = true
                        return
                    }
                    let plant = plantsToScan[nextPlantIdx]
                    nextPlantIdx += 1
                    group.addTask(priority: silentBackground ? .utility : .userInitiated) {
                        do {
                            let grouped = try await HomePlantReadings.fetchOrCached(
                                unit: plant.id,
                                maxAge: 600,
                                background: true
                            )
                            return (plant.id, plant.name, .success(grouped))
                        } catch {
                            return (plant.id, plant.name, .failure(error))
                        }
                    }
                }
                for _ in 0..<discoveryConcurrency { enqueuePlant() }
                for await (pid, pname, res) in group {
                    if Task.isCancelled || activeScanToken != token || (silentBackground && Self.shouldYieldBackgroundScan) {
                        if silentBackground && Self.shouldYieldBackgroundScan { abortedForCamera = true }
                        group.cancelAll()
                        break
                    }
                    discoveredPlantsCount += 1
                    if !silentBackground && plantsToScan.count > 1 {
                        scanState.scanProgressText = "正在读取测点（\(discoveredPlantsCount)/\(plantsToScan.count)）· \(pname)"
                    }
                    switch res {
                    case .success(let grouped):
                        var candidates: [HomePlantReadings.Reading] = grouped[.quality] ?? []
                        candidates.append(contentsOf: grouped[.flow] ?? [])
                        candidates.append(contentsOf: grouped[.instrument] ?? [])
                        var seenIDs = Set<String>()
                        for row in candidates where !row.digital && !row.pointId.isEmpty {
                            guard seenIDs.insert(row.pointId).inserted else { continue }
                            if DataAnomalyDetector.isCumulativeFlowName(row.name) { continue }
                            let unitStr = PlantReadingValue.splitNumberAndUnit(PlantReadingValue.displayValue(row.value)).unit
                            if DataAnomalyDetector.isFlowPoint(row.name) && DataAnomalyDetector.isCumulativeVolumeUnit(unitStr) {
                                continue
                            }
                            if onlyInOut && !DataAnomalyDetector.isInflowOutflowMonitoredPoint(row.name, unitText: unitStr) { continue }
                            if DataAnomalyDetector.isInflowPoint(row.name) && !DataAnomalyDetector.isInflowOutflowMonitoredPoint(row.name, unitText: unitStr) {
                                continue
                            }
                            let custom = limitStore.limit(forPointID: row.pointId, name: row.name)
                            targetPoints.append((pid, pname, row.pointId, row.name, unitStr, custom))
                        }
                    case .failure(let error):
                        failedPlantIDs.insert(pid)
                        if !(error is CancellationError) && firstError == nil {
                            firstError = error.localizedDescription
                        }
                    }
                    enqueuePlant()
                }
            }

            if Task.isCancelled || activeScanToken != token {
                return ScanOutcome(scannedPoints: 0, insertedCount: 0, updatedCount: 0, alarmImportedCount: 0, errorMessage: nil, isCancelled: true)
            }
            if abortedForCamera || (silentBackground && Self.shouldYieldBackgroundScan) {
                return ScanOutcome(scannedPoints: 0, insertedCount: 0, updatedCount: 0, alarmImportedCount: 0, errorMessage: nil, isCancelled: true)
            }

            // 2. 并发拉取各测点历史曲线并在子任务后台线程完成实际数值超标与同值识别（整月分段巡检自动限并发保护慢接口）
            let defaultBizID = Net.shared.bizid
            let totalWork = max(1, targetPoints.count)
            var completedWork = 0

            if !targetPoints.isEmpty {
                let concurrency = min(silentBackground ? 1 : 6, targetPoints.count)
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
                        let bizIDs: [String] = !pt.plantID.isEmpty ? [pt.plantID] : (defaultBizID.isEmpty ? [] : [defaultBizID])
                        let plantFlowUpper = config.effectiveOutflowFlowUpperLimit(forPlantID: pt.plantID)
                        let shouldPace = silentBackground && idx > 0
                        nextIdx += 1
                        group.addTask(priority: silentBackground ? .utility : .userInitiated) {
                            do {
                                if shouldPace {
                                    try await Task.sleep(nanoseconds: 250_000_000)
                                }
                                // 出水 pH 起始多拉 1 小时历史数据，确保窗口首小时也能精准计算自然整点小时均值
                                let fetchWindow: DateInterval = SCADALimitPresets.isPHName(pt.name)
                                    ? DateInterval(start: window.start.addingTimeInterval(-3600), end: window.end)
                                    : window
                                // 小时频次水质分析仪（COD/氨氮/TN/TP）整月仅 ~720 条，32 天单次直拉免拆分；pH 16 天，高频流量 7 天
                                let chunkDays: Int = DataAnomalyDetector.isFlowPoint(pt.name)
                                    ? 7
                                    : (SCADALimitPresets.isPHName(pt.name) ? 16 : 32)
                                // 批量历史扫描统一走独立后台连接池（background: true），绝不挤占首页/板块/巡检/监控的主交互连接池
                                let list = try await PointHistoryScreen.fetchSeries(
                                    pointID: pt.id,
                                    bizIDs: bizIDs,
                                    window: fetchWindow,
                                    background: true,
                                    maxChunkDays: chunkDays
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
                            // 按时间正序写入，确保早晚独立事件不互相错配；仅近期（24h 内）未恢复事件触发即时报警
                            for rec in detected.reversed() {
                                let res = upsertReturningRecord(rec, persistImmediately: false)
                                let isRecentOngoing = res.record.isEffectiveReport
                                    && !res.record.isRecovered
                                    && now.timeIntervalSince(res.record.endedAt) <= 24 * 3600
                                switch res.outcome {
                                case .inserted:
                                    inserted += 1
                                    if isRecentOngoing {
                                        newlyDetectedOngoing.append(res.record)
                                    }
                                case .updated:
                                    updated += 1
                                    if isRecentOngoing {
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

            if (inserted > 0 || updated > 0) && sessionEpoch == scanEpoch {
                persistRecords()
            }
            if !newlyDetectedOngoing.isEmpty && !Task.isCancelled && activeScanToken == token && sessionEpoch == scanEpoch {
                triggerOngoingAlarmIfNeeded(newlyDetectedOngoing, now: Date())
            }
            if !abortedForCamera && !Task.isCancelled && activeScanToken == token && sessionEpoch == scanEpoch {
                syncLiveActivity(activePlantID: nil)
                if scannedCount > 0 || firstError == nil {
                    let finishedAt = Date()
                    scanState.lastScanAt = finishedAt
                    for plant in plantsToScan where !failedPlantIDs.contains(plant.id) {
                        lastAutoScanByPlant[plant.id] = finishedAt
                    }
                    if !isAggregate && !failedPlantIDs.contains(plantID) {
                        lastAutoScanByPlant[plantID] = finishedAt
                    }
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

    /// 逐月回溯全年（1月–当月或12月）进出水历史曲线：
    /// - 一次拉取所有目标厂区测点清单，倒序从最近月份逐月回溯至 1 月；
    /// - 每月窗口前后各留 6 小时重叠缓冲，确保跨月连续同值与跨整点 pH 小时均值完整无遗漏；
    /// - 每扫完一个月立即落盘保存，支持随时点击「停止」而不丢失已扫描月份成果。
    func scanPlantYear(
        year: Int,
        plantID: String,
        plantName: String,
        operatorName: String,
        orgUnits: [OrgUnit],
        isAggregate: Bool,
        targetPlantIDs: Set<String>? = nil
    ) async -> ScanOutcome {
        if scanInFlight {
            if !scanState.isScanning {
                cancelScan()
            } else {
                return ScanOutcome(scannedPoints: 0, insertedCount: 0, updatedCount: 0, alarmImportedCount: 0, errorMessage: nil, isCancelled: true)
            }
        }
        guard !plantID.isEmpty || (targetPlantIDs?.isEmpty == false) else {
            return ScanOutcome(scannedPoints: 0, insertedCount: 0, updatedCount: 0, alarmImportedCount: 0, errorMessage: "请先选择具体厂区")
        }

        let token = UUID()
        activeScanToken = token
        scanInFlight = true
        scanState.isScanning = true
        scanState.scanProgressText = "正在读取 \(String(year)) 年全年巡检测点…"
        scanState.scanProgressFraction = 0.04

        let safePlantName = plantName == "正在加载…" ? "" : plantName
        let scanEpoch = sessionEpoch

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
            let cal = DataAnomalyRecord.shanghaiCalendar
            let curYear = cal.component(.year, from: now)
            let curMonth = cal.component(.month, from: now)
            let maxMonth = year < curYear ? 12 : max(1, min(12, curMonth))
            let monthsToScan = Array((1...maxMonth).reversed())

            let flatlineHours = Double(max(1, config.flatlineHours))
            let onlyInOut = config.inflowOutflowOnly
            let skipZeroFlow = config.ignoreZeroFlowFlatline
            let allowedPlants = authorizedPlantIDs

            let plantsToScan: [(id: String, name: String)] = {
                if let targetPlantIDs, !targetPlantIDs.isEmpty {
                    let leaf = orgUnits.filter(\.isPlant).map { ($0.id, $0.name) }
                    var seen = Set<String>()
                    var out: [(id: String, name: String)] = []
                    for item in leaf where targetPlantIDs.contains(item.0) && (allowedPlants == nil || allowedPlants?.contains(item.0) == true) {
                        if seen.insert(item.0).inserted { out.append(item) }
                    }
                    if !out.isEmpty { return out }
                }
                if !isAggregate {
                    if let allowedPlants, !allowedPlants.contains(plantID) { return [] }
                    return [(plantID, safePlantName)]
                }
                let leaf = orgUnits.filter(\.isPlant).map { ($0.id, $0.name) }
                let filtered = leaf.filter { allowedPlants == nil || allowedPlants?.contains($0.0) == true }
                if !filtered.isEmpty { return filtered }
                if !plantID.isEmpty, allowedPlants == nil || allowedPlants?.contains(plantID) == true {
                    return [(plantID, safePlantName)]
                }
                return []
            }()

            if plantsToScan.isEmpty {
                return ScanOutcome(scannedPoints: 0, insertedCount: 0, updatedCount: 0, alarmImportedCount: 0, errorMessage: "未找到可扫描的授权厂区")
            }

            var targetPoints: [(plantID: String, plantName: String, id: String, name: String, unit: String, customLimit: SCADALimitRange?)] = []
            var firstError: String?
            let yearDiscoveryConcurrency = min(6, plantsToScan.count)
            var nextYearPlantIdx = 0
            var yearDiscoveredCount = 0
            await withTaskGroup(of: (String, String, Result<[HomePlantReadings.Category: [HomePlantReadings.Reading]], Error>).self) { group in
                @MainActor func enqueueYearPlant() {
                    guard !Task.isCancelled, activeScanToken == token, nextYearPlantIdx < plantsToScan.count else { return }
                    let plant = plantsToScan[nextYearPlantIdx]
                    nextYearPlantIdx += 1
                    group.addTask(priority: .userInitiated) {
                        do {
                            let grouped = try await HomePlantReadings.fetchOrCached(unit: plant.id, maxAge: 600, background: true)
                            return (plant.id, plant.name, .success(grouped))
                        } catch {
                            return (plant.id, plant.name, .failure(error))
                        }
                    }
                }
                for _ in 0..<yearDiscoveryConcurrency { enqueueYearPlant() }
                for await (pid, pname, res) in group {
                    if Task.isCancelled || activeScanToken != token {
                        group.cancelAll()
                        break
                    }
                    yearDiscoveredCount += 1
                    if plantsToScan.count > 1 {
                        scanState.scanProgressText = "正在读取测点（\(yearDiscoveredCount)/\(plantsToScan.count)）· \(pname)"
                    }
                    switch res {
                    case .success(let grouped):
                        var candidates: [HomePlantReadings.Reading] = grouped[.quality] ?? []
                        candidates.append(contentsOf: grouped[.flow] ?? [])
                        candidates.append(contentsOf: grouped[.instrument] ?? [])
                        var seenIDs = Set<String>()
                        for row in candidates where !row.digital && !row.pointId.isEmpty {
                            guard seenIDs.insert(row.pointId).inserted else { continue }
                            if DataAnomalyDetector.isCumulativeFlowName(row.name) { continue }
                            let unitStr = PlantReadingValue.splitNumberAndUnit(PlantReadingValue.displayValue(row.value)).unit
                            if DataAnomalyDetector.isFlowPoint(row.name) && DataAnomalyDetector.isCumulativeVolumeUnit(unitStr) { continue }
                            if onlyInOut && !DataAnomalyDetector.isInflowOutflowMonitoredPoint(row.name, unitText: unitStr) { continue }
                            if DataAnomalyDetector.isInflowPoint(row.name) && !DataAnomalyDetector.isInflowOutflowMonitoredPoint(row.name, unitText: unitStr) { continue }
                            let custom = limitStore.limit(forPointID: row.pointId, name: row.name)
                            targetPoints.append((pid, pname, row.pointId, row.name, unitStr, custom))
                        }
                    case .failure(let error):
                        if !(error is CancellationError) && firstError == nil {
                            firstError = error.localizedDescription
                        }
                    }
                    enqueueYearPlant()
                }
            }

            if Task.isCancelled || activeScanToken != token {
                return ScanOutcome(scannedPoints: 0, insertedCount: 0, updatedCount: 0, alarmImportedCount: 0, errorMessage: nil, isCancelled: true)
            }
            guard !targetPoints.isEmpty else {
                return ScanOutcome(scannedPoints: 0, insertedCount: 0, updatedCount: 0, alarmImportedCount: 0, errorMessage: firstError ?? "未发现可扫描的进出水测点")
            }

            let defaultBizID = Net.shared.bizid
            let totalJobs = max(1, monthsToScan.count * targetPoints.count)
            var completedJobs = 0
            var totalInserted = 0
            var totalUpdated = 0
            var totalScannedPoints = 0
            let yearPrefix = "\(year)-"

            let currentMonthKey = DataAnomalyRecord.monthKey(for: now)
            var sigByPlant: [String: String] = [:]
            for pt in targetPoints where !pt.plantID.isEmpty && sigByPlant[pt.plantID] == nil {
                sigByPlant[pt.plantID] = scanSignature(forPlantID: pt.plantID)
            }

            for (mIdx, monthNum) in monthsToScan.enumerated() {
                if Task.isCancelled || activeScanToken != token || sessionEpoch != scanEpoch { break }
                let mk = String(format: "%04d-%02d", year, monthNum)
                let isPastMonth = mk < currentMonthKey
                let monthPoints: [(plantID: String, plantName: String, id: String, name: String, unit: String, customLimit: SCADALimitRange?)] = isPastMonth
                    ? targetPoints.filter {
                        guard let sig = sigByPlant[$0.plantID] else { return true }
                        return completedPastMonthSignatures["\($0.plantID)|\(mk)"] != sig
                    }
                    : targetPoints
                if monthPoints.isEmpty {
                    completedJobs += targetPoints.count
                    scanState.scanProgressFraction = min(0.98, 0.05 + 0.93 * (Double(completedJobs) / Double(totalJobs)))
                    scanState.scanProgressText = "已跳过已扫历史月 \(String(year))年\(monthNum)月（\(mIdx + 1)/\(monthsToScan.count)月）"
                    continue
                }
                completedJobs += (targetPoints.count - monthPoints.count)

                let baseWin = DataAnomalyScanRange.monthWindow(forMonthKey: mk, now: now)
                // 前后各留 6 小时缓冲，确保跨月连续同值与跨整点 pH 小时均值核算精准
                let paddedStart = baseWin.start.addingTimeInterval(-6 * 3600)
                let paddedEnd = min(now, baseWin.end.addingTimeInterval(6 * 3600))
                let monthWindow = DateInterval(start: paddedStart, end: max(paddedStart.addingTimeInterval(3600), paddedEnd))

                var monthInserted = 0
                var monthUpdated = 0
                var monthFailedPlants = Set<String>()
                let concurrency = min(6, monthPoints.count)
                var nextIdx = 0

                await withTaskGroup(of: (String, String, Result<[DataAnomalyRecord], Error>).self) { group in
                    @MainActor func enqueueNext() {
                        guard !Task.isCancelled, activeScanToken == token, nextIdx < monthPoints.count else { return }
                        let pt = monthPoints[nextIdx]
                        nextIdx += 1
                        let bizIDs: [String] = !pt.plantID.isEmpty ? [pt.plantID] : (defaultBizID.isEmpty ? [] : [defaultBizID])
                        let plantFlowUpper = config.effectiveOutflowFlowUpperLimit(forPlantID: pt.plantID)
                        let chunkDays: Int = DataAnomalyDetector.isFlowPoint(pt.name)
                            ? 7
                            : (SCADALimitPresets.isPHName(pt.name) ? 16 : 32)
                        group.addTask(priority: .userInitiated) {
                            do {
                                // 全年扫描走独立后台连接池（background: true）+ 4 路控并发，既防压垮水厂后台也不阻塞其他页面加载
                                let list = try await PointHistoryScreen.fetchSeries(
                                    pointID: pt.id,
                                    bizIDs: bizIDs,
                                    window: monthWindow,
                                    background: true,
                                    maxChunkDays: chunkDays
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
                                return (pt.plantID, pt.name, .success(detected))
                            } catch {
                                return (pt.plantID, pt.name, .failure(error))
                            }
                        }
                    }

                    for _ in 0..<concurrency { enqueueNext() }

                    for await (pid, ptName, res) in group {
                        if Task.isCancelled || activeScanToken != token || sessionEpoch != scanEpoch {
                            group.cancelAll()
                            break
                        }
                        completedJobs += 1
                        scanState.scanProgressFraction = min(0.98, 0.05 + 0.93 * (Double(completedJobs) / Double(totalJobs)))
                        scanState.scanProgressText = "正在扫描 \(String(year))年\(monthNum)月（\(mIdx + 1)/\(monthsToScan.count)月）· \(ptName)"

                        switch res {
                        case .success(let detected):
                            totalScannedPoints += 1
                            for rec in detected.reversed() where rec.monthKey.hasPrefix(yearPrefix) {
                                let up = upsertReturningRecord(rec, persistImmediately: false)
                                switch up.outcome {
                                case .inserted: monthInserted += 1
                                case .updated: monthUpdated += 1
                                case .unchanged: break
                                }
                            }
                        case .failure(let err):
                            monthFailedPlants.insert(pid)
                            if firstError == nil && !(err is CancellationError) {
                                firstError = err.localizedDescription
                            }
                        }
                        enqueueNext()
                    }
                }
                if isPastMonth && !Task.isCancelled && activeScanToken == token && sessionEpoch == scanEpoch {
                    let scannedPlantIDs = Set(monthPoints.map(\.plantID))
                    var addedMonthCache = false
                    for pid in scannedPlantIDs where !pid.isEmpty && !monthFailedPlants.contains(pid) {
                        if let sig = sigByPlant[pid], completedPastMonthSignatures["\(pid)|\(mk)"] != sig {
                            completedPastMonthSignatures["\(pid)|\(mk)"] = sig
                            addedMonthCache = true
                        }
                    }
                    if addedMonthCache {
                        persistScannedMonths()
                    }
                }

                totalInserted += monthInserted
                totalUpdated += monthUpdated
                if (monthInserted > 0 || monthUpdated > 0) && sessionEpoch == scanEpoch {
                    persistRecords()
                }
            }

            if !Task.isCancelled && activeScanToken == token && sessionEpoch == scanEpoch {
                syncLiveActivity(activePlantID: nil)
                let finishedAt = Date()
                scanState.lastScanAt = finishedAt
                for plant in plantsToScan {
                    lastAutoScanByPlant[plant.id] = finishedAt
                }
                persistConfig()
            }

            let wasStopped = Task.isCancelled || activeScanToken != token
            return ScanOutcome(
                scannedPoints: totalScannedPoints,
                insertedCount: totalInserted,
                updatedCount: totalUpdated,
                alarmImportedCount: 0,
                errorMessage: totalScannedPoints == 0 ? firstError : nil,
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
        formatLeaderBriefListText(monthKey: monthKey, plantIDs: plantID.map { [$0] }, plantLabel: plantLabel)
    }

    func formatLeaderBriefListText(monthKey: String, plantIDs: Set<String>?, plantLabel: String) -> String {
        let items = records(forMonth: monthKey, plantIDs: plantIDs)
            .filter(\.isEffectiveReport)
            .sorted { $0.startedAt < $1.startedAt }
        if items.isEmpty {
            let plantPart = (plantLabel.isEmpty || plantLabel == "全部厂区") ? "" : " \(plantLabel)"
            return "\(DataAnomalyRecord.monthTitle(for: monthKey))\(plantPart) 无数据超标或同值异常"
        }
        let distinctPlants = Set(items.compactMap { $0.plantName.isEmpty ? nil : $0.plantName })
        let showPlantPrefix = ((plantIDs == nil || (plantIDs?.count ?? 0) > 1) && distinctPlants.count > 1)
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
        formatMonthlyReportText(monthKey: monthKey, plantIDs: plantID.map { [$0] }, plantLabel: plantLabel)
    }

    func formatMonthlyReportText(monthKey: String, plantIDs: Set<String>?, plantLabel: String) -> String {
        let summary = monthlySummary(monthKey: monthKey, plantIDs: plantIDs)
        let items = records(forMonth: monthKey, plantIDs: plantIDs).filter(\.isEffectiveReport)
        let title = DataAnomalyRecord.monthTitle(for: monthKey)
        let showPlantPrefix = (plantIDs == nil || (plantIDs?.count ?? 0) > 1)
        var lines: [String] = []
        lines.append("【\(title) \(plantLabel) 数据异常统计报告】")
        lines.append("有效异常报告总计：\(summary.effectiveTotal) 份（数据同值 \(summary.flatlineCount) 份｜数据超标 \(summary.exceedanceCount) 份\(summary.manualCount > 0 ? "｜手工补录 \(summary.manualCount) 份" : "")）")
        let ongoingPart = summary.ongoingCount > 0 ? "｜未恢复 \(summary.ongoingCount) 份" : ""
        let phPart = summary.phExemptCount > 0 ? "｜pH均值达标免报 \(summary.phExemptCount) 条" : ""
        lines.append("处理进度：已确认 \(summary.confirmedCount) 份｜待核实 \(summary.pendingCount) 份\(ongoingPart)\(phPart)\(summary.falsePositiveCount > 0 ? "（另已排除误报 \(summary.falsePositiveCount) 份）" : "")")
        if !summary.topPoints.isEmpty {
            let topLine = summary.topPoints.prefix(4).map { "\($0.name)（\($0.count)次）" }.joined(separator: "、")
            lines.append("高频异常测点：\(topLine)")
        }
        if !items.isEmpty {
            lines.append("—— 异常与恢复明细（共 \(items.count) 份）——")
            for (idx, r) in items.enumerated() {
                let plantPrefix = showPlantPrefix && !r.plantName.isEmpty ? "[\(r.plantName)] " : ""
                lines.append("\(idx + 1). \(plantPrefix)\(r.leaderDetailText)")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// 格式化年度异常报告精简汇报清单（供领导/本厂一键发微信）
    func formatYearlyLeaderBriefText(year: Int, plantID: String?, plantLabel: String) -> String {
        formatYearlyLeaderBriefText(year: year, plantIDs: plantID.map { [$0] }, plantLabel: plantLabel)
    }

    func formatYearlyLeaderBriefText(year: Int, plantIDs: Set<String>?, plantLabel: String) -> String {
        let items = records(forYear: year, plantIDs: plantIDs)
            .filter(\.isEffectiveReport)
            .sorted { $0.startedAt < $1.startedAt }
        if items.isEmpty {
            let plantPart = (plantLabel.isEmpty || plantLabel == "全部厂区") ? "" : " \(plantLabel)"
            return "\(year)年\(plantPart) 无数据超标或同值异常"
        }
        let distinctPlants = Set(items.compactMap { $0.plantName.isEmpty ? nil : $0.plantName })
        let showPlantPrefix = ((plantIDs == nil || (plantIDs?.count ?? 0) > 1) && distinctPlants.count > 1)
        return items.enumerated().map { idx, r in
            let prefix = (showPlantPrefix && !r.plantName.isEmpty) ? "[\(r.plantName)] " : ""
            return "\(idx + 1). \(prefix)\(r.leaderBriefText)"
        }.joined(separator: "\n")
    }

    /// 格式化年度异常报告纯文字汇总（领导权限自动带各厂排名与各月榜首厂区）
    func formatYearlyReportText(year: Int, plantID: String?, plantLabel: String, includePlantRanking: Bool) -> String {
        formatYearlyReportText(year: year, plantIDs: plantID.map { [$0] }, plantLabel: plantLabel, includePlantRanking: includePlantRanking)
    }

    func formatYearlyReportText(year: Int, plantIDs: Set<String>?, plantLabel: String, includePlantRanking: Bool) -> String {
        let summary = yearlySummary(year: year, plantIDs: plantIDs)
        let items = records(forYear: year, plantIDs: plantIDs)
            .filter(\.isEffectiveReport)
            .sorted { $0.startedAt < $1.startedAt }
        let isMultiPlantScope = (plantIDs == nil || (plantIDs?.count ?? 0) > 1)
        var lines: [String] = []
        lines.append("【\(year)年 \(plantLabel) 数据异常年度统计报告】")
        lines.append("全年有效报告总计：\(summary.effectiveTotal) 份（数据超标 \(summary.exceedanceCount) 份｜数据同值 \(summary.flatlineCount) 份\(summary.manualCount > 0 ? "｜手工补录 \(summary.manualCount) 份" : "")）")
        let ongoingPart = summary.ongoingCount > 0 ? "｜未恢复 \(summary.ongoingCount) 份" : ""
        let phPart = summary.phExemptCount > 0 ? "｜pH均值达标免报 \(summary.phExemptCount) 条" : ""
        lines.append("处理进度：已确认 \(summary.confirmedCount) 份｜待核实 \(summary.pendingCount) 份\(ongoingPart)\(phPart)\(summary.falsePositiveCount > 0 ? "（另已排除误报 \(summary.falsePositiveCount) 份）" : "")")
        if includePlantRanking && isMultiPlantScope && !summary.plantRanking.isEmpty {
            lines.append("—— \(year)年各厂异常排名 ——")
            for (idx, p) in summary.plantRanking.enumerated() {
                lines.append("第\(idx + 1)名 \(p.plantName)：\(p.total) 份（超标 \(p.exceedanceCount)｜同值 \(p.flatlineCount)）")
            }
        }
        let activeMonths = summary.monthlyItems.filter { $0.total > 0 }
        if !activeMonths.isEmpty {
            lines.append("—— 各月统计 ——")
            for m in activeMonths {
                if includePlantRanking && isMultiPlantScope, let topName = m.topPlantName, m.topPlantCount > 0 {
                    lines.append("\(m.month)月：共 \(m.total) 份（最多：\(topName) \(m.topPlantCount) 份）")
                } else {
                    lines.append("\(m.month)月：\(m.total) 份（超标 \(m.exceedanceCount)｜同值 \(m.flatlineCount)）")
                }
            }
        }
        if !summary.topPoints.isEmpty {
            let topLine = summary.topPoints.prefix(4).map { "\($0.name)（\($0.count)次）" }.joined(separator: "、")
            lines.append("全年高频异常测点：\(topLine)")
        }
        if !items.isEmpty {
            lines.append("—— 全年明细（共 \(items.count) 份）——")
            for (idx, r) in items.enumerated() {
                let plantPrefix = isMultiPlantScope && !r.plantName.isEmpty ? "[\(r.plantName)] " : ""
                lines.append("\(idx + 1). \(plantPrefix)\(r.leaderDetailText)")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// 格式化排名统计分析报告（支持全厂与分板块导出发微信群）
    func formatRankingReportText(periodTitle: String, scopeLabel: String, analytics: RankingAnalytics) -> String {
        var lines: [String] = []
        lines.append("【\(periodTitle) \(scopeLabel) 异常排名统计】")
        lines.append("有效异常总计：\(analytics.effectiveTotal) 份（超标 \(analytics.exceedanceCount) 份｜同值 \(analytics.flatlineCount) 份\(analytics.ongoingCount > 0 ? "｜未恢复 \(analytics.ongoingCount) 份" : "")）")
        lines.append("涉异常厂区：\(analytics.affectedPlantCount)/\(analytics.totalPlantsInScope) 座（零异常达标 \(analytics.zeroAnomalyPlants.count) 座）")
        if !analytics.sectorBreakdown.isEmpty {
            lines.append("—— 各板块对比 ——")
            for sec in analytics.sectorBreakdown {
                let pct = Int((sec.shareRatio * 100).rounded())
                let topPart = sec.topPlantName.isEmpty ? "" : "，最多：\(sec.topPlantName)(\(sec.topPlantCount)份)"
                lines.append("\(sec.name)：\(sec.totalReports) 份（占\(pct)%｜超标\(sec.exceedanceCount)｜同值\(sec.flatlineCount)｜涉\(sec.affectedPlants)/\(sec.totalPlants)厂\(topPart)）")
            }
        }
        if !analytics.metricBreakdown.isEmpty {
            let topMetrics = analytics.metricBreakdown.prefix(5).map { "\($0.name)(\($0.total)份)" }.joined(separator: "、")
            lines.append("高发异常指标：\(topMetrics)")
        }
        if !analytics.plantRanking.isEmpty {
            lines.append("—— 各厂异常排行 ——")
            for (idx, p) in analytics.plantRanking.enumerated() {
                let secTag = p.sectorName.isEmpty ? "" : "[\(p.sectorName)]"
                let cause = p.topPointName.isEmpty ? "" : "｜主因:\(p.topPointName)(\(p.topPointCount))"
                lines.append("第\(idx + 1)名 \(secTag)\(p.plantName)：\(p.total) 份（超标\(p.exceedanceCount)｜同值\(p.flatlineCount)\(cause)）")
            }
        }
        if !analytics.zeroAnomalyPlants.isEmpty {
            let names = analytics.zeroAnomalyPlants.map(\.name).joined(separator: "、")
            lines.append("零异常达标厂区（\(analytics.zeroAnomalyPlants.count)座）：\(names)")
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

        if !activeAccountKey.isEmpty {
            let acctKey = activeAccountKey
            let root = rootDirectory
            var grouped: [String: [DataAnomalyRecord]] = [:]
            for rec in snapshot {
                let pid = rec.plantID.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !pid.isEmpty else { continue }
                if let allowed = authorizedPlantIDs, !allowed.contains(pid) { continue }
                let fileName = Self.plantFileName(for: pid)
                grouped[fileName, default: []].append(rec)
            }
            for (fileName, list) in grouped where list.count > 2000 {
                grouped[fileName] = Array(list.prefix(2000))
            }
            let currentFiles = Set(grouped.keys)
            let deletableFiles: Set<String> = {
                guard let allowed = authorizedPlantIDs else { return activePlantFileNamesOnDisk }
                return Set(allowed.intersection(loadedPlantIDsInSession).map(Self.plantFileName(for:)))
            }()
            let removedFiles = activePlantFileNamesOnDisk.intersection(deletableFiles).subtracting(currentFiles)
            activePlantFileNamesOnDisk.subtract(removedFiles)
            activePlantFileNamesOnDisk.formUnion(currentFiles)
            let groupedCopy = grouped
            ioQueue.async {
                let fm = FileManager.default
                let plantsDir = Self.accountDirectoryURL(root: root, accountKey: acctKey)
                    .appendingPathComponent("plants", isDirectory: true)
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                if !groupedCopy.isEmpty {
                    try? fm.createDirectory(at: plantsDir, withIntermediateDirectories: true)
                }
                for (fileName, list) in groupedCopy {
                    guard let data = try? encoder.encode(list) else { continue }
                    let fileURL = plantsDir.appendingPathComponent(fileName)
                    try? data.write(to: fileURL, options: .atomic)
                }
                for doomed in removedFiles {
                    try? fm.removeItem(at: plantsDir.appendingPathComponent(doomed))
                }
            }
            return
        }

        guard isIsolatedTestInstance else { return }
        let url = legacyRecordsFileURL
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
        guard !suppressConfigPersist else { return }
        var snapshot = config
        snapshot.lastAutoScanByPlant = lastAutoScanByPlant
        let url: URL
        if !activeAccountKey.isEmpty {
            url = Self.accountDirectoryURL(root: rootDirectory, accountKey: activeAccountKey)
                .appendingPathComponent("config_v1.json")
        } else if isIsolatedTestInstance {
            url = legacyConfigFileURL
        } else {
            return
        }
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

// MARK: - 数据异常巡检时段（支持近24小时 / 近72小时 / 近7天 / 本月整月）

enum DataAnomalyScanRange: String, CaseIterable, Identifiable {
    case hours24 = "24h"
    case hours72 = "72h"
    case days7 = "7d"
    case selectedMonth = "month"

    var id: String { rawValue }

    func chipTitle(selectedMonthKey: String, currentMonthKey: String) -> String {
        switch self {
        case .hours24: return "近24小时"
        case .hours72: return "近72小时"
        case .days7: return "近7天"
        case .selectedMonth:
            if selectedMonthKey == currentMonthKey { return "本月异常" }
            let parts = selectedMonthKey.split(separator: "-")
            if parts.count == 2, let m = Int(parts[1]) { return "\(m)月整月" }
            return "本月异常"
        }
    }

    func actionButtonTitle(selectedMonthKey: String, currentMonthKey: String) -> String {
        switch self {
        case .selectedMonth:
            if selectedMonthKey == currentMonthKey { return "巡检本月" }
            let parts = selectedMonthKey.split(separator: "-")
            if parts.count == 2, let m = Int(parts[1]) { return "巡检\(m)月" }
            return "巡检本月"
        case .hours24, .hours72, .days7:
            return "开始巡检"
        }
    }

    func resultLabel(selectedMonthKey: String, currentMonthKey: String) -> String {
        switch self {
        case .hours24: return "近 24 小时"
        case .hours72: return "近 72 小时"
        case .days7: return "近 7 天"
        case .selectedMonth:
            return selectedMonthKey == currentMonthKey
                ? "本月"
                : DataAnomalyRecord.monthTitle(for: selectedMonthKey)
        }
    }

    func makeWindow(selectedMonthKey: String, now: Date = Date()) -> DateInterval {
        switch self {
        case .hours24:
            return DateInterval(start: now.addingTimeInterval(-24 * 3600), end: now)
        case .hours72:
            return DateInterval(start: now.addingTimeInterval(-72 * 3600), end: now)
        case .days7:
            return DateInterval(start: now.addingTimeInterval(-168 * 3600), end: now)
        case .selectedMonth:
            return Self.monthWindow(forMonthKey: selectedMonthKey, now: now)
        }
    }

    static func monthWindow(forMonthKey monthKey: String, now: Date = Date()) -> DateInterval {
        let cal = DateRangeBar.calendar
        let parts = monthKey.split(separator: "-")
        if parts.count == 2, let y = Int(parts[0]), let m = Int(parts[1]) {
            var comps = DateComponents()
            comps.year = y
            comps.month = m
            comps.day = 1
            comps.hour = 0
            comps.minute = 0
            comps.second = 0
            if let startOfMonth = cal.date(from: comps),
               let nextMonth = cal.date(byAdding: .month, value: 1, to: startOfMonth) {
                let monthEnd = nextMonth.addingTimeInterval(-1)
                let clampedEnd = min(now, monthEnd)
                if clampedEnd > startOfMonth {
                    return DateInterval(start: startOfMonth, end: clampedEnd)
                }
                return DateInterval(start: startOfMonth, end: startOfMonth.addingTimeInterval(3600))
            }
        }
        let startOfCurrent = cal.date(from: cal.dateComponents([.year, .month], from: now)) ?? now.addingTimeInterval(-24 * 3600)
        return DateInterval(start: startOfCurrent, end: max(startOfCurrent.addingTimeInterval(3600), now))
    }
}

// MARK: - 数据异常检测与月度报告主界面

struct DataAnomalyScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var store = DataAnomalyStore.shared

    @Namespace private var periodTabNS
    @Namespace private var rankingModeNS
    @State private var reportPeriod: ReportPeriod = .month
    @State private var selectedMonthKey: String = DataAnomalyRecord.monthKey(for: Date())
    @State private var scopeSelection: ScopeSelection = .all
    @State private var filterTag: FilterTag = .all
    @State private var pointNameFilter: String? = nil
    @State private var selectedScanRange: DataAnomalyScanRange = .hours72
    @State private var rankingIsYearly: Bool = false
    @State private var rankingSectorID: String? = nil // nil = 全部厂区
    @State private var rankingSort: RankingSort = .total
    @State private var showAllRankedPlants: Bool = false
    @State private var showZeroAnomalyPlants: Bool = false
    @State private var showPHExemptSection: Bool = false
    @State private var activeSheet: ActiveSheet?
    @State private var pendingEditAction: (() -> Void)?
    @State private var pendingDelete: DataAnomalyRecord?
    @State private var pendingSameDayMerge: DataAnomalyRecord?
    @State private var confirmLargeYearScan: Bool = false
    @State private var selectedPointHistory: HistoryTarget?

    private enum ReportPeriod: String, Identifiable {
        case month = "本月报告"
        case year = "今年报告"
        case ranking = "排名统计"
        var id: String { rawValue }
    }

    fileprivate enum ScopeSelection: Equatable {
        case all
        case sector(String)
        case plant(String)
    }

    fileprivate struct ScopePickerSnapshot: Equatable {
        struct PlantEntry: Identifiable, Equatable {
            let id: String
            let name: String
        }
        struct SectorEntry: Identifiable, Equatable {
            let id: String
            let name: String
            let plants: [PlantEntry]
        }
        let sectors: [SectorEntry]
        let plants: [PlantEntry]
        let current: ScopeSelection
    }

    private enum RankingSort: String, CaseIterable, Identifiable {
        case total = "总份数"
        case exceedance = "按超标"
        case flatline = "按同值"
        case ongoing = "未恢复"
        var id: String { rawValue }
    }

    private static var chartCurveSymbol: String {
        if #available(iOS 16.0, *) { return "chart.xyaxis.line" }
        return "chart.line.uptrend.xyaxis"
    }

    private enum FilterTag: String, CaseIterable, Identifiable {
        case all = "全部"
        case ongoing = "未恢复"
        case exceedance = "数据超标"
        case flatline = "数据同值"
        case phExempt = "pH免报"
        case pending = "待核实"
        case excluded = "已排除"
        var id: String { rawValue }
    }

    private enum ActiveSheet: Identifiable {
        case addManual
        case settings
        case edit(DataAnomalyRecord)
        var id: String {
            switch self {
            case .addManual: return "add"
            case .settings: return "settings"
            case .edit(let r): return "edit-\(r.id)"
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

    private var canViewMultiplePlants: Bool {
        app.isMultiPlantLeader || store.isMultiPlantLeader || plantFilterOptions.count > 1
    }

    private var availablePeriods: [ReportPeriod] {
        canViewMultiplePlants ? [.month, .year, .ranking] : [.month, .year]
    }

    private var activePeriod: ReportPeriod {
        if reportPeriod == .ranking && !canViewMultiplePlants { return .month }
        return reportPeriod
    }

    private var sectors: [OrgUnit.SectorGroup] {
        guard canViewMultiplePlants else { return [] }
        return OrgUnit.extractSectors(from: app.orgUnits, allowedPlantIDs: store.authorizedPlantIDs)
    }

    private var sectorShortByPlantID: [String: String] {
        var map: [String: String] = [:]
        for sec in sectors {
            for pid in sec.plantIDs {
                map[pid] = sec.shortName
            }
        }
        return map
    }

    private var singleAuthorizedPlantID: String? {
        if let firstPlant = app.plants.first(where: { !$0.id.isEmpty })?.id {
            return firstPlant
        }
        if !app.isAggregateUnit && !app.unit.isEmpty {
            return app.unit
        }
        if let onlyAuthorized = store.authorizedPlantIDs?.first, !onlyAuthorized.isEmpty {
            return onlyAuthorized
        }
        return app.unit.isEmpty ? nil : app.unit
    }

    /// 当前「本月报告 / 今年报告」生效的厂区集合（nil 表示全部授权厂区）
    private var effectiveScopePlantIDs: Set<String>? {
        if !canViewMultiplePlants {
            return singleAuthorizedPlantID.map { [$0] }
        }
        switch scopeSelection {
        case .all:
            return nil
        case .sector(let sid):
            if let sec = sectors.first(where: { $0.id == sid }), !sec.plantIDs.isEmpty {
                return sec.plantIDs
            }
            return nil
        case .plant(let pid):
            if !pid.isEmpty && plantFilterOptions.contains(where: { $0.id == pid }) {
                return [pid]
            }
            return nil
        }
    }

    private var singleSelectedPlantID: String? {
        if !canViewMultiplePlants {
            return singleAuthorizedPlantID
        }
        if case .plant(let pid) = scopeSelection, !pid.isEmpty,
           plantFilterOptions.contains(where: { $0.id == pid }) {
            return pid
        }
        return nil
    }

    private var activeSectorSelected: OrgUnit.SectorGroup? {
        if case .sector(let sid) = scopeSelection {
            return sectors.first(where: { $0.id == sid })
        }
        return nil
    }

    private var activeScopeLabel: String {
        if !canViewMultiplePlants {
            return plantDisplayName(for: singleAuthorizedPlantID ?? "")
        }
        switch scopeSelection {
        case .all:
            return "全部厂区"
        case .sector(let sid):
            if let sec = sectors.first(where: { $0.id == sid }) {
                return sec.shortName.isEmpty ? sec.name : "\(sec.shortName)板块"
            }
            return "全部厂区"
        case .plant(let pid):
            if plantFilterOptions.contains(where: { $0.id == pid }) {
                return plantDisplayName(for: pid)
            }
            return "全部厂区"
        }
    }

    private var activeScopeFullName: String {
        if !canViewMultiplePlants {
            return plantDisplayName(for: singleAuthorizedPlantID ?? "")
        }
        switch scopeSelection {
        case .all:
            return plantFilterOptions.count > 1 ? "全部厂区（\(plantFilterOptions.count) 厂）" : "全部厂区"
        case .sector(let sid):
            if let sec = sectors.first(where: { $0.id == sid }) {
                return "\(sec.name)（\(sec.plantIDs.count) 厂）"
            }
            return "全部厂区"
        case .plant(let pid):
            if plantFilterOptions.contains(where: { $0.id == pid }) {
                return plantDisplayName(for: pid)
            }
            return "全部厂区"
        }
    }

    private func plantDisplayName(for id: String) -> String {
        if !id.isEmpty {
            if let org = app.orgUnits.first(where: { $0.id == id }), !org.name.isEmpty { return org.name }
            if let p = app.plants.first(where: { $0.id == id }), !p.name.isEmpty { return p.name }
            if let saved = store.availablePlants.first(where: { $0.id == id }), !saved.name.isEmpty { return saved.name }
            if app.unit == id && app.unitName != "正在加载…" && !app.unitName.isEmpty { return app.unitName }
        }
        return "本厂"
    }

    private var selectedYear: Int {
        Int(selectedMonthKey.prefix(4)) ?? store.currentYear
    }

    private var periodRecords: [DataAnomalyRecord] {
        switch activePeriod {
        case .month:
            return store.records(forMonth: selectedMonthKey, plantIDs: effectiveScopePlantIDs)
        case .year:
            return store.records(forYear: selectedYear, plantIDs: effectiveScopePlantIDs)
        case .ranking:
            return []
        }
    }

    private func matchesPointFilter(_ record: DataAnomalyRecord) -> Bool {
        guard let target = pointNameFilter, !target.isEmpty else { return true }
        let label = record.pointName.isEmpty ? "未命名测点" : record.pointName
        if label == target { return true }
        return DataAnomalyDetector.normalizedPointName(label) == DataAnomalyDetector.normalizedPointName(target)
    }

    private var phExemptRecords: [DataAnomalyRecord] {
        periodRecords.filter { $0.isPHHourlyExempt && matchesPointFilter($0) }
    }

    private var visibleRecords: [DataAnomalyRecord] {
        let base: [DataAnomalyRecord]
        switch filterTag {
        case .all:
            base = periodRecords.filter(\.isEffectiveReport)
        case .ongoing:
            base = store.allOngoingRecords(plantIDs: effectiveScopePlantIDs)
        case .flatline:
            base = periodRecords.filter { $0.isEffectiveReport && $0.kind == .flatline }
        case .exceedance:
            base = periodRecords.filter { $0.isEffectiveReport && $0.kind == .exceedance }
        case .phExempt:
            base = periodRecords.filter(\.isPHHourlyExempt)
        case .pending:
            base = periodRecords.filter { $0.status == .pending && !$0.isPHHourlyExempt }
        case .excluded:
            base = periodRecords.filter { $0.status == .falsePositive }
        }
        guard pointNameFilter != nil else { return base }
        return base.filter(matchesPointFilter)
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

    private func togglePointFilter(_ name: String, scrollProxy: ScrollViewProxy) {
        Haptics.selection()
        let next: String? = (pointNameFilter == name) ? nil : name
        let apply = {
            pointNameFilter = next
            if next != nil && (filterTag == .excluded || filterTag == .phExempt) {
                filterTag = .all
            }
        }
        if reduceMotion {
            apply()
        } else {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.86), apply)
        }
        if next != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                if reduceMotion {
                    scrollProxy.scrollTo("anomaly-records-anchor", anchor: .top)
                } else {
                    withAnimation(.spring(response: 0.36, dampingFraction: 0.88)) {
                        scrollProxy.scrollTo("anomaly-records-anchor", anchor: .top)
                    }
                }
            }
        }
    }

    private func jumpFromRankingToPlant(_ plantID: String, scrollProxy: ScrollViewProxy) {
        guard !plantID.isEmpty else { return }
        Haptics.selection()
        let targetPeriod: ReportPeriod = rankingIsYearly ? .year : .month
        let apply = {
            scopeSelection = .plant(plantID)
            pointNameFilter = nil
            filterTag = .all
            reportPeriod = targetPeriod
        }
        if reduceMotion {
            apply()
        } else {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.86), apply)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            scrollProxy.scrollTo("anomaly-top-anchor", anchor: .top)
        }
    }

    private func jumpFromRankingToMetric(_ metricName: String, scrollProxy: ScrollViewProxy) {
        Haptics.selection()
        let targetPeriod: ReportPeriod = rankingIsYearly ? .year : .month
        let targetScope: ScopeSelection = {
            if let secID = rankingSectorID { return .sector(secID) }
            return .all
        }()
        let apply = {
            scopeSelection = targetScope
            pointNameFilter = metricName
            filterTag = .all
            reportPeriod = targetPeriod
        }
        if reduceMotion {
            apply()
        } else {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.86), apply)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            if reduceMotion {
                scrollProxy.scrollTo("anomaly-records-anchor", anchor: .top)
            } else {
                withAnimation(.spring(response: 0.36, dampingFraction: 0.88)) {
                    scrollProxy.scrollTo("anomaly-records-anchor", anchor: .top)
                }
            }
        }
    }

    var body: some View {
        let sectorMap = sectorShortByPlantID
        let summary = store.monthlySummary(monthKey: selectedMonthKey, plantIDs: effectiveScopePlantIDs, sectorByPlantID: sectorMap)
        let yearSummary = store.yearlySummary(year: selectedYear, plantIDs: effectiveScopePlantIDs, sectorByPlantID: sectorMap)
        let displayed = visibleRecords
        let phExemptList = phExemptRecords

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

            // 顶部固定控制区（放在 ScrollView 之外：既彻底避免 iOS 26 ScrollView+Menu 跳动，也避免滚动时实时液态玻璃重采闪烁）
            VStack(spacing: 8) {
                reportPeriodSwitcher(yearTotal: yearSummary.effectiveTotal)
                if activePeriod != .ranking {
                    monthAndPlantBar
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 6)
            .background(C.bg)

            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(spacing: 12) {
                        Color.clear
                            .frame(height: 0)
                            .id("anomaly-top-anchor")

                        if activePeriod == .ranking {
                            rankingTabContent(scrollProxy: scrollProxy)
                        } else {
                            // 2. 月度或年度异常报告统计总卡
                            if activePeriod == .month {
                                monthlySummaryCard(summary: summary, scrollProxy: scrollProxy)

                                // 3. 自动记录状态与多时段一键巡检条（支持 24h / 72h / 7天 / 本月整月巡检，支持板块定向巡检）
                                DataAnomalyScanControlCard(
                                    store: store,
                                    scanTargetID: singleSelectedPlantID ?? activeSectorSelected?.id ?? (canViewMultiplePlants ? (plantFilterOptions.first?.id ?? app.unit) : app.unit),
                                    scanTargetName: activeScopeFullName,
                                    selectedMonthKey: selectedMonthKey,
                                    currentMonthKey: store.currentMonthKey,
                                    selectedRange: $selectedScanRange,
                                    onRunScan: { Task { await runScan(range: selectedScanRange) } }
                                )
                            } else {
                                yearlySummaryCard(summary: yearSummary, scrollProxy: scrollProxy)

                                // 3b. 一键扫描全年卡片（逐月回溯，扫完一月即落盘，随时可停止）
                                DataAnomalyYearlyScanCard(
                                    store: store,
                                    year: selectedYear,
                                    currentYear: store.currentYear,
                                    targetName: activeScopeFullName,
                                    disabled: plantFilterOptions.isEmpty && app.unit.isEmpty,
                                    onScanYear: { triggerYearScanWithGuard() }
                                )
                            }

                            // 4. 类型/恢复状态快筛胶囊 + 测点精准筛选提示条
                            VStack(spacing: 8) {
                                filterChipsStrip(
                                    effectiveTotal: activePeriod == .month ? summary.effectiveTotal : yearSummary.effectiveTotal,
                                    exceedanceCount: activePeriod == .month ? summary.exceedanceCount : yearSummary.exceedanceCount,
                                    flatlineCount: activePeriod == .month ? summary.flatlineCount : yearSummary.flatlineCount,
                                    phExemptCount: activePeriod == .month ? summary.phExemptCount : yearSummary.phExemptCount,
                                    pendingCount: activePeriod == .month ? summary.pendingCount : yearSummary.pendingCount,
                                    falsePositiveCount: activePeriod == .month ? summary.falsePositiveCount : yearSummary.falsePositiveCount
                                )

                                if let activePoint = pointNameFilter {
                                    activePointFilterBar(pointName: activePoint, matchCount: displayed.count)
                                }
                            }
                            .id("anomaly-records-anchor")

                            // 5. 异常与恢复报告明细列表
                            if displayed.isEmpty {
                                let hasOnlyPHExempt = (filterTag == .all && !phExemptList.isEmpty)
                                if !hasOnlyPHExempt {
                                    EmptyHint(
                                        text: emptyHintText,
                                        systemImage: filterTag == .excluded || filterTag == .ongoing || filterTag == .phExempt ? "checkmark.circle" : "waveform.path.ecg",
                                        actionTitle: emptyActionTitle,
                                        action: emptyActionClosure
                                    )
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 26)
                                    .elevatedCard(cornerRadius: 14, shadowRadius: 4)
                                }
                            } else {
                                LazyVStack(spacing: 10) {
                                    ForEach(displayed) { record in
                                        recordCard(record)
                                    }
                                }
                            }

                            // 5b. 出水 pH 瞬时异常但自然小时均值达标（6~9）免报透明核验区
                            if filterTag == .all && !phExemptList.isEmpty {
                                phExemptInlineSection(records: phExemptList, autoExpanded: displayed.isEmpty || phExemptList.count <= 3)
                            }
                        }

                        // 永久存档说明脚注
                        HStack(spacing: 5) {
                            Image(systemName: "lock.fill")
                                .font(.caption2)
                            Text(canViewMultiplePlants
                                 ? "各账号与厂区独立分档永久保存（高权限账号可按板块或全部厂区汇总排名）；退出/切换账号或清理缓存均不丢失。"
                                 : "按当前账号与本厂独立永久保存（他厂账号完全隔离不可见）；退出/切换账号或清理缓存均不丢失。")
                                .font(.caption2)
                        }
                        .foregroundStyle(C.sub)
                        .padding(.top, 2)
                        .padding(.bottom, 16)
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                }
                .clipped()
                .softScrollEdges(.bottom)
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .onAppear {
            app.syncAuthorizedAnomalyPlants()
            if app.orgUnits.isEmpty && app.plants.isEmpty {
                Task { await app.loadPlants() }
            }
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
        .push(item: $activeSheet) { sheet in
            switch sheet {
            case .addManual:
                let defaultPID = singleSelectedPlantID ?? activeSectorSelected?.plants.first?.id ?? singleAuthorizedPlantID ?? (app.isAggregateUnit ? (app.plants.first?.id ?? "") : app.unit)
                AddManualAnomalySheet(
                    defaultPlantID: defaultPID,
                    defaultPlantName: plantDisplayName(for: defaultPID),
                    plantOptions: plantFilterOptions,
                    operatorName: app.currentUserName
                )
                .environmentObject(app)
            case .settings:
                let activeRankingSec = (activePeriod == .ranking)
                    ? rankingSectorID.flatMap { id in sectors.first(where: { $0.id == id }) }
                    : nil
                let settingsScopePlantIDs: Set<String>? = activeRankingSec?.plantIDs ?? effectiveScopePlantIDs
                let settingsScopeLabel: String = activeRankingSec?.name ?? activeScopeLabel
                let settingsPlantID: String = {
                    if !canViewMultiplePlants {
                        return singleSelectedPlantID ?? singleAuthorizedPlantID ?? app.unit
                    }
                    if activePeriod == .ranking { return "" }
                    return singleSelectedPlantID ?? ""
                }()
                let settingsPlantName: String = {
                    if !canViewMultiplePlants { return activeScopeLabel }
                    if activePeriod != .ranking, singleSelectedPlantID != nil { return activeScopeLabel }
                    return settingsScopeLabel
                }()
                DataAnomalySettingsSheet(
                    store: store,
                    plantID: settingsPlantID,
                    plantName: settingsPlantName,
                    selectedMonthKey: selectedMonthKey,
                    scopePlantIDs: settingsScopePlantIDs,
                    scopeLabel: settingsScopeLabel,
                    canViewMultiplePlants: canViewMultiplePlants
                )
                .environmentObject(app)
            case .edit(let record):
                EditDataAnomalySheet(record: record) { status, reason, recoveredAt, recoveredValue in
                    pendingEditAction = {
                        store.updateRecord(
                            id: record.id,
                            status: status,
                            reason: reason,
                            recoveredAt: .some(recoveredAt),
                            recoveredValue: recoveredValue
                        )
                        Haptics.success()
                        app.show("异常报告已更新")
                    }
                } onDelete: {
                    pendingEditAction = {
                        store.deleteRecord(id: record.id)
                        Haptics.light()
                        app.show("已删除该份异常报告")
                    }
                }
            }
        }
        .onChange(of: activeSheet == nil) { isNil in
            if isNil, let deferred = pendingEditAction {
                pendingEditAction = nil
                deferred()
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
        .background {
            Color.clear.alert(item: $pendingSameDayMerge) { target in
                let siblings = store.sameDaySiblings(for: target)
                let count = max(2, siblings.count)
                return Alert(
                    title: Text("合为一份报告？"),
                    message: Text("将把当日「\(target.pointName)」的 \(count) 次异常记录合并为 1 份报告，并在备注中完整保留每次超标与恢复时段。"),
                    primaryButton: .default(Text("合并为 1 份")) {
                        if store.mergeSameDayRecords(for: target) != nil {
                            Haptics.success()
                            app.show("已将当日 \(count) 次「\(target.pointName)」合并为 1 份报告")
                        }
                    },
                    secondaryButton: .cancel(Text("取消"))
                )
            }
        }
        .background {
            Color.clear.alert("确认扫描全年多厂数据？", isPresented: $confirmLargeYearScan) {
                Button("开始扫描") {
                    Task { await runYearScan() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("当前范围「\(activeScopeFullName)」包含较多厂区，将逐月回溯 \(String(selectedYear)) 年进出水曲线；每扫完一个月自动保存，过程中可随时点击「停止」。")
            }
        }
    }

    private func triggerYearScanWithGuard() {
        guard !store.scanState.isScanning else { return }
        let targetCount: Int = {
            if singleSelectedPlantID != nil { return 1 }
            if let sec = activeSectorSelected { return sec.plantIDs.count }
            return plantFilterOptions.count
        }()
        if targetCount >= 8 {
            confirmLargeYearScan = true
        } else {
            Task { await runYearScan() }
        }
    }

    private var emptyActionTitle: String? {
        guard pointNameFilter == nil else { return "清除测点筛选" }
        guard filterTag == .all && !app.unit.isEmpty else { return nil }
        if activePeriod == .month {
            return "巡检\(selectedScanRange.chipTitle(selectedMonthKey: selectedMonthKey, currentMonthKey: store.currentMonthKey))"
        }
        if activePeriod == .year {
            return "扫描 \(String(selectedYear)) 年全年"
        }
        return nil
    }

    private var emptyActionClosure: (() -> Void)? {
        if pointNameFilter != nil {
            return {
                Haptics.selection()
                pointNameFilter = nil
            }
        }
        guard filterTag == .all && !app.unit.isEmpty else { return nil }
        if activePeriod == .month {
            return {
                guard !store.scanState.isScanning else { return }
                Task { await runScan(range: selectedScanRange) }
            }
        }
        if activePeriod == .year {
            return {
                triggerYearScanWithGuard()
            }
        }
        return nil
    }

    private var emptyHintText: String {
        let scopePrefix = activePeriod == .month ? "本月" : "\(String(selectedYear))年"
        if let activePoint = pointNameFilter {
            return "\(scopePrefix)「\(activePoint)」在当前筛选条件下暂无异常记录"
        }
        switch filterTag {
        case .all:
            let fullScope = activePeriod == .month ? DataAnomalyRecord.monthTitle(for: selectedMonthKey) : "\(String(selectedYear))年"
            return "\(fullScope) 暂无有效数据异常报告；超标/同值会自动记录，也可点击上方扫描或从历史曲线导入"
        case .ongoing:
            return "当前没有未恢复的数据异常"
        case .flatline:
            return "\(scopePrefix)暂无「数据同值（恒值）」异常记录"
        case .exceedance:
            return "\(scopePrefix)暂无「数据超标」异常记录"
        case .phExempt:
            return "\(scopePrefix)暂无小时均值达标免报的出水 pH 波动记录"
        case .pending:
            return "\(scopePrefix)暂无待核实的异常报告"
        case .excluded:
            return "\(scopePrefix)暂无已排除的误报记录"
        }
    }

    // MARK: - 0. 本月报告 / 今年报告 / 排名统计 分段切换（iOS 26/27 原生液态玻璃 + iOS 15–18 经典胶囊轨道）

    @ViewBuilder
    private func reportPeriodSwitcher(yearTotal: Int) -> some View {
        let periods = availablePeriods
        let yearTabTitle: String = {
            if selectedYear == store.currentYear {
                return periods.count >= 3 ? "今年报告(\(yearTotal))" : "今年报告（\(yearTotal)）"
            }
            return "\(String(selectedYear))年(\(yearTotal))"
        }()
        if !AppDesignSystem.usesLegacyIOS15Fallbacks {
            let selectionBinding = Binding<ReportPeriod>(
                get: { activePeriod },
                set: { next in
                    guard activePeriod != next else { return }
                    Haptics.selection()
                    reportPeriod = next
                }
            )
            Picker("报告周期", selection: selectionBinding) {
                ForEach(periods) { period in
                    Text(period == .month ? "本月报告" : (period == .year ? yearTabTitle : "排名统计"))
                        .tag(period)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(minHeight: 32)
            .fixedSize(horizontal: false, vertical: true)
        } else {
            AdaptiveGlassContainer(spacing: 4) {
                HStack(spacing: 4) {
                    ForEach(periods) { period in
                        let selected = activePeriod == period
                        let labelText: String = {
                            switch period {
                            case .month: return "本月报告"
                            case .year: return yearTabTitle
                            case .ranking: return "排名统计"
                            }
                        }()
                        Button {
                            guard activePeriod != period else { return }
                            Haptics.selection()
                            if reduceMotion {
                                reportPeriod = period
                            } else {
                                withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                                    reportPeriod = period
                                }
                            }
                        } label: {
                            Text(labelText)
                                .font(.footnote.weight(selected ? .semibold : .medium).monospacedDigit())
                                .lineLimit(1)
                                .minimumScaleFactor(0.80)
                                .foregroundStyle(selected ? C.text : C.sub)
                                .padding(.horizontal, 6)
                                .frame(maxWidth: .infinity, minHeight: 36)
                                .background {
                                    if selected {
                                        Capsule()
                                            .fill(colorScheme == .dark ? Color(hex: 0x33353D) : Color.white)
                                            .overlay(
                                                Capsule().strokeBorder(
                                                    Color.white.opacity(colorScheme == .dark ? 0.12 : 0.85),
                                                    lineWidth: 0.6
                                                )
                                            )
                                            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.32 : 0.10), radius: 4, x: 0, y: 1.5)
                                    }
                                }
                                .contentShape(Capsule())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.97))
                        .accessibilityAddTraits(selected ? [.isSelected] : [])
                    }
                }
                .padding(4)
                .modifier(AnomalySegmentedTrackModifier())
            }
        }
    }

    // MARK: - 1. 一体化时间步进 + 板块/厂区控制栏（消除中间留白断层；iOS 26/27 原生液态玻璃胶囊，iOS 15–18 经典精致卡片栏）

    private var monthAndPlantBar: some View {
        let isYearMode = (activePeriod == .year)
        let showJumpCurrent: Bool = isYearMode
            ? (selectedYear < store.currentYear)
            : (selectedMonthKey < store.currentMonthKey)

        let timeSection = HStack(spacing: 0) {
            periodTimeStepperContent(isYearly: isYearMode, countPlantIDs: effectiveScopePlantIDs, compact: showJumpCurrent)
            if showJumpCurrent {
                Button {
                    Haptics.selection()
                    let apply = {
                        selectedMonthKey = store.currentMonthKey
                    }
                    if reduceMotion { apply() }
                    else { withAnimation(.spring(response: 0.30, dampingFraction: 0.86), apply) }
                } label: {
                    Text(isYearMode ? "今年" : "本月")
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(C.barAccent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(C.barAccent.opacity(colorScheme == .dark ? 0.20 : 0.12), in: Capsule())
                        .frame(minHeight: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 4)
            }
        }

        let plantSection = Group {
            if canViewMultiplePlants {
                Menu {
                    Button {
                        Haptics.selection()
                        selectScope(.all)
                    } label: {
                        let title = plantFilterOptions.count > 1 ? "全部厂区（\(plantFilterOptions.count) 厂）" : "全部厂区"
                        if scopeSelection == .all {
                            Label(title, systemImage: "checkmark")
                        } else {
                            Text(title)
                        }
                    }

                    if !sectors.isEmpty {
                        Section("按板块查看") {
                            ForEach(sectors) { sec in
                                Button {
                                    Haptics.selection()
                                    selectScope(.sector(sec.id))
                                } label: {
                                    let title = "\(sec.name)（\(sec.plants.count) 厂）"
                                    if scopeSelection == .sector(sec.id) {
                                        Label(title, systemImage: "checkmark")
                                    } else {
                                        Text(title)
                                    }
                                }
                            }
                        }
                        Section("按单厂查看") {
                            ForEach(sectors) { sec in
                                Menu("\(sec.name)（\(sec.plants.count) 厂）") {
                                    ForEach(sec.plants, id: \.id) { plant in
                                        Button {
                                            Haptics.selection()
                                            selectScope(.plant(plant.id))
                                        } label: {
                                            if scopeSelection == .plant(plant.id) {
                                                Label(plant.name, systemImage: "checkmark")
                                            } else {
                                                Text(plant.name)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        Section("按单厂查看") {
                            ForEach(plantFilterOptions, id: \.id) { plant in
                                Button {
                                    Haptics.selection()
                                    selectScope(.plant(plant.id))
                                } label: {
                                    if scopeSelection == .plant(plant.id) {
                                        Label(plant.name, systemImage: "checkmark")
                                    } else {
                                        Text(plant.name)
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: activeSectorSelected != nil ? "square.grid.2x2.fill" : "building.2.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(C.barAccent)
                        Text(activeScopeLabel)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(C.text)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(C.sub)
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 42)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("切换厂区或板块")
                .accessibilityValue(activeScopeLabel)
            } else {
                // 普通单厂账号：紧凑显示本厂专属归属徽章
                HStack(spacing: 5) {
                    Image(systemName: "building.2.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(C.barAccent.opacity(0.85))
                    Text(activeScopeLabel)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(C.bodyText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 42)
                .accessibilityLabel("当前厂区：\(activeScopeLabel)")
            }
        }

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    timeSection
                    Divider()
                    plantSection
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .modifier(AnomalyToolbarContainerModifier(isAccessibilityStack: true))
            } else {
                HStack(spacing: 0) {
                    timeSection
                        .layoutPriority(2)
                    Spacer(minLength: 4)
                    Rectangle()
                        .fill(C.cardHairline)
                        .frame(width: 0.7, height: 22)
                        .padding(.horizontal, 2)
                    plantSection
                        .frame(maxWidth: showJumpCurrent ? 136 : 168, alignment: .trailing)
                        .layoutPriority(1)
                }
                .padding(.horizontal, 4)
                .frame(minHeight: 44)
                .modifier(AnomalyToolbarContainerModifier(isAccessibilityStack: false))
            }
        }
    }

    @ViewBuilder
    private func periodTimeStepperContent(isYearly: Bool, countPlantIDs: Set<String>?, compact: Bool = false) -> some View {
        let arrowW: CGFloat = compact ? 30 : 32
        if !isYearly {
            HStack(spacing: 0) {
                Button {
                    Haptics.selection()
                    stepMonth(by: -1)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(C.barAccent)
                        .frame(width: arrowW, height: 42)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("上一个月")

                let monthItems = store.availableMonthKeys.map { mk in
                    let c = store.effectiveCount(forMonth: mk, plantIDs: countPlantIDs)
                    return StablePopoverMenuItem(
                        id: mk,
                        title: "\(DataAnomalyRecord.monthTitle(for: mk))（\(c) 份）",
                        isSelected: mk == selectedMonthKey
                    )
                }
                StablePopoverMenu(items: monthItems, minWidth: 210, maxWidth: 280) { mk in
                    if reduceMotion {
                        selectedMonthKey = mk
                    } else {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                            selectedMonthKey = mk
                        }
                    }
                } label: {
                    HStack(spacing: compact ? 2 : 3) {
                        Text(DataAnomalyRecord.monthTitle(for: selectedMonthKey))
                            .font((compact ? Font.footnote : Font.subheadline).weight(.semibold).monospacedDigit())
                            .foregroundStyle(C.text)
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                        if !compact {
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(C.sub.opacity(0.75))
                        }
                    }
                    .padding(.horizontal, compact ? 2 : 4)
                    .frame(minHeight: 42)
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
                        .foregroundStyle(isCurrentMonth ? C.sub.opacity(0.30) : C.barAccent)
                        .frame(width: arrowW, height: 42)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isCurrentMonth)
                .accessibilityLabel("下一个月")
            }
        } else {
            HStack(spacing: 0) {
                Button {
                    Haptics.selection()
                    stepYear(by: -1)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(C.barAccent)
                        .frame(width: arrowW, height: 42)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("上一年")

                let yearItems = store.availableYears.map { yr in
                    let c = store.effectiveCount(forYear: yr, plantIDs: countPlantIDs)
                    return StablePopoverMenuItem(
                        id: String(yr),
                        title: "\(String(yr))年（\(c) 份）",
                        isSelected: yr == selectedYear
                    )
                }
                StablePopoverMenu(items: yearItems, minWidth: 210, maxWidth: 280) { raw in
                    if let yr = Int(raw) {
                        selectYear(yr)
                    }
                } label: {
                    HStack(spacing: compact ? 2 : 3) {
                        Text("\(String(selectedYear))年")
                            .font((compact ? Font.footnote : Font.subheadline).weight(.semibold).monospacedDigit())
                            .foregroundStyle(C.text)
                            .lineLimit(1)
                        if !compact {
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(C.sub.opacity(0.75))
                        }
                    }
                    .padding(.horizontal, compact ? 4 : 6)
                    .frame(minHeight: 42)
                    .contentShape(Rectangle())
                }

                let isCurrentYear = selectedYear >= store.currentYear
                Button {
                    guard !isCurrentYear else { return }
                    Haptics.selection()
                    stepYear(by: 1)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isCurrentYear ? C.sub.opacity(0.30) : C.barAccent)
                        .frame(width: arrowW, height: 42)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isCurrentYear)
                .accessibilityLabel("下一年")
            }
        }
    }

    private func selectScope(_ next: ScopeSelection) {
        let apply = {
            scopeSelection = next
            pointNameFilter = nil
        }
        if reduceMotion {
            apply()
        } else {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.86), apply)
        }
    }

    private func selectYear(_ year: Int) {
        let clampedYear = min(store.currentYear, max(2020, year))
        let targetKey: String
        if clampedYear == store.currentYear {
            targetKey = store.currentMonthKey
        } else {
            targetKey = String(format: "%04d-12", clampedYear)
        }
        if reduceMotion {
            selectedMonthKey = targetKey
        } else {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                selectedMonthKey = targetKey
            }
        }
    }

    private func stepYear(by delta: Int) {
        selectYear(selectedYear + delta)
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
            if reduceMotion {
                selectedMonthKey = nextKey
            } else {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                    selectedMonthKey = nextKey
                }
            }
        }
    }

    // MARK: - 2. 月度统计总卡（清爽视觉层次 + 异常占比条 + 高频测点一键直达对应数据）

    @ViewBuilder
    private func summaryHeroCountRow(total: Int, unitSuffix: String, ongoingCount: Int) -> some View {
        let countLabel = HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("\(total)")
                .font(.system(size: 32, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(total > 0 ? C.text : C.sub)
                .adaptiveNumericTransition()
                .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.84), value: total)
            Text(unitSuffix)
                .font(.footnote.weight(.medium))
                .foregroundStyle(C.sub)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        let statusBadge = Group {
            if ongoingCount > 0 {
                Text("\(ongoingCount) 份未恢复")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(C.dangerRedSolid, in: Capsule())
            } else if total > 0 {
                Text("全部已恢复")
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(C.okGreen)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(C.okGreen.opacity(colorScheme == .dark ? 0.20 : 0.12), in: Capsule())
            }
        }
        if dynamicTypeSize >= .xLarge {
            VStack(alignment: .leading, spacing: 6) {
                countLabel
                statusBadge
            }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                countLabel
                statusBadge
                Spacer(minLength: 0)
            }
        }
    }

    private func clickableTopPointsStrip(
        title: String,
        topPoints: [(name: String, count: Int)],
        scrollProxy: ScrollViewProxy
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(C.sub)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 4)
                Text(pointNameFilter != nil ? "已选「\(pointNameFilter ?? "")」· 再点取消" : "点击指标直达明细")
                    .font(.caption2)
                    .foregroundStyle(pointNameFilter != nil ? C.barAccent : C.sub.opacity(0.75))
                    .lineLimit(1)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(topPoints, id: \.name) { pt in
                        let isSelected = (pointNameFilter == pt.name)
                        Button {
                            togglePointFilter(pt.name, scrollProxy: scrollProxy)
                        } label: {
                            HStack(spacing: 4) {
                                Text("\(pt.name) · \(pt.count)次")
                                    .font(.caption2.weight(isSelected ? .semibold : .medium).monospacedDigit())
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                if isSelected {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 10, weight: .semibold))
                                }
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(isSelected ? .white : C.bodyText)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(
                                isSelected ? C.bar : C.cardBg,
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(isSelected ? Color.clear : C.cardHairline, lineWidth: 0.6)
                            )
                            .frame(minHeight: 32)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                        .accessibilityHint("筛选并定位到\(pt.name)异常数据")
                    }
                }
                .padding(.vertical, 1)
            }
        }
    }

    private func activePointFilterBar(pointName: String, matchCount: Int) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal.decrease.circle.fill")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(C.barAccent)
            Text("已定位指标：\(pointName)（\(matchCount) 份）")
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(C.text)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button {
                Haptics.selection()
                if reduceMotion {
                    pointNameFilter = nil
                } else {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        pointNameFilter = nil
                    }
                }
            } label: {
                Text("查看全部")
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(C.barAccent)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(C.barAccent.opacity(colorScheme == .dark ? 0.20 : 0.12), in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(C.barAccent.opacity(colorScheme == .dark ? 0.14 : 0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(C.barAccent.opacity(0.24), lineWidth: 0.8)
        )
    }

    private func monthlySummaryCard(
        summary: DataAnomalyStore.MonthlySummary,
        scrollProxy: ScrollViewProxy
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(DataAnomalyRecord.monthTitle(for: selectedMonthKey)) 异常报告")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(C.text)
                        .lineLimit(1)
                    Text(activeScopeFullName)
                        .font(.caption2)
                        .foregroundStyle(C.sub)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                HStack(spacing: 6) {
                    let copyMonthItems = [
                        StablePopoverMenuItem(id: "brief", title: "复制发领导简报", isSelected: false, systemImage: "doc.on.doc"),
                        StablePopoverMenuItem(id: "full", title: "复制完整月度统计", isSelected: false, systemImage: "list.bullet.rectangle")
                    ]
                    StablePopoverMenu(items: copyMonthItems, minWidth: 210, maxWidth: 280) { action in
                        if action == "brief" {
                            let text = store.formatLeaderBriefListText(
                                monthKey: selectedMonthKey,
                                plantIDs: effectiveScopePlantIDs,
                                plantLabel: activeScopeLabel
                            )
                            UIPasteboard.general.string = text
                            Haptics.success()
                            app.show("已复制领导简报，可直接发微信")
                        } else if action == "full" {
                            let text = store.formatMonthlyReportText(
                                monthKey: selectedMonthKey,
                                plantIDs: effectiveScopePlantIDs,
                                plantLabel: activeScopeLabel
                            )
                            UIPasteboard.general.string = text
                            Haptics.success()
                            app.show("已复制完整月度统计报告")
                        }
                    } label: {
                        Label("复制报告", systemImage: "doc.on.doc")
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

                    let shareMonthItems = [
                        StablePopoverMenuItem(id: "brief", title: "分享发领导简报", isSelected: false, systemImage: "paperplane"),
                        StablePopoverMenuItem(id: "full", title: "分享完整月度统计", isSelected: false, systemImage: "doc.text")
                    ]
                    StablePopoverMenu(items: shareMonthItems, minWidth: 210, maxWidth: 280) { action in
                        if action == "brief" {
                            let text = store.formatLeaderBriefListText(
                                monthKey: selectedMonthKey,
                                plantIDs: effectiveScopePlantIDs,
                                plantLabel: activeScopeLabel
                            )
                            AnomalySharePresenter.present(items: [text])
                        } else if action == "full" {
                            let text = store.formatMonthlyReportText(
                                monthKey: selectedMonthKey,
                                plantIDs: effectiveScopePlantIDs,
                                plantLabel: activeScopeLabel
                            )
                            AnomalySharePresenter.present(items: [text])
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

            summaryHeroCountRow(total: summary.effectiveTotal, unitSuffix: "份有效报告", ongoingCount: summary.ongoingCount)

            if summary.effectiveTotal > 0 {
                summaryCompositionBar(
                    exceedanceCount: summary.exceedanceCount,
                    flatlineCount: summary.flatlineCount,
                    manualCount: summary.manualCount
                )
            }

            let tiles = Group {
                summaryMetricTile(
                    title: "数据超标",
                    value: "\(summary.exceedanceCount) 份",
                    dotColor: C.dangerRed,
                    accent: summary.exceedanceCount > 0 ? C.dangerRed : C.sub
                )
                summaryMetricTile(
                    title: "数据同值",
                    value: "\(summary.flatlineCount) 份",
                    dotColor: C.warnOrange,
                    accent: summary.flatlineCount > 0 ? C.warnOrange : C.sub
                )
                summaryMetricTile(
                    title: "已确认 / 待核实",
                    value: "\(summary.confirmedCount) / \(summary.pendingCount)",
                    dotColor: C.barAccent,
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
                clickableTopPointsStrip(title: "高频测点", topPoints: summary.topPoints, scrollProxy: scrollProxy)
            }
        }
        .padding(14)
        .elevatedCard(cornerRadius: 16, shadowRadius: 5)
    }

    // MARK: - 2a. 年度统计总卡（修复 2,026 逗号 + 1-12月全量不裁切柱图 + 全年高频可点筛选）

    private func yearlySummaryCard(
        summary: DataAnomalyStore.YearlySummary,
        scrollProxy: ScrollViewProxy
    ) -> some View {
        let maxMonthCount = max(1, summary.monthlyItems.map(\.total).max() ?? 1)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(String(summary.year))年 异常年报")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(C.text)
                        .lineLimit(1)
                    Text(activeScopeFullName)
                        .font(.caption2)
                        .foregroundStyle(C.sub)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                HStack(spacing: 6) {
                    let copyYearItems = [
                        StablePopoverMenuItem(id: "brief", title: "复制全年汇报清单", isSelected: false, systemImage: "doc.on.doc"),
                        StablePopoverMenuItem(id: "full", title: "复制完整年度统计", isSelected: false, systemImage: "list.bullet.rectangle")
                    ]
                    StablePopoverMenu(items: copyYearItems, minWidth: 210, maxWidth: 280) { action in
                        if action == "brief" {
                            let text = store.formatYearlyLeaderBriefText(
                                year: summary.year,
                                plantIDs: effectiveScopePlantIDs,
                                plantLabel: activeScopeLabel
                            )
                            UIPasteboard.general.string = text
                            Haptics.success()
                            app.show("已复制全年简报，可直接发微信")
                        } else if action == "full" {
                            let text = store.formatYearlyReportText(
                                year: summary.year,
                                plantIDs: effectiveScopePlantIDs,
                                plantLabel: activeScopeLabel,
                                includePlantRanking: canViewMultiplePlants
                            )
                            UIPasteboard.general.string = text
                            Haptics.success()
                            app.show("已复制完整年度统计报告")
                        }
                    } label: {
                        Label("复制年报", systemImage: "doc.on.doc")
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

                    let shareYearItems = [
                        StablePopoverMenuItem(id: "brief", title: "分享全年汇报清单", isSelected: false, systemImage: "paperplane"),
                        StablePopoverMenuItem(id: "full", title: "分享完整年度统计", isSelected: false, systemImage: "doc.text")
                    ]
                    StablePopoverMenu(items: shareYearItems, minWidth: 210, maxWidth: 280) { action in
                        if action == "brief" {
                            let text = store.formatYearlyLeaderBriefText(
                                year: summary.year,
                                plantIDs: effectiveScopePlantIDs,
                                plantLabel: activeScopeLabel
                            )
                            AnomalySharePresenter.present(items: [text])
                        } else if action == "full" {
                            let text = store.formatYearlyReportText(
                                year: summary.year,
                                plantIDs: effectiveScopePlantIDs,
                                plantLabel: activeScopeLabel,
                                includePlantRanking: canViewMultiplePlants
                            )
                            AnomalySharePresenter.present(items: [text])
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
                    .accessibilityLabel("分享年度异常报告")
                }
            }

            summaryHeroCountRow(total: summary.effectiveTotal, unitSuffix: "份全年有效报告", ongoingCount: summary.ongoingCount)

            if summary.effectiveTotal > 0 {
                summaryCompositionBar(
                    exceedanceCount: summary.exceedanceCount,
                    flatlineCount: summary.flatlineCount,
                    manualCount: summary.manualCount
                )
            }

            let tiles = Group {
                summaryMetricTile(
                    title: "数据超标",
                    value: "\(summary.exceedanceCount) 份",
                    dotColor: C.dangerRed,
                    accent: summary.exceedanceCount > 0 ? C.dangerRed : C.sub
                )
                summaryMetricTile(
                    title: "数据同值",
                    value: "\(summary.flatlineCount) 份",
                    dotColor: C.warnOrange,
                    accent: summary.flatlineCount > 0 ? C.warnOrange : C.sub
                )
                summaryMetricTile(
                    title: "已确认 / 待核实",
                    value: "\(summary.confirmedCount) / \(summary.pendingCount)",
                    dotColor: C.barAccent,
                    accent: C.barAccent
                )
            }
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 8) { tiles }
            } else {
                HStack(spacing: 8) { tiles }
            }

            // 1–12月各月报告迷你柱图（窄屏/常规屏均完整展示全部 1月–12月，彻底解决首尾裁切）
            if !summary.monthlyItems.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("各月报告分布")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(C.sub)
                        Spacer()
                        Text("点击月份查看详情")
                            .font(.caption2)
                            .foregroundStyle(C.sub.opacity(0.75))
                    }
                    let barContent = HStack(alignment: .bottom, spacing: dynamicTypeSize.isAccessibilitySize ? 8 : 2) {
                        ForEach(summary.monthlyItems) { item in
                            let ratio = item.total > 0 ? max(0.18, CGFloat(item.total) / CGFloat(maxMonthCount)) : 0.0
                            Button {
                                Haptics.selection()
                                if reduceMotion {
                                    selectedMonthKey = item.monthKey
                                    reportPeriod = .month
                                } else {
                                    withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                                        selectedMonthKey = item.monthKey
                                        reportPeriod = .month
                                    }
                                }
                            } label: {
                                VStack(spacing: 4) {
                                    Text(item.total > 0 ? "\(item.total)" : "0")
                                        .font(.system(size: 9.5, weight: item.total > 0 ? .bold : .regular, design: .rounded).monospacedDigit())
                                        .foregroundStyle(item.total > 0 ? C.text : C.sub.opacity(0.55))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.70)
                                    ZStack(alignment: .bottom) {
                                        Capsule()
                                            .fill(C.cardBg)
                                            .frame(width: dynamicTypeSize.isAccessibilitySize ? 14 : 11, height: 34)
                                        if item.total > 0 {
                                            Capsule()
                                                .fill(item.exceedanceCount > 0 ? C.dangerRed.opacity(0.85) : C.barAccent)
                                                .frame(width: dynamicTypeSize.isAccessibilitySize ? 14 : 11, height: max(6, 34 * ratio))
                                        }
                                    }
                                    Text("\(item.month)月")
                                        .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                                        .foregroundStyle(item.total > 0 ? C.bodyText : C.sub.opacity(0.65))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.72)
                                }
                                .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? nil : .infinity, minHeight: 62)
                                .frame(minWidth: dynamicTypeSize.isAccessibilitySize ? 30 : 0)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(item.month)月，\(item.total)份异常报告")
                        }
                    }
                    if dynamicTypeSize.isAccessibilitySize {
                        ScrollView(.horizontal, showsIndicators: false) {
                            barContent.padding(.horizontal, 2)
                        }
                    } else {
                        barContent
                    }
                }
            }

            if !summary.topPoints.isEmpty {
                Divider()
                clickableTopPointsStrip(title: "全年高频", topPoints: summary.topPoints, scrollProxy: scrollProxy)
            }
        }
        .padding(14)
        .elevatedCard(cornerRadius: 16, shadowRadius: 5)
    }

    // MARK: - 2b. 独立「排名统计」深度分析页（支持全部厂区 & 按板块切换 + 板块对比 + 高发指标 + 排行榜 + 达标厂区）

    private func rankingTabContent(scrollProxy: ScrollViewProxy) -> some View {
        let activeRankingSector = rankingSectorID.flatMap { id in sectors.first(where: { $0.id == id }) }
        let rankingScopePlantIDs: Set<String>? = activeRankingSector?.plantIDs
        let rankingScopeLabel: String = activeRankingSector?.name ?? "全部厂区"
        let periodTitle = rankingIsYearly ? "\(String(selectedYear))年" : DataAnomalyRecord.monthTitle(for: selectedMonthKey)

        let analytics = store.rankingAnalytics(
            isYearly: rankingIsYearly,
            monthKey: selectedMonthKey,
            year: selectedYear,
            scopePlantIDs: rankingScopePlantIDs,
            allPlantsInScope: plantFilterOptions,
            sectors: sectors
        )

        let sortedPlants: [DataAnomalyStore.PlantRankItem] = {
            switch rankingSort {
            case .total:
                return analytics.plantRanking
            case .exceedance:
                return analytics.plantRanking.sorted {
                    if $0.exceedanceCount != $1.exceedanceCount { return $0.exceedanceCount > $1.exceedanceCount }
                    return $0.total > $1.total
                }
            case .flatline:
                return analytics.plantRanking.sorted {
                    if $0.flatlineCount != $1.flatlineCount { return $0.flatlineCount > $1.flatlineCount }
                    return $0.total > $1.total
                }
            case .ongoing:
                return analytics.plantRanking.sorted {
                    if $0.ongoingCount != $1.ongoingCount { return $0.ongoingCount > $1.ongoingCount }
                    return $0.total > $1.total
                }
            }
        }()

        return VStack(spacing: 12) {
            // 1. 当月/全年切换 + 时间步进 + 复制/分享排名报告
            rankingControlBar(periodTitle: periodTitle, scopeLabel: rankingScopeLabel, scopePlantIDs: rankingScopePlantIDs, analytics: analytics)

            // 2. 板块快切胶囊（全部厂区 | 电白广业环境 | 高州环保科技 ...）
            if !sectors.isEmpty {
                rankingSectorChipsStrip
            }

            // 3. 总览 KPI 卡片（总份数 + 环比/月均 + 4 格核心指标）
            rankingOverviewCard(periodTitle: periodTitle, scopeLabel: rankingScopeLabel, analytics: analytics)

            // 4. 各板块异常对比卡（仅查看全部厂区且有 >=2 板块时显示，点击板块即进入该板块统计）
            if !analytics.sectorBreakdown.isEmpty {
                sectorComparisonCard(items: analytics.sectorBreakdown)
            }

            // 5. 高发异常指标分布（点击任意指标直达明细列表）
            if !analytics.metricBreakdown.isEmpty {
                metricDistributionCard(items: analytics.metricBreakdown, scrollProxy: scrollProxy)
            }

            // 6. 各厂异常排行榜（含排序切换、红橙堆叠进度条、板块标签、主因指标与累计时长）
            detailedPlantRankingCard(
                title: "\(periodTitle) \(rankingScopeLabel) 各厂异常排行",
                items: sortedPlants,
                showSectorTag: activeRankingSector == nil && !sectors.isEmpty,
                monthlyLeaders: analytics.monthlyLeaders,
                scrollProxy: scrollProxy
            )

            // 7. 零异常达标厂区正向清单（可折叠）
            if !analytics.zeroAnomalyPlants.isEmpty {
                zeroAnomalyPlantsCard(plants: analytics.zeroAnomalyPlants, showSectorTag: activeRankingSector == nil && !sectors.isEmpty)
            }
        }
    }

    private func rankingControlBar(
        periodTitle: String,
        scopeLabel: String,
        scopePlantIDs: Set<String>?,
        analytics: DataAnomalyStore.RankingAnalytics
    ) -> some View {
        let modeToggle = HStack(spacing: 2) {
            ForEach([false, true], id: \.self) { isYr in
                let sel = rankingIsYearly == isYr
                Button {
                    guard rankingIsYearly != isYr else { return }
                    Haptics.selection()
                    if reduceMotion {
                        rankingIsYearly = isYr
                    } else {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            rankingIsYearly = isYr
                        }
                    }
                } label: {
                    Text(isYr ? "全年" : "当月")
                        .font(.caption.weight(sel ? .semibold : .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(sel ? C.text : C.bodyText)
                        .padding(.horizontal, 9)
                        .frame(minHeight: 32)
                        .background {
                            if sel {
                                if #available(iOS 16.0, *) {
                                    Capsule()
                                        .fill(colorScheme == .dark ? Color(hex: 0x33353D) : Color.white)
                                        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.30 : 0.10), radius: 3, x: 0, y: 1)
                                        .matchedGeometryEffect(id: "rankingModeThumb", in: rankingModeNS)
                                } else {
                                    Capsule()
                                        .fill(colorScheme == .dark ? Color(hex: 0x33353D) : Color.white)
                                        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.30 : 0.10), radius: 3, x: 0, y: 1)
                                }
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(colorScheme == .dark ? Color(hex: 0x1A1B20) : Color(hex: 0xE6E9F0), in: Capsule())

        let exportItems = [
            StablePopoverMenuItem(id: "copy", title: "复制排名统计", isSelected: false, systemImage: "doc.on.doc"),
            StablePopoverMenuItem(id: "share", title: "分享排名统计", isSelected: false, systemImage: "square.and.arrow.up")
        ]
        let exportMenu = StablePopoverMenu(items: exportItems, minWidth: 210, maxWidth: 280) { action in
            let text = store.formatRankingReportText(periodTitle: periodTitle, scopeLabel: scopeLabel, analytics: analytics)
            if action == "copy" {
                UIPasteboard.general.string = text
                Haptics.success()
                app.show("已复制排名统计报告，可直接发微信")
            } else if action == "share" {
                AnomalySharePresenter.present(items: [text])
            }
        } label: {
            Image(systemName: "square.and.arrow.up")
                .font(.caption.weight(.semibold))
                .foregroundStyle(C.barAccent)
                .frame(width: 34, height: 34)
                .background(C.barAccent.opacity(colorScheme == .dark ? 0.20 : 0.12), in: Circle())
                .frame(minWidth: 40, minHeight: 42)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("导出排名统计")

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        modeToggle
                        Spacer(minLength: 4)
                        exportMenu
                    }
                    Divider()
                    periodTimeStepperContent(isYearly: rankingIsYearly, countPlantIDs: scopePlantIDs)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .modifier(AnomalyToolbarContainerModifier(isAccessibilityStack: true))
            } else {
                HStack(spacing: 4) {
                    modeToggle
                    Rectangle()
                        .fill(C.cardHairline)
                        .frame(width: 0.7, height: 22)
                        .padding(.horizontal, 2)
                    periodTimeStepperContent(isYearly: rankingIsYearly, countPlantIDs: scopePlantIDs, compact: true)
                    Spacer(minLength: 2)
                    exportMenu
                }
                .padding(.horizontal, 6)
                .frame(minHeight: 44)
                .modifier(AnomalyToolbarContainerModifier(isAccessibilityStack: false))
            }
        }
    }

    private var rankingSectorChipsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            AdaptiveGlassContainer(spacing: 7) {
                HStack(spacing: 7) {
                    let allSelected = (rankingSectorID == nil)
                    Button {
                        Haptics.selection()
                        if reduceMotion { rankingSectorID = nil }
                        else { withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) { rankingSectorID = nil } }
                    } label: {
                        HStack(spacing: 5) {
                            Text("全部厂区")
                                .font(.caption.weight(allSelected ? .semibold : .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            Text("\(plantFilterOptions.count)")
                                .font(.caption2.weight(.bold).monospacedDigit())
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(C.barAccent.opacity(allSelected ? 0.18 : 0.12), in: Capsule())
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(allSelected ? C.barAccent : C.text)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .frame(minHeight: 36)
                        .liquidGlassChip(selected: allSelected, tint: C.barAccent)
                        .frame(minHeight: 42)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))

                    ForEach(sectors) { sec in
                        let sel = (rankingSectorID == sec.id)
                        Button {
                            Haptics.selection()
                            if reduceMotion { rankingSectorID = sec.id }
                            else { withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) { rankingSectorID = sec.id } }
                        } label: {
                            HStack(spacing: 5) {
                                Text(sec.shortName.isEmpty ? sec.name : sec.shortName)
                                    .font(.caption.weight(sel ? .semibold : .medium))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                Text("\(sec.plantIDs.count)厂")
                                    .font(.caption2.weight(.bold).monospacedDigit())
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(C.barAccent.opacity(sel ? 0.18 : 0.12), in: Capsule())
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(sel ? C.barAccent : C.text)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .frame(minHeight: 36)
                            .liquidGlassChip(selected: sel, tint: C.barAccent)
                            .frame(minHeight: 42)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func rankingOverviewCard(
        periodTitle: String,
        scopeLabel: String,
        analytics: DataAnomalyStore.RankingAnalytics
    ) -> some View {
        let total = max(1, analytics.effectiveTotal)
        let excPct = analytics.effectiveTotal > 0 ? Int((Double(analytics.exceedanceCount) / Double(total) * 100).rounded()) : 0
        let fltPct = analytics.effectiveTotal > 0 ? Int((Double(analytics.flatlineCount) / Double(total) * 100).rounded()) : 0
        let affectPct = analytics.totalPlantsInScope > 0
            ? Int((Double(analytics.affectedPlantCount) / Double(analytics.totalPlantsInScope) * 100).rounded())
            : 0
        let avgPerPlant = analytics.totalPlantsInScope > 0
            ? String(format: "%.1f", Double(analytics.effectiveTotal) / Double(analytics.totalPlantsInScope))
            : "0.0"

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(periodTitle) 异常综合分析")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(C.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Text("\(scopeLabel) · 管辖 \(analytics.totalPlantsInScope) 座厂区 · 厂均 \(avgPerPlant) 份")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(C.sub)
                        .lineLimit(2)
                }
                Spacer(minLength: 4)
                if let prev = analytics.previousPeriodTotal {
                    let delta = analytics.effectiveTotal - prev
                    let isUp = delta > 0
                    let deltaText = delta == 0 ? "持平" : (isUp ? "较上期 +\(delta)" : "较上期 \(delta)")
                    Text(deltaText)
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(isUp ? C.dangerRed : C.okGreen)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background((isUp ? C.dangerRed : C.okGreen).opacity(colorScheme == .dark ? 0.20 : 0.12), in: Capsule())
                }
            }

            summaryHeroCountRow(total: analytics.effectiveTotal, unitSuffix: "份有效异常", ongoingCount: analytics.ongoingCount)

            if analytics.effectiveTotal > 0 {
                summaryCompositionBar(
                    exceedanceCount: analytics.exceedanceCount,
                    flatlineCount: analytics.flatlineCount,
                    manualCount: analytics.manualCount
                )
            }

            let row1 = Group {
                summaryMetricTile(
                    title: "数据超标（占 \(excPct)%）",
                    value: "\(analytics.exceedanceCount) 份",
                    dotColor: C.dangerRed,
                    accent: analytics.exceedanceCount > 0 ? C.dangerRed : C.sub
                )
                summaryMetricTile(
                    title: "数据同值（占 \(fltPct)%）",
                    value: "\(analytics.flatlineCount) 份",
                    dotColor: C.warnOrange,
                    accent: analytics.flatlineCount > 0 ? C.warnOrange : C.sub
                )
            }
            let row2 = Group {
                summaryMetricTile(
                    title: "涉异常厂区（\(affectPct)%）",
                    value: "\(analytics.affectedPlantCount) / \(analytics.totalPlantsInScope) 厂",
                    dotColor: C.barAccent,
                    accent: C.text
                )
                summaryMetricTile(
                    title: "零异常达标厂区",
                    value: "\(analytics.zeroAnomalyPlants.count) 厂",
                    dotColor: C.okGreen,
                    accent: analytics.zeroAnomalyPlants.count > 0 ? C.okGreen : C.sub
                )
            }
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 8) {
                    row1
                    row2
                }
            } else {
                VStack(spacing: 8) {
                    HStack(spacing: 8) { row1 }
                    HStack(spacing: 8) { row2 }
                }
            }

            if analytics.phExemptCount > 0 {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.caption2)
                        .foregroundStyle(C.okGreen)
                    Text("已自动剔除 \(analytics.phExemptCount) 条瞬时跌落但自然小时均值达标（6~9）的出水 pH 波动，不计入排名")
                        .font(.caption2)
                        .foregroundStyle(C.sub)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .elevatedCard(cornerRadius: 16, shadowRadius: 5)
    }

    private func sectorComparisonCard(items: [DataAnomalyStore.SectorRankItem]) -> some View {
        let maxCount = max(1, items.map(\.totalReports).max() ?? 1)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "square.grid.2x2.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(C.barAccent)
                Text("各板块异常对比")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(C.text)
                Spacer(minLength: 4)
                Text("点击板块进入明细")
                    .font(.caption2)
                    .foregroundStyle(C.sub)
            }

            VStack(spacing: 10) {
                ForEach(items) { sec in
                    let pct = Int((sec.shareRatio * 100).rounded())
                    let totalRatio = sec.totalReports > 0 ? max(0.06, CGFloat(sec.totalReports) / CGFloat(maxCount)) : 0
                    let excFrac = sec.totalReports > 0 ? CGFloat(sec.exceedanceCount) / CGFloat(sec.totalReports) : 0
                    Button {
                        Haptics.selection()
                        if reduceMotion { rankingSectorID = sec.id }
                        else { withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) { rankingSectorID = sec.id } }
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .center, spacing: 6) {
                                Text(sec.name)
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(C.text)
                                    .lineLimit(1)
                                Text("涉 \(sec.affectedPlants)/\(sec.totalPlants) 厂")
                                    .font(.caption2.monospacedDigit())
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundStyle(C.barAccent)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(C.barAccent.opacity(colorScheme == .dark ? 0.18 : 0.10), in: Capsule())
                                Spacer(minLength: 4)
                                Text("\(sec.totalReports) 份")
                                    .font(.footnote.weight(.bold).monospacedDigit())
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundStyle(sec.totalReports > 0 ? C.text : C.sub)
                                Text("\(pct)%")
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundStyle(C.sub)
                                    .frame(minWidth: 30, alignment: .trailing)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(C.sub.opacity(0.7))
                            }

                            GeometryReader { geo in
                                let fullW = geo.size.width * totalRatio
                                let excW = fullW * excFrac
                                let fltW = max(0, fullW - excW)
                                ZStack(alignment: .leading) {
                                    Capsule().fill(C.cardBg)
                                    if sec.totalReports > 0 {
                                        HStack(spacing: 1) {
                                            if excW > 0 {
                                                Rectangle().fill(C.dangerRed.opacity(0.88)).frame(width: excW)
                                            }
                                            if fltW > 0 {
                                                Rectangle().fill(C.warnOrange.opacity(0.88)).frame(width: fltW)
                                            }
                                        }
                                        .frame(width: max(6, fullW), alignment: .leading)
                                        .clipShape(Capsule())
                                    }
                                }
                            }
                            .frame(height: 6)

                            HStack(spacing: 8) {
                                Text("超标 \(sec.exceedanceCount) · 同值 \(sec.flatlineCount) · 厂均 \(String(format: "%.1f", sec.avgPerPlant))")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(C.sub)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.84)
                                Spacer(minLength: 4)
                                if !sec.topPlantName.isEmpty {
                                    Text("最多：\(sec.topPlantName) \(sec.topPlantCount)份")
                                        .font(.caption2.weight(.medium).monospacedDigit())
                                        .foregroundStyle(C.bodyText)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.84)
                                }
                            }
                        }
                        .padding(10)
                        .background(C.cardBg.opacity(colorScheme == .dark ? 0.55 : 0.7), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .elevatedCard(cornerRadius: 16, shadowRadius: 5)
    }

    private func metricDistributionCard(
        items: [DataAnomalyStore.MetricRankItem],
        scrollProxy: ScrollViewProxy
    ) -> some View {
        let maxCount = max(1, items.first?.total ?? 1)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "waveform.path.ecg")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(C.dangerRed)
                Text("高发异常指标分布")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(C.text)
                Spacer(minLength: 4)
                Text("点击指标直达明细")
                    .font(.caption2)
                    .foregroundStyle(C.sub)
            }

            VStack(spacing: 8) {
                ForEach(items) { item in
                    let pct = Int((item.shareRatio * 100).rounded())
                    let ratio = max(0.06, CGFloat(item.total) / CGFloat(maxCount))
                    let excFrac = item.total > 0 ? CGFloat(item.exceedanceCount) / CGFloat(item.total) : 0
                    Button {
                        jumpFromRankingToMetric(item.name, scrollProxy: scrollProxy)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(item.name)
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(C.text)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Text("超标 \(item.exceedanceCount) · 同值 \(item.flatlineCount)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(C.sub)
                                    .lineLimit(1)
                                Text("\(item.total) 份")
                                    .font(.footnote.weight(.bold).monospacedDigit())
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundStyle(C.text)
                                    .frame(minWidth: 38, alignment: .trailing)
                                Text("\(pct)%")
                                    .font(.caption2.monospacedDigit())
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundStyle(C.sub)
                                    .frame(minWidth: 28, alignment: .trailing)
                            }
                            GeometryReader { geo in
                                let fullW = geo.size.width * ratio
                                let excW = fullW * excFrac
                                let fltW = max(0, fullW - excW)
                                ZStack(alignment: .leading) {
                                    Capsule().fill(C.cardBg)
                                    HStack(spacing: 1) {
                                        if excW > 0 { Rectangle().fill(C.dangerRed.opacity(0.85)).frame(width: excW) }
                                        if fltW > 0 { Rectangle().fill(C.warnOrange.opacity(0.85)).frame(width: fltW) }
                                    }
                                    .frame(width: max(6, fullW), alignment: .leading)
                                    .clipShape(Capsule())
                                }
                            }
                            .frame(height: 5)
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .elevatedCard(cornerRadius: 16, shadowRadius: 5)
    }

    private func detailedPlantRankingCard(
        title: String,
        items: [DataAnomalyStore.PlantRankItem],
        showSectorTag: Bool,
        monthlyLeaders: [DataAnomalyStore.YearlyMonthItem],
        scrollProxy: ScrollViewProxy
    ) -> some View {
        let maxMetric: Int = {
            switch rankingSort {
            case .total: return max(1, items.map(\.total).max() ?? 1)
            case .exceedance: return max(1, items.map(\.exceedanceCount).max() ?? 1)
            case .flatline: return max(1, items.map(\.flatlineCount).max() ?? 1)
            case .ongoing: return max(1, items.map(\.ongoingCount).max() ?? 1)
            }
        }()
        let displayedItems = showAllRankedPlants ? items : Array(items.prefix(10))

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "chart.bar.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(C.barAccent)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(C.text)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(items.count) 厂")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(C.sub)
            }

            // 排序维度切换（总份数 / 按超标 / 按同值 / 未恢复）
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(RankingSort.allCases) { mode in
                        let sel = (rankingSort == mode)
                        Button {
                            Haptics.selection()
                            if reduceMotion { rankingSort = mode }
                            else { withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) { rankingSort = mode } }
                        } label: {
                            Text(mode.rawValue)
                                .font(.caption2.weight(sel ? .semibold : .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(sel ? .white : C.bodyText)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(sel ? C.bar : C.cardBg, in: Capsule())
                                .frame(minHeight: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if items.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(C.okGreen)
                    Text("当前范围与时段内暂无异常报告，全部厂区达标")
                        .font(.footnote)
                        .foregroundStyle(C.sub)
                }
                .padding(.vertical, 12)
            } else {
                VStack(spacing: 9) {
                    ForEach(Array(displayedItems.enumerated()), id: \.element.id) { idx, entry in
                        let rank = idx + 1
                        let badgeBg: Color = {
                            switch rank {
                            case 1: return C.dangerRedSolid
                            case 2: return C.warnOrangeSolid
                            case 3: return C.bar
                            default: return C.sub.opacity(0.22)
                            }
                        }()
                        let badgeFg: Color = rank <= 3 ? .white : C.sub
                        let activeVal: Int = {
                            switch rankingSort {
                            case .total: return entry.total
                            case .exceedance: return entry.exceedanceCount
                            case .flatline: return entry.flatlineCount
                            case .ongoing: return entry.ongoingCount
                            }
                        }()
                        let ratio = activeVal > 0 ? max(0.06, CGFloat(activeVal) / CGFloat(maxMetric)) : 0
                        let excFrac = entry.total > 0 ? CGFloat(entry.exceedanceCount) / CGFloat(entry.total) : 0
                        let pct = Int((entry.shareRatio * 100).rounded())

                        Button {
                            let targetID = entry.plantID.isEmpty
                                ? (plantFilterOptions.first(where: { $0.name == entry.plantName })?.id ?? "")
                                : entry.plantID
                            jumpFromRankingToPlant(targetID, scrollProxy: scrollProxy)
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 7) {
                                    Text("\(rank)")
                                        .font(.system(size: 11, weight: .bold, design: .rounded).monospacedDigit())
                                        .foregroundStyle(badgeFg)
                                        .frame(width: 20, height: 20)
                                        .background(badgeBg, in: Circle())
                                    Text(entry.plantName)
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(C.text)
                                        .lineLimit(1)
                                    if showSectorTag && !entry.sectorName.isEmpty {
                                        Text(entry.sectorName)
                                            .font(.system(size: 10, weight: .medium))
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                            .foregroundStyle(C.barAccent)
                                            .padding(.horizontal, 5.5)
                                            .padding(.vertical, 1.5)
                                            .background(C.barAccent.opacity(colorScheme == .dark ? 0.20 : 0.11), in: Capsule())
                                    }
                                    if entry.ongoingCount > 0 {
                                        Text("未恢复\(entry.ongoingCount)")
                                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 5.5)
                                            .padding(.vertical, 1.5)
                                            .background(C.dangerRedSolid, in: Capsule())
                                    }
                                    Spacer(minLength: 4)
                                    Text("\(entry.total) 份")
                                        .font(.footnote.weight(.bold).monospacedDigit())
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundStyle(rank == 1 ? C.dangerRed : C.text)
                                    Text("\(pct)%")
                                        .font(.caption2.monospacedDigit())
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundStyle(C.sub)
                                        .frame(minWidth: 28, alignment: .trailing)
                                }

                                GeometryReader { geo in
                                    let fullW = geo.size.width * ratio
                                    let excW = rankingSort == .flatline ? 0 : (rankingSort == .exceedance ? fullW : fullW * excFrac)
                                    let fltW = rankingSort == .exceedance ? 0 : max(0, fullW - excW)
                                    ZStack(alignment: .leading) {
                                        Capsule().fill(C.cardBg)
                                        if activeVal > 0 {
                                            HStack(spacing: 1) {
                                                if excW > 0 { Rectangle().fill(C.dangerRed.opacity(0.86)).frame(width: excW) }
                                                if fltW > 0 { Rectangle().fill(C.warnOrange.opacity(0.86)).frame(width: fltW) }
                                            }
                                            .frame(width: max(6, fullW), alignment: .leading)
                                            .clipShape(Capsule())
                                        }
                                    }
                                }
                                .frame(height: 5.5)
                                .padding(.leading, 27)

                                HStack(spacing: 6) {
                                    Text("超标 \(entry.exceedanceCount) · 同值 \(entry.flatlineCount)")
                                        .font(.caption2.monospacedDigit())
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundStyle(C.sub)
                                    if !entry.topPointName.isEmpty {
                                        Text("· 主因 \(entry.topPointName)(\(entry.topPointCount))")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(C.bodyText)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 2)
                                    if entry.totalDurationMinutes >= 60 {
                                        let hrs = Double(entry.totalDurationMinutes) / 60.0
                                        let hrsText = hrs >= 10
                                            ? "\(Int(hrs.rounded()))h"
                                            : String(format: "%.1fh", hrs)
                                        Text("异常时长 \(hrsText)")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(C.sub)
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                }
                                .padding(.leading, 27)
                            }
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                if items.count > 10 {
                    Button {
                        Haptics.selection()
                        if reduceMotion { showAllRankedPlants.toggle() }
                        else { withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) { showAllRankedPlants.toggle() } }
                    } label: {
                        HStack(spacing: 4) {
                            Text(showAllRankedPlants ? "收起排名" : "展开全部 \(items.count) 个厂区")
                                .font(.caption.weight(.medium))
                            Image(systemName: showAllRankedPlants ? "chevron.up" : "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(C.barAccent)
                        .frame(maxWidth: .infinity, minHeight: 34)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            if !monthlyLeaders.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("各月异常最多厂区")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(C.sub)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(monthlyLeaders) { m in
                                Button {
                                    Haptics.selection()
                                    if reduceMotion {
                                        selectedMonthKey = m.monthKey
                                        rankingIsYearly = false
                                    } else {
                                        withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                                            selectedMonthKey = m.monthKey
                                            rankingIsYearly = false
                                        }
                                    }
                                } label: {
                                    Text("\(m.month)月：\(m.topPlantName ?? "") \(m.topPlantCount)份")
                                        .font(.caption2.weight(.medium).monospacedDigit())
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundStyle(C.barAccent)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 4.5)
                                        .background(C.barAccent.opacity(colorScheme == .dark ? 0.18 : 0.10), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .elevatedCard(cornerRadius: 16, shadowRadius: 5)
    }

    private func zeroAnomalyPlantsCard(plants: [DataAnomalyStore.ZeroAnomalyPlant], showSectorTag: Bool) -> some View {
        let previewLimit = 8
        let visible = (showZeroAnomalyPlants || plants.count <= previewLimit) ? plants : Array(plants.prefix(previewLimit))
        let cols = [GridItem(.adaptive(minimum: 100), spacing: 6)]

        return VStack(alignment: .leading, spacing: 9) {
            Button {
                Haptics.selection()
                if reduceMotion { showZeroAnomalyPlants.toggle() }
                else { withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) { showZeroAnomalyPlants.toggle() } }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(C.okGreen)
                    Text("本周期零异常达标厂区")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(C.text)
                        .lineLimit(1)
                    Text("\(plants.count) 座")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(C.okGreen)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(C.okGreen.opacity(colorScheme == .dark ? 0.20 : 0.12), in: Capsule())
                    Spacer(minLength: 4)
                    if plants.count > previewLimit {
                        Image(systemName: showZeroAnomalyPlants ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(C.sub)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            LazyVGrid(columns: cols, alignment: .leading, spacing: 6) {
                ForEach(visible) { p in
                    HStack(spacing: 4) {
                        Circle()
                            .fill(C.okGreen)
                            .frame(width: 5, height: 5)
                        Text(showSectorTag && !p.sectorShortName.isEmpty ? "\(p.name)·\(p.sectorShortName)" : p.name)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(C.bodyText)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(C.cardBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }

            if plants.count > previewLimit && !showZeroAnomalyPlants {
                Text("还有 \(plants.count - previewLimit) 座零异常厂区，点击上方展开查看")
                    .font(.caption2)
                    .foregroundStyle(C.sub)
            }
        }
        .padding(14)
        .elevatedCard(cornerRadius: 16, shadowRadius: 4)
    }

    private func phExemptInlineSection(records: [DataAnomalyRecord], autoExpanded: Bool) -> some View {
        let isExpanded = autoExpanded || showPHExemptSection
        return VStack(alignment: .leading, spacing: 10) {
            Button {
                Haptics.selection()
                if reduceMotion { showPHExemptSection.toggle() }
                else { withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) { showPHExemptSection.toggle() } }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(C.okGreen)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("出水 pH 瞬时波动核验（\(records.count) 条小时均值达标·免报）")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(C.text)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("瞬时跌落已抓取并自动核对 1 小时均值（6~9 正常），不计入有效异常份数，无需向领导汇报")
                            .font(.caption2)
                            .foregroundStyle(C.sub)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                    if !autoExpanded {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(C.sub)
                    }
                }
                .padding(12)
                .background(C.okGreen.opacity(colorScheme == .dark ? 0.14 : 0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(C.okGreen.opacity(0.28), lineWidth: 0.8)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                LazyVStack(spacing: 10) {
                    ForEach(records) { rec in
                        recordCard(rec)
                    }
                }
            }
        }
    }

    private func summaryCompositionBar(exceedanceCount: Int, flatlineCount: Int, manualCount: Int) -> some View {
        let segments: [(count: Int, color: Color)] = [
            (exceedanceCount, C.dangerRed),
            (flatlineCount, C.warnOrange),
            (manualCount, C.barAccent)
        ].filter { $0.count > 0 }
        let total = max(1, segments.reduce(0) { $0 + $1.count })
        return GeometryReader { geo in
            let spacing: CGFloat = 2
            let avail = max(0, geo.size.width - CGFloat(max(0, segments.count - 1)) * spacing)
            let minSeg: CGFloat = segments.count > 1 ? min(6, avail / CGFloat(segments.count)) : avail
            let rawWidths = segments.map { max(minSeg, avail * CGFloat($0.count) / CGFloat(total)) }
            let rawSum = rawWidths.reduce(0, +)
            let scale = rawSum > avail && rawSum > 0 ? (avail / rawSum) : 1.0
            HStack(spacing: spacing) {
                ForEach(Array(segments.enumerated()), id: \.offset) { idx, seg in
                    Capsule()
                        .fill(seg.color)
                        .frame(width: max(0, rawWidths[idx] * scale))
                }
            }
            .frame(width: geo.size.width, alignment: .leading)
            .clipShape(Capsule())
        }
        .frame(height: 5)
    }

    private func summaryMetricTile(title: String, value: String, dotColor: Color, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(C.sub)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            Text(value)
                .font(.system(size: 16, weight: .bold).monospacedDigit())
                .foregroundStyle(accent)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .adaptiveNumericTransition()
                .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.85), value: value)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 9)
        .background(C.cardBg, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    private func buildScanOrgUnits() -> [OrgUnit] {
        if !app.orgUnits.filter(\.isPlant).isEmpty { return app.orgUnits }
        return app.plants.map { OrgUnit(id: $0.id, name: $0.name, type: "W", depth: 1, hasChildren: false) }
    }

    private func runScan(range: DataAnomalyScanRange) async {
        let targetPlantIDs = effectiveScopePlantIDs
        let isAllScope = canViewMultiplePlants && scopeSelection == .all
        let isSectorScope = (activeSectorSelected != nil)
        let targetID = singleSelectedPlantID ?? activeSectorSelected?.id ?? singleAuthorizedPlantID ?? app.unit
        let rawName = activeScopeLabel
        let targetName = rawName == "正在加载…" ? "" : rawName
        let isAgg = isAllScope || isSectorScope || (targetID == app.unit && app.isAggregateUnit)
        let window = range.makeWindow(selectedMonthKey: selectedMonthKey)
        let outcome = await store.scanPlant(
            plantID: targetID,
            plantName: targetName,
            operatorName: app.currentUserName,
            orgUnits: buildScanOrgUnits(),
            isAggregate: isAgg,
            customWindow: window,
            targetPlantIDs: targetPlantIDs,
            silentBackground: false
        )
        let windowLabel = range.resultLabel(selectedMonthKey: selectedMonthKey, currentMonthKey: store.currentMonthKey)
        if outcome.isCancelled {
            app.show("已停止巡检")
        } else if let err = outcome.errorMessage {
            Haptics.error()
            app.show("巡检未完成：\(err)", style: .error)
        } else if outcome.insertedCount > 0 {
            Haptics.success()
            if range != .selectedMonth {
                selectedMonthKey = store.currentMonthKey
            }
            let updPart = outcome.updatedCount > 0 ? "，更新恢复 \(outcome.updatedCount) 份" : ""
            app.show("\(windowLabel)巡检完成：新增 \(outcome.insertedCount) 份异常\(updPart)", style: .success)
        } else if outcome.updatedCount > 0 {
            Haptics.light()
            app.show("\(windowLabel)巡检完成：更新 \(outcome.updatedCount) 份峰值/小时均值/恢复时间")
        } else {
            Haptics.success()
            let suffix = outcome.scannedPoints > 0 ? "（已巡检 \(outcome.scannedPoints) 个进出水测点）" : ""
            app.show("\(windowLabel)全部达标且无同值卡死\(suffix)", style: .success)
        }
    }

    private func runYearScan() async {
        let targetPlantIDs = effectiveScopePlantIDs
        let isAllScope = canViewMultiplePlants && scopeSelection == .all
        let isSectorScope = (activeSectorSelected != nil)
        let targetID = singleSelectedPlantID ?? activeSectorSelected?.id ?? singleAuthorizedPlantID ?? app.unit
        let rawName = activeScopeLabel
        let targetName = rawName == "正在加载…" ? "" : rawName
        let isAgg = isAllScope || isSectorScope || (targetID == app.unit && app.isAggregateUnit)
        let outcome = await store.scanPlantYear(
            year: selectedYear,
            plantID: targetID,
            plantName: targetName,
            operatorName: app.currentUserName,
            orgUnits: buildScanOrgUnits(),
            isAggregate: isAgg,
            targetPlantIDs: targetPlantIDs
        )
        let yearLabel = "\(String(selectedYear))年"
        if outcome.isCancelled {
            let saved = outcome.insertedCount + outcome.updatedCount
            app.show(saved > 0 ? "已停止扫描，已自动保存 \(saved) 份记录" : "已停止全年扫描")
        } else if let err = outcome.errorMessage {
            Haptics.error()
            app.show("\(yearLabel)扫描未完成：\(err)", style: .error)
        } else if outcome.insertedCount > 0 {
            Haptics.success()
            let updPart = outcome.updatedCount > 0 ? "，更新 \(outcome.updatedCount) 份" : ""
            app.show("\(yearLabel)全年扫描完成：新增 \(outcome.insertedCount) 份异常\(updPart)", style: .success)
        } else if outcome.updatedCount > 0 {
            Haptics.light()
            app.show("\(yearLabel)全年扫描完成：更新 \(outcome.updatedCount) 份记录")
        } else {
            Haptics.success()
            app.show("\(yearLabel)全年巡检完成，未发现新增异常", style: .success)
        }
    }

    // MARK: - 4. 快筛胶囊

    private func filterChipsStrip(
        effectiveTotal: Int,
        exceedanceCount: Int,
        flatlineCount: Int,
        phExemptCount: Int,
        pendingCount: Int,
        falsePositiveCount: Int
    ) -> some View {
        let totalOngoing = store.allOngoingRecords(plantIDs: effectiveScopePlantIDs).count
        let counts: [FilterTag: Int] = [
            .all: effectiveTotal,
            .ongoing: totalOngoing,
            .exceedance: exceedanceCount,
            .flatline: flatlineCount,
            .phExempt: phExemptCount,
            .pending: pendingCount,
            .excluded: falsePositiveCount
        ]
        let visibleTags: [FilterTag] = FilterTag.allCases.filter { tag in
            if tag == .phExempt { return phExemptCount > 0 || filterTag == .phExempt }
            return true
        }
        return ScrollView(.horizontal, showsIndicators: false) {
            AdaptiveGlassContainer(spacing: 7) {
                HStack(spacing: 7) {
                    ForEach(visibleTags) { tag in
                        let selected = filterTag == tag
                        let count = counts[tag] ?? 0
                        let chipTint: Color = {
                            if tag == .exceedance || tag == .ongoing { return C.dangerRed }
                            if tag == .phExempt { return C.okGreen }
                            return C.barAccent
                        }()
                        Button {
                            Haptics.selection()
                            if reduceMotion {
                                filterTag = tag
                            } else {
                                withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                                    filterTag = tag
                                }
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Text(tag.rawValue)
                                    .font(.caption.weight(selected ? .semibold : .medium))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                Text("\(count)")
                                    .font(.caption2.weight(.bold).monospacedDigit())
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(
                                        chipTint.opacity(selected ? 0.18 : 0.12),
                                        in: Capsule()
                                    )
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(selected ? chipTint : C.text)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .frame(minHeight: 36)
                            .liquidGlassChip(
                                selected: selected,
                                tint: chipTint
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
    }

    // MARK: - 5. 异常与恢复报告卡片（左侧语义色条 + 出水 pH 小时均值透明核验 + 375pt 防裁切动作栏）

    private func cleanNumericThreshold(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "一级A", with: "")
            .replacingOccurrences(of: "一级B", with: "")
            .replacingOccurrences(of: "国标 pH", with: "")
            .replacingOccurrences(of: "国标", with: "")
            .replacingOccurrences(of: "自定义", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned
    }

    private func recordCard(_ record: DataAnomalyRecord) -> some View {
        let isExemptPH = record.isPHHourlyExempt
        let accent: Color = {
            if isExemptPH { return C.okGreen }
            switch record.kind {
            case .flatline: return C.warnOrange
            case .exceedance: return C.dangerRed
            case .manual: return C.barAccent
            }
        }()
        let recoveryBadgeColor: Color = {
            if isExemptPH { return C.okGreen }
            if record.status == .falsePositive { return C.sub }
            if record.isRecovered { return C.okGreen }
            return record.kind == .exceedance ? C.dangerRed : C.warnOrange
        }()
        let recoveryBadgeTitle: String = {
            if isExemptPH { return "均值达标·免报" }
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
        let limitBadge = record.kind == .exceedance ? cleanNumericThreshold(record.thresholdText) : ""

        return VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 6) {
                if dynamicTypeSize >= .xLarge {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(record.pointName)
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(C.text)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 6) {
                            StatusPill(text: isExemptPH ? "瞬时波动" : record.kind.title, color: accent)
                            StatusPill(text: recoveryBadgeTitle, color: recoveryBadgeColor)
                        }
                    }
                } else {
                    HStack(alignment: .center, spacing: 6) {
                        Text(record.pointName)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(C.text)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        StatusPill(text: isExemptPH ? "瞬时波动" : record.kind.title, color: accent)
                        Spacer(minLength: 4)
                        StatusPill(text: recoveryBadgeTitle, color: recoveryBadgeColor)
                    }
                }

                if record.kind == .exceedance && !record.observedValue.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(record.observedValue)
                            .font(.system(size: 18, weight: .bold).monospacedDigit())
                            .foregroundStyle(isExemptPH ? C.warnOrange : C.dangerRed)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        if !limitBadge.isEmpty {
                            Text("限值 \(limitBadge)")
                                .font(.caption2.weight(.medium).monospacedDigit())
                                .foregroundStyle(C.sub)
                                .lineLimit(1)
                        }
                    }
                } else if record.kind == .flatline && !record.observedValue.isEmpty {
                    if dynamicTypeSize >= .xLarge {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("恒定 \(record.observedValue)")
                                .font(.system(size: 17, weight: .bold).monospacedDigit())
                                .foregroundStyle(C.warnOrange)
                                .lineLimit(2)
                            Text("连续 \(DataAnomalyRecord.formatDuration(minutes: record.durationMinutes)) 无变化")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(C.sub)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(C.cardBg, in: Capsule())
                        }
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 7) {
                            Text("恒定 \(record.observedValue)")
                                .font(.system(size: 17, weight: .bold).monospacedDigit())
                                .foregroundStyle(C.warnOrange)
                                .lineLimit(1)
                                .minimumScaleFactor(0.82)
                            Text("连续 \(DataAnomalyRecord.formatDuration(minutes: record.durationMinutes)) 无变化")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(C.sub)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(C.cardBg, in: Capsule())
                        }
                    }
                } else {
                    Text(record.summaryHeadline)
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(record.kind == .exceedance ? C.dangerRed : C.bodyText)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // 出水 pH 自然小时均值核验条（明确告知是否需要向领导打报告）
                if !record.hourlyAverageDetail.isEmpty {
                    let phTone: Color = {
                        if record.hourlyAverageCompliant == true { return C.okGreen }
                        if record.hourlyAverageCompliant == false { return C.dangerRed }
                        return C.warnOrange
                    }()
                    let phIcon: String = {
                        if record.hourlyAverageCompliant == true { return "checkmark.seal.fill" }
                        if record.hourlyAverageCompliant == false { return "exclamationmark.triangle.fill" }
                        return "clock.fill"
                    }()
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: phIcon)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(phTone)
                            .padding(.top, 1.5)
                        Text(record.hourlyAverageDetail)
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(phTone)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(phTone.opacity(colorScheme == .dark ? 0.16 : 0.10), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(phTone.opacity(0.28), lineWidth: 0.7)
                    )
                }

                // 一句话汇报预览（直接呈现「12月12日19时出水总磷超标，21时恢复正常」+ 持续时长/恢复读数）
                VStack(alignment: .leading, spacing: 3.5) {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: record.isRecovered ? "checkmark.circle.fill" : "clock.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(record.isRecovered ? C.okGreen : accent)
                            .padding(.top, 2)
                        Text(record.leaderBriefText)
                            .font(.footnote.weight(.medium).monospacedDigit())
                            .foregroundStyle(C.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !detailMeta.isEmpty {
                        Text(detailMeta.joined(separator: " · "))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(record.isRecovered ? C.okGreen : C.sub)
                            .padding(.leading, 18)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(C.cardBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                // 同日同测点多次异常提示条 + 一键合为一份报告按钮（O(1) 计数，大字号自动纵向排布，44pt 触控热区）
                let sameDayCount = store.sameDaySiblingCount(for: record)
                if sameDayCount >= 2 {
                    let mergeButton = Button {
                        Haptics.selection()
                        pendingSameDayMerge = record
                    } label: {
                        Text("合为 1 份")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(C.bar, in: Capsule())
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
                    .padding(.vertical, -8)

                    Group {
                        if dynamicTypeSize.isAccessibilitySize {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(alignment: .top, spacing: 6) {
                                    Image(systemName: "doc.on.doc.fill")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(C.barAccent)
                                        .padding(.top, 2)
                                    Text("当日同测点共 \(sameDayCount) 次异常，可合为一份报告")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(C.bodyText)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                mergeButton
                            }
                        } else {
                            HStack(spacing: 8) {
                                Image(systemName: "doc.on.doc.fill")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(C.barAccent)
                                Text("当日同测点共 \(sameDayCount) 次异常，可合为一份报告")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(C.bodyText)
                                    .lineLimit(2)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 4)
                                mergeButton
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(C.barAccent.opacity(colorScheme == .dark ? 0.16 : 0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(C.barAccent.opacity(0.24), lineWidth: 0.7)
                    )
                }

                HStack(spacing: 8) {
                    if !record.plantName.isEmpty {
                        Label(record.plantName, systemImage: "building.2.fill")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(C.barAccent)
                            .lineLimit(1)
                    }
                    Text(record.source.title)
                        .font(.caption2)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(C.sub)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(C.cardBg, in: Capsule())
                    if record.status != .falsePositive && !isExemptPH {
                        Text(record.status.title)
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(record.status == .confirmed ? C.okGreen : C.sub)
                    }
                    Spacer(minLength: 0)
                }

                if !record.reason.isEmpty {
                    Text("原因/备注：\(record.reason)")
                        .font(.caption)
                        .foregroundStyle(C.sub)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(C.cardBg, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
            }

            Divider()

            recordCardActionBar(record)
        }
        .padding(.top, 13)
        .padding(.bottom, 10)
        .padding(.trailing, 13)
        .padding(.leading, 16)
        .overlay(alignment: .leading) {
            Capsule()
                .fill(accent.opacity(record.status == .falsePositive ? 0.35 : 0.90))
                .frame(width: 3.5)
                .padding(.vertical, 12)
                .padding(.leading, 5)
        }
        .elevatedCard(
            cornerRadius: 16,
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
        let isExemptPH = record.isPHHourlyExempt
        let copyButton = Button {
            UIPasteboard.general.string = isExemptPH ? record.leaderDetailText : record.leaderBriefText
            Haptics.success()
            app.show(isExemptPH ? "已复制 pH 均值核验记录" : "已复制汇报，可直接粘贴发给领导")
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 11, weight: .semibold))
                Text(isExemptPH ? "复制均值" : "复制汇报")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(isExemptPH ? C.okGreen : C.barAccent)
            .padding(.horizontal, 9)
            .frame(minHeight: 34)
            .background((isExemptPH ? C.okGreen : C.barAccent).opacity(colorScheme == .dark ? 0.20 : 0.11), in: Capsule())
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
                    HStack(spacing: 4) {
                        Image(systemName: Self.chartCurveSymbol)
                            .font(.system(size: 11, weight: .semibold))
                        Text("看曲线")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(C.text)
                    .padding(.horizontal, 9)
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
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 11, weight: .semibold))
                Text(record.isRecovered ? "核实" : "补录恢复")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(C.text)
            .padding(.horizontal, 9)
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

        if dynamicTypeSize >= .xLarge {
            VStack(alignment: .leading, spacing: 4) {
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
                Spacer(minLength: 2)
                deleteButton
            }
        }
    }
}

private struct DataAnomalyYearlyScanCard: View {
    @ObservedObject var store: DataAnomalyStore
    @ObservedObject private var scanState = DataAnomalyStore.shared.scanState
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let year: Int
    let currentYear: Int
    let targetName: String
    let disabled: Bool
    let onScanYear: () -> Void

    var body: some View {
        let maxMonth: Int = {
            if year < currentYear { return 12 }
            return max(1, min(12, DataAnomalyRecord.shanghaiCalendar.component(.month, from: Date())))
        }()
        let subtitle = "逐月回溯 \(String(year))年 1月–\(maxMonth)月 进出水曲线，扫完一月立即存档，可随时停止"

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
                        .padding(.horizontal, 14)
                        .frame(minHeight: 36)
                        .background(C.dangerRed.opacity(0.14), in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
            } else {
                Button {
                    Haptics.selection()
                    onScanYear()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption2.weight(.semibold))
                        Text("扫描全年")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 13)
                    .frame(minHeight: 36)
                    .background(C.bar, in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                .disabled(disabled)
            }
        }

        VStack(alignment: .leading, spacing: 10) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    headerText(subtitle: subtitle)
                    actionButton
                }
            } else {
                HStack(spacing: 10) {
                    headerText(subtitle: subtitle)
                    Spacer(minLength: 4)
                    actionButton
                }
            }

            if scanState.isScanning {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: max(0.04, scanState.scanProgressFraction))
                        .tint(C.barAccent)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: scanState.scanProgressFraction)
                    Text(scanState.scanProgressText)
                        .font(.caption2)
                        .foregroundStyle(C.sub)
                        .lineLimit(1)
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.86), value: scanState.isScanning)
        .padding(13)
        .elevatedCard(cornerRadius: 16, shadowRadius: 4)
    }

    private func headerText(subtitle: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: "calendar.badge.clock")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(C.barAccent)
            VStack(alignment: .leading, spacing: 2) {
                Text("全年异常扫描 · \(targetName)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(C.text)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(C.sub)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct DataAnomalyScanControlCard: View {
    @ObservedObject var store: DataAnomalyStore
    @ObservedObject private var scanState = DataAnomalyStore.shared.scanState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var rangePillNS
    let scanTargetID: String
    let scanTargetName: String
    let selectedMonthKey: String
    let currentMonthKey: String
    @Binding var selectedRange: DataAnomalyScanRange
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
                        .padding(.horizontal, 14)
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
                        Text(selectedRange.actionButtonTitle(selectedMonthKey: selectedMonthKey, currentMonthKey: currentMonthKey))
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 13)
                    .frame(minHeight: 36)
                    .background(C.bar, in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                .disabled(scanTargetID.isEmpty)
            }
        }

        VStack(alignment: .leading, spacing: 10) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    headerInfo(statusLine: statusLine)
                    actionButton
                }
            } else {
                HStack(spacing: 10) {
                    headerInfo(statusLine: statusLine)
                    Spacer(minLength: 4)
                    actionButton
                }
            }

            Divider()

            rangePickerBar

            if selectedRange == .selectedMonth && !scanState.isScanning {
                HStack(spacing: 5) {
                    Image(systemName: "calendar")
                        .font(.caption2)
                        .foregroundStyle(C.barAccent)
                    Text("将分段回溯 \(DataAnomalyRecord.monthTitle(for: selectedMonthKey)) 整月曲线，自动补齐本月报告中的超标与同值记录")
                        .font(.caption2)
                        .foregroundStyle(C.sub)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if scanState.isScanning {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: max(0.05, scanState.scanProgressFraction))
                        .tint(C.barAccent)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: scanState.scanProgressFraction)
                    Text(scanState.scanProgressText)
                        .font(.caption2)
                        .foregroundStyle(C.sub)
                        .lineLimit(1)
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.86), value: scanState.isScanning)
        .padding(13)
        .elevatedCard(cornerRadius: 16, shadowRadius: 4)
    }

    private func headerInfo(statusLine: String) -> some View {
        HStack(spacing: 9) {
            Circle()
                .fill(store.config.autoScanEnabled ? C.okGreen : C.sub.opacity(0.45))
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text("异常巡检 · \(scanTargetName)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(C.text)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                Text(statusLine)
                    .font(.caption2)
                    .foregroundStyle(C.sub)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var rangePickerBar: some View {
        if dynamicTypeSize.isAccessibilitySize {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(DataAnomalyScanRange.allCases) { item in
                        rangeButton(item, fillWidth: false)
                    }
                }
            }
        } else {
            HStack(spacing: 6) {
                ForEach(DataAnomalyScanRange.allCases) { item in
                    rangeButton(item, fillWidth: true)
                }
            }
        }
    }

    private func rangeButton(_ item: DataAnomalyScanRange, fillWidth: Bool) -> some View {
        let isSelected = (selectedRange == item)
        let title = item.chipTitle(selectedMonthKey: selectedMonthKey, currentMonthKey: currentMonthKey)
        return Button {
            guard !scanState.isScanning else { return }
            Haptics.selection()
            if reduceMotion {
                selectedRange = item
            } else {
                withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                    selectedRange = item
                }
            }
        } label: {
            Text(title)
                .font(.caption.weight(isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? C.barAccent : C.bodyText)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .padding(.horizontal, fillWidth ? 6 : 11)
                .frame(maxWidth: fillWidth ? .infinity : nil, minHeight: 34)
                .background {
                    if isSelected {
                        if #available(iOS 16.0, *) {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(C.barAccent.opacity(colorScheme == .dark ? 0.22 : 0.12))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .strokeBorder(C.barAccent.opacity(colorScheme == .dark ? 0.50 : 0.35), lineWidth: 0.9)
                                )
                                .matchedGeometryEffect(id: "scanRangePill", in: rangePillNS)
                        } else {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(C.barAccent.opacity(colorScheme == .dark ? 0.22 : 0.12))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .strokeBorder(C.barAccent.opacity(colorScheme == .dark ? 0.50 : 0.35), lineWidth: 0.9)
                                )
                        }
                    } else {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(C.cardBg)
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(C.cardHairline, lineWidth: 0.6)
                            )
                    }
                }
                .frame(minHeight: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
        .disabled(scanState.isScanning)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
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
        VStack(spacing: 0) {
            BlueHeader(
                title: "核实与恢复记录",
                trailing: AnyView(
                    Button {
                        onSave(status, reason, hasRecovered ? max(record.startedAt, recoveredAt) : nil, hasRecovered ? recoveredValue : "")
                        dismiss()
                    } label: {
                        HeaderGlassPill {
                            Text("保存")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                        }
                    }
                    .buttonStyle(.plain)
                ),
                back: { dismiss() }
            )
            Form {
                Section("异常摘要") {
                    workOrderValue("所属厂区", record.plantName.isEmpty ? "当前厂区" : record.plantName)
                    workOrderValue("测点名称", record.pointName)
                    workOrderValue("异常类型", record.kind.title)
                    workOrderValue(record.kind == .exceedance ? "超标时间" : (record.kind == .flatline ? "同值起始" : "发生时间"), DataAnomalyRecord.shortDateTime(record.startedAt))
                    if !record.observedValue.isEmpty {
                        workOrderValue(record.kind == .flatline ? "恒定读数" : "超标读数", record.observedValue)
                    }
                    if !record.hourlyAverageDetail.isEmpty {
                        workOrderValue("自然小时均值", record.hourlyAverageDetail)
                    }
                    let previewRecAt = hasRecovered ? max(record.startedAt, recoveredAt) : nil
                    let previewDuration = previewRecAt.map { DataAnomalyRecord.safeMinutes(from: record.startedAt, to: $0) } ?? record.durationMinutes
                    let liveBrief = DataAnomalyRecord.makeLeaderBriefText(
                        kind: record.kind,
                        pointName: record.pointName,
                        startedAt: record.startedAt,
                        recoveredAt: previewRecAt,
                        durationMinutes: previewDuration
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
                    Toggle("已恢复正常", isOn: $hasRecovered.animation(.spring(response: 0.30, dampingFraction: 0.85)))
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
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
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
                            .frame(height: 92)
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
            .compactFormTopPadding(8)
            .background(C.bg)
            .environment(\.locale, Locale(identifier: "zh_CN"))
            .environment(\.timeZone, DateRangeBar.zone)
            .keyboardDoneToolbar()
            .dismissKeyboardOnDrag()
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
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
            outflowFlowUpperLimit: flowUpperForPick,
            unitText: unitText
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
        _selectedIDs = State(initialValue: Set(found.filter { !$0.isPHHourlyExempt }.map(\.id)))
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

    private func recomputeAutoDetections() {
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
        selectedIDs = Set(updated.filter { !$0.isPHHourlyExempt }.map(\.id))
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(
                title: "导入曲线异常与恢复",
                trailing: AnyView(
                    Button {
                        performImport()
                    } label: {
                        HeaderGlassPill {
                            Text(confirmTitle)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(!canConfirm)
                ),
                back: { dismiss() }
            )
            Form {
                Section {
                    workOrderValue("测点", pointName)
                    if plantOptions.count > 1 {
                        StableFormPickerRow(
                            title: "所属厂区",
                            valueText: plantOptions.first(where: { $0.id == selectedPlantID })?.name ?? "请选择",
                            items: plantOptions.map { opt in
                                StablePopoverMenuItem(id: opt.id, title: opt.name, isSelected: opt.id == selectedPlantID)
                            }
                        ) { nextID in
                            guard nextID != selectedPlantID else { return }
                            selectedPlantID = nextID
                            recomputeAutoDetections()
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
                        let excludedReason = DataAnomalyStore.exclusionReason(
                            kind: DataAnomalyDetector.isInflowPoint(pointName) ? .flatline : .exceedance,
                            source: .curveImport,
                            pointName: pointName,
                            unitText: unitText,
                            inflowOutflowOnly: false
                        )
                        Section {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(excludedReason != nil ? "该测点已按规则排除自动异常统计" : "当前时段曲线未自动检出超标或连续同值")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(excludedReason != nil ? C.warnOrange : C.text)
                                Text(excludedReason ?? "可切换到上方「曲线选点导入」，直接从当前曲线的采样时刻中指定异常发生点与恢复正常点导入报告。")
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
                                                Text(rec.isPHHourlyExempt ? "pH瞬时波动" : rec.kind.title)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(rec.isPHHourlyExempt ? C.okGreen : (rec.kind == .exceedance ? C.dangerRed : C.warnOrange))
                                                StatusPill(
                                                    text: rec.isPHHourlyExempt ? "均值达标·免报" : (rec.isRecovered ? "已识别恢复" : "尚未恢复"),
                                                    color: (rec.isPHHourlyExempt || rec.isRecovered) ? C.okGreen : C.dangerRed
                                                )
                                            }
                                            Text(rec.leaderBriefText)
                                                .font(.caption.weight(.medium).monospacedDigit())
                                                .foregroundStyle(C.text)
                                            if !rec.observedValue.isEmpty {
                                                Text(rec.kind == .flatline ? "恒定 \(rec.observedValue)" : rec.observedValue)
                                                    .font(.caption.weight(.semibold).monospacedDigit())
                                                    .foregroundStyle(rec.isPHHourlyExempt ? C.okGreen : (rec.kind == .exceedance ? C.dangerRed : C.warnOrange))
                                            }
                                            if !rec.hourlyAverageDetail.isEmpty {
                                                Text(rec.hourlyAverageDetail)
                                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                                    .foregroundStyle(rec.hourlyAverageCompliant == true ? C.okGreen : C.dangerRed)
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
                            } else if SCADALimitPresets.isPHName(pointName) {
                                workOrderValue("异常类型", "数据超标（出水 pH 不计同值）")
                            } else {
                                Picker("异常类型", selection: $manualKind) {
                                    Text("数据超标").tag(DataAnomalyRecord.Kind.exceedance)
                                    Text("数据同值").tag(DataAnomalyRecord.Kind.flatline)
                                }
                                .pickerStyle(.segmented)
                                .onChange(of: manualKind) { _ in Haptics.selection() }
                            }

                            StableFormPickerRow(
                                title: "异常发生点",
                                valueText: sampleLabel(at: startPickerBinding.wrappedValue),
                                items: pickableSamples.indices.map { idx in
                                    StablePopoverMenuItem(
                                        id: String(idx),
                                        title: sampleLabel(at: idx),
                                        isSelected: idx == startPickerBinding.wrappedValue
                                    )
                                },
                                minWidth: 220,
                                maxWidth: 300
                            ) { raw in
                                if let idx = Int(raw) {
                                    startPickerBinding.wrappedValue = idx
                                }
                            }

                            if canPickRecoverySample {
                                Toggle("同时导入恢复数据点", isOn: $hasRecoverySample)
                                    .tint(C.bar)

                                if hasRecoverySample {
                                    let recoverIndices = Array((safeStartIndex + 1)..<pickableSamples.count)
                                    StableFormPickerRow(
                                        title: "恢复正常点",
                                        valueText: sampleLabel(at: recoverPickerBinding.wrappedValue),
                                        items: recoverIndices.map { idx in
                                            StablePopoverMenuItem(
                                                id: String(idx),
                                                title: sampleLabel(at: idx),
                                                isSelected: idx == recoverPickerBinding.wrappedValue
                                            )
                                        },
                                        minWidth: 220,
                                        maxWidth: 300
                                    ) { raw in
                                        if let idx = Int(raw) {
                                            recoverPickerBinding.wrappedValue = idx
                                        }
                                    }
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
            .compactFormTopPadding(8)
            .background(C.bg)
            .keyboardDoneToolbar()
            .dismissKeyboardOnDrag()
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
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
            let accepted = chosen.filter { DataAnomalyStore.shared.isRecordAccepted($0) }
            guard !accepted.isEmpty else {
                Haptics.warning()
                let reason = chosen.first.flatMap {
                    DataAnomalyStore.exclusionReason(
                        kind: $0.kind,
                        source: $0.source,
                        pointName: $0.pointName,
                        unitText: $0.unitText,
                        inflowOutflowOnly: false
                    )
                } ?? "该测点已按规则排除，未计入异常档案"
                app.show(reason, style: .warning)
                dismiss()
                return
            }
            let res = DataAnomalyStore.shared.importCurveRecords(accepted)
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
            outflowFlowUpperLimit: flowUpper,
            unitText: unitText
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

        let isPHManual = SCADALimitPresets.isPHName(pointName)
        let effectiveManualKind: DataAnomalyRecord.Kind = isPHManual ? .exceedance : manualKind
        let phManualEval: DataAnomalyDetector.PHHourlyEvaluation? = {
            guard isPHManual, let effLimit else { return nil }
            return DataAnomalyDetector.evaluatePHHourlyAverages(
                samples: samples,
                startedAt: startSample.time,
                endedAt: endTime,
                isRecovered: recSample != nil,
                violatedUpper: isUpper,
                limit: effLimit
            )
        }()

        let rec = DataAnomalyRecord(
            id: UUID().uuidString,
            dedupKey: dedup,
            kind: effectiveManualKind,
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
            hourlyAverage: phManualEval?.worstAverage,
            hourlyAverageCompliant: phManualEval?.isCompliant,
            hourlyAverageDetail: phManualEval?.detailText ?? "",
            detectedAt: Date(),
            durationMinutes: durMin,
            sampleCount: max(1, rawSlice.count),
            observedValue: obsText,
            thresholdText: thresholdStr,
            reason: manualReason.trimmingCharacters(in: .whitespacesAndNewlines),
            operatorName: operatorName
        )
        if let excludedReason = DataAnomalyStore.exclusionReason(
            kind: rec.kind,
            source: rec.source,
            pointName: rec.pointName,
            unitText: rec.unitText,
            inflowOutflowOnly: false
        ) {
            Haptics.warning()
            app.show(excludedReason, style: .warning)
            return
        }
        if effectiveManualKind == .flatline {
            let minHours = max(1, DataAnomalyStore.shared.config.flatlineHours)
            if rec.effectiveFlatlineMinutes < minHours * 60 {
                Haptics.warning()
                app.show("同值持续不足 \(minHours) 小时，按当前规则不记录异常", style: .warning)
                return
            }
        }
        if isPHManual && phManualEval?.isCompliant != false {
            Haptics.warning()
            let detail = phManualEval?.detailText.isEmpty == false ? "（\(phManualEval!.detailText)）" : ""
            app.show("该时段出水 pH 小时均值在 6~9 正常范围内\(detail)，不记录异常", style: .warning)
            return
        }
        guard DataAnomalyStore.shared.isRecordAccepted(rec) else {
            Haptics.warning()
            app.show("未选择有效授权厂区，未能保存", style: .warning)
            return
        }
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
    var initialStart: Date = Date().addingTimeInterval(-6 * 3600)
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
        initialStart: Date = Date().addingTimeInterval(-6 * 3600),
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
        VStack(spacing: 0) {
            BlueHeader(
                title: "登记数据异常报告",
                trailing: AnyView(
                    Button {
                        saveManual()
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
                back: { dismiss() }
            )
            Form {
                Section("异常基本信息") {
                    if plantOptions.count > 1 {
                        StableFormPickerRow(
                            title: "所属厂区",
                            valueText: plantOptions.first(where: { $0.id == plantID })?.name ?? "请选择",
                            items: plantOptions.map { opt in
                                StablePopoverMenuItem(id: opt.id, title: opt.name, isSelected: opt.id == plantID)
                            }
                        ) { nextID in
                            plantID = nextID
                        }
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
                    .id(isInflow)
                    .frame(minHeight: 32)
                    .onChange(of: kind) { newKind in
                        Haptics.selection()
                        if DataAnomalyDetector.isInflowPoint(pointName) && newKind == .exceedance {
                            kind = .flatline
                        }
                    }

                    TextField("测点名称（如 出水总氮、出水 COD）", text: Binding(
                        get: { pointName },
                        set: { newName in
                            pointName = newName
                            if DataAnomalyDetector.isInflowPoint(newName) && kind == .exceedance {
                                kind = .flatline
                            }
                        }
                    ))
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
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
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
                    Toggle("已恢复正常", isOn: $hasRecovered.animation(.spring(response: 0.30, dampingFraction: 0.85)))
                        .tint(C.bar)
                    if hasRecovered {
                        DatePicker("恢复时间", selection: $endDate, in: startDate..., displayedComponents: [.date, .hourAndMinute])
                        TextField("恢复读数（选填，如 13.8 mg/L）", text: $recoveredValue)
                    }
                    TextField(kind == .flatline ? "恒定数值（如 18.4 mg/L）" : "超标峰值（如 0.62 mg/L）", text: $observedValue)
                    TextField(kind == .flatline ? "说明（如 连续 6 小时无变化）" : "限值说明（选填，如 ≤0.5 mg/L）", text: $thresholdText)
                }
                .listRowBackground(C.surface)

                Section("原因与处理备注") {
                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $reason)
                            .frame(height: 88)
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
            .compactFormTopPadding(8)
            .background(C.bg)
            .environment(\.locale, Locale(identifier: "zh_CN"))
            .environment(\.timeZone, DateRangeBar.zone)
            .keyboardDoneToolbar()
            .dismissKeyboardOnDrag()
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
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
        guard DataAnomalyStore.shared.isRecordAccepted(rec) else {
            Haptics.warning()
            app.show("未选择有效授权厂区，未能保存", style: .warning)
            return
        }
        let outcome = DataAnomalyStore.shared.upsert(rec)
        Haptics.success()
        switch outcome {
        case .inserted:
            app.show("已记入数据异常报告", style: .success)
        case .updated:
            app.show("已合并更新对应异常报告", style: .success)
        case .unchanged:
            app.show("该异常报告已在档案中")
        }
        dismiss()
    }
}

// MARK: - 双代际自适应控制栏视觉修饰器（iOS 26/27 原生液态玻璃 / iOS 15–18 经典精致表面）

private struct AnomalySegmentedTrackModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background(colorScheme == .dark ? Color(hex: 0x1A1B20) : Color(hex: 0xE6E9F0), in: Capsule())
            .overlay(
                Capsule().strokeBorder(
                    colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.055),
                    lineWidth: 0.75
                )
            )
    }
}

private struct AnomalyToolbarContainerModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let isAccessibilityStack: Bool

    func body(content: Content) -> some View {
        // 含多个 Menu 的组合控制栏不直接对父容器套 `.glassEffect`，
        // 彻底避免 iOS 26 点击年份/厂区 Menu 时液态玻璃 morph 动画劫持整条父栏导致右侧厂区被挤压出屏和背景重影。
        let radius: CGFloat = isAccessibilityStack ? 14 : 22
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(C.surface, in: shape)
            .overlay(shape.strokeBorder(C.cardHairline, lineWidth: 0.75))
            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.0 : 0.045), radius: 5, x: 0, y: 1.5)
    }
}

// MARK: - 检测规则、标准与数据清理弹窗

private struct DataAnomalySettingsSheet: View {
    @ObservedObject var store: DataAnomalyStore
    let plantID: String
    let plantName: String
    let selectedMonthKey: String
    let scopePlantIDs: Set<String>?
    let scopeLabel: String
    let canViewMultiplePlants: Bool
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var demoNotice: (text: String, isWarning: Bool)?
    @State private var flowLimitText: String
    @State private var flowValidationError: String?
    @State private var pendingClearAction: ClearAction?
    @State private var shortFlatCount: Int
    @State private var monthCount: Int
    @State private var scopeCount: Int
    @State private var allAuthCount: Int
    private let hourChoices = [2, 3, 4, 6]

    private enum ClearAction: Identifiable {
        case shortFlatlines(hours: Int, count: Int)
        case currentMonth(monthKey: String, count: Int)
        case currentScope(count: Int)
        case allAuthorized(count: Int)

        var id: String {
            switch self {
            case .shortFlatlines(let h, _): return "short-\(h)"
            case .currentMonth(let mk, _): return "month-\(mk)"
            case .currentScope: return "scope"
            case .allAuthorized: return "all"
            }
        }
    }

    init(
        store: DataAnomalyStore,
        plantID: String,
        plantName: String,
        selectedMonthKey: String,
        scopePlantIDs: Set<String>?,
        scopeLabel: String,
        canViewMultiplePlants: Bool
    ) {
        self.store = store
        self.plantID = plantID
        self.plantName = plantName
        self.selectedMonthKey = selectedMonthKey
        self.scopePlantIDs = scopePlantIDs
        self.scopeLabel = scopeLabel
        self.canViewMultiplePlants = canViewMultiplePlants
        let initial: Double? = plantID.isEmpty
            ? store.config.outflowFlowUpperLimit
            : store.config.outflowFlowUpperLimitByPlant[plantID]
        _flowLimitText = State(initialValue: initial.map { SCADALimitRange.fmt($0) } ?? "")
        _shortFlatCount = State(initialValue: store.countFlatlineShorterThan(hours: store.config.flatlineHours, plantIDs: scopePlantIDs))
        _monthCount = State(initialValue: store.countRecords(forMonth: selectedMonthKey, plantIDs: scopePlantIDs))
        _scopeCount = State(initialValue: store.countRecords(plantIDs: scopePlantIDs))
        _allAuthCount = State(initialValue: store.countRecords(plantIDs: nil))
    }

    private func refreshCounts() {
        shortFlatCount = store.countFlatlineShorterThan(hours: store.config.flatlineHours, plantIDs: scopePlantIDs)
        monthCount = store.countRecords(forMonth: selectedMonthKey, plantIDs: scopePlantIDs)
        scopeCount = store.countRecords(plantIDs: scopePlantIDs)
        allAuthCount = store.countRecords(plantIDs: nil)
    }

    private var flowPlaceholder: String {
        if !plantID.isEmpty, let global = store.config.outflowFlowUpperLimit, global.isFinite, global > 0 {
            return "沿用全局 \(SCADALimitRange.fmt(global))"
        }
        return "留空不报超标"
    }

    private var flowSectionFooter: String {
        if plantID.isEmpty {
            return "仅针对出水瞬时流量（m³/h），自动排除累计/累积水量表。输入数值后，各厂区瞬时流量超过该值即自动记录超标、触发报警并追踪恢复时间；各厂区也可切到单厂后单独设置。留空则仅查同值、不报流量超标。"
        }
        if let global = store.config.outflowFlowUpperLimit, global.isFinite, global > 0 {
            return "专用于「\(plantName)」的出水瞬时流量（m³/h）超标上限（自动排除累计/累积流量）：超过该值即自动记入超标报告并报警，回落至上限以内自动记录恢复时间；留空则沿用全局默认上限（\(SCADALimitRange.fmt(global)) m³/h）。"
        }
        return "专用于「\(plantName)」的出水瞬时流量（m³/h）超标上限（自动排除累计/累积流量）：超过该值即自动记入超标报告并报警，回落至上限以内自动记录恢复时间；留空则不报流量超标。"
    }

    private func parseFlowLimitInput(_ raw: String) -> (valid: Bool, value: Double?) {
        let normalized = NumericInputParser.normalize(raw)
        if normalized.isEmpty {
            return (true, nil)
        }
        if let val = NumericInputParser.parseSignedBound(normalized), val > 0 {
            return (true, val)
        }
        return (false, nil)
    }

    private func validateFlowLimitInput(_ raw: String) {
        let parsed = parseFlowLimitInput(raw)
        flowValidationError = parsed.valid ? nil : "请输入大于 0 的数字（例如 120）"
    }

    @discardableResult
    private func commitFlowLimitIfValid() -> Bool {
        let parsed = parseFlowLimitInput(flowLimitText)
        guard parsed.valid else {
            flowValidationError = "请输入大于 0 的数字（例如 120）"
            return false
        }
        flowValidationError = nil
        store.config.setOutflowFlowUpperLimit(parsed.value, forPlantID: plantID)
        return true
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(
                title: "异常检测规则",
                back: {
                    guard commitFlowLimitIfValid() else {
                        Haptics.warning()
                        return
                    }
                    dismiss()
                }
            )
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
                    footer: Text("仅连续达到或超过设定时长（默认 6 小时）才记录「数据同值」异常并报警，低于设定时长一律不记录；调高时长时自动清除历史短同值记录（出水 pH 不统计同值）。")
                ) {
                    StableFormPickerRow(
                        title: "连续同值时长",
                        valueText: "连续 \(store.config.flatlineHours) 小时同值无变化",
                        items: hourChoices.map { h in
                            StablePopoverMenuItem(
                                id: String(h),
                                title: "连续 \(h) 小时同值无变化",
                                isSelected: h == store.config.flatlineHours
                            )
                        },
                        minWidth: 210,
                        maxWidth: 280
                    ) { raw in
                        if let h = Int(raw) {
                            store.config.flatlineHours = h
                        }
                    }
                    .onChange(of: store.config.flatlineHours) { newHours in
                        let purged = store.lastAutoPurgedShortFlatlineCount
                        if purged > 0 {
                            app.show("已设为 ≥\(newHours) 小时才记录同值，并自动清除 \(purged) 条旧短同值", style: .success)
                        } else {
                            app.show("已设为连续 ≥\(newHours) 小时同值才记录异常")
                        }
                    }
                }
                .listRowBackground(C.surface)

                Section(
                    header: Text("自动检测范围"),
                    footer: Text("出水 COD/氨氮/TP/TN/瞬时流量同步查超标与同值；出水 pH 不查同值，仅在自然小时均值 <6 或 >9 时记录超标异常（瞬时跌落但小时均值在 6~9 内不记异常）；进水仅统计 COD 与氨氮同值。")
                ) {
                    Toggle("仅检测进出水核心测点", isOn: $store.config.inflowOutflowOnly)
                        .tint(C.bar)
                    Toggle("夜间停泵零流量忽略同值误报", isOn: $store.config.ignoreZeroFlowFlatline)
                        .tint(C.bar)
                }
                .listRowBackground(C.surface)

                Section(
                    header: Text("出水瞬时流量超标上限（自定义）"),
                    footer: Text(flowSectionFooter)
                ) {
                    HStack(spacing: 8) {
                        Text(plantID.isEmpty ? "全局默认上限" : "\(plantName) 上限")
                            .foregroundStyle(C.text)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                        Spacer(minLength: 8)
                        TextField(flowPlaceholder, text: $flowLimitText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .frame(minWidth: 68, maxWidth: 120)
                            .onChange(of: flowLimitText) { validateFlowLimitInput($0) }
                        Text("m³/h")
                            .font(.subheadline)
                            .foregroundStyle(C.sub)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        if !flowLimitText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Button {
                                Haptics.selection()
                                flowLimitText = ""
                                flowValidationError = nil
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

                Section("出水监测项") {
                    workOrderValue("出水 COD（化学需氧量）", "≤ 40 mg/L · 查同值")
                    workOrderValue("出水氨氮（NH3-N）", "≤ 5 mg/L · 查同值")
                    workOrderValue("出水总磷（TP）", "≤ 0.5 mg/L · 查同值")
                    workOrderValue("出水总氮（TN）", "≤ 15 mg/L · 查同值")
                    workOrderValue("出水酸碱度（pH）", "小时均值 6.0 ~ 9.0 · 不查同值")
                    let parsedPreview = parseFlowLimitInput(flowLimitText)
                    let activeFlowUpper: Double? = {
                        if parsedPreview.valid {
                            if let localVal = parsedPreview.value { return localVal }
                            return plantID.isEmpty ? nil : store.config.outflowFlowUpperLimit
                        }
                        return store.config.effectiveOutflowFlowUpperLimit(forPlantID: plantID)
                    }()
                    workOrderValue(
                        "出水瞬时流量（排除累计）",
                        activeFlowUpper.map { "> \(SCADALimitRange.fmt($0)) m³/h 超标 · 查同值" } ?? "未设上限 · 仅查同值"
                    )
                }
                .listRowBackground(C.surface)

                Section("进水监测项（仅查同值，不判超标）") {
                    workOrderValue("进水 COD", "仅查同值")
                    workOrderValue("进水氨氮", "仅查同值")
                }
                .listRowBackground(C.surface)

                Section(
                    header: Text("数据管理与清理"),
                    footer: Text("所有清理操作仅作用于当前账号授权范围内的本地历史档案，绝不影响其他账号或其他厂区数据；清除后可随时重新巡检或扫描全年。")
                ) {
                    workOrderValue("当前范围已存档", "\(scopeCount) 条记录")

                    Button {
                        Haptics.selection()
                        pendingClearAction = .shortFlatlines(hours: store.config.flatlineHours, count: shortFlatCount)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.body)
                                .foregroundStyle(shortFlatCount > 0 ? C.warnOrange : C.sub)
                                .frame(width: 22)
                            Text("清理低于 \(store.config.flatlineHours) 小时的旧同值记录")
                                .foregroundStyle(shortFlatCount > 0 ? C.warnOrange : C.sub)
                            Spacer()
                            Text("\(shortFlatCount) 条")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(C.sub)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .disabled(shortFlatCount == 0)

                    Button(role: .destructive) {
                        Haptics.selection()
                        pendingClearAction = .currentMonth(monthKey: selectedMonthKey, count: monthCount)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "calendar.badge.minus")
                                .font(.body)
                                .foregroundStyle(monthCount > 0 ? C.dangerRed : C.sub)
                                .frame(width: 22)
                            Text("清除 \(DataAnomalyRecord.monthTitle(for: selectedMonthKey)) 异常数据")
                                .foregroundStyle(monthCount > 0 ? C.dangerRed : C.sub)
                            Spacer()
                            Text("\(monthCount) 条")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(C.sub)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .disabled(monthCount == 0)

                    Button(role: .destructive) {
                        Haptics.selection()
                        pendingClearAction = .currentScope(count: scopeCount)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "trash")
                                .font(.body)
                                .foregroundStyle(scopeCount > 0 ? C.dangerRed : C.sub)
                                .frame(width: 22)
                            Text(scopePlantIDs == nil ? "清空本账号全部异常数据" : "清除「\(scopeLabel)」全部数据")
                                .foregroundStyle(scopeCount > 0 ? C.dangerRed : C.sub)
                            Spacer()
                            Text("\(scopeCount) 条")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(C.sub)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .disabled(scopeCount == 0)

                    if canViewMultiplePlants && scopePlantIDs != nil {
                        Button(role: .destructive) {
                            Haptics.selection()
                            pendingClearAction = .allAuthorized(count: allAuthCount)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "trash.fill")
                                    .font(.body)
                                    .foregroundStyle(allAuthCount > 0 ? C.dangerRed : C.sub)
                                    .frame(width: 22)
                                Text("清空本账号全部厂区数据")
                                    .foregroundStyle(allAuthCount > 0 ? C.dangerRed : C.sub)
                                Spacer()
                                Text("\(allAuthCount) 条")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(C.sub)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                        .disabled(allAuthCount == 0)
                    }
                }
                .listRowBackground(C.surface)

                Section("数据持久保存") {
                    Text("各账号与厂区的异常报告及规则设置独立保存在本机 Application Support 隔离档案目录：普通厂区账号仅保存和查看本厂数据、他厂账号互不可见；高权限领导账号可按板块或全部厂区汇总统计；退出/切换账号或清理缓存均不丢失。")
                        .font(.footnote)
                        .foregroundStyle(C.sub)
                }
                .listRowBackground(C.surface)
            }
            .hideScrollBackground()
            .compactFormTopPadding(8)
            .background(C.bg)
            .keyboardDoneToolbar()
            .dismissKeyboardOnDrag()
            .navigationPopGuard(disableEdgePop: flowValidationError != nil)
            .onDisappear {
                _ = commitFlowLimitIfValid()
            }
            .onChange(of: store.config.flatlineHours) { _ in
                refreshCounts()
            }
            .onChange(of: store.records.count) { _ in
                refreshCounts()
            }
            .alert(item: $pendingClearAction) { action in
                switch action {
                case .shortFlatlines(let hours, let count):
                    return Alert(
                        title: Text("清理旧同值记录？"),
                        message: Text("将清理当前范围内持续不足 \(hours) 小时的 \(count) 条自动同值记录（不影响已手工登记或超标记录）。"),
                        primaryButton: .destructive(Text("清理 \(count) 条")) {
                            let removed = store.purgeFlatlineShorterThan(hours: hours, plantIDs: scopePlantIDs)
                            Haptics.success()
                            app.show("已清理 \(removed) 条低于 \(hours) 小时的同值记录", style: .success)
                        },
                        secondaryButton: .cancel(Text("取消"))
                    )
                case .currentMonth(let mk, let count):
                    return Alert(
                        title: Text("清除当月异常数据？"),
                        message: Text("将永久删除「\(scopeLabel)」\(DataAnomalyRecord.monthTitle(for: mk)) 的 \(count) 条异常报告，清除后可重新巡检。"),
                        primaryButton: .destructive(Text("清除 \(count) 条")) {
                            let removed = store.clearRecords(forMonth: mk, plantIDs: scopePlantIDs)
                            Haptics.success()
                            app.show("已清除 \(removed) 条 \(DataAnomalyRecord.monthTitle(for: mk)) 异常记录", style: .success)
                        },
                        secondaryButton: .cancel(Text("取消"))
                    )
                case .currentScope(let count):
                    return Alert(
                        title: Text(scopePlantIDs == nil ? "清空本账号全部异常数据？" : "清除「\(scopeLabel)」全部数据？"),
                        message: Text("将永久删除 \(count) 条历史异常报告（此操作不可撤销，清除后可重新点击巡检或扫描全年）。"),
                        primaryButton: .destructive(Text("全部清除")) {
                            let removed = store.clearAllRecords(plantIDs: scopePlantIDs)
                            Haptics.success()
                            app.show("已清除 \(removed) 条异常记录", style: .success)
                        },
                        secondaryButton: .cancel(Text("取消"))
                    )
                case .allAuthorized(let count):
                    return Alert(
                        title: Text("清空全部厂区异常数据？"),
                        message: Text("将永久删除当前账号所辖全部厂区的 \(count) 条异常报告（此操作不可撤销）。"),
                        primaryButton: .destructive(Text("全部清空")) {
                            let removed = store.clearAllRecords(plantIDs: nil)
                            Haptics.success()
                            app.show("已清空本账号全部 \(removed) 条异常记录", style: .success)
                        },
                        secondaryButton: .cancel(Text("取消"))
                    )
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
    }
}

/// 直接在当前最顶层 UIViewController 上弹出原生 UIActivityViewController（消除 SwiftUI .sheet 包裹导致的双层转场与 iOS 15 弹窗异常）
@MainActor
private enum AnomalySharePresenter {
    static func present(items: [Any], retryCount: Int = 0) {
        guard !items.isEmpty else { return }
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let root = scene.windows.first(where: \.isKeyWindow)?.rootViewController ?? scene.windows.first?.rootViewController else {
            return
        }
        var presenter = root
        while let presented = presenter.presentedViewController, !presented.isBeingDismissed {
            presenter = presented
        }
        if presenter.presentedViewController != nil {
            guard retryCount < 4 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                present(items: items, retryCount: retryCount + 1)
            }
            return
        }
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        presenter.present(controller, animated: true)
    }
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
    var onAcknowledge: (() -> Void)? = nil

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
            let acknowledgeBtn = Button {
                Haptics.selection()
                withAnimation(.easeOut(duration: 0.2)) {
                    store.acknowledgeOngoingAlarms(alarms.map(\.id))
                }
                onAcknowledge?()
            } label: {
                Text("已知悉")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(accent)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(accent.opacity(colorScheme == .dark ? 0.22 : 0.14), in: Capsule())
                    .overlay(Capsule().strokeBorder(accent.opacity(0.35), lineWidth: 0.8))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("已知悉，收起本次报警提醒与灵动岛")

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
                        HStack(spacing: 4) {
                            openReportBtn
                            acknowledgeBtn
                        }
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
                            .minimumScaleFactor(0.85)
                        Spacer(minLength: 4)
                        HStack(spacing: 4) {
                            openReportBtn
                            acknowledgeBtn
                        }
                    }
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    let distinctAlarmPlants = Set(alarms.map(\.plantID).filter { !$0.isEmpty })
                    let showPlantTag = (plantID == nil && distinctAlarmPlants.count > 1)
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
                                    if showPlantTag && !item.plantName.isEmpty {
                                        Text(item.plantName)
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(C.barAccent)
                                            .lineLimit(1)
                                    }
                                    Text(item.pointName)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(C.text)
                                        .lineLimit(1)
                                    if isFlat && !item.observedValue.isEmpty {
                                        Text(item.observedValue)
                                            .font(.caption.weight(.bold).monospacedDigit())
                                            .foregroundStyle(C.warnOrange)
                                            .lineLimit(1)
                                    }
                                    Text(tagText)
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 6.5)
                                        .padding(.vertical, 2)
                                        .background(tagBg, in: Capsule())
                                }
                                .fixedSize(horizontal: true, vertical: false)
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
    @ObservedObject private var limitStore = SCADALimitStore.shared

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: alertChannel.latestAlertEvent?.id) { _ in
                guard app.loggedIn, let event = alertChannel.latestAlertEvent else { return }
                app.show(event.message, style: .warning)
            }
            .onChange(of: limitStore.latestAlertBanner?.id) { _ in
                guard app.loggedIn, let banner = limitStore.latestAlertBanner else { return }
                app.show(banner.message, style: .warning)
            }
    }
}

/// 独立可搜索厂区/板块选择器：不观察 `DataAnomalyStore`，彻底根治后台扫描更新记录时系统 Menu 自动跳回顶部的痛点
private struct AnomalyScopePickerSheet: View {
    let snapshot: DataAnomalyScreen.ScopePickerSnapshot
    let onSelect: (DataAnomalyScreen.ScopeSelection) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var matchingSectors: [DataAnomalyScreen.ScopePickerSnapshot.SectorEntry] {
        let q = trimmedQuery
        guard !q.isEmpty else { return snapshot.sectors }
        return snapshot.sectors.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    private var matchingSectorPlants: [(sector: DataAnomalyScreen.ScopePickerSnapshot.SectorEntry, plants: [DataAnomalyScreen.ScopePickerSnapshot.PlantEntry])] {
        let q = trimmedQuery
        return snapshot.sectors.compactMap { sec in
            let list = q.isEmpty
                ? sec.plants
                : sec.plants.filter { $0.name.localizedCaseInsensitiveContains(q) || sec.name.localizedCaseInsensitiveContains(q) }
            return list.isEmpty ? nil : (sec, list)
        }
    }

    private var matchingFlatPlants: [DataAnomalyScreen.ScopePickerSnapshot.PlantEntry] {
        let q = trimmedQuery
        guard !q.isEmpty else { return snapshot.plants }
        return snapshot.plants.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        let content = StackNavigation(lightStatusBar: false) {
            VStack(spacing: 0) {
                if snapshot.plants.count > 6 || !snapshot.sectors.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.footnote)
                            .foregroundStyle(C.sub)
                        TextField("搜索厂区或板块（共 \(snapshot.plants.count) 厂）", text: $searchText)
                            .font(.system(size: 14.5))
                            .submitLabel(.search)
                            .disableAutocorrection(true)
                        if !searchText.isEmpty {
                            Button { searchText = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(C.sub)
                                    .frame(width: 36, height: 36)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清除搜索")
                        }
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, searchText.isEmpty ? 12 : 4)
                    .frame(minHeight: 40)
                    .adaptiveSearchField()
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 6)
                }

                List {
                    if trimmedQuery.isEmpty {
                        Section {
                            scopeRow(
                                title: snapshot.plants.count > 1 ? "全部厂区（\(snapshot.plants.count) 厂）" : "全部厂区",
                                systemImage: "building.2.fill",
                                selected: snapshot.current == .all
                            ) {
                                Haptics.selection()
                                onSelect(.all)
                                dismiss()
                            }
                        }
                        .listRowBackground(C.surface)
                    }

                    if !snapshot.sectors.isEmpty {
                        if !matchingSectors.isEmpty {
                            Section("按板块查看") {
                                ForEach(matchingSectors) { sec in
                                    scopeRow(
                                        title: "\(sec.name)（\(sec.plants.count) 厂）",
                                        systemImage: "square.grid.2x2.fill",
                                        selected: snapshot.current == .sector(sec.id)
                                    ) {
                                        Haptics.selection()
                                        onSelect(.sector(sec.id))
                                        dismiss()
                                    }
                                }
                            }
                            .listRowBackground(C.surface)
                        }

                        ForEach(matchingSectorPlants, id: \.sector.id) { group in
                            Section(group.sector.name) {
                                ForEach(group.plants) { plant in
                                    scopeRow(
                                        title: plant.name,
                                        systemImage: "building.fill",
                                        selected: snapshot.current == .plant(plant.id)
                                    ) {
                                        Haptics.selection()
                                        onSelect(.plant(plant.id))
                                        dismiss()
                                    }
                                }
                            }
                            .listRowBackground(C.surface)
                        }

                        if matchingSectors.isEmpty && matchingSectorPlants.isEmpty {
                            Section {
                                EmptyHint(text: "未找到包含「\(trimmedQuery)」的厂区或板块", systemImage: "magnifyingglass")
                                    .frame(maxWidth: .infinity)
                            }
                            .listRowBackground(Color.clear)
                        }
                    } else {
                        Section("选择厂区") {
                            if matchingFlatPlants.isEmpty {
                                EmptyHint(text: "未找到包含「\(trimmedQuery)」的厂区", systemImage: "magnifyingglass")
                                    .frame(maxWidth: .infinity)
                            } else {
                                ForEach(matchingFlatPlants) { plant in
                                    scopeRow(
                                        title: plant.name,
                                        systemImage: "building.fill",
                                        selected: snapshot.current == .plant(plant.id)
                                    ) {
                                        Haptics.selection()
                                        onSelect(.plant(plant.id))
                                        dismiss()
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
                .compactFormTopPadding(6)
            }
            .background(C.bg.ignoresSafeArea())
            .navigationTitle("选择查看范围")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .dismissKeyboardOnDrag()

        if #available(iOS 16.0, *) {
            content
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        } else {
            content
                .background(
                    LegacySheetDetentConfigurator(prefersMedium: true, prefersGrabberVisible: true, cornerRadius: 20)
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                )
        }
    }

    private func scopeRow(title: String, systemImage: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(selected ? C.barAccent : C.sub)
                    .frame(width: 20)
                Text(title)
                    .font(.system(size: 15, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? C.barAccent : C.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 6)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(C.barAccent)
                }
            }
            .frame(minHeight: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
