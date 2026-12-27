import SwiftUI
import UIKit

// MARK: - 全厂分工艺段设备监控 + 启停记录 + 故障信息（100% 真实 SCADA 实时/历史数据）

struct PlantEquipmentPoint: Identifiable, Codable, Equatable, Sendable {
    enum Role: String, Codable, Equatable, Sendable {
        case run
        case fault
        case remote
        case autoMode
        case control
        case valveState
        case frequencySet
        case frequencyFeedback
        case electrical
        case otherParam
    }

    let id: String
    let pointID: String
    let rawName: String
    let shortLabel: String
    let value: String
    let unit: String
    let digital: Bool
    let role: Role
    let sectionCode: String
    let sectionName: String

    var numericValue: Double? {
        let cleaned = PlantReadingValue.clean(value)
        guard !cleaned.isEmpty else { return nil }
        if let d = Double(cleaned), d.isFinite { return d }
        return SCADALimitStore.parseNumericValue(cleaned)
    }

    var isActiveDigital: Bool? {
        guard digital, let num = PlantEquipmentAggregator.parseDigitalValue(value) else { return nil }
        return num > 0.5
    }

    var formattedDisplayValue: String {
        let cleaned = PlantReadingValue.clean(value)
        guard !cleaned.isEmpty else { return "—" }
        if digital { return cleaned }
        return PlantReadingValue.displayValue(PlantReadingValue.withUnit(cleaned, unit: unit))
    }

    /// 角色感知的开关量状态文案（避免把远程/手自动/阀位误标为「运行/停止」）
    var roleAwareDigitalStatus: (label: String, color: Color, active: Bool) {
        guard let active = isActiveDigital else {
            return ("无状态", Color(uiColor: .systemGray3), false)
        }
        switch role {
        case .fault:
            return active ? ("故障报警", C.dangerRed, true) : ("正常", C.okGreen, false)
        case .remote:
            let localPrimary = (rawName.contains("就地") || rawName.contains("本地")) && !rawName.contains("远程")
            let isRemote = localPrimary ? !active : active
            return isRemote ? ("远程", C.barAccent, true) : ("就地", C.sub, false)
        case .autoMode:
            let manualPrimary = rawName.contains("手动") && !rawName.contains("自动")
            let isAuto = manualPrimary ? !active : active
            return isAuto ? ("自动", C.barAccent, true) : ("手动", C.sub, false)
        case .valveState:
            if rawName.contains("关到位") || (rawName.contains("关") && !rawName.contains("开")) {
                return active ? ("关到位", C.sub, false) : ("未关到位", C.barAccent, true)
            }
            if rawName.contains("开到位") {
                return active ? ("开到位", C.okGreen, true) : ("未开到位", C.sub, false)
            }
            return active ? ("开启", C.okGreen, true) : ("关闭", C.sub, false)
        default:
            let isStopChannel = (rawName.contains("停止") || rawName.contains("停机")) && !rawName.contains("运行") && !rawName.contains("启停")
            let running = isStopChannel ? !active : active
            return running ? ("运行", C.okGreen, true) : ("停止", C.sub, false)
        }
    }
}

struct PlantEquipmentDevice: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let name: String
    let sectionCode: String
    let sectionName: String
    let runPoint: PlantEquipmentPoint?
    let faultPoint: PlantEquipmentPoint?
    let remotePoint: PlantEquipmentPoint?
    let autoPoint: PlantEquipmentPoint?
    let controlPoint: PlantEquipmentPoint?
    let extraParams: [PlantEquipmentPoint]
    let allPoints: [PlantEquipmentPoint]

    var isValveOnly: Bool {
        runPoint == nil && controlPoint == nil && allPoints.contains(where: { $0.role == .valveState })
    }

    /// `true` 运行中/开启，`false` 已停止/关闭，`nil` 未知/无运行测点
    var isRunning: Bool? {
        let runCandidates = allPoints.filter { $0.role == .run }
        let effectiveRuns = runCandidates.isEmpty ? [runPoint].compactMap { $0 } : runCandidates
        var sawRunReading = false
        for r in effectiveRuns {
            guard let active = r.isActiveDigital else { continue }
            sawRunReading = true
            let isStop = (r.rawName.contains("停止") || r.rawName.contains("停机"))
                && !r.rawName.contains("运行") && !r.rawName.contains("启停")
            let running = isStop ? !active : active
            if running { return true }
        }
        if sawRunReading { return false }
        if let c = controlPoint?.isActiveDigital { return c }
        // 阀门/闸门类设备回退使用开到位/关到位/开度判定开启或关闭
        if let openPt = allPoints.first(where: { $0.role == .valveState && $0.digital && $0.rawName.contains("开") }),
           let active = openPt.isActiveDigital {
            return active
        }
        if let closePt = allPoints.first(where: { $0.role == .valveState && $0.digital && $0.rawName.contains("关") }),
           let active = closePt.isActiveDigital {
            return !active
        }
        if let openingPt = allPoints.first(where: { $0.role == .valveState && !$0.digital }),
           let val = openingPt.numericValue {
            return val > 5.0
        }
        return nil
    }

    var activeStatusTitle: String { isValveOnly ? "开启" : "运行" }
    var inactiveStatusTitle: String { isValveOnly ? "关闭" : "停止" }

    /// `true` 存在故障信号，`false` 正常，`nil` 无故障测点
    var isFaulty: Bool? {
        faultPoint?.isActiveDigital
    }

    var controlModeBadge: String? {
        var parts: [String] = []
        if let r = remotePoint, let active = r.isActiveDigital {
            if (r.rawName.contains("就地") || r.rawName.contains("本地")) && !r.rawName.contains("远程") {
                parts.append(active ? "就地" : "远程")
            } else {
                parts.append(active ? "远程" : "就地")
            }
        }
        if let a = autoPoint, let active = a.isActiveDigital {
            if a.rawName.contains("手动") && !a.rawName.contains("自动") {
                parts.append(active ? "手动" : "自动")
            } else {
                parts.append(active ? "自动" : "手动")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "·")
    }

    var primaryMetricText: String? {
        if let freq = extraParams.first(where: { $0.role == .frequencyFeedback && $0.numericValue != nil }) {
            return freq.formattedDisplayValue
        }
        if let elec = extraParams.first(where: { $0.role == .electrical && $0.numericValue != nil }) {
            return elec.formattedDisplayValue
        }
        if let opening = extraParams.first(where: { $0.role == .valveState && !$0.digital && $0.numericValue != nil }) {
            return "\(opening.shortLabel) \(opening.formattedDisplayValue)"
        }
        if let other = extraParams.first(where: { !$0.digital && $0.numericValue != nil }) {
            return "\(other.shortLabel) \(other.formattedDisplayValue)"
        }
        return nil
    }

    var primaryStartStopPoint: PlantEquipmentPoint? {
        let runCandidates = allPoints.filter { $0.role == .run }
        if let activeRun = runCandidates.first(where: { $0.isActiveDigital == true && !($0.rawName.contains("停止") && !$0.rawName.contains("运行")) }) {
            return activeRun
        }
        if let explicitRun = runCandidates.first(where: { $0.rawName.contains("运行") || $0.rawName.contains("运转") }) {
            return explicitRun
        }
        return runPoint ?? controlPoint
            ?? allPoints.first(where: { $0.digital && $0.role == .valveState && $0.rawName.contains("开") })
            ?? allPoints.first(where: { $0.digital && $0.role == .valveState })
    }
}

struct PlantEquipmentSectionGroup: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let code: String
    let name: String
    let devices: [PlantEquipmentDevice]

    var runningCount: Int { devices.filter { $0.isRunning == true }.count }
    var stoppedCount: Int { devices.filter { $0.isRunning == false }.count }
    var faultCount: Int { devices.filter { $0.isFaulty == true }.count }
}

struct PlantEquipmentStateEvent: Identifiable, Equatable, Sendable {
    let id: String
    let timestamp: Date
    let isOn: Bool
    let pointName: String
    let durationSeconds: TimeInterval?
}

struct PlantEquipmentRunSummary: Equatable, Sendable {
    let startCount: Int
    let stopCount: Int
    let totalOnSeconds: TimeInterval
    let currentIsOn: Bool?
    let currentStateSince: Date?
    let events: [PlantEquipmentStateEvent] // 最新在前
    let sampleCount: Int
}

// MARK: - 纯函数聚合器与启停记录提取器（可独立单测）

enum PlantEquipmentAggregator {
    /// 仅保留水厂核心重点机电主机（提升/回流/污泥/排泥/吸砂泵、鼓风机、池体搅拌/推流器、格栅除污机、
    /// 刮吸泥机、纤维转盘、叠螺/脱水机、紫外消毒、除臭装置等；不展示加药/PAC/PAM、循环水泵、阀门及手自动指令点）
    nonisolated private static let equipmentKeywords = [
        "泵", "鼓风", "风机", "搅拌", "推流", "格栅", "除污机", "转盘",
        "刮泥", "吸泥", "刮吸泥", "行车吸泥", "行车刮泥", "行车", "桁车",
        "吸砂", "除砂", "砂水分离",
        "脱水", "叠螺", "压滤", "板框", "除臭", "紫外", "消毒", "曝气机", "曝气器",
        "空压机", "输送机", "压榨机", "滗水", "转刷", "转碟",
        "臭氧机", "臭氧发生", "浓缩机", "破碎机", "离心机"
    ]

    /// 明确排除的 PLC 计数、间歇计时、手自动运行指令、PAC/PAM 加药辅助、阀门与非核心杂项
    nonisolated private static let excludedNonDeviceTokens = [
        "台数", "数量", "个数", "次数", "间歇", "停止分", "运行分", "停止秒", "运行秒",
        "手动运行", "自动运行", "手动启动", "自动启动", "手动停止", "自动停止",
        "远程启动", "远程停止", "就地启动", "就地停止",
        "单动", "联动", "点动", "启动指令", "停止指令", "手动控制", "自动控制",
        "加药泵", "加药机", "加药装置", "溶药", "循环水泵", "除臭循环",
        "PAC", "PAM", "pac", "pam",
        "轮换", "轮值", "计时", "定时", "延时", "周期", "设定值", "参数", "保护",
        "急停", "联锁", "总故障", "综合故障", "综合报警", "通讯", "通信", "心跳",
        "电源", "母线", "空开", "断路器", "网关", "电表", "电量", "电能", "功率因数",
        "变压器", "空调", "照明", "门禁", "烟感", "备妥", "就绪", "允许", "使能",
        "屏蔽", "切换", "指示灯", "报警灯", "蜂鸣器", "配电柜", "控制柜", "电控柜",
        "开关柜", "电容柜", "进线柜", "出线柜", "复位", "消音", "液位", "水位",
        "时间", "时长", "累计", "小时", "报警值", "上限", "下限",
        "阀", "闸门", "堰门",
        "轴流风机", "换气扇", "暖风机", "屋顶风机", "壁式风机",
        "前进到位", "后退到位", "左到位", "右到位", "限位", "行程", "消防", "生活水"
    ]

    nonisolated private static let roomExhaustFanTokens = ["排风机", "送风机", "通风机"]

    nonisolated private static let nonEquipmentCJKTokens = [
        "氨氮", "总氮", "总磷", "浊度", "溶解氧", "水温", "液位", "水位", "流量", "累计", "电导", "余氯", "温度"
    ]

    nonisolated private static let nonEquipmentASCIITokens = [
        "cod", "nh4", "nh3", "tn", "tp", "ph", "ss", "orp", "ups", "pac", "pam"
    ]

    nonisolated private static let analogTelemetryTokens = [
        "频率", "电流", "功率", "电压", "时间", "时长", "小时", "累计",
        "液位", "水位", "流量", "温度", "压力", "压差", "开度", "阀位",
        "转速", "次数", "设定", "给定", "上限", "下限", "报警值", "延时",
        "台数", "间歇", "停止分", "运行分"
    ]

    /// 兼容剥离 B402_IN_1_ / B402_R_ / S_ / A_ / R_ / F_ / DI_ / DO_ 等 PLC 点位前缀，同时保留 P1_/P2-/M1_ 设备编号
    nonisolated private static let plcPrefixRegex = try? NSRegularExpression(
        pattern: #"^(?:(?:[A-Za-z]{1,4}\d{3,4}[_\-])(?:(?:(?:IN|OUT|AI|AO|DI|DO|CH|DB)(?:[_\-]?\d+)?|(?:R|F|S|A|M|C|RM|AM|ST|RUN|FLT|HZ|Q|I)\d*)[_\-])*|(?:[A-Za-z]{1,4}\d{1,2}[_\-])(?:(?:(?:IN|OUT|AI|AO|DI|DO|CH|DB)(?:[_\-]?\d+)?|(?:R|F|S|A|M|C|RM|AM|ST|RUN|FLT|HZ|Q|I)\d*)[_\-])+|(?:(?:IN|OUT|AI|AO|DI|DO|CH|DB|PLC|RUN|FLT|ERR|ALM|AUTO|REM|LOC|MAN|ST|SW|RM|AM|HZ)(?:[_\-]?\d+)?|[A-Za-z])[_\-])+"#,
        options: [.caseInsensitive]
    )

    nonisolated private static let hashTokenRegex = try? NSRegularExpression(
        pattern: #"(?:#(\d+)|(\d+)#)"#
    )

