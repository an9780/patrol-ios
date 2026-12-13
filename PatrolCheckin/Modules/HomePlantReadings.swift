import SwiftUI

struct HomePlantReadings: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.scenePhase) private var scenePhase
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
        allReadingsList.compactMap { row in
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
                VStack(spacing: 10) {
                    ForEach(0..<4, id: \.self) { idx in
                        HStack(spacing: 10) {
                            Circle().fill(Color.primary.opacity(0.08)).frame(width: 28, height: 28)
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.primary.opacity(0.08))
                                .frame(width: idx % 2 == 0 ? 128 : 104, height: 13)
                            Spacer()
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.primary.opacity(0.08))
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
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row in
                        let violation = limitStore.evaluate(valueText: row.value, digital: row.digital, pointID: row.pointId, name: row.name)
                        let configuredLimit = row.digital ? nil : limitStore.limit(forPointID: row.pointId, name: row.name)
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
                                            Text(violation.detailText)
                                                .font(.system(size: 10.5, weight: .semibold))
                                        }
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(C.dangerRed, in: Capsule())
                                    } else if let configuredLimit {
                                        Text("警戒 \(configuredLimit.compactRangeText)")
                                            .font(.caption2)
                                            .foregroundColor(C.sub)
                                    }
                                }
                                Spacer(minLength: 10)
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
                                .frame(minWidth: 72, alignment: .trailing)
                            }
                            .frame(minHeight: 46)
                            .padding(.vertical, 2)
                            .padding(.horizontal, violation != nil ? 8 : 0)
                            .background(
                                violation != nil ? C.dangerRed.opacity(0.08) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                        .disabled(row.pointId.isEmpty)
                        if row.id != rows.last?.id {
                            Divider().padding(.leading, 40)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .transaction { $0.animation = nil }
                if let updatedAt {
                    HStack {
                        Spacer()
                        Text("\(Self.updateClock.string(from: updatedAt)) 更新")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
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
        .background(C.surface)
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
            await load(quiet: displayedUnit == unit && !readings.isEmpty)
            if !Task.isCancelled && error == nil && displayedUnit == unit {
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

    private func load(quiet: Bool = false) async {
        guard !unit.isEmpty else { return }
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
            guard loadID == id else { return }
            readings = next
            displayedUnit = unit
            updatedAt = Date()
            error = nil
            Self.saveCachedReadings(next, unit: unit)
            let flat = next.values.flatMap { $0 }.map { (pointID: $0.pointId, name: $0.name, valueText: $0.value, digital: $0.digital) }
            limitStore.notifyIfNewlyExceeded(flat)
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && loadID == id && (!effectiveQuiet || readings.isEmpty) {
                self.error = error.localizedDescription
            }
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

    nonisolated static func clean(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let missing = ["", "-", "--", "—", "null", "<null>", "nan", "n/a"]
        return missing.contains(trimmed.lowercased()) ? "" : trimmed
    }

    nonisolated static func withUnit(_ value: String, unit: String) -> String {
        let unit = unit.replacingOccurrences(of: "m3", with: "m³", options: .caseInsensitive)
        let value = value.replacingOccurrences(of: "m3", with: "m³", options: .caseInsensitive)
        guard !unit.isEmpty, !value.lowercased().hasSuffix(unit.lowercased()) else { return value }
        return value + " " + unit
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

    private var lamp: Color {
        let alarm = ["故障", "警告", "需维护", "过载", "超时"].contains { name.contains($0) }
        let code = Double(value)
        if alarm { return code == 1 ? .yellow : .gray }
        if code == nil { return .gray }
        return code == 0 || code == -1 ? .red : .green
    }

    private static func splitNumberAndUnit(_ formatted: String) -> (number: String, unit: String) {
        guard let range = leadingNumberRange(in: formatted) else {
            return (formatted, "")
        }
        let num = String(formatted[range])
        let unit = String(formatted[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        if let first = unit.first, first.isNumber || ["-", "+", ":", "."].contains(first) {
            return (formatted, "")
        }
        return (num, unit)
    }

    var body: some View {
        if digital {
            Circle().fill(lamp).frame(width: 20, height: 20)
                .accessibilityLabel(Text(value.isEmpty ? "无状态" : "状态 " + value))
        } else if value.isEmpty {
            Text("—")
                .font(.system(size: numberSize, weight: .regular))
                .foregroundColor(C.sub)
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

struct PlantReadingIcon: View {
    let name: String
    var isWaterVolume = false
    var size: CGFloat = 30

    private var asset: String {
        if isWaterVolume { return "iv_flow" }
        let text = name.lowercased()
        let types: [(String, [String])] = [
            ("iv_temp", ["温度"]), ("iv_nh3", ["氨氮", "nh3"]),
            ("iv_cod", ["cod"]), ("iv_ph", ["ph"]),
            ("iv_tp", ["总磷", "tp"]), ("iv_tn", ["总氮", "tn"]),
            ("iv_mlss", ["污泥浓度", "mlss"]), ("iv_do", ["溶解氧", "do1", "do2"]),
            ("iv_hz", ["频率", "hz"]), ("iv_airflow", ["风量"]),
            ("iv_flow", ["流量"]), ("iv_liqu", ["液位"]),
            ("iv_ele", ["电流", "电压", "电度表"]), ("iv_pa", ["压力"])
        ]
        return types.first { type in type.1.contains { text.contains($0) } }?.0 ?? "iv_eqp"
    }

    var body: some View {
        Image(asset).resizable().scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}
