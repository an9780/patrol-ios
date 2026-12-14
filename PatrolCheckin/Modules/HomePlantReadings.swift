import SwiftUI

struct HomePlantReadings: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var limitStore = SCADALimitStore.shared
    let unit: String
    var refreshTrigger: Int = 0
    var onSelectReading: ((Reading) -> Void)? = nil

    struct Reading: Identifiable, Codable {
        var id: String { pointId + "/" + name }
        let pointId: String
        let name: String
        let value: String
        let digital: Bool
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
    @State private var error: String?
    @State private var displayedUnit = ""
    @State private var lastLoadedKey = ""
    @State private var updatedAt: Date?
    @State private var loadID = UUID()

    private static let updateClock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "HH:mm"
        return f
    }()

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
        return allReadingsList.compactMap { row in
            guard let violation = limitStore.evaluate(valueText: row.value, digital: row.digital, pointID: row.pointId, name: row.name) else {
                return nil
            }
            return SCADALimitAlarmBanner.AlertItem(
                id: row.id,
                pointID: row.pointId,
                name: row.name,
                valueText: row.value,
                violation: violation
            )
        }
    }

    private var autoRefreshEnabled: Bool {
        scenePhase == .active && !unit.isEmpty && (Category.allCases[selection] == .flow || !limitStore.limits.isEmpty)
    }

    var body: some View {
        let alerts = displayedUnit == unit ? activeThresholdAlerts : []
        let waitingInitial = loading || (displayedUnit != unit && error == nil && !unit.isEmpty)
        VStack(alignment: .leading, spacing: 0) {
            MonitoringTabs(titles: Category.allCases.map(\.title), selection: $selection, horizontalPadding: 0)
                .padding(.horizontal, 12)
                .padding(.top, 3)
            if !alerts.isEmpty {
                SCADALimitAlarmBanner(alerts: alerts) { alert in
                    if let matched = allReadingsList.first(where: { $0.id == alert.id }) {
                        onSelectReading?(matched)
                    } else if !alert.pointID.isEmpty {
                        app.pushRoot(.pointHistory(id: alert.pointID, name: alert.name))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .padding(.bottom, 6)
            }
            if waitingInitial && readings.isEmpty {
                let placeholderAlpha: Double = colorScheme == .dark ? 0.13 : 0.08
                VStack(spacing: 10) {
                    ForEach(0..<4, id: \.self) { idx in
                        HStack(spacing: 10) {
                            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                                .fill(Color.primary.opacity(placeholderAlpha))
                                .frame(width: 28, height: 28)
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.primary.opacity(placeholderAlpha))
                                .frame(width: idx % 2 == 0 ? 128 : 104, height: 13)
                            Spacer()
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.primary.opacity(placeholderAlpha))
                                .frame(width: 56, height: 13)
                        }
                        .frame(minHeight: 40)
                        if idx < 3 { Divider().padding(.leading, 38) }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .allowsHitTesting(false)
            } else if let error = error, readings.isEmpty {
                VStack(spacing: 8) {
                    Text(error)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    Button("重试") { Task { await load() } }
                        .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
                .padding(.horizontal, 16)
            } else if let rows = readings[Category.allCases[selection]], !rows.isEmpty {
                let isEquipmentTab = Category.allCases[selection] == .equipment
                let eqSummary: (running: Int, stopped: Int, fault: Int)? = {
                    guard isEquipmentTab else { return nil }
                    var running = 0, stopped = 0, fault = 0
                    for r in rows where r.digital {
                        let code = Double(r.value)
                        if PlantReadingIcon.isFaultChannel(r.name) {
                            if code == 1 { fault += 1 }
                        } else if let code {
                            if code == 0 || code == -1 { stopped += 1 }
                            else { running += 1 }
                        }
                    }
                    return (running + stopped + fault > 0) ? (running, stopped, fault) : nil
                }()
                if let s = eqSummary {
                    HStack(spacing: 12) {
                        HStack(spacing: 4) {
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(C.okGreen)
                                .accessibilityHidden(true)
                            Text("运行 \(s.running)")
                                .font(.caption.weight(.medium).monospacedDigit())
                                .foregroundStyle(C.bodyText)
                        }
                        HStack(spacing: 4) {
                            Image(systemName: "stop.circle.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(C.dangerRed)
                                .accessibilityHidden(true)
                            Text("停止 \(s.stopped)")
                                .font(.caption.weight(.medium).monospacedDigit())
                                .foregroundStyle(C.sub)
                        }
                        if s.fault > 0 {
                            HStack(spacing: 4) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 10.5, weight: .bold))
                                    .foregroundStyle(C.dangerRed)
                                    .accessibilityHidden(true)
                                Text("故障 \(s.fault)")
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(C.dangerRed)
                            }
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(C.cardBg.opacity(0.75), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
                    .padding(.bottom, 2)
                }
                let hasLimits = !limitStore.limits.isEmpty
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row in
                        let violation = hasLimits ? limitStore.evaluate(valueText: row.value, digital: row.digital, pointID: row.pointId, name: row.name) : nil
                        let configuredLimit = (hasLimits && !row.digital) ? limitStore.limit(forPointID: row.pointId, name: row.name) : nil
                        Button {
                            onSelectReading?(row)
                        } label: {
                            HStack(spacing: 10) {
                                PlantReadingIcon(name: row.name, isWaterVolume: Category.allCases[selection] == .flow, size: 30)
                                VStack(alignment: .leading, spacing: 2.5) {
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
                                                .lineLimit(1)
                                        }
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 6.5)
                                        .padding(.vertical, 2)
                                        .background(C.dangerRedSolid, in: Capsule())
                                    } else if let configuredLimit {
                                        Text("警戒 \(configuredLimit.compactRangeText)")
                                            .font(.caption2)
                                            .foregroundColor(C.sub)
                                    }
                                }
                                Spacer(minLength: 8)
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
                                if !row.pointId.isEmpty {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(.tertiary)
                                        .accessibilityHidden(true)
                                }
                            }
                            .frame(minHeight: 46)
                            .padding(.vertical, 2)
                            .padding(.horizontal, 12)
                            .background(
                                violation != nil ? C.dangerRed.opacity(colorScheme == .dark ? 0.14 : 0.08) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                        .disabled(row.pointId.isEmpty)
                        .contextMenu {
                            if !row.digital && !row.value.isEmpty {
                                Button {
                                    UIPasteboard.general.string = "\(row.name)：\(PlantReadingValue.displayValue(row.value))"
                                    Haptics.success()
                                } label: {
                                    Label("复制测点数值", systemImage: "doc.on.doc")
                                }
                            }
                            if !row.pointId.isEmpty {
                                Button {
                                    onSelectReading?(row)
                                } label: {
                                    Label("查看历史曲线", systemImage: "chart.xyaxis.line")
                                }
                            }
                        }
                        if row.id != rows.last?.id {
                            Divider().padding(.leading, 52)
                        }
                    }
                }
                .transaction { $0.animation = nil }
                if let updatedAt {
                    HStack {
                        Spacer()
                        Text("\(Self.updateClock.string(from: updatedAt)) 更新")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(C.sub)
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 2)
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
        .background(C.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .background(
            TabScopedPoller(
                tabRouter: app.tabRouter,
                activeTab: 0,
                enabled: autoRefreshEnabled,
                key: unit,
                intervalSeconds: 30,
                runImmediately: false
            ) {
                if !loading { await load(quiet: true) }
            }
        )
        .onAppear {
            if displayedUnit != unit, !unit.isEmpty, let cached = Self.loadCachedReadings(unit: unit) {
                readings = cached
                displayedUnit = unit
                updatedAt = nil
                error = nil
            }
        }
        .task(id: [unit, String(app.foregroundRefresh), String(refreshTrigger)]) {
            let key = "\(unit)|\(app.foregroundRefresh)|\(refreshTrigger)"
            if displayedUnit == unit && lastLoadedKey == key && error == nil { return }
            let ok = await load(quiet: displayedUnit == unit && !readings.isEmpty)
            if ok && !Task.isCancelled && error == nil && displayedUnit == unit {
                lastLoadedKey = key
            }
        }
    }

    private static func readingsCacheKey(unit: String) -> String {
        "com.patrol.checkin.homeReadings.\(Net.server).\(Net.shared.userid).\(unit)"
    }

    static func loadCachedReadings(unit: String) -> [Category: [Reading]]? {
        guard !unit.isEmpty,
              let data = UserDefaults.standard.data(forKey: readingsCacheKey(unit: unit)),
              let raw = try? JSONDecoder().decode([String: [Reading]].self, from: data) else {
            return nil
        }
        var mapped: [Category: [Reading]] = [:]
        for (k, v) in raw {
            if let cat = Category(rawValue: k) { mapped[cat] = v }
        }
        return mapped.isEmpty ? nil : mapped
    }

    private static func saveCachedReadings(_ map: [Category: [Reading]], unit: String) {
        guard !unit.isEmpty, !map.isEmpty else { return }
        let key = readingsCacheKey(unit: unit)
        DispatchQueue.global(qos: .utility).async {
            var raw: [String: [Reading]] = [:]
            for (k, v) in map { raw[k.rawValue] = v }
            if let data = try? JSONEncoder().encode(raw) {
                UserDefaults.standard.set(data, forKey: key)
            }
        }
    }

    @discardableResult
    private func load(quiet: Bool = false) async -> Bool {
        guard !unit.isEmpty else { return false }
        var effectiveQuiet = quiet
        if displayedUnit != unit {
            updatedAt = nil
            error = nil
            if let cached = Self.loadCachedReadings(unit: unit) {
                readings = cached
                effectiveQuiet = true
            } else {
                readings = [:]
                effectiveQuiet = false
            }
            displayedUnit = unit
        }
        let id = UUID()
        loadID = id
        if !effectiveQuiet {
            loading = true
            error = nil
        }
        defer { if loadID == id { loading = false } }
        do {
            let next = try await Self.fetch(unit: unit)
            try Task.checkCancellation()
            guard loadID == id else { return false }
            readings = next
            displayedUnit = unit
            updatedAt = Date()
            error = nil
            Self.saveCachedReadings(next, unit: unit)
            let flat = next.values.flatMap { $0 }.map { (pointID: $0.pointId, name: $0.name, valueText: $0.value, digital: $0.digital) }
            limitStore.notifyIfNewlyExceeded(flat)
            return true
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && loadID == id && (!effectiveQuiet || readings.isEmpty) {
                self.error = error.localizedDescription
            }
            return false
        }
    }

    static func fetch(unit: String) async throws -> [Category: [Reading]] {
        let raw = try await Net.shared.query(
            "SIPAIIS_DataCenter/zone/getBizWaterDataByFile4GY.do",
            ["unitId": unit, "ng": ""])
        let root = Net.dict(raw)
        let payload = root["result"] ?? root["data"] ?? raw
        let decoded = Net.objectRows(payload)
        let candidate = decoded?.first ?? Net.dict(payload)
        guard decoded?.isEmpty == true || Category.allCases.contains(where: { candidate[$0.rawValue] != nil }) else {
            throw APIError.message("服务器未返回厂区指标配置")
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
            case .quality, .flow:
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
            }
            var seen = Set<String>()
            let visible = rows.filter { FormOption.showsProcessItem($0.name) && seen.insert($0.id).inserted }
            next[category] = category == .flow ? visible : visible.filter { !$0.value.isEmpty } + visible.filter { $0.value.isEmpty }
        }
        return next
    }

    private static func reading(_ item: [String: Any], group: String = "") -> Reading? {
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
        let signal = Net.str(item, "signaltype").uppercased()
        let digital = signal == "DI" || signal == "DO"
        let unit = PlantReadingValue.clean(Net.str(item, "unit"))
        let value = digital || raw.isEmpty ? raw : PlantReadingValue.withUnit(raw, unit: unit)
        return Reading(pointId: Net.str(item, "mpointId"), name: title, value: value, digital: digital)
    }

}

struct PlantReadingValue: View {
    let name: String
    let value: String
    let digital: Bool
    var valueColor: Color = C.bodyText
    var numberSize: CGFloat = 15.5
    var unitSize: CGFloat = 11.5
    var numberWeight: Font.Weight = .medium

    private static let missingTokens: Set<String> = ["", "-", "--", "—", "null", "<null>", "nan", "n/a"]

    nonisolated static func clean(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return missingTokens.contains(trimmed.lowercased()) ? "" : trimmed
    }

    nonisolated static func normalizeUnit(_ rawUnit: String) -> String {
        var u = rawUnit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty else { return "" }
        u = u.replacingOccurrences(of: "m3", with: "m³", options: .caseInsensitive)
        let lower = u.lowercased()
        switch lower {
        case "mg/l": return "mg/L"
        case "ug/l", "μg/l": return "μg/L"
        case "g/l": return "g/L"
        case "kw": return "kW"
        case "kwh", "kw·h", "kw.h": return "kWh"
        case "mpa": return "MPa"
        case "kpa": return "kPa"
        case "pa": return "Pa"
        case "hz": return "Hz"
        case "mv": return "mV"
        case "us/cm", "μs/cm": return "μS/cm"
        case "m³/h": return "m³/h"
        case "m³/d": return "m³/d"
        case "l/s": return "L/s"
        case "l/min": return "L/min"
        default:
            return u
        }
    }

    nonisolated static func withUnit(_ value: String, unit: String) -> String {
        let normalizedUnit = normalizeUnit(unit)
        let normalizedValue = value.replacingOccurrences(of: "m3", with: "m³", options: .caseInsensitive)
        guard !normalizedUnit.isEmpty, !normalizedValue.lowercased().hasSuffix(normalizedUnit.lowercased()) else {
            return normalizedValue
        }
        return normalizedValue + " " + normalizedUnit
    }

    private static let numberRegex = try? NSRegularExpression(
        pattern: #"^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?"#
    )
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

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
        if rounded == 0, decimal != 0, let tiny = Double(number), tiny.isFinite, tiny != 0 {
            return String(format: "%.4g", locale: posixLocale, tiny) + suffix
        }
        return NSDecimalNumber(decimal: rounded).stringValue + suffix
    }

    /// Computes LED lamp color, active glow state, and semantic VoiceOver status in one pass.
    /// Shares `PlantReadingIcon.isFaultChannel` so fault/overheat/e-stop channels NEVER invert polarity.
    nonisolated static func digitalStatus(name: String, value: String) -> (color: Color, active: Bool, label: String) {
        let isFault = PlantReadingIcon.isFaultChannel(name)
        let code = Double(value)
        if isFault {
            if code == 1 {
                let mild = name.contains("警告") || name.contains("需维护") || name.contains("超时")
                return (mild ? C.warnOrange : C.dangerRed, true, mild ? "预警" : "故障报警")
            }
            return (Color(uiColor: .systemGray3), false, code == nil ? "无状态" : "正常")
        }
        guard let code else {
            return (Color(uiColor: .systemGray3), false, "无状态")
        }
        if code == 0 || code == -1 {
            return (C.dangerRed, true, "停止")
        }
        return (C.okGreen, true, "运行")
    }

    private static func splitNumberAndUnit(_ formatted: String) -> (number: String, unit: String) {
        guard let range = leadingNumberRange(in: formatted) else {
            return (formatted, "")
        }
        let num = String(formatted[range])
        let rawUnit = String(formatted[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        if let first = rawUnit.first, first.isNumber || ["-", "+", ":", "."].contains(first) {
            return (formatted, "")
        }
        return (num, normalizeUnit(rawUnit))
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
            if parts.unit.isEmpty {
                Text(parts.number)
                    .font(.system(size: numberSize, weight: numberWeight))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundColor(valueColor)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(parts.number)
                        .font(.system(size: numberSize, weight: numberWeight))
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundColor(valueColor)
                    Text(parts.unit)
                        .font(.system(size: unitSize, weight: .regular))
                        .lineLimit(1)
                        .foregroundColor(C.sub)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
    }
}

/// 通用矢量微章组件（深浅模式自适应底板 + 半透圆角矩形 + 精细描边 + 高清矢量图标/化学简写）
/// 零位图糊边、零深色模式刺眼白底，且纯原生矢量绘制确保列表 120fps 丝滑滚动。
struct AdaptiveIconBadge: View {
    @Environment(\.colorScheme) private var colorScheme

    enum Content: Equatable {
        case glyph(String)
        case symbol(String)
    }

    let content: Content
    let accent: Color
    var size: CGFloat = 30
    var cornerRatio: CGFloat = 0.30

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
        private static let tealColor = makeColor(light: 0x0F766E, dark: 0x2DD4BF)
        private static let skyColor = makeColor(light: 0x0369A1, dark: 0x38BDF8)
        private static let indigoColor = makeColor(light: 0x4338CA, dark: 0x818CF8)
        private static let violetColor = makeColor(light: 0x6D28D9, dark: 0xC084FC)
        private static let aquaColor = makeColor(light: 0x0E7490, dark: 0x22D3EE)
        private static let ochreColor = makeColor(light: 0x92400E, dark: 0xFBBF24)
        private static let emeraldColor = makeColor(light: 0x047857, dark: 0x34D399)
        private static let roseColor = makeColor(light: 0xBE185D, dark: 0xF472B6)
        private static let oceanColor = makeColor(light: 0x1D4ED8, dark: 0x60A5FA)
        private static let coralColor = makeColor(light: 0xC2410C, dark: 0xFB923C)
        private static let goldColor = makeColor(light: 0xA16207, dark: 0xFACC15)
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

    private static let faultKeywords = [
        "故障", "报警", "告警", "过载", "急停", "保护", "缺相", "断相",
        "漏水", "渗漏", "浸水", "超温", "过热", "过流", "过压", "欠压",
        "失电", "卡阻", "警告", "需维护", "超时", "跳闸", "堵转", "异常"
    ]

    private static let roomPrefixes = [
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

    nonisolated static func resolveSpec(name: String, isWaterVolume: Bool = false) -> Spec {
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

        // 3) 水质参数（精准化学缩写 + 专属语义色）
        if text.contains("cod") || text.contains("化学需氧量") {
            return Spec(kind: .cod, content: .glyph("COD"), palette: .amber)
        }
        if text.contains("bod") || text.contains("生化需氧量") {
            return Spec(kind: .bod, content: .glyph("BOD"), palette: .coral)
        }
        if text.contains("氨氮") || text.contains("nh3") || text.contains("nh4") {
            return Spec(kind: .nh3, content: .glyph("NH₃"), palette: .sky)
        }
        if text.contains("酸碱") || containsASCIIWord("ph", in: text) {
            return Spec(kind: .ph, content: .glyph("pH"), palette: .teal)
        }
        if text.contains("总氮") || text.contains("硝态氮") || text.contains("no3") || containsASCIIWord("tn", in: text) {
            return Spec(kind: .tn, content: .glyph("TN"), palette: .indigo)
        }
        if text.contains("总磷") || containsASCIIWord("tp", in: text) {
            return Spec(kind: .tp, content: .glyph("TP"), palette: .violet)
        }
        if text.contains("溶解氧") || text.contains("溶氧") || (!text.contains("通道") && containsASCIIWord("do", in: text)) {
            return Spec(kind: .doValue, content: .glyph("DO"), palette: .aqua)
        }
        if text.contains("污泥浓度") || text.contains("mlss") || text.contains("悬浮物") || text.contains("浊度") || containsASCIIWord("ss", in: text) {
            return Spec(kind: .ss, content: .glyph("SS"), palette: .ochre)
        }
        if text.contains("余氯") || text.contains("总氯") || text.contains("cl2") {
            return Spec(kind: .chlorine, content: .glyph("Cl₂"), palette: .emerald)
        }
        if text.contains("氧化还原") || containsASCIIWord("orp", in: text) {
            return Spec(kind: .orp, content: .glyph("ORP"), palette: .rose)
        }
        if text.contains("电导") || text.contains("盐度") || containsASCIIWord("ec", in: text) || containsASCIIWord("tds", in: text) {
            return Spec(kind: .conductivity, content: .glyph("EC"), palette: .teal)
        }

        // 4) 仪表与工艺遥测（先检查电/风/温/压/液/频，避免「电度累计量」「风量累计量」误入水量）
        if text.contains("电流") || text.contains("电压") || text.contains("电度") || text.contains("电表")
            || text.contains("电耗") || text.contains("单耗") || text.contains("功率")
            || text.contains("用电") || text.contains("电量") || text.contains("电能") || text.contains("能耗")
            || text.contains("kwh") || text.contains("三相") || text.contains("扭矩") || text.contains("负荷") {
            return Spec(kind: .electrical, content: .symbol("bolt.fill"), palette: .gold)
        }
        if text.contains("风量") || text.contains("气量") || text.contains("风速") {
            return Spec(kind: .airflow, content: .symbol("wind"), palette: .aqua)
        }
        if text.contains("温度") || text.contains("水温") || text.contains("室温") || text.contains("油温") || text.contains("绕组") || text.contains("轴承温") {
            return Spec(kind: .temperature, content: .symbol("thermometer"), palette: .coral)
        }
        if text.contains("压力") || text.contains("压差") || text.contains("压强") || text.contains("真空")
            || text.contains("风压") || text.contains("水压") || text.contains("油压") || text.contains("气压") || text.contains("扬程")
            || containsASCIIWord("mpa", in: text) || containsASCIIWord("kpa", in: text) {
            return Spec(kind: .pressure, content: .symbol("gauge"), palette: .indigo)
        }
        if text.contains("液位") || text.contains("水位") || text.contains("泥位") || text.contains("料位") || text.contains("池位") {
            return Spec(kind: .level, content: .symbol("humidity.fill"), palette: .sky)
        }
        if text.contains("频率") || text.contains("转速") || containsASCIIWord("hz", in: text) {
            return Spec(kind: .frequency, content: .glyph("Hz"), palette: .violet)
        }
        if text.contains("开度") || text.contains("阀位") || text.contains("闸位") || text.contains("导叶") || text.contains("行程") {
            return Spec(kind: .valveOpening, content: .symbol("dial.max.fill"), palette: .ocean)
        }
        if text.contains("运行时间") || text.contains("运行时长") || text.contains("累计时间")
            || text.contains("累计运行") || text.contains("运行小时") || text.contains("启停次数") || text.contains("时长") {
            return Spec(kind: .runtime, content: .symbol("clock.fill"), palette: .slate)
        }
        if text.contains("流量") || text.contains("水量") || text.contains("排泥量")
            || text.contains("进水累计") || text.contains("出水累计") || text.contains("日累计") || text.contains("总累计") || text.contains("累计量") {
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
            || equipText.contains("刮泥") || equipText.contains("吸泥") || equipText.contains("转盘")
            || equipText.contains("转刷") || equipText.contains("转碟") || equipText.contains("脱水")
            || equipText.contains("离心机") || equipText.contains("压滤") || equipText.contains("叠螺")
            || equipText.contains("板框") || equipText.contains("滗水器") || equipText.contains("砂水分离")
            || equipText.contains("输送") || equipText.contains("螺旋") || equipText.contains("浓缩") || equipText.contains("除砂") {
            return Spec(kind: .mechanical, content: .symbol("gearshape.2.fill"), palette: .indigo)
        }
        if equipText.contains("阀") || equipText.contains("闸") || equipText.contains("启闭") {
            return Spec(kind: .valve, content: .symbol("slider.horizontal.3"), palette: .indigo)
        }
        if equipText.contains("风机") || equipText.contains("鼓风") || equipText.contains("罗茨")
            || equipText.contains("空压机") || equipText.contains("磁悬浮") || equipText.contains("空气悬浮")
            || equipText.contains("曝气") {
            let sym: String = {
                if #available(iOS 16.0, *) { return "fanblades.fill" }
                return "wind"
            }()
            return Spec(kind: .blower, content: .symbol(sym), palette: .teal)
        }
        if equipText.contains("泵") {
            return Spec(kind: .pump, content: .symbol("arrow.triangle.2.circlepath"), palette: .sky)
        }
        if equipText.contains("加药") || equipText.contains("消毒") || equipText.contains("紫外")
            || equipText.contains("臭氧") || equipText.contains("除臭") || equipText.contains("碳源")
            || equipText.contains("次氯酸") || containsASCIIWord("pac", in: equipText) || containsASCIIWord("pam", in: equipText) {
            return Spec(kind: .dosing, content: .symbol("eyedropper.halffull"), palette: .violet)
        }
        if equipText.contains("远程") || equipText.contains("就地") || equipText.contains("自动")
            || equipText.contains("手动") || equipText.contains("联锁") || equipText.contains("开关") || equipText.contains("控制") {
            return Spec(kind: .controlMode, content: .symbol("switch.2"), palette: .ocean)
        }

        // 6) 其余通用设备默认矢量图标
        return Spec(kind: .genericEquipment, content: .symbol("gearshape.fill"), palette: .emerald)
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