    nonisolated private static let leadingAlphaNumRegex = try? NSRegularExpression(
        pattern: #"^([a-z])(\d+)(?=[^\da-z])"#
    )

    nonisolated private static let trailingNumberRegex = try? NSRegularExpression(
        pattern: #"^(.+?)(\d+)$"#
    )

    nonisolated private static let leadingNumberRegex = try? NSRegularExpression(
        pattern: #"^(\d+)(.+)$"#
    )

    nonisolated private static let trailingParenRegex = try? NSRegularExpression(
        pattern: #"[（(]([^（）()]+)[）)]$"#
    )

    nonisolated private static let equipmentModifiers = [
        "罗茨", "离心式", "离心", "磁悬浮", "空气悬浮", "管道式", "回转式",
        "液体", "潜水", "自吸", "隔膜", "螺杆", "柱塞", "平流沉砂池", "调节池",
        "厌氧池", "缺氧池", "好氧池", "生物滤池"
    ]

    nonisolated private static func containsASCIIWord(_ word: String, in lowerText: String) -> Bool {
        var searchStart = lowerText.startIndex
        while let range = lowerText.range(of: word, range: searchStart..<lowerText.endIndex) {
            let beforeOK: Bool = {
                guard range.lowerBound > lowerText.startIndex else { return true }
                let prev = lowerText[lowerText.index(before: range.lowerBound)]
                return !(prev.isASCII && (prev.isLetter || prev.isNumber))
            }()
            let afterOK: Bool = {
                guard range.upperBound < lowerText.endIndex else { return true }
                let next = lowerText[range.upperBound]
                return !(next.isASCII && (next.isLetter || next.isNumber))
            }()
            if beforeOK && afterOK { return true }
            searchStart = range.upperBound
        }
        return false
    }

    nonisolated static func parseDigitalValue(_ raw: Any?) -> Double? {
        guard let raw, !(raw is NSNull) else { return nil }
        if let n = raw as? NSNumber {
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        guard let str = raw as? String else { return nil }
        let trimmed = PlantReadingValue.clean(str)
        guard !trimmed.isEmpty else { return nil }
        if let d = Double(trimmed), d.isFinite { return d }
        let lower = trimmed.lowercased()
        let onTokens: Set<String> = [
            "true", "yes", "on", "运行", "运行中", "启动", "运转", "开", "开启",
            "开到位", "故障", "故障报警", "报警", "告警", "异常", "远程", "自动",
            "合", "合闸", "触发"
        ]
        if onTokens.contains(lower) { return 1.0 }
        let offTokens: Set<String> = [
            "false", "no", "off", "停止", "已停止", "停机", "关", "关闭",
            "关到位", "正常", "无故障", "恢复", "就地", "本地", "手动",
            "分", "分闸", "断开"
        ]
        if offTokens.contains(lower) { return 0.0 }
        return SCADALimitStore.parseNumericValue(trimmed)
    }

    nonisolated static func parseRawSectionPoint(
        _ row: [String: Any],
        sectionCode: String,
        sectionName: String
    ) -> PlantEquipmentPoint? {
        let nestedRaw = row["mPoint"] ?? row["mpoint"]
        let mpoint: [String: Any] = {
            if let d = nestedRaw as? [String: Any] { return d }
            if let s = nestedRaw as? String,
               let data = s.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return obj
            }
            return [:]
        }()

        // 合并嵌套 mPoint（保留外层非空字段），支持大小写无关查找
        var lowerMap: [String: Any] = [:]
        for (k, v) in mpoint where !(v is NSNull) {
            lowerMap[k.lowercased()] = v
        }
        for (k, v) in row where !(v is NSNull) {
            let lk = k.lowercased()
            if let s = v as? String, s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, lowerMap[lk] != nil {
                continue
            }
            lowerMap[lk] = v
        }

        func pick(_ keys: String...) -> String {
            for k in keys {
                if let val = lowerMap[k.lowercased()] {
                    let s: String = {
                        if let str = val as? String { return str }
                        if let num = val as? NSNumber { return num.stringValue }
                        return ""
                    }()
                    let cleaned = PlantReadingValue.clean(s)
                    if !cleaned.isEmpty { return cleaned }
                }
            }
            return ""
        }

        // 优先显式测点 ID 或嵌套 mPoint.id，避免误取外层关系表 id
        let explicitPID = pick("mpointid", "pointid", "measurepointid")
        let nestedID = PlantReadingValue.clean(Net.str(mpoint, "id"))
        let pid = !explicitPID.isEmpty ? explicitPID : (!nestedID.isEmpty ? nestedID : pick("id", "mpointcode"))

        let rawName = pick("parmname", "mpointname", "pointname", "name")
        guard !rawName.isEmpty, FormOption.showsProcessItem(rawName) else { return nil }
        let rawVal = pick("parmvalue", "mpvalue", "currentvalue", "curvalue", "realvalue", "value", "val")
        let unit = pick("unit", "parmunit", "mpunit", "unitname")
        let sig = pick("signaltype", "signal_type", "datatype").uppercased()
        let explicitDigitalSig = ["DI", "DO", "开关量", "状态量", "BOOL", "BOOLEAN"].contains(sig)
        let digital = explicitDigitalSig || isLikelyDigitalName(rawName, unit: unit)
        guard let role = classifyRole(name: rawName, digital: digital) else { return nil }
        let shortLabel = shortRoleLabel(for: role, rawName: rawName)
        return PlantEquipmentPoint(
            id: pid.isEmpty ? "\(sectionCode)|\(rawName)" : pid,
            pointID: pid,
            rawName: rawName,
            shortLabel: shortLabel,
            value: rawVal,
            unit: digital ? "" : unit,
            digital: digital,
            role: role,
            sectionCode: sectionCode,
            sectionName: sectionName
        )
    }

    nonisolated private static func isLikelyDigitalName(_ name: String, unit: String) -> Bool {
        if !unit.isEmpty { return false }
        if analogTelemetryTokens.contains(where: { name.contains($0) }) { return false }
        let digitalHints = ["运行", "运转", "停止", "停机", "故障", "远程", "就地", "本地", "手自动", "手动", "自动", "启停", "开到位", "关到位", "开阀", "关阀"]
        return digitalHints.contains { name.contains($0) }
    }

    nonisolated static func classifyRole(name: String, digital: Bool) -> PlantEquipmentPoint.Role? {
        let lower = name.lowercased()
        // 1. 强排除台数统计、间歇运行/停止分、定时/延时、电源/柜体/通讯等非设备测点
        if excludedNonDeviceTokens.contains(where: { name.contains($0) })
            || nonEquipmentASCIITokens.contains(where: { containsASCIIWord($0, in: lower) }) {
            return nil
        }
        // 房间通风扇排除，但保留工艺「除臭排风机」
        if !name.contains("除臭") && roomExhaustFanTokens.contains(where: { name.contains($0) }) {
            return nil
        }
        // 排除单独的停止线圈点（如「鼓风机停止1」），但保留「运行/停止」合一点及显式「停止状态/停止反馈」
        if (name.contains("停止") || name.contains("停机"))
            && !name.contains("运行") && !name.contains("启停")
            && !name.contains("状态") && !name.contains("反馈") && !name.contains("信号") {
            return nil
        }

        // 2. 必须命中水厂重点机电设备关键词（泵/风机/搅拌/格栅/刮吸泥/转盘/叠螺/消毒/除臭/重点电动阀等）
        let hasEqWord = equipmentKeywords.contains { name.contains($0) }
        guard hasEqWord else { return nil }

        if nonEquipmentCJKTokens.contains(where: { name.contains($0) }) {
            return nil
        }

        // 3. 先识别模拟量遥测与设定，严禁「运行频率」「运行电流」误判为运行开关量
        if name.contains("频率设定") || name.contains("设定频率") || name.contains("频率给定") {
            return .frequencySet
        }
        if name.contains("频率") {
            return .frequencyFeedback
        }
        if name.contains("电流") || name.contains("功率") || name.contains("电压") {
            return .electrical
        }
        if name.contains("开度") || name.contains("阀位") {
            return .valveState
        }

        if digital {
            if name.contains("故障") {
                return .fault
            }
            if name.contains("开到位") || name.contains("关到位") || name.contains("开阀") || name.contains("关阀")
                || name.contains("开控制") || name.contains("关控制") {
                return .valveState
            }
            if name.contains("运行") || name.contains("运转")
                || name.contains("停止") || name.contains("停机") {
                return .run
            }
            if name.contains("远程") || name.contains("就地") || name.contains("本地") {
                return .remote
            }
            if name.contains("手自动") || name.contains("自动") || name.contains("手动") {
                return .autoMode
            }
            if name.contains("启停") || name.contains("启动") || name.contains("开关") {
                return .control
            }
            return .otherParam
        }
        return nil
    }

    nonisolated private static func shortRoleLabel(for role: PlantEquipmentPoint.Role, rawName: String) -> String {
        switch role {
        case .run:
            return (rawName.contains("停止") || rawName.contains("停机")) && !rawName.contains("运行") ? "停止" : "运行"
        case .fault: return "故障"
        case .remote: return (rawName.contains("就地") || rawName.contains("本地")) && !rawName.contains("远程") ? "就地" : "远程"
        case .autoMode: return "手自动"
        case .control: return "启停"
        case .valveState:
            if rawName.contains("开到位") { return "开到位" }
            if rawName.contains("关到位") { return "关到位" }
            if rawName.contains("开度") { return "开度" }
            return "阀位"
        case .frequencySet: return "频率设定"
        case .frequencyFeedback: return "频率反馈"
        case .electrical:
            if rawName.contains("电流") { return "电流" }
            if rawName.contains("功率") { return "功率" }
            return "电压"
        case .otherParam:
            return "状态"
        }
    }

