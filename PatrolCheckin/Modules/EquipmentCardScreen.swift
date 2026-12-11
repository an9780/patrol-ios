import SwiftUI

struct EquipmentCardScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    let equipment: [String: Any]

    @State private var tab = 0
    @State private var detail: [String: Any] = [:]
    @State private var detailError: String?
    @State private var loadingDetail = true
    @State private var records: [[String: Any]] = []
    @State private var recordsError: String?
    @State private var loadingRecords = true
    @State private var updatedAt: Date?
    @State private var lastLoadedKey = ""
    @State private var showReportFault = false
    @State private var aiContext: AICopilotContext? = nil

    private let equipmentStatuses = ["0": "停用", "1": "在用", "2": "封存", "3": "报废待处理"]
    private let runningStatuses = ["0": "停止", "1": "运行", "2": "故障", "3": "检修"]

    private var equipmentId: String { Net.str(equipment, "id") }
    private var reportTargetUnitId: String {
        let eqUnit = field("unit", "id")
        return eqUnit.isEmpty ? (app.isAggregateUnit ? "" : app.unit) : eqUnit
    }
    private var reportTargetUnitName: String {
        let eqUnitName = field("unit", "name")
        return eqUnitName.isEmpty ? app.unitName : eqUnitName
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(
                title: "设备详情",
                trailing: AnyView(
                    HStack(spacing: 6) {
                        Button {
                            Haptics.selection()
                            openEquipmentAICopilot()
                        } label: {
                            HeaderGlassPill {
                                HStack(spacing: 3) {
                                    Image(systemName: "sparkles")
                                        .font(.caption2.weight(.bold))
                                    Text("AI维修")
                                        .font(.caption.weight(.semibold))
                                }
                                .foregroundColor(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                            }
                            .frame(minHeight: 44)
                        }
                        .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                        .accessibilityLabel("AI 机电维修大师")

                        if !equipmentId.isEmpty && !reportTargetUnitId.isEmpty {
                            Button {
                                Haptics.selection()
                                showReportFault = true
                            } label: {
                                HeaderGlassPill {
                                    HStack(spacing: 3) {
                                        Image(systemName: "exclamationmark.triangle")
                                            .font(.caption2.weight(.semibold))
                                        Text("报障")
                                            .font(.caption.weight(.semibold))
                                    }
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                }
                                .frame(minHeight: 44)
                            }
                            .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                            .accessibilityLabel("上报此设备异常")
                        }
                    }
                ),
                back: { dismiss() }
            )
            MonitoringTabs(titles: ["设备详情", "维修记录", "测量点"], selection: $tab)

            PullRefreshScrollView(updatedAt: updatedAt, refresh: { await reload() }) {
                LazyVStack(spacing: 10) {
                    switch tab {
                    case 0: detailTab
                    case 1: recordTab
                    default: pointTab
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 20)
            }
            .background(C.bg)
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .push(isPresented: $showReportFault) {
            FaultReportScreen(
                unitOverride: reportTargetUnitId,
                unitNameOverride: reportTargetUnitName,
                initialSectionId: field("processSection", "id"),
                initialSectionName: field("processSection", "name"),
                initialEquipmentId: equipmentId,
                initialEquipmentName: field("equipmentname"),
                initialEquipmentCode: field("equipmentcardid")
            )
            .environmentObject(app)
        }
        .task(id: [equipmentId, String(app.foregroundRefresh)]) {
            let key = "\(equipmentId)|\(app.foregroundRefresh)"
            if (!detail.isEmpty || !records.isEmpty) && lastLoadedKey == key { return }
            lastLoadedKey = key
            await reload()
        }
        .sheet(item: $aiContext) { ctx in
            AICopilotSheet(context: ctx)
        }
    }

    private func openEquipmentAICopilot() {
        let eqName = field("equipmentname")
        let eqCode = field("equipmentcardid")
        let eqModel = field("equipmentmodelname")
        let eqSec = field("processSection", "name")
        let eqRun = runningStatuses[field("runningStatus")] ?? field("runningStatus")
        let specs = configuredSpecs(from: equipmentRows("equipmentCardPropList"))
            .map { "\($0.label)=\($0.value)" }.joined(separator: "；")
        let pts = equipmentRows("mPoint4APP").prefix(12).compactMap { row -> String? in
            let n = value(row, "parmname")
            let v = value(row, "parmvalue")
            guard !n.isEmpty, !v.isEmpty else { return nil }
            return "\(n)=\(v)\(value(row, "unit"))"
        }.joined(separator: "；")
        let hist = records.prefix(6).map { rec -> String in
            let p = value(rec, "problemcontent").isEmpty ? value(rec, "contents") : value(rec, "problemcontent")
            let r = value(rec, "problemresult")
            let t = String(value(rec, "insdt").prefix(10))
            return "[\(t)] 故障：\(p)" + (r.isEmpty ? "" : " → 处置：\(r)")
        }.joined(separator: "\n")

        var lines: [String] = [
            "厂区：\(reportTargetUnitName)",
            "设备名称：\(eqName)（编号：\(eqCode)，型号：\(eqModel.isEmpty ? "未配置" : eqModel)）",
            "工艺位置：\(eqSec.isEmpty ? "—" : eqSec)，当前状态：\(eqRun.isEmpty ? "—" : eqRun)"
        ]
        if !specs.isEmpty { lines.append("技术参数：\(specs)") }
        if !pts.isEmpty { lines.append("实时测量点：\(pts)") }
        if !hist.isEmpty { lines.append("历史维修记录：\n\(hist)") }

        aiContext = AICopilotContext(
            unitId: reportTargetUnitId,
            plantName: reportTargetUnitName,
            sceneTitle: "AI 机电维修大师",
            structuredData: lines.joined(separator: "\n"),
            quickActions: [
                AIQuickAction(title: "常见故障排查路线", icon: "wrench.and.screwdriver.fill", prompt: "请结合本设备型号参数、实时测点和历史维修记录，列出最可能的故障隐患、由简到繁的排查顺序与安全断电注意点。"),
                AIQuickAction(title: "备件与工具清单", icon: "shippingbox.fill", prompt: "请列出检修或保养这台设备前建议提前备齐的易损件、密封件、润滑耗材和检测工具清单。"),
                AIQuickAction(title: "高频复发根因分析", icon: "arrow.triangle.2.circlepath", prompt: "结合上述历史维修记录，分析这台设备是否有重复性故障规律，如何彻底根治？")
            ],
            autoRunActionIndex: 0
        )
    }

    private var detailTab: some View {
        let status = field("equipmentstatus")
        let running = field("runningStatus")
        let model = field("equipmentmodelname")
        let configuredType = field("equipmentTypeNumber", "name")
        let properties = configuredSpecs(from: equipmentRows("equipmentCardPropList"))
        let statusLabel = equipmentStatuses[status] ?? status
        let runningLabel = runningStatuses[running] ?? running
        return VStack(spacing: 10) {
            if let detailError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundColor(C.warnOrange)
                    Text(detailError)
                        .font(.footnote)
                        .foregroundColor(C.sub)
                    Spacer()
                    Button("重试") { Task { await loadDetail() } }
                        .font(.footnote.weight(.medium))
                        .foregroundColor(C.bar)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .elevatedCard(cornerRadius: 11, shadowRadius: 3)
            }
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text(field("equipmentname").isEmpty ? "设备档案" : field("equipmentname"))
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Spacer()
                    if !runningLabel.isEmpty {
                        statusPill(runningLabel, color: runningStatusColor(running))
                    }
                    if !statusLabel.isEmpty {
                        statusPill(statusLabel, color: status == "1" ? C.infoTeal : .secondary)
                    }
                }
                .padding(12)
                Divider().padding(.leading, 12)
                detailRow("设备编号", field("equipmentcardid"))
                detailRow("规格型号", model.isEmpty ? "暂未配置" : model)
                detailRow("ABC分类", field("equipmentLevel", "levelname"))
                detailRow("设备类型", configuredType.isEmpty ? field("equipmentClass", "name") : configuredType)
                detailRow("工艺位置", field("processSection", "name"))
                detailRow("所属厂区", field("unit", "name"), showDivider: false)
            }
            .elevatedCard(cornerRadius: 13, shadowRadius: 5)

            if !properties.isEmpty {
                VStack(spacing: 0) {
                    HStack {
                        Text("技术参数")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    Divider().padding(.leading, 12)
                    ForEach(properties.indices, id: \.self) { idx in
                        let spec = properties[idx]
                        detailRow(spec.label, spec.value, showDivider: idx < properties.count - 1)
                    }
                }
                .elevatedCard(cornerRadius: 13, shadowRadius: 5)
            }
        }
    }

    private struct SpecItem {
        let label: String
        let value: String
    }

    private func configuredSpecs(from rows: [[String: Any]]) -> [SpecItem] {
        rows.compactMap { property in
            let reading = value(property, "propValue")
            guard !reading.isEmpty else { return nil }
            let rawUnit = value(property, "propUnit")
                .replacingOccurrences(of: "KW", with: "kW")
                .replacingOccurrences(of: "m3", with: "m³", options: .caseInsensitive)
            let label = localizedPropLabel(property, unit: rawUnit)
            guard !label.isEmpty else { return nil }
            let formatted = PlantReadingValue.displayValue(PlantReadingValue.withUnit(reading, unit: rawUnit))
            return SpecItem(label: label, value: formatted)
        }
    }

    private func localizedPropLabel(_ property: [String: Any], unit: String) -> String {
        for key in ["propDesc", "propCnName", "propTitle", "propLabel", "cnName", "displayName", "title", "label", "remark"] {
            let candidate = value(property, key)
            if !candidate.isEmpty { return candidate }
        }
        let rawName = value(property, "propName")
        guard !rawName.isEmpty else { return "" }
        let normalized = rawName.lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
        let unitLower = unit.lowercased()
        let map: [String: String] = [
            "flow": "额定流量",
            "flow1": "主流量",
            "flow2": "副流量",
            "ratedflow": (unitLower == "kw" || unitLower == "w") ? "额定功率" : "额定流量",
            "frequency": "额定频率",
            "ratedfrequency": "额定频率",
            "freq": "额定频率",
            "rateda": "额定电流",
            "ratedcurrent": "额定电流",
            "current": "额定电流",
            "ratedv": "额定电压",
            "ratedvoltage": "额定电压",
            "voltage": "额定电压",
            "ratedp": "额定功率",
            "ratedpower": "额定功率",
            "power": "额定功率",
            "motorpower": "电机功率",
            "ratedrspeed": "额定转速",
            "ratedspeed": "额定转速",
            "rspeed": "额定转速",
            "speed": "额定转速",
            "ratedrspeed2": "副额定转速",
            "ratedspeed2": "副额定转速",
            "rspeed2": "副额定转速",
            "head": "额定扬程",
            "ratedhead": "额定扬程",
            "lift": "额定扬程",
            "ratedlift": "额定扬程",
            "pressure": "额定压力",
            "ratedpressure": "额定压力",
            "workpressure": "工作压力",
            "caliber": "口径",
            "diameter": "口径",
            "dn": "公称直径",
            "inletdn": "进水口径",
            "outletdn": "出水口径",
            "capacity": "容积",
            "volume": "容积",
            "weight": "重量",
            "temperature": "工作温度",
            "temp": "工作温度",
            "efficiency": "效率",
            "protection": "防护等级",
            "ip": "防护等级",
            "iplevel": "防护等级",
            "insulation": "绝缘等级",
            "material": "材质",
            "phase": "相数",
            "poles": "极数",
            "size": "外形尺寸",
            "dimension": "外形尺寸"
        ]
        return map[normalized] ?? rawName
    }

    private func statusPill(_ title: String, color: Color) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.12), in: Capsule())
    }

    private func runningStatusColor(_ code: String) -> Color {
        switch code {
        case "1": return C.infoTeal
        case "2": return C.dangerRed
        case "3": return C.warnOrange
        default:  return .secondary
        }
    }

    private func detailRow(_ label: String, _ value: String, showDivider: Bool = true) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(label)
                    .font(.system(size: 14))
                    .foregroundColor(C.sub)
                    .frame(minWidth: 78, alignment: .leading)
                Text(value.isEmpty ? "—" : value)
                    .font(.system(size: 15.5))
                    .foregroundColor(C.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            if showDivider {
                Divider().padding(.leading, 12)
            }
        }
    }

    private var recordTab: some View {
        Group {
            if records.isEmpty {
                listStatus(loading: loadingRecords, error: recordsError, empty: "暂无维修记录")
            } else {
                ForEach(records.indices, id: \.self) { idx in
                    let record = records[idx]
                    VStack(alignment: .leading, spacing: 6) {
                        let problem = value(record, "problemcontent")
                        let result = value(record, "problemresult")
                        Text(problem.isEmpty ? value(record, "contents") : problem)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(C.text)
                        if !result.isEmpty {
                            Text(result)
                                .font(.system(size: 13.5))
                                .foregroundColor(C.sub)
                        }
                        let timeText = String(value(record, "insdt").replacingOccurrences(of: "T", with: " ").prefix(16))
                        if !timeText.isEmpty {
                            Text(timeText)
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundColor(C.sub)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .elevatedCard(cornerRadius: 14, shadowRadius: 5)
                    .id(value(record, "id").isEmpty ? "rec-\(idx)" : value(record, "id"))
                }
            }
        }
    }

    private var pointTab: some View {
        let points = equipmentRows("mPoint4APP").filter {
            let name = value($0, "parmname")
            return !name.isEmpty && FormOption.showsProcessItem(name)
        }
        return Group {
            if points.isEmpty {
                listStatus(loading: loadingDetail, error: detailError, empty: "暂无测量点")
            } else {
                VStack(spacing: 0) {
                    ForEach(points.indices, id: \.self) { idx in
                        let point = points[idx]
                        let name = value(point, "parmname")
                        let id = value(point, "id")
                        let configuredSignal = value(point, "signalType")
                        let signal = (configuredSignal.isEmpty ? value(point, "signaltype") : configuredSignal).uppercased()
                        let digital = signal == "DI" || signal == "DO"
                        let reading = value(point, "parmvalue")
                        let display = digital || reading.isEmpty ? reading : PlantReadingValue.withUnit(reading, unit: value(point, "unit"))
                        let row = readingRow(name, showDivider: idx < points.count - 1) {
                            HStack(spacing: 6) {
                                PlantReadingValue(name: name, value: display, digital: digital)
                                if !id.isEmpty {
                                    Image(systemName: "chevron.right")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                        if id.isEmpty {
                            row
                        } else {
                            NavigationLink {
                                PointHistoryScreen(pointId: id, pointName: name).hideTabBar()
                            } label: {
                                row
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("查看历史曲线")
                        }
                    }
                }
                .elevatedCard(cornerRadius: 14, shadowRadius: 5)
            }
        }
    }

    private func readingRow<Reading: View>(_ name: String, showDivider: Bool = true, @ViewBuilder reading: () -> Reading) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                PlantReadingIcon(name: name, size: 28)
                Text(name)
                    .font(.system(size: 14.5, weight: .regular))
                    .foregroundColor(C.bodyText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                reading()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            if showDivider {
                Divider().padding(.leading, 50)
            }
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func listStatus(loading: Bool, error: String?, empty: String) -> some View {
        if loading {
            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 36)
        } else {
            EmptyHint(text: error ?? empty)
        }
    }

    private func value(_ row: [String: Any], _ key: String) -> String {
        PlantReadingValue.clean(Net.str(row, key))
    }

    private func field(_ key: String, _ nestedKey: String? = nil) -> String {
        if let nestedKey {
            let updated = value(Net.dict(detail[key]), nestedKey)
            return updated.isEmpty ? value(Net.dict(equipment[key]), nestedKey) : updated
        }
        let updated = value(detail, key)
        return updated.isEmpty ? value(equipment, key) : updated
    }

    private func equipmentRows(_ key: String) -> [[String: Any]] {
        let updated = Net.array(detail, key: key)
        return updated.isEmpty ? Net.array(equipment, key: key) : updated
    }

    private func reload() async {
        async let card: Void = loadDetail()
        async let repair: Void = loadRecords()
        _ = await (card, repair)
        updatedAt = Date()
    }

    private func loadDetail() async {
        loadingDetail = true
        detailError = nil
        defer { loadingDetail = false }
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_Equipment/equipment/doview4Id.do", ["id": equipmentId])
            try Task.checkCancellation()
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            let payloads: [Any?] = [root["rows"], result["rows"], root["result"], root["data"], raw]
            for payload in payloads {
                let row = Net.array(payload).first ?? Net.dict(payload)
                let returnedId = value(row, "id")
                if returnedId == equipmentId && !returnedId.isEmpty
                    || returnedId.isEmpty && !value(row, "equipmentname").isEmpty {
                    detail = row
                    return
                }
            }
            throw APIError.message(Net.message(raw))
        } catch {
            if !Task.isCancelled { detailError = "设备档案与测量点加载失败，可下拉重试" }
        }
    }

    private func loadRecords() async {
        loadingRecords = true
        recordsError = nil
        defer { loadingRecords = false }
        do {
            let unitId = value(Net.dict(equipment["unit"]), "id")
            let raw = try await Net.shared.query(
                "SIPAIIS_Equipment/maintenance/getMaintenanceDetailList.do",
                ["page": "1", "rows": "50", "sort": "id", "type": "2", "order": "desc",
                 "unitId": unitId.isEmpty ? app.unit : unitId, "equipmentId": equipmentId])
            try Task.checkCancellation()
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            guard let rows = root["rows"] ?? result["rows"], !(rows is NSNull) else {
                throw APIError.message(Net.message(raw))
            }
            records = Net.array(rows)
            let eqName = field("equipmentname")
            let eqSec = field("processSection", "name")
            let memUnit = reportTargetUnitId.isEmpty ? app.unit : reportTargetUnitId
            let memPlant = reportTargetUnitName.isEmpty ? app.unitName : reportTargetUnitName
            for rec in records.prefix(15) {
                let p = value(rec, "problemcontent").isEmpty ? value(rec, "contents") : value(rec, "problemcontent")
                let r = value(rec, "problemresult")
                if !p.isEmpty {
                    AIFaultMemoryStore.shared.recordCase(
                        id: value(rec, "id"),
                        unitId: memUnit,
                        plantName: memPlant,
                        sectionName: eqSec,
                        equipmentName: eqName,
                        symptom: p,
                        resolution: r,
                        recordedAt: String(value(rec, "insdt").prefix(10))
                    )
                }
            }
        } catch {
            if !Task.isCancelled { recordsError = "维修记录加载失败，可下拉重试" }
        }
    }
}
