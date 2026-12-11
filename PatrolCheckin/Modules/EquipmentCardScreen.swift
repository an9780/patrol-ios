import SwiftUI
import UIKit

struct EquipmentCardScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    let equipment: [String: Any]

    private struct PartItem: Identifiable {
        let id: String
        let name: String
        let spec: String
        let stock: String
    }

    @State private var tab = 0
    @State private var detail: [String: Any] = [:]
    @State private var detailError: String?
    @State private var loadingDetail = true
    @State private var records: [[String: Any]] = []
    @State private var maintainRecords: [[String: Any]] = []
    @State private var recordKind = 0 // 0 维修记录, 1 保养记录
    @State private var recordsError: String?
    @State private var loadingRecords = true
    @State private var parts: [PartItem] = []
    @State private var loadingParts = false
    @State private var pointQuery = ""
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
                    HStack(spacing: 4) {
                        HeaderGlassCircleButton(
                            systemName: "sparkles",
                            accessibilityLabel: "AI 机电维修大师",
                            fontSize: 14,
                            hitWidth: 38
                        ) {
                            Haptics.selection()
                            openEquipmentAICopilot()
                        }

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
            MonitoringTabs(titles: ["设备详情", "维保记录", "测量点"], selection: $tab)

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
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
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
        let eqMaker = firstField("equipmentmanufacturer", "manufacturer", "factory")
        let eqSec = field("processSection", "name")
        let eqRun = runningStatuses[field("runningStatus")] ?? field("runningStatus")
        let specs = configuredSpecs(from: equipmentRows("equipmentCardPropList"))
            .map { "\($0.label)=\($0.value)" }.joined(separator: "；")
        let partsText = parts.prefix(12).map { p in
            p.spec.isEmpty ? p.name : "\(p.name)(\(p.spec))"
        }.joined(separator: "、")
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
        if !eqMaker.isEmpty { lines.append("制造厂家：\(eqMaker)") }
        if !specs.isEmpty { lines.append("技术参数：\(specs)") }
        if !partsText.isEmpty { lines.append("本机配套备件：\(partsText)") }
        if !pts.isEmpty { lines.append("实时测量点：\(pts)") }
        if !hist.isEmpty { lines.append("历史维修记录：\n\(hist)") }

        aiContext = AICopilotContext(
            unitId: reportTargetUnitId,
            plantName: reportTargetUnitName,
            sceneTitle: "AI 机电维修大师",
            structuredData: lines.joined(separator: "\n"),
            quickActions: [
                AIQuickAction(title: "常见故障排查路线", icon: "wrench.and.screwdriver.fill", prompt: "请结合本设备型号参数、配套备件、实时测点和历史维修记录，列出最可能的故障隐患、由简到繁的排查顺序与安全断电注意点。"),
                AIQuickAction(title: "备件与工具清单", icon: "shippingbox.fill", prompt: "请结合本机配套备件目录，列出检修或保养前建议提前备齐的易损件、密封件、润滑耗材和检测工具清单。"),
                AIQuickAction(title: "高频复发根因分析", icon: "arrow.triangle.2.circlepath", prompt: "结合上述历史维修记录，分析这台设备是否有重复性故障规律，如何彻底根治？")
            ],
            autoRunActionIndex: 0
        )
    }

    private var detailTab: some View {
        let status = field("equipmentstatus")
        let running = field("runningStatus")
        let model = field("equipmentmodelname")
        let code = field("equipmentcardid")
        let configuredType = field("equipmentTypeNumber", "name")
        let properties = configuredSpecs(from: equipmentRows("equipmentCardPropList"))
        let statusLabel = equipmentStatuses[status] ?? status
        let runningLabel = runningStatuses[running] ?? running
        let extendedArchive = extendedArchiveRows()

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

            // 基本档案卡片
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

                // 设备编号（支持一键复制）
                VStack(spacing: 0) {
                    HStack(alignment: .center, spacing: 10) {
                        Text("设备编号")
                            .font(.system(size: 14))
                            .foregroundColor(C.sub)
                            .frame(minWidth: 78, alignment: .leading)
                        Text(code.isEmpty ? "—" : code)
                            .font(.system(size: 15).monospacedDigit())
                            .foregroundColor(C.text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        if !code.isEmpty {
                            Button {
                                UIPasteboard.general.string = code
                                Haptics.success()
                                app.show("已复制设备编号")
                            } label: {
                                Label("复制", systemImage: "doc.on.doc")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundColor(C.bar)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(C.bar.opacity(0.10), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    Divider().padding(.leading, 12)
                }

                detailRow("规格型号", model.isEmpty ? "暂未配置" : model)
                detailRow("ABC分类", field("equipmentLevel", "levelname"))
                detailRow("设备类型", configuredType.isEmpty ? field("equipmentClass", "name") : configuredType)
                detailRow("工艺位置", field("processSection", "name"))
                detailRow("所属厂区", field("unit", "name"), showDivider: !extendedArchive.isEmpty)

                ForEach(extendedArchive.indices, id: \.self) { idx in
                    let row = extendedArchive[idx]
                    detailRow(row.label, row.value, showDivider: idx < extendedArchive.count - 1)
                }
            }
            .elevatedCard(cornerRadius: 13, shadowRadius: 5)

            // 技术参数卡片（仅展示有配置实测值的中文化参数）
            if !properties.isEmpty {
                VStack(spacing: 0) {
                    HStack {
                        Text("技术参数")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Spacer()
                        Text("\(properties.count) 项")
                            .font(.caption2)
                            .foregroundStyle(C.sub)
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

            // 配套备件清单卡片
            if !parts.isEmpty || loadingParts {
                VStack(spacing: 0) {
                    HStack {
                        Label("配套备件清单", systemImage: "shippingbox.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Spacer()
                        if loadingParts {
                            ProgressView().scaleEffect(0.75)
                        } else {
                            Text("\(parts.count) 种")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(C.bar)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(C.bar.opacity(0.10), in: Capsule())
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    if !parts.isEmpty {
                        Divider().padding(.leading, 12)
                        ForEach(parts.indices, id: \.self) { idx in
                            let part = parts[idx]
                            VStack(spacing: 0) {
                                HStack(alignment: .center, spacing: 8) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(part.name)
                                            .font(.system(size: 14.5, weight: .medium))
                                            .foregroundStyle(C.text)
                                        if !part.spec.isEmpty {
                                            Text(part.spec)
                                                .font(.caption)
                                                .foregroundStyle(C.sub)
                                        }
                                    }
                                    Spacer()
                                    if !part.stock.isEmpty {
                                        Text(part.stock)
                                            .font(.caption.weight(.semibold).monospacedDigit())
                                            .foregroundStyle(C.infoTeal)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(C.infoTeal.opacity(0.11), in: Capsule())
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                if idx < parts.count - 1 {
                                    Divider().padding(.leading, 12)
                                }
                            }
                        }
                    }
                }
                .elevatedCard(cornerRadius: 13, shadowRadius: 5)
            }
        }
    }

    private func firstField(_ keys: String...) -> String {
        for k in keys {
            let v = field(k)
            if !v.isEmpty { return v }
        }
        return ""
    }

    private func extendedArchiveRows() -> [(label: String, value: String)] {
        let candidates: [(String, [String])] = [
            ("制造厂家", ["equipmentmanufacturer", "manufacturer", "factory", "supplier"]),
            ("出厂编号", ["factorynumber", "serialnumber", "leavefactoryno", "productno"]),
            ("安装位置", ["installposition", "installationposition", "location", "address"]),
            ("启用日期", ["enabledate", "usedate", "commissioningdate", "startdate", "installdate"]),
            ("购置日期", ["buydate", "purchasedate", "indate"]),
            ("使用年限", ["servicelife", "uselifeyear", "lifespan"]),
            ("质保到期", ["warrantydate", "qualitydate", "guaranteeDate"]),
            ("资产原值", ["originalvalue", "assetvalue", "price"]),
            ("责任人员", ["manager", "dutyman", "responsibleperson", "owner"]),
            ("档案备注", ["remark", "memo", "note"])
        ]
        var out: [(String, String)] = []
        for (label, keys) in candidates {
            for k in keys {
                var v = field(k)
                guard !v.isEmpty else { continue }
                if v.hasPrefix("1900-01-01") || v.hasPrefix("0000-") { continue }
                if label.contains("日期") || label.contains("到期") {
                    v = String(v.replacingOccurrences(of: "T", with: " ").prefix(10))
                }
                out.append((label, v))
                break
            }
        }
        return out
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
                    .font(.system(size: 15))
                    .foregroundColor(C.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            if showDivider {
                Divider().padding(.leading, 12)
            }
        }
    }

    private var recordTab: some View {
        let activeList = recordKind == 0 ? records : maintainRecords
        return VStack(spacing: 10) {
            Picker("记录类型", selection: $recordKind) {
                Text("维修记录 (\(records.count))").tag(0)
                Text("保养记录 (\(maintainRecords.count))").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: recordKind) { _ in Haptics.selection() }

            if activeList.isEmpty {
                listStatus(
                    loading: loadingRecords,
                    error: recordsError,
                    empty: recordKind == 0 ? "暂无维修记录" : "暂无保养记录"
                )
            } else {
                ForEach(activeList.indices, id: \.self) { idx in
                    let record = activeList[idx]
                    let recID = value(record, "id")
                    let card = recordCardView(record, isMaintain: recordKind == 1, showChevron: !recID.isEmpty)
                    if recID.isEmpty {
                        card.id("rec-\(recordKind)-\(idx)")
                    } else {
                        NavigationLink {
                            HistoryDetailScreen(record: record, abnormal: false)
                                .environmentObject(app)
                                .hideTabBar()
                        } label: {
                            card
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                        .id("\(recordKind)-\(recID)")
                    }
                }
            }
        }
    }

    private func recordCardView(_ record: [String: Any], isMaintain: Bool, showChevron: Bool) -> some View {
        let problem = value(record, "problemcontent").isEmpty ? value(record, "contents") : value(record, "problemcontent")
        let result = value(record, "problemresult")
        let timeText = String(value(record, "insdt").replacingOccurrences(of: "T", with: " ").prefix(16))
        let statusCode = value(record, "status")
        let statusMap = ["0": "处理中", "1": "已完成", "2": "待处理", "3": "已关闭", "4": "已退回"]
        let statusText = statusMap[statusCode] ?? ""
        let statusColor: Color = statusCode == "1" || statusCode == "3" ? C.okGreen : (statusCode == "0" ? C.bar : C.warnOrange)
        let money = value(record, "actualMoney")

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(problem.isEmpty ? (isMaintain ? "设备保养记录" : "设备维修记录") : problem)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(C.text)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                if !statusText.isEmpty {
                    statusPill(statusText, color: statusColor)
                }
            }
            if !result.isEmpty {
                Text(result)
                    .font(.system(size: 13.5))
                    .foregroundColor(C.sub)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
            }
            HStack(spacing: 10) {
                if !timeText.isEmpty {
                    Label(timeText, systemImage: "clock")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(C.sub)
                }
                if !money.isEmpty && money != "0" {
                    Text("¥\(money)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundColor(C.bar)
                }
                Spacer()
                if showChevron {
                    Text("详情")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(C.bar)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(13)
        .elevatedCard(cornerRadius: 13, shadowRadius: 5)
    }

    private var pointTab: some View {
        let allPoints = equipmentRows("mPoint4APP").filter {
            let name = value($0, "parmname")
            return !name.isEmpty && FormOption.showsProcessItem(name)
        }
        let q = pointQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let points = q.isEmpty ? allPoints : allPoints.filter { value($0, "parmname").localizedCaseInsensitiveContains(q) }
        return VStack(spacing: 8) {
            if allPoints.count > 5 {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.footnote)
                        .foregroundStyle(C.sub)
                    TextField("筛选本设备测量点（共 \(allPoints.count) 个）", text: $pointQuery)
                        .font(.system(size: 14))
                    if !pointQuery.isEmpty {
                        Button { pointQuery = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(C.sub)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 36)
                .adaptiveSearchField()
            }

            if points.isEmpty {
                listStatus(
                    loading: loadingDetail,
                    error: detailError,
                    empty: q.isEmpty ? "暂无测量点" : "未找到匹配「\(q)」的测量点"
                )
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
        async let spareParts: Void = loadParts()
        _ = await (card, repair, spareParts)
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

    private func loadParts() async {
        guard !equipmentId.isEmpty else { return }
        loadingParts = true
        defer { loadingParts = false }
        do {
            let raw = try await Net.shared.getQuery(
                "SIPAIIS_Equipment/equipment/equipmentParts/selectEquipmentById.do",
                ["id": equipmentId]
            )
            try Task.checkCancellation()
            let res = Net.dict(Net.dict(raw)["result"])
            let rows = Net.objectRows(res["equipmentPartsList"] ?? Net.dict(raw)["rows"] ?? res) ?? []
            var seen = Set<String>()
            parts = rows.enumerated().compactMap { idx, row in
                let pid = value(row, "partsId").isEmpty ? value(row, "id") : value(row, "partsId")
                let name = value(row, "partsName").isEmpty ? value(row, "name") : value(row, "partsName")
                guard !name.isEmpty else { return nil }
                let dedup = pid.isEmpty ? "\(idx)-\(name)" : pid
                guard seen.insert(dedup).inserted else { return nil }
                let spec = [value(row, "partsModel"), value(row, "spec"), value(row, "model")].first { !$0.isEmpty } ?? ""
                let num = [value(row, "partsNum"), value(row, "num"), value(row, "stockNum")].first { !$0.isEmpty } ?? ""
                let unit = value(row, "partsUnit").isEmpty ? value(row, "unit") : value(row, "partsUnit")
                let stock = num.isEmpty ? "" : (unit.isEmpty ? "数量 \(num)" : "\(num) \(unit)")
                return PartItem(id: dedup, name: name, spec: spec, stock: stock)
            }
        } catch {
            // Optional endpoint; keep silent if backend has no parts configured for this device
        }
    }

    private func loadRecords() async {
        loadingRecords = true
        recordsError = nil
        defer { loadingRecords = false }
        let unitId = value(Net.dict(equipment["unit"]), "id")
        let targetUnit = unitId.isEmpty ? app.unit : unitId

        async let repairRaw = try? Net.shared.query(
            "SIPAIIS_Equipment/maintenance/getMaintenanceDetailList.do",
            ["page": "1", "rows": "50", "sort": "id", "type": "2", "order": "desc",
             "unitId": targetUnit, "equipmentId": equipmentId]
        )
        async let maintainRaw = try? Net.shared.query(
            "SIPAIIS_Equipment/maintenance/getMaintenanceDetailList.do",
            ["page": "1", "rows": "50", "sort": "id", "type": "1", "order": "desc",
             "unitId": targetUnit, "equipmentId": equipmentId]
        )
        let (rRaw, mRaw) = await (repairRaw, maintainRaw)
        guard !Task.isCancelled else { return }

        if let rRaw {
            let root = Net.dict(rRaw)
            let result = Net.dict(root["result"])
            if let rows = root["rows"] ?? result["rows"], !(rows is NSNull) {
                records = Net.array(rows)
            }
        }
        if let mRaw {
            let root = Net.dict(mRaw)
            let result = Net.dict(root["result"])
            if let rows = root["rows"] ?? result["rows"], !(rows is NSNull) {
                maintainRecords = Net.array(rows)
            }
        }
        if rRaw == nil && mRaw == nil {
            recordsError = "维保记录加载失败，可下拉重试"
            return
        }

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
    }
}