    nonisolated static func extractDeviceName(from rawName: String) -> String {
        var s = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let regex = plcPrefixRegex {
            let ns = s as NSString
            let range = NSRange(location: 0, length: ns.length)
            s = regex.stringByReplacingMatches(in: s, options: [], range: range, withTemplate: "")
        }

        let statusWords = [
            "累计运行时间", "运行时间", "运行时长", "工作时间", "运行频率",
            "运行状态", "运行信号", "运行反馈", "运行", "运转",
            "运行/停止", "运行/停机", "运行停止",
            "故障报警", "故障信号", "故障", "报警",
            "远程控制", "远程就地", "远程/就地", "就地/远程", "本地/远程", "远程/本地", "远程", "就地", "本地",
            "手自动", "手动/自动", "自动/手动", "自动", "手动",
            "启停控制", "启停", "启动", "停止", "停机",
            "频率反馈", "频率设定", "频率给定", "设定频率", "频率",
            "电流反馈", "电流", "功率", "电压",
            "开到位", "关到位", "开度", "阀位", "开阀", "关阀", "开控制", "关控制", "开关", "状态", "控制", "信号", "反馈"
        ]

        // 剥离尾部括号内的状态/遥测说明，绝不破坏设备名本身合法括号
        let parenKeywords = ["运行时间", "运行时长", "运行频率", "运行", "故障", "远程", "就地", "本地", "手动", "自动", "频率", "电流", "功率", "电压", "开到位", "关到位", "开度", "阀位", "启停", "启动", "停止", "状态", "反馈", "设定", "给定", "报警", "控制", "信号", "开阀", "关阀"]
        var strippedParen = true
        while strippedParen {
            strippedParen = false
            let trimmed = s.trimmingCharacters(in: CharacterSet(charactersIn: " _-·:："))
            if let regex = trailingParenRegex,
               let match = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length)),
               match.numberOfRanges >= 2 {
                let inside = (trimmed as NSString).substring(with: match.range(at: 1))
                if parenKeywords.contains(where: { inside.contains($0) }) {
                    s = (trimmed as NSString).substring(to: match.range.location)
                    strippedParen = true
                }
            }
        }

        // 循环剥离尾部直连状态词（如 “远程启动” / “运行故障” / “运行/停止”）以及尾部「状态词+编号」（如 “鼓风机运行1” -> “鼓风机1”）
        let trimChars = CharacterSet(charactersIn: " _-·:：/／")
        var changed = true
        while changed {
            changed = false
            let trimmed = s.trimmingCharacters(in: trimChars)
            for suffix in statusWords where trimmed.hasSuffix(suffix) && trimmed.count > suffix.count {
                s = String(trimmed.dropLast(suffix.count))
                changed = true
                break
            }
            if !changed,
               let regex = trailingNumberRegex,
               let m = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length)),
               m.numberOfRanges == 3 {
                let ns = trimmed as NSString
                let head = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: trimChars)
                let digits = ns.substring(with: m.range(at: 2))
                for suffix in statusWords where head.hasSuffix(suffix) && head.count > suffix.count {
                    let base = String(head.dropLast(suffix.count)).trimmingCharacters(in: trimChars)
                    if !base.isEmpty {
                        s = "\(base)\(digits)"
                        changed = true
                        break
                    }
                }
            }
        }
        let finalName = s.trimmingCharacters(in: trimChars)
        return finalName.isEmpty ? rawName : finalName
    }

    nonisolated static func normalizedDeviceKey(_ name: String) -> String {
        let s = name.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "＃", with: "#")
            .replacingOccurrences(of: "号", with: "#")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "(", with: "")
            .replacingOccurrences(of: ")", with: "")
            .replacingOccurrences(of: "（", with: "")
            .replacingOccurrences(of: "）", with: "")
        guard !s.isEmpty else { return "" }

        // 1) 当字符串中恰好出现 1 个 #N / N# 编号（首、中、尾任意位置）时统一归一为 `<body>#<num>`
        if let regex = hashTokenRegex {
            let ns = s as NSString
            let matches = regex.matches(in: s, range: NSRange(location: 0, length: ns.length))
            if matches.count == 1, let m = matches.first {
                let numRange = m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range(at: 2)
                if numRange.location != NSNotFound {
                    let num = ns.substring(with: numRange)
                    let before = ns.substring(to: m.range.location)
                    let after = ns.substring(from: m.range.location + m.range.length)
                    let body = before + after
                    if body.count >= 2 {
                        return "\(body)#\(num)"
                    }
                }
            }
        }

        // 2) 归一前置字母+编号（如 P1混合液回流泵 -> 混合液回流泵p#1）
        if let regex = leadingAlphaNumRegex {
            let ns = s as NSString
            if let m = regex.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)), m.numberOfRanges == 3 {
                let letter = ns.substring(with: m.range(at: 1))
                let num = ns.substring(with: m.range(at: 2))
                let body = ns.substring(from: m.range.location + m.range.length)
                if body.count >= 2 {
                    return "\(body)\(letter)#\(num)"
                }
            }
        }

        // 3) 归一首/尾纯数字编号（鼓风机2 -> 鼓风机#2，2鼓风机 -> 鼓风机#2）
        if let regex = leadingNumberRegex {
            let ns = s as NSString
            if let m = regex.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)), m.numberOfRanges == 3 {
                let num = ns.substring(with: m.range(at: 1))
                let body = ns.substring(with: m.range(at: 2))
                if body.count >= 2 && !body.contains("#") {
                    return "\(body)#\(num)"
                }
            }
        }
        if let regex = trailingNumberRegex {
            let ns = s as NSString
            if let m = regex.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)), m.numberOfRanges == 3 {
                let body = ns.substring(with: m.range(at: 1))
                let num = ns.substring(with: m.range(at: 2))
                if body.count >= 2 && !body.contains("#") {
                    return "\(body)#\(num)"
                }
            }
        }
        return s
    }

    nonisolated private static func splitNormalizedKey(_ key: String) -> (base: String, num: String?) {
        if let hashIdx = key.lastIndex(of: "#") {
            let base = String(key[..<hashIdx])
            let num = String(key[key.index(after: hashIdx)...])
            return (base, num.isEmpty ? nil : num)
        }
        return (key, nil)
    }

    nonisolated private static func stripEquipmentModifiers(_ base: String) -> String {
        var b = base
        for mod in equipmentModifiers {
            b = b.replacingOccurrences(of: mod, with: "")
        }
        return b
    }

    nonisolated static func aggregate(
        sectionPoints: [(sectionCode: String, sectionName: String, points: [PlantEquipmentPoint])],
        fallbackHomeEquipment: [HomePlantReadings.Reading] = []
    ) -> [PlantEquipmentSectionGroup] {
        var groups: [PlantEquipmentSectionGroup] = []
        var coveredDeviceKeys = Set<String>()
        var coveredPointIDs = Set<String>()

        func isCoreSignal(_ pt: PlantEquipmentPoint) -> Bool {
            pt.role == .run || pt.role == .fault || pt.role == .valveState || pt.role == .control
        }

        func buildDevices(from points: [PlantEquipmentPoint], sectionCode: String, sectionName: String) -> [PlantEquipmentDevice] {
            var bucketOrder: [String] = []
            var buckets: [String: (displayName: String, points: [PlantEquipmentPoint])] = [:]

            for pt in points {
                let devName = extractDeviceName(from: pt.rawName)
                let key = normalizedDeviceKey(devName)
                guard !key.isEmpty else { continue }
                if var existing = buckets[key] {
                    if !existing.points.contains(where: { $0.id == pt.id }) {
                        existing.points.append(pt)
                    }
                    if existing.displayName.contains("_") && !devName.contains("_") {
                        existing.displayName = devName
                    }
                    buckets[key] = existing
                } else {
                    bucketOrder.append(key)
                    buckets[key] = (devName, [pt])
                }
            }

            // 同工艺段二次合并：将仅有频率/电流/设定的参数桶（如「鼓风机1（频率反馈）」）归并到同段唯一匹配的同编号核心设备（如「罗茨鼓风机1#」）
            let coreKeys = bucketOrder.filter { key in
                buckets[key]?.points.contains(where: isCoreSignal) == true
            }
            var mergedParamKeys = Set<String>()
            for key in bucketOrder where !coreKeys.contains(key) {
                guard let paramBucket = buckets[key] else { continue }
                let (pBase, pNum) = splitNormalizedKey(key)
                let pStripped = stripEquipmentModifiers(pBase)
                guard pStripped.count >= 2 else { continue }
                let matches = coreKeys.filter { ck in
                    let (cBase, cNum) = splitNormalizedKey(ck)
                    guard cNum == pNum else { return false }
                    let cStripped = stripEquipmentModifiers(cBase)
                    return cBase == pBase || cStripped == pStripped || cBase.hasSuffix(pStripped) || pBase.hasSuffix(cStripped)
                }
                if matches.count == 1, let targetKey = matches.first, var target = buckets[targetKey] {
                    for pt in paramBucket.points where !target.points.contains(where: { $0.id == pt.id }) {
                        target.points.append(pt)
                    }
                    buckets[targetKey] = target
                    mergedParamKeys.insert(key)
                }
            }

            var devices: [PlantEquipmentDevice] = []
            for key in bucketOrder where !mergedParamKeys.contains(key) {
                guard let bucket = buckets[key] else { continue }
                let pts = bucket.points
                // 仅具有核心状态信号（运行/启停/故障/阀位）才成独立设备，避免单挂频率反馈生成幽灵卡片
                let hasCoreSignal = pts.contains(where: isCoreSignal)
                guard hasCoreSignal else { continue }
                let runPoints = pts.filter { $0.role == .run }
                let runPt = runPoints.first(where: { $0.rawName.contains("运行") || $0.rawName.contains("运转") })
                    ?? runPoints.first(where: { $0.isActiveDigital == true })
                    ?? runPoints.first
                let faultPt = pts.first(where: { $0.role == .fault })
                let remotePt = pts.first(where: { $0.role == .remote })
                let autoPt = pts.first(where: { $0.role == .autoMode })
                let ctrlPt = pts.first(where: { $0.role == .control })
                let coreIDs = Set([runPt?.id, faultPt?.id, remotePt?.id, autoPt?.id, ctrlPt?.id].compactMap { $0 })
                let extras = pts.filter { !coreIDs.contains($0.id) }
                let device = PlantEquipmentDevice(
                    id: "\(sectionCode)|\(key)",
                    name: bucket.displayName,
                    sectionCode: sectionCode,
                    sectionName: sectionName,
                    runPoint: runPt,
                    faultPoint: faultPt,
                    remotePoint: remotePt,
                    autoPoint: autoPt,
                    controlPoint: ctrlPt,
                    extraParams: extras,
                    allPoints: pts
                )
                // 过滤无实时运行/停止且无故障状态的空壳幽灵行（如除臭循环水泵无状态读数）
                guard device.isRunning != nil || device.isFaulty == true else { continue }
                devices.append(device)
                coveredDeviceKeys.insert(key)
                for p in pts where !p.pointID.isEmpty { coveredPointIDs.insert(p.pointID) }
            }

            // 排序：故障置顶 -> 运行中 -> 停止 -> 自然编号序
            return devices.sorted { a, b in
                let af = a.isFaulty == true ? 0 : 1
                let bf = b.isFaulty == true ? 0 : 1
                if af != bf { return af < bf }
                let ar = a.isRunning == true ? 0 : (a.isRunning == false ? 1 : 2)
                let br = b.isRunning == true ? 0 : (b.isRunning == false ? 1 : 2)
                if ar != br { return ar < br }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }

        for entry in sectionPoints {
            let devices = buildDevices(from: entry.points, sectionCode: entry.sectionCode, sectionName: entry.sectionName)
            if !devices.isEmpty {
                groups.append(PlantEquipmentSectionGroup(
                    id: entry.sectionCode.isEmpty ? entry.sectionName : entry.sectionCode,
                    code: entry.sectionCode,
                    name: entry.sectionName.isEmpty ? "厂区设备" : entry.sectionName,
                    devices: devices
                ))
            }
        }

        // 将首页默认「设备」分组里未出现在工艺段里的测点兜底补齐，保证绝不比原版少任何一台设备
        let extraHomePoints: [PlantEquipmentPoint] = fallbackHomeEquipment.compactMap { row in
            if !row.pointId.isEmpty && coveredPointIDs.contains(row.pointId) { return nil }
            let devKey = normalizedDeviceKey(extractDeviceName(from: row.name))
            if coveredDeviceKeys.contains(devKey) { return nil }
            guard let role = classifyRole(name: row.name, digital: row.digital) else { return nil }
            let parts = PlantReadingValue.splitNumberAndUnit(row.value)
            return PlantEquipmentPoint(
                id: row.pointId.isEmpty ? "home|\(row.name)" : row.pointId,
                pointID: row.pointId,
                rawName: row.name,
                shortLabel: shortRoleLabel(for: role, rawName: row.name),
                value: row.digital ? row.value : parts.number,
                unit: row.digital ? "" : parts.unit,
                digital: row.digital,
                role: role,
                sectionCode: "__home_main__",
                sectionName: "主要设备"
            )
        }
        let extraDevices = buildDevices(from: extraHomePoints, sectionCode: "__home_main__", sectionName: "主要设备")
        if !extraDevices.isEmpty {
            groups.append(PlantEquipmentSectionGroup(
                id: "__home_main__",
                code: "__home_main__",
                name: groups.isEmpty ? "厂区设备" : "其他主要设备",
                devices: extraDevices
            ))
        }

        return sortSections(groups)
    }

    /// 工艺段显示排序（稳定保留同档内原有工艺顺序）：
    /// 0: 厂内有运行中或故障设备的工艺段
    /// 1: 厂内全停止/无运行记录的工艺段（下沉到厂内尾部、泵站之前）
    /// 2: 外围泵站（有运行/故障者在前）
    /// 3: 外围泵站（全停止）
    nonisolated static func sortSections(_ groups: [PlantEquipmentSectionGroup]) -> [PlantEquipmentSectionGroup] {
        func tier(_ g: PlantEquipmentSectionGroup) -> Int {
            let isPumpStation = g.name.contains("泵站")
            let hasActivity = g.runningCount > 0 || g.faultCount > 0
            if isPumpStation {
                return hasActivity ? 2 : 3
            }
            return hasActivity ? 0 : 1
        }
        return groups.enumerated()
            .sorted { a, b in
                let ta = tier(a.element)
                let tb = tier(b.element)
                if ta != tb { return ta < tb }
                return a.offset < b.offset
            }
            .map(\.element)
    }

    /// 从 PLC 历史采样点精确提取设备启停（或故障）跳变记录（0→1 启动/触发，1→0 停止/恢复）与累计时长。
    nonisolated static func extractStateTransitions(
        samples rawSamples: [(date: Date, value: Double)],
        pointName: String,
        windowEnd: Date = Date(),
        liveIsOn: Bool? = nil
    ) -> PlantEquipmentRunSummary {
        // 按秒级时间戳去重（order=desc 输入优先保留首条最新记录），杜绝跨分片重叠产生 0 秒幽灵跳变
        var seenSec = Set<Int64>()
        var deduped: [(date: Date, value: Double)] = []
        deduped.reserveCapacity(rawSamples.count)
        for sample in rawSamples where sample.value.isFinite {
            let sec = Int64(sample.date.timeIntervalSince1970.rounded())
            if seenSec.insert(sec).inserted {
                deduped.append(sample)
            }
        }
        let sorted = deduped.sorted { $0.date < $1.date }
        guard let first = sorted.first, let last = sorted.last else {
            return PlantEquipmentRunSummary(
                startCount: 0, stopCount: 0, totalOnSeconds: 0,
                currentIsOn: nil, currentStateSince: nil, events: [], sampleCount: 0
            )
        }

        let invertStop = (pointName.contains("停止") || pointName.contains("停机"))
            && !pointName.contains("运行") && !pointName.contains("启停")
        var transitions: [(date: Date, isOn: Bool)] = []
        var prevState = invertStop ? !(first.value > 0.5) : (first.value > 0.5)
        var lastStateChangeDate = first.date
        var totalOn: TimeInterval = 0
        var runSegmentStart: Date? = prevState ? first.date : nil

        var deltas: [TimeInterval] = []
        var prevDateForDelta = first.date
        for sample in sorted.dropFirst() {
            let dt = sample.date.timeIntervalSince(prevDateForDelta)
            if dt > 0 { deltas.append(dt) }
            prevDateForDelta = sample.date
            let state = invertStop ? !(sample.value > 0.5) : (sample.value > 0.5)
            if state != prevState {
                transitions.append((date: sample.date, isOn: state))
                if state {
                    runSegmentStart = sample.date
                } else if let segStart = runSegmentStart {
                    totalOn += max(0, sample.date.timeIntervalSince(segStart))
                    runSegmentStart = nil
                }
                prevState = state
                lastStateChangeDate = sample.date
            }
        }
        if prevState, let segStart = runSegmentStart {
            let medianInterval: TimeInterval = {
                guard !deltas.isEmpty else { return 3600 }
                let s = deltas.sorted()
                return s[s.count / 2]
            }()
            let cappedWindowEnd = min(windowEnd, Date())
            let isLiveWindow = abs(windowEnd.timeIntervalSinceNow) < 600
            let isCOVSparse = sorted.count <= 4 || medianInterval > 1800
            let endRef: Date
            if (liveIsOn == true && isLiveWindow) || isCOVSparse {
                endRef = max(last.date, cappedWindowEnd)
            } else {
                endRef = max(last.date, min(cappedWindowEnd, last.date.addingTimeInterval(max(3600, medianInterval * 2))))
            }
            totalOn += max(0, endRef.timeIntervalSince(segStart))
        }

        // 计算每条跳变对应的前一段持续时长，并按最新在前返回
        var events: [PlantEquipmentStateEvent] = []
        events.reserveCapacity(transitions.count)
        for idx in transitions.indices {
            let cur = transitions[idx]
            let prevDate: Date = idx > 0 ? transitions[idx - 1].date : first.date
            let dur = max(0, cur.date.timeIntervalSince(prevDate))
            events.append(PlantEquipmentStateEvent(
                id: "\(Int64(cur.date.timeIntervalSince1970))-\(cur.isOn ? 1 : 0)-\(idx)",
                timestamp: cur.date,
                isOn: cur.isOn,
                pointName: pointName,
                durationSeconds: idx > 0 ? dur : nil
            ))
        }

        return PlantEquipmentRunSummary(
            startCount: transitions.filter(\.isOn).count,
            stopCount: transitions.filter { !$0.isOn }.count,
            totalOnSeconds: totalOn,
            currentIsOn: invertStop ? !(last.value > 0.5) : (last.value > 0.5),
            currentStateSince: lastStateChangeDate,
            events: events.reversed(),
            sampleCount: sorted.count
        )
    }

    nonisolated static func formatDuration(seconds: TimeInterval) -> String {
        if !seconds.isFinite || seconds <= 0.5 {
            return "0分钟"
        }
        let totalMins = Int((seconds / 60.0).rounded())
        if totalMins < 1 {
            let secs = max(1, Int(seconds.rounded()))
            return "\(secs)秒"
        }
        let days = totalMins / 1440
        let hours = (totalMins % 1440) / 60
        let mins = totalMins % 60
        if days > 0 {
            return hours > 0 ? "\(days)天\(hours)小时" : "\(days)天"
        }
        if hours > 0 {
            return mins > 0 ? "\(hours)小时\(mins)分" : "\(hours)小时"
        }
        return "\(mins)分钟"
    }

    nonisolated static func alarmMatchesDevice(pointName: String, desc: String, deviceName: String) -> Bool {
        let devKey = normalizedDeviceKey(deviceName)
        guard !devKey.isEmpty else { return false }
        let (devBase, devNum) = splitNormalizedKey(devKey)
        let pKey = normalizedDeviceKey(extractDeviceName(from: pointName))
        if !pKey.isEmpty {
            if pKey == devKey { return true }
            let (pBase, pNum) = splitNormalizedKey(pKey)
            if pNum == devNum, min(pBase.count, devBase.count) >= 3 {
                let pStripped = stripEquipmentModifiers(pBase)
                let dStripped = stripEquipmentModifiers(devBase)
                if pStripped == dStripped || pBase.hasSuffix(dStripped) || devBase.hasSuffix(pStripped) {
                    return true
                }
            }
        }
        return EquipmentCardScreen.matchesEquipmentName(pointName: pointName, equipmentName: deviceName)
            || EquipmentCardScreen.matchesEquipmentName(pointName: desc, equipmentName: deviceName)
    }
}

