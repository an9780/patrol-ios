import SwiftUI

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

struct ProductionBoardGroup: Identifiable {
    let id: Int
    let title: String
    let rows: [Row]

    struct Row: Identifiable {
        let id: Int
        let label: String
        let value: String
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
        let payload = envelope["result"] ?? envelope["data"] ?? response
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
            let row = Net.dict(payload)
            let metrics = values(row, fields: [("instantaneousFlow", "瞬时流量"),
                                               ("yesterdayFlow", "昨日水量"), ("monFlow", "累计水量")])
            if metrics.isEmpty, !row.isEmpty { break }
            if payload is NSNull || Net.objectRows(payload)?.isEmpty == true { return [] }
            guard !row.isEmpty else { break }
            return [Self(id: 0, title: "", rows: metrics)]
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
        throw APIError.message("后台返回的看板数据格式无法读取")
    }
}

struct ProductionBoardScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var kind = ProductionBoardKind.overview
    @State private var start = DateRangeBar.calendar.dateInterval(of: .month, for: Date())?.start ?? Date()
    @State private var end = Date()
    @State private var groups: [ProductionBoardGroup] = []
    @State private var loading = false
    @State private var message: String?
    @State private var loadID = UUID()

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "生产看板", back: { dismiss() })
            Picker("看板", selection: $kind) {
                ForEach(ProductionBoardKind.allCases) { item in Text(item.rawValue).tag(item) }
            }
            .pickerStyle(.segmented)
            .padding()
            if kind == .flow {
                DateRangeBar(start: $start, end: $end, includesTime: false)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
            }
            List {
                if loading { ProgressView("正在读取看板数据") }
                else if let message {
                    Text(message).foregroundStyle(.secondary)
                    Button("重试") { Task { await load() } }
                } else if groups.isEmpty {
                    Text("暂无看板数据").foregroundStyle(.secondary)
                }
                ForEach(groups) { group in
                    Section(group.title) {
                        ForEach(group.rows) { row in workOrderValue(row.label, row.value) }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .refreshable { await load() }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationBarHidden(true)
        .task(id: [app.unit, kind.rawValue, fromDay, throughDay]) { await load() }
    }

    private var fromDay: String { Self.dateFormat.string(from: start) }
    private var throughDay: String { Self.dateFormat.string(from: end) }

    private func load() async {
        let id = UUID()
        loadID = id
        groups = []
        message = nil
        let unit = app.unit
        let selectedKind = kind
        let from = fromDay
        let through = throughDay
        loading = !unit.isEmpty && (selectedKind != .flow || from <= through)
        defer { if loadID == id { loading = false } }
        guard loading else {
            message = unit.isEmpty ? "请选择厂区" : "结束日期需等于或晚于开始日期"
            return
        }
        do {
            let result = try await selectedKind.fetch(unit: unit, from: from, through: through)
            try Task.checkCancellation()
            if loadID == id { groups = result }
        } catch {
            if !Task.isCancelled, loadID == id { message = error.localizedDescription }
        }
    }

    private static let dateFormat: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "Asia/Shanghai")
        format.dateFormat = "yyyy-MM-dd"
        return format
    }()
}