// MARK: - 首页「设备」页签：全厂分工艺段设备监控视图

struct HomePlantEquipmentSection: View {
    let unit: String
    let fallbackHomeEquipment: [HomePlantReadings.Reading]
    let refreshTrigger: Int
    let isActive: Bool
    let onSelectDevice: (PlantEquipmentDevice) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private enum StatusFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case running = "运行"
        case stopped = "停止"
        case fault = "故障"
        var id: String { rawValue }
    }

    @State private var sections: [PlantEquipmentSectionGroup] = []
    @State private var loading = false
    @State private var error: String?
    @State private var selectedSectionID: String = "__all__"
    @State private var statusFilter: StatusFilter = .all
    @State private var showSectionPopover = false
    @State private var showStatusPopover = false
    @State private var searchText = ""
    @State private var loadedUnit = ""
    @State private var lastLoadedKey = ""
    @State private var lastHandledRefreshTrigger = 0
    @State private var loadID = UUID()
    @State private var updatedAt: Date?
    @State private var partialSyncWarning: String?
    @State private var syncProgressText: String?

    private static let clockFormatter = LockedDateFormatter { f in
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "HH:mm"
    }

    private var allDevices: [PlantEquipmentDevice] {
        sections.flatMap(\.devices)
    }

    private var totalCount: Int { allDevices.count }
    private var runningCount: Int { allDevices.filter { $0.isRunning == true }.count }
    private var stoppedCount: Int { allDevices.filter { $0.isRunning == false }.count }
    private var faultCount: Int { allDevices.filter { $0.isFaulty == true }.count }

    private var filteredSections: [PlantEquipmentSectionGroup] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = selectedSectionID == "__all__"
            ? sections
            : sections.filter { $0.id == selectedSectionID }
        return base.compactMap { sec in
            let kept = sec.devices.filter { dev in
                switch statusFilter {
                case .all: break
                case .running: if dev.isRunning != true { return false }
                case .stopped: if dev.isRunning != false { return false }
                case .fault: if dev.isFaulty != true { return false }
                }
                if !q.isEmpty {
                    let hitName = dev.name.localizedCaseInsensitiveContains(q)
                    let hitSec = dev.sectionName.localizedCaseInsensitiveContains(q)
                    if !hitName && !hitSec { return false }
                }
                return true
            }
            guard !kept.isEmpty else { return nil }
            return PlantEquipmentSectionGroup(id: sec.id, code: sec.code, name: sec.name, devices: kept)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if sections.isEmpty && (loading || (loadedUnit != unit && error == nil && !unit.isEmpty)) {
                let placeholderAlpha: Double = colorScheme == .dark ? 0.13 : 0.08
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        ProgressView().scaleEffect(0.75)
                        Text("正在同步全厂工艺段设备…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    .padding(.bottom, 4)
                    ForEach(0..<4, id: \.self) { idx in
                        HStack(spacing: 10) {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(Color.primary.opacity(placeholderAlpha))
                                .frame(width: 32, height: 32)
                            VStack(alignment: .leading, spacing: 5) {
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(Color.primary.opacity(placeholderAlpha))
                                    .frame(width: idx % 2 == 0 ? 132 : 108, height: 13)
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .fill(Color.primary.opacity(placeholderAlpha * 0.8))
                                    .frame(width: 72, height: 10)
                            }
                            Spacer()
                            Capsule()
                                .fill(Color.primary.opacity(placeholderAlpha))
                                .frame(width: 52, height: 22)
                        }
                        .frame(minHeight: 54)
                        .padding(.horizontal, 12)
                        if idx < 3 { Divider().padding(.leading, 54) }
                    }
                }
                .padding(.vertical, 4)
                .allowsHitTesting(false)
            } else if let error, sections.isEmpty {
                VStack(spacing: 8) {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("重试") { Task { await load(forceRefresh: true) } }
                        .buttonStyle(.bordered)
                        .tint(C.barAccent)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 22)
                .padding(.horizontal, 16)
            } else if sections.isEmpty {
                Text("当前厂区暂无设备运行测点")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            } else {
                // 简洁单行筛选栏（工艺段原生下拉 + 运行状态原生下拉，保留 iOS 26–27 液态玻璃与 iOS 15–18 原生观感）
                compactFilterBar

                // 分工艺段重点设备卡片清单
                if filteredSections.isEmpty {
                    VStack(spacing: 8) {
                        Text("当前筛选条件下暂无设备")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Button("查看全部设备") {
                            statusFilter = .all
                            selectedSectionID = "__all__"
                            searchText = ""
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(C.barAccent)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                } else {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(filteredSections) { sec in
                            VStack(alignment: .leading, spacing: 0) {
                                HStack(spacing: 6) {
                                    Text(sec.name)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    Text("运行 \(sec.runningCount)/\(sec.devices.count)")
                                        .font(.caption2.weight(.medium).monospacedDigit())
                                        .foregroundStyle(sec.runningCount > 0 ? C.okGreen : C.sub)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background((sec.runningCount > 0 ? C.okGreen : C.sub).opacity(0.11), in: Capsule())
                                    if sec.faultCount > 0 {
                                        Text("故障 \(sec.faultCount)")
                                            .font(.caption2.weight(.semibold).monospacedDigit())
                                            .foregroundStyle(C.dangerRed)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1.5)
                                            .background(C.dangerRed.opacity(0.12), in: Capsule())
                                    }
                                    Spacer(minLength: 4)
                                }
                                .padding(.horizontal, 12)
                                .padding(.top, 4)
                                .padding(.bottom, 5)

                                ForEach(Array(sec.devices.enumerated()), id: \.element.id) { idx, device in
                                    Button {
                                        Haptics.selection()
                                        onSelectDevice(device)
                                    } label: {
                                        deviceRow(device)
                                    }
                                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                                    if idx + 1 < sec.devices.count {
                                        Divider().padding(.leading, 52)
                                    }
                                }
                            }
                        }
                    }
                    .transaction { $0.animation = nil }
                }

                // 5. 底部刷新状态条
                HStack(spacing: 8) {
                    if loading {
                        ProgressView()
                            .scaleEffect(0.72)
                        Text(syncProgressText ?? "正在同步全厂设备状态…")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else if let warn = error ?? partialSyncWarning {
                        Button {
                            Task { await load(forceRefresh: true) }
                        } label: {
                            Label(partialSyncWarning != nil && error == nil ? "部分工艺段同步失败，点击重试" : "同步失败，点击重试", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(C.warnOrange)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint(warn)
                    }
                    Spacer()
                    if let updatedAt {
                        Text("共 \(sections.count) 个工艺段 · \(Self.clockFormatter.string(from: updatedAt)) 更新")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(C.sub)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 2)
                .padding(.bottom, 8)
            }
        }
        .onAppear {
            hydrateFromCacheIfNeeded()
        }
        .task(id: "\(unit)|\(refreshTrigger)|\(isActive)") {
            guard isActive, !unit.isEmpty else { return }
            let key = "\(unit)|\(refreshTrigger)"
            let isExplicitRefresh = refreshTrigger != lastHandledRefreshTrigger && lastHandledRefreshTrigger != 0
            if loadedUnit != unit {
                sections = []
                updatedAt = nil
                error = nil
                partialSyncWarning = nil
                selectedSectionID = "__all__"
                statusFilter = .all
                showSectionPopover = false
                showStatusPopover = false
                searchText = ""
                hydrateFromCacheIfNeeded()
            }
            if lastLoadedKey == key && !sections.isEmpty && error == nil && partialSyncWarning == nil { return }
            lastHandledRefreshTrigger = refreshTrigger
            await load(forceRefresh: isExplicitRefresh)
            if !Task.isCancelled && error == nil && partialSyncWarning == nil && loadedUnit == unit {
                lastLoadedKey = key
            }
        }
    }

    private var selectedSectionTitle: String {
        if selectedSectionID == "__all__" {
            return "全部工艺段"
        }
        return sections.first(where: { $0.id == selectedSectionID })?.name ?? "全部工艺段"
    }

    private var statusMenuDotColor: Color {
        switch statusFilter {
        case .all: return C.barAccent
        case .running: return C.okGreen
        case .stopped: return C.sub
        case .fault: return C.dangerRed
        }
    }

    private var statusMenuTitle: String {
        switch statusFilter {
        case .all: return "运行 \(runningCount)/\(totalCount)"
        case .running: return "运行中 \(runningCount)"
        case .stopped: return "已停止 \(stoppedCount)"
        case .fault: return "故障 \(faultCount)"
        }
    }

    private var sectionChipLabel: some View {
        let isActive = selectedSectionID != "__all__"
        return HStack(spacing: 5) {
            Text(selectedSectionTitle)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 9.5, weight: .semibold))
                .opacity(0.75)
        }
        .foregroundStyle(isActive ? .white : C.bodyText)
        .padding(.horizontal, 11)
        .frame(minHeight: 32)
        .liquidGlassChip(selected: isActive, tint: C.bar, unselectedFill: C.cardBg)
        .frame(minHeight: 40)
        .contentShape(Rectangle())
    }

    private var statusChipLabel: some View {
        let isFiltered = statusFilter != .all
        let statusTint: Color = statusFilter == .fault ? C.dangerRedSolid : (statusFilter == .running ? C.okGreenSolid : C.bar)
        return HStack(spacing: 5) {
            Circle()
                .fill(isFiltered ? Color.white : statusMenuDotColor)
                .frame(width: 6.5, height: 6.5)
            Text(statusMenuTitle)
                .font(.caption.weight(.semibold).monospacedDigit())
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 9.5, weight: .semibold))
                .opacity(0.75)
        }
        .foregroundStyle(isFiltered ? .white : C.bodyText)
        .padding(.horizontal, 11)
        .frame(minHeight: 32)
        .liquidGlassChip(selected: isFiltered, tint: statusTint, unselectedFill: C.cardBg)
        .frame(minHeight: 40)
        .contentShape(Rectangle())
    }

    private var compactFilterBar: some View {
        HStack(spacing: 8) {
            if sections.count > 1 {
                if #available(iOS 26.0, *) {
                    Button {
                        Haptics.selection()
                        showStatusPopover = false
                        showSectionPopover = true
                    } label: {
                        sectionChipLabel
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                    .popover(isPresented: $showSectionPopover, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
                        sectionPopoverMenu
                            .presentationCompactAdaptation(.popover)
                    }
                    .accessibilityLabel("选择工艺段")
                    .accessibilityValue(selectedSectionTitle)
                } else {
                    Menu {
                        Button {
                            Haptics.selection()
                            selectedSectionID = "__all__"
                        } label: {
                            let label = "全部工艺段（\(totalCount) 台）"
                            if selectedSectionID == "__all__" { Label(label, systemImage: "checkmark") }
                            else { Text(label) }
                        }
                        Divider()
                        ForEach(sections) { sec in
                            Button {
                                Haptics.selection()
                                selectedSectionID = sec.id
                            } label: {
                                let label = "\(sec.name)（\(sec.devices.count) 台）"
                                if selectedSectionID == sec.id { Label(label, systemImage: "checkmark") }
                                else { Text(label) }
                            }
                        }
                    } label: {
                        sectionChipLabel
                    }
                    .accessibilityLabel("选择工艺段")
                    .accessibilityValue(selectedSectionTitle)
                }
            }

            if #available(iOS 26.0, *) {
                Button {
                    Haptics.selection()
                    showSectionPopover = false
                    showStatusPopover = true
                } label: {
                    statusChipLabel
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                .popover(isPresented: $showStatusPopover, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
                    statusPopoverMenu
                        .presentationCompactAdaptation(.popover)
                }
                .accessibilityLabel("筛选设备状态")
                .accessibilityValue(statusMenuTitle)
            } else {
                Menu {
                    Button {
                        Haptics.selection()
                        statusFilter = .all
                    } label: {
                        let label = "全部设备（\(totalCount) 台）"
                        if statusFilter == .all { Label(label, systemImage: "checkmark") }
                        else { Text(label) }
                    }
                    Button {
                        Haptics.selection()
                        statusFilter = .running
                    } label: {
                        let label = "运行中（\(runningCount) 台）"
                        if statusFilter == .running { Label(label, systemImage: "checkmark") }
                        else { Text(label) }
                    }
                    Button {
                        Haptics.selection()
                        statusFilter = .stopped
                    } label: {
                        let label = "已停止（\(stoppedCount) 台）"
                        if statusFilter == .stopped { Label(label, systemImage: "checkmark") }
                        else { Text(label) }
                    }
                    if faultCount > 0 || statusFilter == .fault {
                        Button {
                            Haptics.selection()
                            statusFilter = .fault
                        } label: {
                            let label = "故障报警（\(faultCount) 台）"
                            if statusFilter == .fault { Label(label, systemImage: "checkmark") }
                            else { Text(label) }
                        }
                    }
                } label: {
                    statusChipLabel
                }
                .accessibilityLabel("筛选设备状态")
                .accessibilityValue(statusMenuTitle)
            }

            Spacer(minLength: 0)

            if faultCount > 0 && statusFilter != .fault {
                Button {
                    Haptics.selection()
                    showSectionPopover = false
                    showStatusPopover = false
                    statusFilter = .fault
                } label: {
                    HStack(spacing: 3) {
                        Circle()
                            .fill(C.dangerRed)
                            .frame(width: 6, height: 6)
                        Text("故障 \(faultCount)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .lineLimit(1)
                    }
                    .foregroundStyle(C.dangerRed)
                    .padding(.horizontal, 9)
                    .frame(minHeight: 28)
                    .background(C.dangerRed.opacity(0.12), in: Capsule())
                    .frame(minHeight: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 2)
    }

    private var sectionPopoverMenu: some View {
        let rowCount = sections.count + 1
        let maxH: CGFloat = min(CGFloat(rowCount) * 44 + 8, 360)
        return ScrollView(.vertical, showsIndicators: rowCount > 8) {
            VStack(spacing: 0) {
                popoverMenuRow(
                    title: "全部工艺段",
                    countText: "\(totalCount) 台",
                    selected: selectedSectionID == "__all__",
                    accent: C.barAccent
                ) {
                    selectedSectionID = "__all__"
                    showSectionPopover = false
                }
                ForEach(sections) { sec in
                    Divider().padding(.leading, 36)
                    popoverMenuRow(
                        title: sec.name,
                        countText: "\(sec.devices.count) 台",
                        selected: selectedSectionID == sec.id,
                        accent: C.barAccent
                    ) {
                        selectedSectionID = sec.id
                        showSectionPopover = false
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .frame(width: 228, height: maxH)
    }

    private var statusPopoverMenu: some View {
        VStack(spacing: 0) {
            popoverMenuRow(
                title: "全部设备",
                countText: "\(totalCount) 台",
                selected: statusFilter == .all,
                accent: C.barAccent
            ) {
                statusFilter = .all
                showStatusPopover = false
            }
            Divider().padding(.leading, 36)
            popoverMenuRow(
                title: "运行中",
                countText: "\(runningCount) 台",
                selected: statusFilter == .running,
                accent: C.okGreen
            ) {
                statusFilter = .running
                showStatusPopover = false
            }
            Divider().padding(.leading, 36)
            popoverMenuRow(
                title: "已停止",
                countText: "\(stoppedCount) 台",
                selected: statusFilter == .stopped,
                accent: C.sub
            ) {
                statusFilter = .stopped
                showStatusPopover = false
            }
            if faultCount > 0 || statusFilter == .fault {
                Divider().padding(.leading, 36)
                popoverMenuRow(
                    title: "故障报警",
                    countText: "\(faultCount) 台",
                    selected: statusFilter == .fault,
                    accent: C.dangerRed
                ) {
                    statusFilter = .fault
                    showStatusPopover = false
                }
            }
        }
        .padding(.vertical, 4)
        .frame(width: 204)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func popoverMenuRow(
        title: String,
        countText: String,
        selected: Bool,
        accent: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(accent)
                    .frame(width: 16, alignment: .center)
                    .opacity(selected ? 1 : 0)
                Text(title)
                    .font(.subheadline.weight(selected ? .semibold : .regular))
                    .foregroundStyle(C.text)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(countText)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(selected ? accent : C.sub)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func deviceRow(_ device: PlantEquipmentDevice) -> some View {
        let faulty = device.isFaulty == true
        let running = device.isRunning
        let subParts: [String] = [
            device.primaryMetricText,
            device.controlModeBadge
        ].compactMap { $0 }

        @ViewBuilder
        var badgesView: some View {
            HStack(spacing: 5) {
                if faulty {
                    HStack(spacing: 2.5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 9.5, weight: .bold))
                        Text("故障")
                            .font(.caption2.weight(.bold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(C.dangerRedSolid, in: Capsule())
                    .fixedSize(horizontal: true, vertical: false)
                }

                if let running {
                    HStack(spacing: 3) {
                        Image(systemName: running ? "play.circle.fill" : "stop.circle.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text(running ? device.activeStatusTitle : device.inactiveStatusTitle)
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(running ? C.okGreen : C.sub)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background((running ? C.okGreen : C.sub).opacity(0.12), in: Capsule())
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
        }

        let statusDesc = faulty ? "故障" : (running == true ? device.activeStatusTitle : (running == false ? device.inactiveStatusTitle : "状态未知"))

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        PlantReadingIcon(name: device.name, size: 32).equatable()
                        Text(device.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(faulty ? C.dangerRed : C.text)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    if !subParts.isEmpty {
                        Text(subParts.joined(separator: " · "))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(C.sub)
                    }
                    badgesView
                }
            } else {
                HStack(spacing: 10) {
                    ZStack(alignment: .bottomTrailing) {
                        PlantReadingIcon(name: device.name, size: 32).equatable()
                        Circle()
                            .fill(faulty ? C.dangerRed : (running == true ? C.okGreen : C.sub))
                            .frame(width: 9, height: 9)
                            .overlay(Circle().stroke(C.surface, lineWidth: 1.5))
                            .offset(x: 2, y: 2)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(device.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(faulty ? C.dangerRed : C.text)
                            .lineLimit(1)
                            .minimumScaleFactor(0.84)

                        if !subParts.isEmpty {
                            Text(subParts.joined(separator: " · "))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(C.sub)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    badgesView

                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(minHeight: 54)
        .background(faulty ? C.dangerRed.opacity(colorScheme == .dark ? 0.14 : 0.06) : Color.clear)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(device.name)，\(statusDesc)")
        .accessibilityHint("点击查看启停记录与故障信息")
    }

    static func cacheKey(for unitID: String) -> String {
        "plant_eq_hub_v3|\(unitID)"
    }

    nonisolated static func sectionFetchPriority(_ name: String) -> Int {
        let lowYield = ["在线仪表", "仪表房", "仪表间", "配电", "化验", "加药", "办公", "综合楼", "监控", "门卫"]
        if lowYield.contains(where: { name.contains($0) }) { return 2 }
        let coreMechanical = ["风机", "鼓风", "二沉", "刮泥", "吸泥", "回流", "转盘", "生化", "好氧", "厌氧", "缺氧", "沉砂", "格栅", "提升", "进水泵", "污泥", "脱水", "叠螺", "消毒", "除臭", "泵"]
        if coreMechanical.contains(where: { name.contains($0) }) { return 0 }
        return 1
    }

    private func hydrateFromCacheIfNeeded() {
        guard !unit.isEmpty else { return }
        let ns = DiskSWRCache.currentNamespace()
        if let hit = DiskSWRCache.shared.peekMemory([PlantEquipmentSectionGroup].self, namespace: ns, key: Self.cacheKey(for: unit), freshTTL: 90),
           !hit.value.isEmpty {
            sections = PlantEquipmentAggregator.sortSections(hit.value)
            loadedUnit = unit
            updatedAt = hit.savedAt
            return
        }
        // 不再用首页 7 条精简设备预填充，避免切换新厂时先闪现「厂区设备 运行 2/7」再跳变全厂工艺段
    }

    private func load(forceRefresh: Bool) async {
        let targetUnit = unit
        guard !targetUnit.isEmpty else { return }
        let reqID = UUID()
        loadID = reqID
        let ns = DiskSWRCache.currentNamespace()
        let key = Self.cacheKey(for: targetUnit)

        if !forceRefresh {
            if let mem = DiskSWRCache.shared.peekMemory([PlantEquipmentSectionGroup].self, namespace: ns, key: key, freshTTL: 90, maxStaleTTL: 24 * 3600),
               !mem.value.isEmpty {
                sections = PlantEquipmentAggregator.sortSections(mem.value)
                loadedUnit = targetUnit
                updatedAt = mem.savedAt
                if mem.isFresh {
                    loading = false
                    syncProgressText = nil
                    error = nil
                    return
                }
            } else if let disk = await DiskSWRCache.shared.load([PlantEquipmentSectionGroup].self, namespace: ns, key: key, freshTTL: 90, maxStaleTTL: 24 * 3600),
                      !disk.value.isEmpty {
                guard loadID == reqID else { return }
                sections = PlantEquipmentAggregator.sortSections(disk.value)
                loadedUnit = targetUnit
                updatedAt = disk.savedAt
                if disk.isFresh {
                    loading = false
                    syncProgressText = nil
                    error = nil
                    return
                }
            }
        }

        loading = true
        syncProgressText = nil
        error = nil
        partialSyncWarning = nil
        defer {
            if loadID == reqID {
                loading = false
                syncProgressText = nil
            }
        }

        let fastForeground = sections.isEmpty
        do {
            let rawSections = try await ProcessSectionStore.shared.fetch(
                unitId: targetUnit,
                forceRefresh: forceRefresh,
                background: !fastForeground
            )
            try Task.checkCancellation()
            let visibleSections = rawSections.filter { !$0.code.isEmpty && FormOption.showsProcessItem($0.name) }
            // 核心机电工艺段优先调度，首波 0.5 秒内即可渐进渲染全厂主力设备，配电/仪表房置后拉取不阻塞首屏
            let prioritizedIndices = visibleSections.indices.sorted { lhs, rhs in
                let lp = Self.sectionFetchPriority(visibleSections[lhs].name)
                let rp = Self.sectionFetchPriority(visibleSections[rhs].name)
                if lp != rp { return lp < rp }
                return lhs < rhs
            }

            enum SectionFetchOutcome: Sendable {
                case success(order: Int, code: String, name: String, points: [PlantEquipmentPoint])
                case failure(order: Int, error: Error)
            }
            var results: [(order: Int, code: String, name: String, points: [PlantEquipmentPoint])] = []
            var successCount = 0
            var failedCount = 0
            var firstError: Error?
            var lastStreamPublishUptime: TimeInterval = 0

            try await withThrowingTaskGroup(of: SectionFetchOutcome.self) { group in
                let maxConcurrent = fastForeground ? 6 : 4
                let useBackground = !fastForeground
                var nextPos = 0
                func enqueueNext() {
                    guard nextPos < prioritizedIndices.count else { return }
                    let originalIdx = prioritizedIndices[nextPos]
                    let sec = visibleSections[originalIdx]
                    nextPos += 1
                    group.addTask {
                        do {
                            let pts = try await Self.fetchSectionPoints(unitID: targetUnit, section: sec, background: useBackground)
                            return .success(order: originalIdx, code: sec.code, name: sec.name, points: pts)
                        } catch {
                            if error is CancellationError { throw error }
                            if case APIError.authenticationRequired = error { throw error }
                            return .failure(order: originalIdx, error: error)
                        }
                    }
                }
                for _ in 0..<min(maxConcurrent, prioritizedIndices.count) {
                    enqueueNext()
                }
                while let outcome = try await group.next() {
                    switch outcome {
                    case .success(let order, let code, let name, let pts):
                        successCount += 1
                        results.append((order, code, name, pts))
                    case .failure(_, let err):
                        failedCount += 1
                        if firstError == nil { firstError = err }
                    }
                    enqueueNext()

                    // 首次空屏进入设备页签时启用渐进流式渲染：首批工艺段到位即秒出设备卡片，其余分段无缝补齐
                    let doneCount = successCount + failedCount
                    if fastForeground && loadID == reqID && doneCount < visibleSections.count {
                        let nowUptime = ProcessInfo.processInfo.systemUptime
                        let shouldPublish = sections.isEmpty || (nowUptime - lastStreamPublishUptime >= 0.25)
                        if shouldPublish {
                            let partialOrdered = results
                                .sorted { $0.order < $1.order }
                                .map { (sectionCode: $0.code, sectionName: $0.name, points: $0.points) }
                            let partialAgg = PlantEquipmentAggregator.aggregate(
                                sectionPoints: partialOrdered,
                                fallbackHomeEquipment: []
                            )
                            if !partialAgg.isEmpty {
                                sections = partialAgg
                                loadedUnit = targetUnit
                                lastStreamPublishUptime = nowUptime
                            }
                        }
                        syncProgressText = "正在同步其余工艺段 (\(doneCount)/\(visibleSections.count))…"
                    }
                }
            }
            try Task.checkCancellation()
            guard loadID == reqID else { return }

            if successCount == 0 && !visibleSections.isEmpty, let firstError {
                throw firstError
            }

            let ordered = results
                .sorted { $0.order < $1.order }
                .map { (sectionCode: $0.code, sectionName: $0.name, points: $0.points) }
            let aggregated = PlantEquipmentAggregator.aggregate(
                sectionPoints: ordered,
                fallbackHomeEquipment: fallbackHomeEquipment
            )
            if failedCount > 0 {
                partialSyncWarning = firstError?.localizedDescription ?? "部分工艺段同步失败"
                if !aggregated.isEmpty || sections.isEmpty {
                    sections = aggregated
                    loadedUnit = targetUnit
                }
            } else {
                sections = aggregated
                loadedUnit = targetUnit
                updatedAt = Date()
                if !aggregated.isEmpty {
                    DiskSWRCache.shared.save(aggregated, namespace: ns, key: key)
                }
            }
            if selectedSectionID != "__all__" && !sections.contains(where: { $0.id == selectedSectionID }) {
                selectedSectionID = "__all__"
            }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && loadID == reqID {
                if sections.isEmpty && !fallbackHomeEquipment.isEmpty {
                    sections = PlantEquipmentAggregator.aggregate(sectionPoints: [], fallbackHomeEquipment: fallbackHomeEquipment)
                    loadedUnit = targetUnit
                }
                self.error = error.localizedDescription
            }
        }
    }

    static func fetchSectionPoints(unitID: String, section: ProcessSectionItem, background: Bool = true) async throws -> [PlantEquipmentPoint] {
        let pageSize = 100
        let maxPages = 8
        var seen = Set<String>()
        var seenRawIDs = Set<String>()
        var allPoints: [PlantEquipmentPoint] = []
        var fetchedRawCount = 0

        for page in 1...maxPages {
            let raw = try await Net.shared.query(
                "SIPAIIS_DataCenter/work/processSection/getMPointByProcessSection4APP.do",
                [
                    "bizid": unitID,
                    "processSectionCode": section.code,
                    "page": String(page),
                    "rows": String(pageSize),
                    "sort": "ParmName",
                    "signaltype": ""
                ],
                background: background
            )
            try Task.checkCancellation()
            let root = Net.dict(raw)
            let code = Net.str(root, "code")
            if !code.isEmpty && code != "1" && code != "0" && code != "200" {
                throw APIError.message(Net.message(raw, fallback: "读取工艺段设备失败"))
            }
            let result = Net.dict(root["result"])
            let total = max(Net.int(root, "total"), Net.int(result, "total"))
            let payload = result["list"] ?? result["rows"] ?? root["rows"] ?? root["result"] ?? raw
            let rows = Net.objectRows(payload) ?? []
            if rows.isEmpty { break }
            fetchedRawCount += rows.count

            var newRawInPage = 0
            for row in rows {
                let rawKey = Net.str(row, "mpointid").isEmpty
                    ? (Net.str(row, "id").isEmpty ? Net.str(row, "parmname") : Net.str(row, "id"))
                    : Net.str(row, "mpointid")
                if rawKey.isEmpty || seenRawIDs.insert(rawKey).inserted {
                    newRawInPage += 1
                }
                if let pt = PlantEquipmentAggregator.parseRawSectionPoint(row, sectionCode: section.code, sectionName: section.name),
                   seen.insert(pt.id).inserted {
                    allPoints.append(pt)
                }
            }
            if total > 0 && fetchedRawCount >= total { break }
            if rows.count < pageSize { break }
            if page > 1 && newRawInPage == 0 { break }
        }
        return allPoints
    }
}

/// 首页单厂水质载入后低优静默预热全厂工艺段设备至 L1/L2 缓存，用户切换至「设备」页签即可 0ms 秒开。
@MainActor
final class PlantEquipmentHubPrewarmer {
    static let shared = PlantEquipmentHubPrewarmer()
    private var activeUnit: String?
    private var task: Task<Void, Never>?

    func prewarmIfNeeded(unit: String, fallbackHomeEquipment: [HomePlantReadings.Reading]) {
        guard !unit.isEmpty, !Net.shared.token.isEmpty else { return }
        let info = ProcessInfo.processInfo
        if info.isLowPowerModeEnabled || info.thermalState == .serious || info.thermalState == .critical {
            return
        }
        let ns = DiskSWRCache.currentNamespace()
        let key = HomePlantEquipmentSection.cacheKey(for: unit)
        if let mem = DiskSWRCache.shared.peekMemory([PlantEquipmentSectionGroup].self, namespace: ns, key: key, freshTTL: 90),
           mem.isFresh, !mem.value.isEmpty {
            return
        }
        if activeUnit == unit, task != nil { return }
        task?.cancel()
        activeUnit = unit
        task = Task(priority: .utility) { @MainActor [weak self] in
            defer {
                if self?.activeUnit == unit {
                    self?.activeUnit = nil
                    self?.task = nil
                }
            }
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            if let disk = await DiskSWRCache.shared.load([PlantEquipmentSectionGroup].self, namespace: ns, key: key, freshTTL: 90),
               disk.isFresh, !disk.value.isEmpty {
                return
            }
            guard !Task.isCancelled else { return }
            guard let rawSections = try? await ProcessSectionStore.shared.fetch(unitId: unit, forceRefresh: false, background: true) else {
                return
            }
            let visibleSections = rawSections.filter { !$0.code.isEmpty && FormOption.showsProcessItem($0.name) }
            guard !visibleSections.isEmpty else { return }
            let prioritizedIndices = visibleSections.indices.sorted { lhs, rhs in
                let lp = HomePlantEquipmentSection.sectionFetchPriority(visibleSections[lhs].name)
                let rp = HomePlantEquipmentSection.sectionFetchPriority(visibleSections[rhs].name)
                if lp != rp { return lp < rp }
                return lhs < rhs
            }
            var results: [(order: Int, code: String, name: String, points: [PlantEquipmentPoint])] = []
            var failed = 0
            await withTaskGroup(of: (Int, String, String, [PlantEquipmentPoint]?).self) { group in
                let maxConcurrent = 4
                var nextPos = 0
                func enqueue() {
                    guard nextPos < prioritizedIndices.count else { return }
                    let idx = prioritizedIndices[nextPos]
                    let sec = visibleSections[idx]
                    nextPos += 1
                    group.addTask {
                        let pts = try? await HomePlantEquipmentSection.fetchSectionPoints(unitID: unit, section: sec, background: true)
                        return (idx, sec.code, sec.name, pts)
                    }
                }
                for _ in 0..<min(maxConcurrent, prioritizedIndices.count) { enqueue() }
                for await (idx, code, name, pts) in group {
                    guard !Task.isCancelled else {
                        group.cancelAll()
                        return
                    }
                    if let pts {
                        results.append((idx, code, name, pts))
                    } else {
                        failed += 1
                    }
                    enqueue()
                }
            }
            guard !Task.isCancelled, failed == 0, !results.isEmpty else { return }
            guard DiskSWRCache.currentNamespace() == ns else { return }
            let ordered = results
                .sorted { $0.order < $1.order }
                .map { (sectionCode: $0.code, sectionName: $0.name, points: $0.points) }
            let aggregated = PlantEquipmentAggregator.aggregate(
                sectionPoints: ordered,
                fallbackHomeEquipment: fallbackHomeEquipment
            )
            if !aggregated.isEmpty {
                DiskSWRCache.shared.save(aggregated, namespace: ns, key: key)
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        activeUnit = nil
    }
}

// MARK: - 设备运行详情页（实时参数 + 启停记录 + 故障信息 + 关联测点）

struct PlantEquipmentDetailScreen: View {
    let unitID: String
    let unitName: String
    let device: PlantEquipmentDevice

    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private enum RangePreset: String, CaseIterable, Identifiable {
        case hours24 = "近24小时"
        case days3 = "近3天"
        case days7 = "近7天"
        case thisMonth = "本月"
        case custom = "自定义"
        var id: String { rawValue }
    }

    private enum DetailRoute: Identifiable {
        case pointHistory(pointID: String, name: String, unit: String, interval: DateInterval?)
        case reportFault
        var id: String {
            switch self {
            case .pointHistory(let pid, _, _, _): return "pt-\(pid)"
            case .reportFault: return "fault-report"
            }
        }
    }

    @State private var tab = 0 // 0 启停记录, 1 故障信息, 2 关联测点
    @State private var preset: RangePreset = .days3
    @State private var startDate: Date = DateRangeBar.calendar.date(byAdding: .day, value: -3, to: Date()) ?? Date().addingTimeInterval(-3 * 86400)
    @State private var endDate: Date = Date()

    @State private var runSummary: PlantEquipmentRunSummary?
    @State private var loadingRun = false
    @State private var runError: String?
    @State private var runDisplayLimit = 60

    @State private var faultSummary: PlantEquipmentRunSummary?
    @State private var alarms: [AlarmParsedRecord] = []
    @State private var loadingFaults = false
    @State private var faultError: String?
    @State private var faultDisplayLimit = 60

    @State private var activeRoute: DetailRoute?
    @State private var refreshNonce = 0
    @State private var runRequestID = UUID()
    @State private var faultRequestID = UUID()
    @State private var lastLoadedRunKey = ""
    @State private var lastLoadedFaultKey = ""

    nonisolated private static let fullTimeFormatter = LockedDateFormatter { f in
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    }

    private static let compactTimeFormatter = LockedDateFormatter { f in
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "MM-dd HH:mm:ss"
    }

    private static func displayEventTime(_ date: Date) -> String {
        let cal = DateRangeBar.calendar
        if cal.component(.year, from: date) == cal.component(.year, from: Date()) {
            return compactTimeFormatter.string(from: date)
        }
        return fullTimeFormatter.string(from: date)
    }

    private var candidateBizIDs: [String] {
        [unitID, app.unit, Net.shared.bizid]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .reduce(into: [String]()) { acc, id in
                if !id.isEmpty && !acc.contains(id) { acc.append(id) }
            }
    }

    private var windowKey: String {
        "\(preset.rawValue)|\(Int(startDate.timeIntervalSince1970))|\(Int(endDate.timeIntervalSince1970))|\(refreshNonce)"
    }

    private var activeWindow: DateInterval {
        let now = Date()
        let cal = DateRangeBar.calendar
        switch preset {
        case .hours24:
            return DateInterval(start: now.addingTimeInterval(-24 * 3600), end: now)
        case .days3:
            return DateInterval(start: now.addingTimeInterval(-3 * 86400), end: now)
        case .days7:
            return DateInterval(start: now.addingTimeInterval(-7 * 86400), end: now)
        case .thisMonth:
            let s = cal.dateInterval(of: .month, for: now)?.start ?? cal.startOfDay(for: now)
            return DateInterval(start: s, end: max(s.addingTimeInterval(60), now))
        case .custom:
            let s = min(now.addingTimeInterval(-60), cal.startOfDay(for: startDate))
            let lastDay = cal.startOfDay(for: endDate)
            let nextDay = cal.date(byAdding: .day, value: 1, to: lastDay) ?? lastDay.addingTimeInterval(86400)
            let rawEnd = nextDay.addingTimeInterval(-1)
            let clamped = min(now, rawEnd)
            return DateInterval(start: s, end: max(s.addingTimeInterval(60), clamped))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(
                title: device.name,
                trailing: AnyView(
                    Button {
                        Haptics.selection()
                        activeRoute = .reportFault
                    } label: {
                        HeaderGlassPill {
                            HStack(spacing: 3) {
                                Image(systemName: "exclamationmark.triangle")
                                    .font(.caption2.weight(.semibold))
                                Text("报障")
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                        }
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
                    .accessibilityLabel("上报此设备故障")
                ),
                back: { dismiss() }
            )

            PullRefreshScrollView(softEdges: .vertical, refresh: {
                await reloadActiveTab(force: true)
            }) {
                VStack(alignment: .leading, spacing: 12) {
                    liveHeroCard

                    MonitoringTabs(
                        titles: ["启停记录", "故障信息", "关联测点"],
                        selection: $tab,
                        horizontalPadding: 0,
                        verticalPadding: 0,
                        backgroundColor: .clear
                    )

                    if tab == 0 || tab == 1 {
                        timeRangeBar
                    }

                    switch tab {
                    case 0:
                        startStopTabContent
                    case 1:
                        faultInfoTabContent
                    default:
                        relatedPointsTabContent
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 24)
            }
            .background(C.bg)
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .push(item: $activeRoute) { route in
            switch route {
            case .pointHistory(let pid, let name, let unitText, let iv):
                PointHistoryScreen(
                    pointId: pid,
                    pointName: name,
                    unit: unitText,
                    initialInterval: iv,
                    plantId: unitID.isEmpty ? nil : unitID,
                    plantName: unitName.isEmpty ? nil : unitName
                )
                .environmentObject(app)
                .hideTabBar()
            case .reportFault:
                FaultReportScreen(
                    unitOverride: unitID,
                    unitNameOverride: unitName,
                    initialSectionName: device.sectionCode == "__home_main__" ? "" : device.sectionName,
                    initialEquipmentName: device.name
                )
                .environmentObject(app)
                .hideTabBar()
            }
        }
        .task(id: "\(tab)|\(windowKey)") {
            await reloadActiveTab(force: false)
        }
    }

    // MARK: 顶部实时状态与参数看板（对齐 PC 组态弹窗）

    private var liveHeroCard: some View {
        let faulty = device.isFaulty == true
        let running = device.isRunning
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                PlantReadingIcon(name: device.name, size: 40).equatable()
                VStack(alignment: .leading, spacing: 3) {
                    Text(device.name)
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(C.text)
                        .lineLimit(2)
                    HStack(spacing: 6) {
                        Text(device.sectionName)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(C.barAccent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(C.barAccent.opacity(0.12), in: Capsule())
                    }
                }
                Spacer(minLength: 4)
            }

            // 指示灯状态行
            let tileColumns = dynamicTypeSize >= .xLarge
                ? [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
                : Array(repeating: GridItem(.flexible(), spacing: 8), count: device.controlModeBadge == nil ? 2 : 3)
            LazyVGrid(columns: tileColumns, spacing: 8) {
                statusIndicatorTile(
                    title: device.isValveOnly ? "阀门状态" : "运行状态",
                    value: running == true ? (device.isValveOnly ? "已开启" : "运行中") : (running == false ? (device.isValveOnly ? "已关闭" : "已停止") : "未知"),
                    color: running == true ? C.okGreen : C.sub,
                    icon: running == true ? "play.circle.fill" : (running == false ? "stop.circle.fill" : "questionmark.circle")
                )
                statusIndicatorTile(
                    title: "故障信号",
                    value: faulty ? "故障中" : (device.faultPoint != nil ? "正常" : "无测点"),
                    color: faulty ? C.dangerRed : (device.faultPoint != nil ? C.okGreen : C.sub),
                    icon: faulty ? "exclamationmark.triangle.fill" : "checkmark.shield.fill"
                )
                if let mode = device.controlModeBadge {
                    statusIndicatorTile(
                        title: "控制模式",
                        value: mode,
                        color: C.barAccent,
                        icon: "switch.2"
                    )
                }
            }

            // 频率 / 电流 / 设定值等关联 AI/AO 实时参数网格
            let paramPoints = device.extraParams.filter { !$0.digital }
            if !paramPoints.isEmpty {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    ForEach(paramPoints) { pt in
                        Button {
                            guard !pt.pointID.isEmpty else { return }
                            Haptics.selection()
                            activeRoute = .pointHistory(pointID: pt.pointID, name: pt.rawName, unit: pt.unit, interval: activeWindow)
                        } label: {
                            HStack(spacing: 6) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(pt.shortLabel)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Text(pt.formattedDisplayValue)
                                        .font(.subheadline.weight(.bold).monospacedDigit())
                                        .foregroundStyle(C.text)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                }
                                Spacer(minLength: 2)
                                if !pt.pointID.isEmpty {
                                    Image(systemName: "chevron.right")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(C.cardBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.97))
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .elevatedCard(cornerRadius: 14, shadowOpacity: 0.045, shadowRadius: 6, shadowY: 2)
    }

    private func statusIndicatorTile(title: String, value: String, color: Color, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(color)
                Text(value)
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(colorScheme == .dark ? 0.16 : 0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: 时间筛选栏

    private var timeRangeBar: some View {
        VStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(RangePreset.allCases) { p in
                        let selected = preset == p
                        Button {
                            Haptics.selection()
                            preset = p
                        } label: {
                            Text(p.rawValue)
                                .font(.caption.weight(selected ? .semibold : .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(selected ? .white : C.bodyText)
                                .padding(.horizontal, 11)
                                .frame(minHeight: 30)
                                .liquidGlassChip(selected: selected, tint: C.bar, unselectedFill: C.surface)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 12)
            }
            .padding(.horizontal, -12)
            if preset == .custom {
                DateRangeBar(start: $startDate, end: $endDate, includesTime: false, horizontalPadding: 0)
            }
        }
    }

    // MARK: 启停记录 Tab

    @ViewBuilder
    private var startStopTabContent: some View {
        if let pt = device.primaryStartStopPoint, !pt.pointID.isEmpty {
            if loadingRun && runSummary == nil {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在读取「\(pt.rawName)」启停记录…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(16)
                .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
            } else if let err = runError, runSummary == nil {
                VStack(alignment: .leading, spacing: 8) {
                    Text(err).font(.footnote).foregroundStyle(.secondary)
                    Button("重试") { refreshNonce &+= 1 }
                        .buttonStyle(.bordered)
                        .tint(C.barAccent)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
            } else if let summary = runSummary {
                // 统计汇总条
                HStack(spacing: 0) {
                    kpiColumn(title: "启动次数", value: "\(summary.startCount) 次", color: C.okGreen)
                    Divider().frame(height: 28)
                    kpiColumn(title: "停止次数", value: "\(summary.stopCount) 次", color: C.dangerRed)
                    Divider().frame(height: 28)
                    kpiColumn(title: "累计运行", value: PlantEquipmentAggregator.formatDuration(seconds: summary.totalOnSeconds), color: C.barAccent)
                }
                .padding(.vertical, 12)
                .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)

                // 启停明细列表（还原 PC 端表格：测点名 + 精确到秒时间 + 绿/红指示灯）
                if summary.events.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(summary.currentIsOn == true ? C.okGreen : (summary.currentIsOn == false ? C.dangerRed : C.sub))
                                .frame(width: 9, height: 9)
                            Text(summary.sampleCount == 0
                                 ? "所选时段内暂无历史运行数据"
                                 : (summary.currentIsOn == true ? "所选时段内设备持续运行，无启停切换" : "所选时段内设备持续停机，无启停切换"))
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(C.text)
                        }
                        Text("监测测点：\(pt.rawName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                } else {
                    let totalEvents = summary.events.count
                    let visibleEvents = Array(summary.events.prefix(runDisplayLimit))
                    let remaining = max(0, totalEvents - visibleEvents.count)
                    LazyVStack(spacing: 0) {
                        HStack {
                            Text("启停时间轴（共 \(totalEvents) 条）")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if loadingRun { ProgressView().scaleEffect(0.7) }
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 12)
                        .padding(.bottom, 8)
                        Divider()

                        ForEach(Array(visibleEvents.enumerated()), id: \.element.id) { idx, ev in
                            let durBadge: String? = {
                                guard let dur = ev.durationSeconds, dur >= 30 else { return nil }
                                return ev.isOn
                                    ? "停机 \(PlantEquipmentAggregator.formatDuration(seconds: dur))"
                                    : "运行 \(PlantEquipmentAggregator.formatDuration(seconds: dur))"
                            }()
                            HStack(alignment: dynamicTypeSize.isAccessibilitySize ? .top : .center, spacing: 12) {
                                Circle()
                                    .fill(ev.isOn ? C.okGreen : C.dangerRed)
                                    .frame(width: 11, height: 11)
                                    .overlay(
                                        Circle()
                                            .stroke((ev.isOn ? C.okGreen : C.dangerRed).opacity(0.28), lineWidth: 3)
                                    )
                                    .padding(.top, dynamicTypeSize.isAccessibilitySize ? 5 : 0)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(ev.isOn ? (device.isValveOnly ? "开启" : "启动") : (device.isValveOnly ? "关闭" : "停止"))
                                            .font(.subheadline.weight(.bold))
                                            .foregroundStyle(ev.isOn ? C.okGreen : C.dangerRed)
                                            .fixedSize(horizontal: true, vertical: false)
                                        Text(Self.displayEventTime(ev.timestamp))
                                            .font(.subheadline.weight(.medium).monospacedDigit())
                                            .foregroundStyle(C.text)
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.84)
                                    }
                                    Text(ev.pointName)
                                        .font(.caption2)
                                        .foregroundStyle(C.sub)
                                        .lineLimit(1)
                                    if dynamicTypeSize.isAccessibilitySize, let durBadge {
                                        Text(durBadge)
                                            .font(.caption2.weight(.medium).monospacedDigit())
                                            .foregroundStyle(C.sub)
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 3)
                                            .background(C.cardBg, in: Capsule())
                                    }
                                }
                                Spacer(minLength: 4)
                                if !dynamicTypeSize.isAccessibilitySize, let durBadge {
                                    Text(durBadge)
                                        .font(.caption2.weight(.medium).monospacedDigit())
                                        .foregroundStyle(C.sub)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(C.cardBg, in: Capsule())
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)

                            if idx + 1 < visibleEvents.count {
                                Divider().padding(.leading, 38)
                            }
                        }

                        if remaining > 0 {
                            Divider()
                            Button {
                                Haptics.selection()
                                runDisplayLimit += 100
                            } label: {
                                HStack(spacing: 5) {
                                    Text("展开更多（还有 \(remaining) 条）")
                                        .font(.footnote.weight(.medium).monospacedDigit())
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 10, weight: .semibold))
                                }
                                .foregroundStyle(C.barAccent)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .background(C.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(C.cardHairline, lineWidth: 0.6)
                    )
                }

                let curveIcon: String = {
                    if #available(iOS 16.0, *) { return "chart.xyaxis.line" }
                    return "chart.line.uptrend.xyaxis"
                }()
                Button {
                    Haptics.selection()
                    activeRoute = .pointHistory(pointID: pt.pointID, name: pt.rawName, unit: "", interval: activeWindow)
                } label: {
                    HStack {
                        Label("查看「\(pt.rawName)」原始运行曲线", systemImage: curveIcon)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(C.barAccent)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 6)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(14)
                    .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
            }
        } else {
            EmptyHint(text: "该设备暂未配置运行状态测点，无法生成启停记录", systemImage: "clock.arrow.circlepath")
                .padding(.vertical, 20)
        }
    }

    // MARK: 故障信息 Tab

    @ViewBuilder
    private var faultInfoTabContent: some View {
        let faulty = device.isFaulty == true
        HStack(spacing: 10) {
            Image(systemName: faulty ? "exclamationmark.triangle.fill" : "checkmark.seal.fill")
                .font(.title3)
                .foregroundStyle(faulty ? C.dangerRed : C.okGreen)
            VStack(alignment: .leading, spacing: 2) {
                Text(faulty ? "当前检测到设备故障信号" : "当前设备无实时故障信号")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(faulty ? C.dangerRed : C.text)
                Text(device.faultPoint?.rawName ?? "未关联独立 PLC 故障测点，以下展示平台历史报警")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            (faulty ? C.dangerRed : C.okGreen).opacity(colorScheme == .dark ? 0.14 : 0.08),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder((faulty ? C.dangerRed : C.okGreen).opacity(0.24), lineWidth: 0.8)
        )

        if loadingFaults && faultSummary == nil && alarms.isEmpty {
            HStack(spacing: 10) {
                ProgressView()
                Text("正在查询故障记录与历史报警…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(16)
            .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
        } else {
            // 1. PLC 故障信号跳变历史
            if let fSummary = faultSummary, !fSummary.events.isEmpty {
                let totalFaults = fSummary.events.count
                let visibleFaults = Array(fSummary.events.prefix(faultDisplayLimit))
                let remainingFaults = max(0, totalFaults - visibleFaults.count)
                LazyVStack(spacing: 0) {
                    HStack {
                        Text("PLC 故障信号记录（共 \(totalFaults) 条）")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
                    .padding(.bottom, 8)
                    Divider()

                    ForEach(Array(visibleFaults.enumerated()), id: \.element.id) { idx, ev in
                        HStack(spacing: 10) {
                            Circle()
                                .fill(ev.isOn ? C.dangerRed : C.okGreen)
                                .frame(width: 10, height: 10)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(ev.isOn ? "触发故障报警" : "故障信号恢复")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(ev.isOn ? C.dangerRed : C.okGreen)
                                Text(Self.displayEventTime(ev.timestamp))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(C.sub)
                            }
                            Spacer()
                            if let dur = ev.durationSeconds, dur >= 30, !ev.isOn {
                                Text("持续 \(PlantEquipmentAggregator.formatDuration(seconds: dur))")
                                    .font(.caption2.monospacedDigit())
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundStyle(C.dangerRed)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(C.dangerRed.opacity(0.11), in: Capsule())
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        if idx + 1 < visibleFaults.count {
                            Divider().padding(.leading, 34)
                        }
                    }

                    if remainingFaults > 0 {
                        Divider()
                        Button {
                            Haptics.selection()
                            faultDisplayLimit += 100
                        } label: {
                            HStack(spacing: 5) {
                                Text("展开更多（还有 \(remainingFaults) 条）")
                                    .font(.footnote.weight(.medium).monospacedDigit())
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .foregroundStyle(C.barAccent)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .background(C.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(C.cardHairline, lineWidth: 0.6)
                )
            }

            // 2. 平台报警记录
            if !alarms.isEmpty {
                LazyVStack(spacing: 0) {
                    HStack {
                        Text("平台历史报警（共 \(alarms.count) 条）")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
                    .padding(.bottom, 8)
                    Divider()

                    ForEach(Array(alarms.enumerated()), id: \.element.key) { idx, rec in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(rec.pointName)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(C.text)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                let st = ["0": "报警中", "1": "已确认", "2": "已恢复"][rec.status] ?? rec.status
                                let stColor: Color = rec.status == "0" ? C.dangerRed : (rec.status == "2" ? C.okGreen : C.barAccent)
                                Text(st)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(stColor)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(stColor.opacity(0.12), in: Capsule())
                            }
                            if !rec.desc.isEmpty {
                                Text(rec.desc)
                                    .font(.caption)
                                    .foregroundStyle(C.bodyText)
                            }
                            HStack(spacing: 8) {
                                Text(rec.displayTime)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                if !rec.recoverTime.isEmpty {
                                    Text("恢复：\(rec.recoverTime)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(C.okGreen)
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        if idx + 1 < alarms.count {
                            Divider().padding(.leading, 14)
                        }
                    }
                }
                .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
            } else if (faultSummary?.events.isEmpty ?? true) && faultError == nil {
                VStack(spacing: 6) {
                    Text("所选时段内暂无故障跳变或历史报警记录")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(16)
                .frame(maxWidth: .infinity)
                .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
            } else if let faultError {
                VStack(alignment: .leading, spacing: 8) {
                    Text(faultError).font(.footnote).foregroundStyle(.secondary)
                    Button("重试") { refreshNonce &+= 1 }
                        .buttonStyle(.bordered)
                        .tint(C.barAccent)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
            }
        }
    }

    // MARK: 关联测点 Tab

    private var relatedPointsTabContent: some View {
        VStack(spacing: 0) {
            ForEach(Array(device.allPoints.enumerated()), id: \.element.id) { idx, pt in
                Button {
                    guard !pt.pointID.isEmpty else { return }
                    Haptics.selection()
                    activeRoute = .pointHistory(pointID: pt.pointID, name: pt.rawName, unit: pt.unit, interval: activeWindow)
                } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(pt.rawName)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(C.text)
                                .lineLimit(2)
                            Text(pt.shortLabel)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 6)
                        if pt.digital {
                            let st = pt.roleAwareDigitalStatus
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(st.color)
                                    .frame(width: 7.5, height: 7.5)
                                Text(st.label)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(st.active ? st.color : C.sub)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background((st.active ? st.color : C.sub).opacity(0.12), in: Capsule())
                        } else {
                            PlantReadingValue(
                                name: pt.rawName,
                                value: pt.formattedDisplayValue,
                                digital: false
                            )
                        }
                        if !pt.pointID.isEmpty {
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .contentShape(Rectangle())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.99))
                .disabled(pt.pointID.isEmpty)

                if idx + 1 < device.allPoints.count {
                    Divider().padding(.leading, 14)
                }
            }
        }
        .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
    }

    private func kpiColumn(title: String, value: String, color: Color) -> some View {
        VStack(spacing: 3) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.subheadline.weight(.bold).monospacedDigit())
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: 数据拉取

    private func reloadActiveTab(force: Bool) async {
        let win = activeWindow
        let key = windowKey
        if tab == 0 {
            if !force && lastLoadedRunKey == key && runSummary != nil && runError == nil { return }
            await loadStartStopHistory(window: win, key: key)
        } else if tab == 1 {
            if !force && lastLoadedFaultKey == key && faultError == nil && (faultSummary != nil || !alarms.isEmpty) { return }
            await loadFaultInfo(window: win, key: key)
        }
    }

    private func loadStartStopHistory(window: DateInterval, key: String) async {
        guard let pt = device.primaryStartStopPoint, !pt.pointID.isEmpty else { return }
        let reqID = UUID()
        runRequestID = reqID
        loadingRun = true
        runError = nil
        runDisplayLimit = 60
        defer { if runRequestID == reqID { loadingRun = false } }
        let bizIDs = candidateBizIDs
        let pointID = pt.pointID
        let rawName = pt.rawName
        let liveIsOn = device.isRunning
        do {
            let samples = try await Self.fetchPointHistory(bizIDs: bizIDs, pointID: pointID, window: window)
            try Task.checkCancellation()
            let computed = await Task.detached(priority: .userInitiated) {
                PlantEquipmentAggregator.extractStateTransitions(
                    samples: samples,
                    pointName: rawName,
                    windowEnd: window.end,
                    liveIsOn: liveIsOn
                )
            }.value
            try Task.checkCancellation()
            guard runRequestID == reqID else { return }
            runSummary = computed
            lastLoadedRunKey = key
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && runRequestID == reqID {
                runError = "启停记录读取失败：\(error.localizedDescription)"
            }
        }
    }

    private func loadFaultInfo(window: DateInterval, key: String) async {
        let reqID = UUID()
        faultRequestID = reqID
        loadingFaults = true
        faultError = nil
        faultDisplayLimit = 60
        defer { if faultRequestID == reqID { loadingFaults = false } }
        let faultPt = device.faultPoint
        let allPIDs = Set(device.allPoints.map(\.pointID).filter { !$0.isEmpty })
        let bizIDs = candidateBizIDs
        let liveIsFaulty = device.isFaulty

        async let plcTask: (summary: PlantEquipmentRunSummary?, error: Error?) = {
            guard let fpt = faultPt, !fpt.pointID.isEmpty else { return (nil, nil) }
            do {
                let samples = try await Self.fetchPointHistory(bizIDs: bizIDs, pointID: fpt.pointID, window: window)
                let summary = await Task.detached(priority: .userInitiated) {
                    PlantEquipmentAggregator.extractStateTransitions(
                        samples: samples,
                        pointName: fpt.rawName,
                        windowEnd: window.end,
                        liveIsOn: liveIsFaulty
                    )
                }.value
                return (summary, nil)
            } catch {
                return (nil, error)
            }
        }()

        async let alarmTask: (records: [AlarmParsedRecord], error: Error?) = {
            do {
                let raw = try await Net.shared.query(
                    "SIPAIIS_DataCenter/work/scadaAlarm/getAlarmListByCache.do",
                    [
                        "unitId": unitID,
                        "page": "1",
                        "rows": "60",
                        "sort": "insdt",
                        "order": "desc",
                        "stdt": Self.fullTimeFormatter.string(from: window.start),
                        "eddt": Self.fullTimeFormatter.string(from: window.end),
                        "alarmLevel": "",
                        "alarmType": "",
                        "subscription": "",
                        "describe": ""
                    ]
                )
                let root = Net.dict(raw)
                let code = Net.str(root, "code")
                if !code.isEmpty && code != "1" && code != "0" && code != "200" {
                    throw APIError.message(Net.message(raw, fallback: "报警记录查询失败"))
                }
                let result = Net.dict(root["result"])
                let payload = result["list"] ?? result["rows"] ?? root["rows"] ?? root["list"] ?? raw
                let rows = Net.objectRows(payload) ?? []
                let matched = rows.map { AlarmParsedRecord.parse($0) }.filter { rec in
                    if !rec.pointID.isEmpty && allPIDs.contains(rec.pointID) { return true }
                    return PlantEquipmentAggregator.alarmMatchesDevice(
                        pointName: rec.pointName,
                        desc: rec.desc,
                        deviceName: device.name
                    )
                }
                return (matched, nil)
            } catch {
                return ([], error)
            }
        }()

        let (plcRes, alarmRes) = await (plcTask, alarmTask)
        guard !Task.isCancelled, faultRequestID == reqID else { return }
        if plcRes.summary != nil || plcRes.error == nil {
            faultSummary = plcRes.summary
        }
        if alarmRes.error == nil {
            alarms = alarmRes.records
        }
        if let err = alarmRes.error, (faultPt == nil || plcRes.error != nil) {
            faultError = "故障信息读取失败：\(err.localizedDescription)"
        } else if let err = plcRes.error, alarmRes.records.isEmpty {
            faultError = "PLC 故障历史读取失败：\(err.localizedDescription)"
        } else {
            lastLoadedFaultKey = key
        }
    }

    nonisolated private static func fetchSingleWindowPointHistory(
        bizIDs: [String],
        pointID: String,
        window: DateInterval
    ) async throws -> [(date: Date, value: Double)] {
        var lastError: Error?
        var foundRows: [[String: Any]] = []
        let sdt = fullTimeFormatter.string(from: window.start)
        let edt = fullTimeFormatter.string(from: window.end)
        for bizID in bizIDs {
            do {
                let raw = try await Net.shared.query(
                    "SIPAIIS_DataCenter/work/mpoint/getHistory.do",
                    [
                        "bizId": bizID,
                        "ids": pointID,
                        "sort": "insdt",
                        "order": "desc",
                        "sdt": sdt,
                        "edt": edt
                    ]
                )
                try Task.checkCancellation()
                let dict = Net.dict(raw)
                let code = Net.str(dict, "code")
                if !code.isEmpty && code != "1" && code != "0" && code != "200" {
                    throw APIError.message(Net.message(raw, fallback: "历史状态查询失败"))
                }
                let rows = PointHistoryScreen.historyRows(raw) ?? []
                if !rows.isEmpty {
                    foundRows = rows
                    break
                }
            } catch {
                if Task.isCancelled || error is CancellationError { throw error }
                if case APIError.authenticationRequired = error { throw error }
                lastError = error
                if Net.isUnconfirmedNetworkError(error) { break }
            }
        }
        if foundRows.isEmpty, let lastError {
            throw lastError
        }
        var out: [(date: Date, value: Double)] = []
        out.reserveCapacity(foundRows.count)
        for row in foundRows {
            let dtStr = ["measuredt", "insdt", "tm", "time"]
                .map { Net.str(row, $0) }
                .first(where: { !$0.isEmpty }) ?? ""
            guard let date = PointHistoryScreen.parseHistoryDateString(dtStr) else { continue }
            let rawVal = row["parmvalue"] ?? row["mpvalue"] ?? row["value"] ?? row["val"] ?? row["v"]
            if let num = PlantEquipmentAggregator.parseDigitalValue(rawVal), num.isFinite {
                out.append((date: date, value: num))
            }
        }
        return out
    }

    nonisolated private static func fetchPointHistory(bizIDs: [String], pointID: String, window: DateInterval) async throws -> [(date: Date, value: Double)] {
        let chunks = PointHistoryScreen.chunkedWindows(for: window, maxChunkDays: 7)
        if chunks.count <= 1 {
            return try await fetchSingleWindowPointHistory(bizIDs: bizIDs, pointID: pointID, window: window)
        }
        var merged: [(date: Date, value: Double)] = []
        var successCount = 0
        var firstError: Error?
        try await withThrowingTaskGroup(of: (Int, [(date: Date, value: Double)]?, Error?).self) { group in
            let maxConcurrent = 4
            var nextIdx = 0
            func enqueue() {
                guard nextIdx < chunks.count else { return }
                let idx = nextIdx
                let chunk = chunks[idx]
                nextIdx += 1
                group.addTask {
                    do {
                        let res = try await fetchSingleWindowPointHistory(bizIDs: bizIDs, pointID: pointID, window: chunk)
                        return (idx, res, nil)
                    } catch {
                        if error is CancellationError { throw error }
                        if case APIError.authenticationRequired = error { throw error }
                        return (idx, nil, error)
                    }
                }
            }
            for _ in 0..<min(maxConcurrent, chunks.count) { enqueue() }
            while let (_, pts, err) = try await group.next() {
                if let pts {
                    successCount += 1
                    merged.append(contentsOf: pts)
                } else if let err, firstError == nil {
                    firstError = err
                }
                enqueue()
            }
        }
        if successCount == 0, let firstError {
            throw firstError
        }
        return merged
    }
}
