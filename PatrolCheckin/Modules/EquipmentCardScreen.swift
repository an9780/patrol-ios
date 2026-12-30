import SwiftUI
import UIKit

struct EquipmentCardScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
    @ObservedObject private var limitStore = SCADALimitStore.shared
    let equipment: [String: Any]

    private struct PartItem: Identifiable, Codable {
        let id: String
        let name: String
        let spec: String
        let stock: String
    }

    @State private var tab = 0
    @State private var detail: [String: Any] = [:]
    @State private var detailError: String?
    @State private var loadingDetail = true
    @State private var hasLoadedDetail = false
    @State private var records: [[String: Any]] = []
    @State private var maintainRecords: [[String: Any]] = []
    @State private var recordKind = 0 // 0 维修记录, 1 保养记录
    @State private var repairError: String?
    @State private var maintainError: String?
    @State private var loadingRecords = false
    @State private var hasLoadedRecords = false
    @State private var parts: [PartItem] = []
    @State private var fallbackPoints: [[String: Any]] = []
    @State private var loadingFallbackPoints = false
    @State private var hasLoadedFallbackPoints = false
    @State private var pointQuery = ""
    @State private var updatedAt: Date?
    @State private var lastLoadedKey = ""
    @State private var loadedEquipmentID = ""
    @State private var detailRequestID = UUID()
    @State private var recordsRequestID = UUID()
    @State private var partsRequestID = UUID()
    @State private var fallbackPointsRequestID = UUID()
    private enum Route: Identifiable {
        case reportFault
        case relatedAlarms
        case relatedOrders
        case record(IdentifiableRecord)
        case point(IdentifiablePoint)

        var id: String {
            switch self {
            case .reportFault: return "report-fault"
            case .relatedAlarms: return "related-alarms"
            case .relatedOrders: return "related-orders"
            case .record(let item): return "record-\(item.id)"
            case .point(let pt): return "point-\(pt.id)"
            }
        }
    }

    @State private var activeRoute: Route?

    @MainActor
    private static var detailMemoryCache: [String: (detail: [String: Any], savedAt: Date)] = [:]

    @MainActor
    static func clearCache() {
        detailMemoryCache.removeAll()
    }

    @MainActor
    private static func detailMemKey(equipmentId: String) -> String {
        "\(Net.server)|\(Net.shared.userid)|\(equipmentId)"
    }

    private struct IdentifiableRecord: Identifiable {
        let id: String
        let record: [String: Any]
    }

    private struct IdentifiablePoint: Identifiable {
        let id: String
        let name: String
        let unit: String
    }

    private let equipmentStatuses = ["0": "停用", "1": "在用", "2": "封存", "3": "报废待处理"]
    private let runningStatuses = ["0": "停止", "1": "运行", "2": "故障", "3": "检修"]

    private var equipmentId: String { Net.str(equipment, "id") }
    private var headerTitle: String {
        let name = field("equipmentname")
        return name.isEmpty ? "设备详情" : name
    }
    private var reportTargetUnitId: String {
        let candidates = [
            field("unit", "id"),
            field("company", "id"),
            field("unitId"),
            field("companyId"),
            field("bizId"),
            app.isAggregateUnit ? "" : app.unit
        ]
        return candidates.first { !$0.isEmpty } ?? ""
    }
    private var reportTargetUnitName: String {
        let candidates = [field("unit", "name"), field("company", "name"), field("unitName"), field("companyName"), app.unitName]
        return candidates.first { !$0.isEmpty } ?? ""
    }
    private var resolvedSectionName: String {
        let candidates = [field("processSection", "sname"), field("processSection", "name"), field("processSectionName")]
        return candidates.first { !$0.isEmpty } ?? ""
    }
    private var resolvedEquipmentPoints: [ParsedEquipmentPoint] {
        let primary = Self.extractMeasurementPoints(from: [detail, equipment])
        let sourceRows = primary.isEmpty ? fallbackPoints : primary
        let eqName = field("equipmentname")
        let isTransformer = eqName.contains("变压器") || eqName.contains("變壓器")
        var seen = Set<String>()
        var out: [ParsedEquipmentPoint] = []
        for (idx, row) in sourceRows.enumerated() {
            guard let pt = Self.parseMeasurementPoint(row, index: idx) else { continue }
            guard isTransformer || FormOption.showsProcessItem(pt.name) else { continue }
            let dedupKey = pt.pointID.isEmpty ? pt.name : pt.pointID
            guard seen.insert(dedupKey).inserted else { continue }
            out.append(pt)
        }
        return out
    }
    private var visiblePointsCount: Int {
        resolvedEquipmentPoints.count
    }
    private var tabTitles: [String] {
        let recTotal = records.count + maintainRecords.count
        let recTitle = hasLoadedRecords && recTotal > 0 ? "维保(\(recTotal))" : "维保记录"
        let ptTitle = (hasLoadedDetail || hasLoadedFallbackPoints) && visiblePointsCount > 0 ? "测点(\(visiblePointsCount))" : "测量点"
        return ["基本档案", recTitle, ptTitle]
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(
                title: headerTitle,
                trailing: !equipmentId.isEmpty && !reportTargetUnitId.isEmpty ? AnyView(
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
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                    .accessibilityLabel("上报此设备异常")
                ) : nil,
                back: { dismiss() }
            )
            MonitoringTabs(titles: tabTitles, selection: $tab)

            PullRefreshScrollView(updatedAt: updatedAt, softEdges: .vertical, refresh: { await reload(forceRefresh: true) }) {
                VStack(spacing: 10) {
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
        .dismissKeyboardOnDrag()
        .push(item: $activeRoute) { route in
            switch route {
            case .reportFault:
                FaultReportScreen(
                    unitOverride: reportTargetUnitId,
                    unitNameOverride: reportTargetUnitName,
                    initialSectionId: field("processSection", "id"),
                    initialSectionName: resolvedSectionName,
                    initialEquipmentId: equipmentId,
                    initialEquipmentName: field("equipmentname"),
                    initialEquipmentCode: field("equipmentcardid")
                )
                .environmentObject(app)
            case .relatedAlarms:
                AlarmScreen(initialQuery: field("equipmentname").isEmpty ? field("equipmentcardid") : field("equipmentname"))
                    .environmentObject(app)
            case .relatedOrders:
                HistoryListScreen(abnormal: true, initialQuery: field("equipmentname").isEmpty ? field("equipmentcardid") : field("equipmentname"))
                    .environmentObject(app)
            case .record(let item):
                HistoryDetailScreen(record: item.record, abnormal: false)
                    .environmentObject(app)
            case .point(let pt):
                PointHistoryScreen(
                    pointId: pt.id,
                    pointName: pt.name,
                    unit: pt.unit,
                    plantId: reportTargetUnitId.isEmpty ? nil : reportTargetUnitId,
                    plantName: reportTargetUnitName.isEmpty ? nil : reportTargetUnitName
                )
                .environmentObject(app)
            }
        }
        .task(id: [equipmentId, String(app.foregroundRefresh), String(app.faultListRevision)]) {
            let revisionChanged = lastLoadedKey != "\(equipmentId)|\(app.foregroundRefresh)|\(app.faultListRevision)"
            if loadedEquipmentID != equipmentId {
                loadedEquipmentID = equipmentId
                detail = [:]
                records = []
                maintainRecords = []
                parts = []
                fallbackPoints = []
                pointQuery = ""
                loadingDetail = true
                hasLoadedDetail = false
                hasLoadedRecords = false
                hasLoadedFallbackPoints = false
                loadingFallbackPoints = false
                detailError = nil
                repairError = nil
                maintainError = nil
                lastLoadedKey = ""
            } else if revisionChanged && tab != 1 {
                // 切到维保页签时再按需拉取最新维保记录，避免在基本档案页白发 2 条 50 行查询
                hasLoadedRecords = false
            }
            let key = "\(equipmentId)|\(app.foregroundRefresh)|\(app.faultListRevision)"
            if hasLoadedDetail && detailError == nil && (tab != 1 || (hasLoadedRecords && repairError == nil && maintainError == nil)) && lastLoadedKey == key {
                return
            }
            await reload(includeRecords: tab == 1)
            if !Task.isCancelled && detailError == nil && (tab != 1 || (repairError == nil && maintainError == nil)) {
                lastLoadedKey = key
            }
        }
        .task(id: "\(equipmentId)|\(tab)|\(hasLoadedDetail)") {
            guard tab == 1, !hasLoadedRecords, !loadingRecords else { return }
            if app.isAggregateUnit && reportTargetUnitId.isEmpty && !hasLoadedDetail { return }
            await loadRecords()
        }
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
                    Button("重试") { Task { await reload(forceRefresh: true) } }
                        .font(.footnote.weight(.medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundColor(C.barAccent)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .elevatedCard(cornerRadius: 11, shadowRadius: 3)
            }

            // 快捷关联跳转：关联报警 / 历史工单 / 维保记录（Feature 【5】）
            let shortcutButtons = Group {
                Button {
                    Haptics.selection()
                    activeRoute = .relatedAlarms
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "bell.badge.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(C.dangerRed)
                        Text("关联报警")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(C.text)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .padding(.horizontal, 6)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .elevatedCard(cornerRadius: 11, shadowRadius: 4)
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.97))

                Button {
                    Haptics.selection()
                    activeRoute = .relatedOrders
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "wrench.and.screwdriver.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(C.barAccent)
                        Text("关联工单")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(C.text)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .padding(.horizontal, 6)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .elevatedCard(cornerRadius: 11, shadowRadius: 4)
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.97))

                Button {
                    Haptics.selection()
                    tab = 1
                } label: {
                    let totalRecs = records.count + maintainRecords.count
                    HStack(spacing: 5) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(C.infoTeal)
                        Text(totalRecs > 0 ? "维保(\(totalRecs))" : "维保记录")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(C.text)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .padding(.horizontal, 6)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .elevatedCard(cornerRadius: 11, shadowRadius: 4)
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.97))
            }
            if dynamicTypeSize >= .xxLarge {
                VStack(spacing: 8) { shortcutButtons }
            } else {
                HStack(spacing: 8) { shortcutButtons }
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
                        statusPill(statusLabel, color: status == "1" ? C.infoTeal : C.sub)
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
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundColor(C.barAccent)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(C.barAccent.opacity(0.14), in: Capsule())
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(minHeight: 44)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    Divider().padding(.leading, 12)
                }

                detailRow("规格型号", model)
                detailRow("ABC 分类", field("equipmentLevel", "levelname"))
                detailRow("设备类型", configuredType.isEmpty ? field("equipmentClass", "name") : configuredType)
                detailRow("工艺位置", field("processSection", "name"))
                detailRow("所属厂区", field("unit", "name"), showDivider: !extendedArchive.isEmpty)

                ForEach(Array(extendedArchive.enumerated()), id: \.offset) { idx, row in
                    detailRow(row.label, row.value, showDivider: idx < extendedArchive.count - 1)
                }

                if !equipmentId.isEmpty && !reportTargetUnitId.isEmpty {
                    Divider()
                    Button {
                        Haptics.selection()
                        activeRoute = .reportFault
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.subheadline.weight(.semibold))
                            Text("报修此设备")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundColor(C.dangerRed)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(C.dangerRed.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .padding(12)
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.98))
                }
            }
            .elevatedCard(cornerRadius: 14, shadowRadius: 5)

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
                    ForEach(Array(properties.enumerated()), id: \.offset) { idx, spec in
                        detailRow(spec.label, spec.value, showDivider: idx < properties.count - 1)
                    }
                }
                .elevatedCard(cornerRadius: 14, shadowRadius: 5)
            }

            // 配套备件清单卡片（仅当后台确实配置了备件时展示，绝不闪现空白转圈卡片）
            if !parts.isEmpty {
                VStack(spacing: 0) {
                    HStack {
                        Label("配套备件清单", systemImage: "shippingbox.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Spacer()
                        Text("\(parts.count) 种")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(C.barAccent)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(C.barAccent.opacity(0.14), in: Capsule())
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    Divider().padding(.leading, 12)
                    ForEach(Array(parts.enumerated()), id: \.element.id) { idx, part in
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
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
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
                .elevatedCard(cornerRadius: 14, shadowRadius: 5)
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
                    if label == "质保到期", let diff = WorkOrderIssuerInfo.overdueDays(deadlineRaw: v) {
                        v = diff > 0 ? "\(v)（已过保）" : "\(v)（质保期内）"
                    }
                } else if label == "使用年限" {
                    if Double(v) != nil && !v.contains("年") {
                        v = "\(PlantReadingValue.displayValue(v)) 年"
                    }
                } else if label == "资产原值" {
                    if let num = Double(v), num.isFinite {
                        guard num > 0 else { continue }
                        v = "¥\(PlantReadingValue.displayValue(v))"
                    }
                } else if label == "责任人员" {
                    if let mapped = userDirectory.namesByID[v], WorkOrderIssuerInfo.isReadableHumanName(mapped) {
                        v = mapped
                    } else if !WorkOrderIssuerInfo.isReadableHumanName(v) {
                        continue
                    }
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

    private static let propLabelMap: [String: String] = [
        "flow": "额定流量",
        "flow1": "主流量",
        "flow2": "副流量",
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
        if normalized == "ratedflow" {
            let unitLower = unit.lowercased()
            return (unitLower == "kw" || unitLower == "w") ? "额定功率" : "额定流量"
        }
        return Self.propLabelMap[normalized] ?? rawName
    }

    private func statusPill(_ title: String, color: Color) -> some View {
        StatusPill(text: title, color: color)
    }

    private func runningStatusColor(_ code: String) -> Color {
        switch code {
        case "1": return C.okGreen
        case "2": return C.dangerRed
        case "3": return C.warnOrange
        default:  return C.sub
        }
    }

    private func detailRow(_ label: String, _ value: String, showDivider: Bool = true) -> some View {
        VStack(spacing: 0) {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(label)
                            .font(.caption)
                            .foregroundColor(C.sub)
                        Text(value.isEmpty ? "—" : value)
                            .font(.system(size: 15))
                            .foregroundColor(value.isEmpty ? C.sub : C.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(label)
                            .font(.system(size: 14))
                            .foregroundColor(C.sub)
                            .frame(minWidth: 78, alignment: .leading)
                        Text(value.isEmpty ? "—" : value)
                            .font(.system(size: 15))
                            .foregroundColor(value.isEmpty ? C.sub : C.text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            if showDivider {
                Divider().padding(.leading, 12)
            }
        }
    }

    private func stableRecordItems(_ list: [[String: Any]]) -> [IdentifiableRecord] {
        var seen = Set<String>()
        return list.enumerated().map { idx, record in
            let rawID = value(record, "id")
            let base = rawID.isEmpty ? "rec-\(recordKind)-\(idx)" : "\(recordKind)-\(rawID)"
            let unique = seen.insert(base).inserted ? base : "\(base)-\(idx)"
            return IdentifiableRecord(id: unique, record: record)
        }
    }

    private var totalMaintenanceCost: Double {
        (records + maintainRecords).reduce(0.0) { acc, rec in
            let raw = value(rec, "actualMoney")
            if let num = Double(raw), num.isFinite, num > 0 { return acc + num }
            return acc
        }
    }

    private var recordTab: some View {
        let activeList = recordKind == 0 ? records : maintainRecords
        let activeError = recordKind == 0 ? repairError : maintainError
        let recordItems = stableRecordItems(activeList)
        return LazyVStack(spacing: 10) {
            if hasLoadedRecords && (!records.isEmpty || !maintainRecords.isEmpty) {
                HStack(spacing: 0) {
                    recordKpiCell(title: "维修次数", value: "\(records.count)", color: C.warnOrange)
                    Divider().frame(height: 26)
                    recordKpiCell(title: "保养次数", value: "\(maintainRecords.count)", color: C.barAccent)
                    Divider().frame(height: 26)
                    recordKpiCell(
                        title: "累计费用",
                        value: totalMaintenanceCost > 0 ? "¥\(PlantReadingValue.displayValue(String(totalMaintenanceCost)))" : "¥0",
                        color: totalMaintenanceCost > 0 ? C.text : C.sub
                    )
                }
                .padding(.vertical, 8)
                .elevatedCard(cornerRadius: 12, shadowRadius: 4)
            }

            Picker("记录类型", selection: $recordKind) {
                Text(hasLoadedRecords ? "维修记录 (\(records.count))" : "维修记录").tag(0)
                Text(hasLoadedRecords ? "保养记录 (\(maintainRecords.count))" : "保养记录").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: recordKind) { _ in Haptics.selection() }

            if let activeError, !activeList.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundColor(C.warnOrange)
                    Text(activeError)
                        .font(.footnote)
                        .foregroundColor(C.sub)
                    Spacer()
                    Button("重试") { Task { await loadRecords() } }
                        .font(.footnote.weight(.medium))
                        .foregroundColor(C.barAccent)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .elevatedCard(cornerRadius: 11, shadowRadius: 3)
            }

            if activeList.isEmpty {
                listStatus(
                    loading: loadingRecords,
                    error: activeError,
                    empty: recordKind == 0 ? "暂无维修记录" : "暂无保养记录",
                    onRetry: activeError != nil ? { Task { await loadRecords() } } : nil
                )
            } else {
                ForEach(recordItems) { item in
                    let recID = value(item.record, "id")
                    let card = recordCardView(item.record, isMaintain: recordKind == 1, showChevron: !recID.isEmpty)
                    if recID.isEmpty {
                        card
                    } else {
                        Button {
                            activeRoute = .record(item)
                        } label: {
                            card
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                    }
                }
            }
        }
    }

    private func recordKpiCell(title: String, value: String, color: Color) -> some View {
        VStack(spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundColor(C.sub)
            Text(value)
                .font(.system(size: 14, weight: .semibold).monospacedDigit())
                .foregroundColor(color)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 4)
    }

    private func recordCardView(_ record: [String: Any], isMaintain: Bool, showChevron: Bool) -> some View {
        let problem = value(record, "problemcontent").isEmpty ? value(record, "contents") : value(record, "problemcontent")
        let result = value(record, "problemresult")
        let timeText = WorkOrderIssuerInfo.cleanTimestamp(value(record, "insdt"))
        let statusCode = value(record, "status")
        let statusMap = ["0": "处理中", "1": "已完成", "2": "待处理", "3": "已关闭", "4": "已退回"]
        let statusText = statusMap[statusCode] ?? ""
        let statusColor: Color = statusCode == "1" || statusCode == "3" ? C.doneText : (statusCode == "0" ? C.barAccent : C.warnOrange)
        let money = value(record, "actualMoney")
        let hasMoney = !money.isEmpty && (Double(money).map { $0.isFinite && $0 > 0 } ?? false)
        let issuer = WorkOrderIssuerInfo.resolve(dicts: [record], userDirectory: userDirectory.namesByID)
        let showFallbackTime = !timeText.isEmpty && issuer.time.isEmpty

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Text(problem.isEmpty ? (isMaintain ? "设备保养记录" : "设备维修记录") : problem)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(C.text)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                if !statusText.isEmpty {
                    statusPill(statusText, color: statusColor)
                }
                if showChevron {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .padding(.top, 4)
                        .accessibilityHidden(true)
                }
            }
            if !result.isEmpty {
                Text(result)
                    .font(.system(size: 13.5))
                    .foregroundColor(C.sub)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
            }
            if !issuer.isEmpty {
                WorkOrderIssuerLine(label: isMaintain ? "下发" : "报障", info: issuer)
            }
            if showFallbackTime || hasMoney {
                HStack(spacing: 10) {
                    if showFallbackTime {
                        Label(timeText, systemImage: "clock")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(C.sub)
                    }
                    if hasMoney {
                        Text("¥\(PlantReadingValue.displayValue(money))")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundColor(C.barAccent)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(13)
        .elevatedCard(cornerRadius: 14, shadowRadius: 5)
    }

    struct ParsedEquipmentPoint: Identifiable {
        let id: String
        let pointID: String
        let name: String
        let reading: String
        let unit: String
        let digital: Bool
        let bizTag: String
        var valueMeaning: String = ""
    }

    nonisolated static func extractMeasurementPoints(from containers: [[String: Any]]) -> [[String: Any]] {
        let candidateKeys = [
            "mPoint4APP", "mpoint4APP", "mPoint4App", "mpoint4app",
            "measurePoints", "measurePointList", "mPointList",
            "mPoints", "mpoints", "mPoint", "mpoint",
            "equPoints", "pointList", "points"
        ]
        for container in containers where !container.isEmpty {
            for key in candidateKeys {
                if let rows = Net.objectRows(container[key]), !rows.isEmpty {
                    return rows
                }
            }
            // Case-insensitive sweep in case server returns unusual casing (e.g. MPoint4APP)
            for (k, v) in container {
                let lower = k.lowercased()
                if lower == "mpoint4app" || lower == "measurepoints" || lower == "mpointlist" || lower == "equpoints" {
                    if let rows = Net.objectRows(v), !rows.isEmpty {
                        return rows
                    }
                }
            }
        }
        return []
    }

    nonisolated static func parseMeasurementPoint(_ rawRow: [String: Any], index: Int) -> ParsedEquipmentPoint? {
        // 兼容后台嵌套 `mPoint`（对象或 JSON 字符串）与平铺测点行两种结构
        var merged = rawRow
        var nestedDict: [String: Any] = [:]
        if let nested = rawRow["mPoint"] ?? rawRow["mpoint"] {
            if let d = nested as? [String: Any] {
                nestedDict = d
            } else if let s = nested as? String,
                      let data = s.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                nestedDict = obj
            }
            for (k, v) in nestedDict {
                let existingEmpty: Bool = {
                    guard let cur = merged[k] else { return true }
                    if cur is NSNull { return true }
                    if let str = cur as? String, PlantReadingValue.clean(str).isEmpty { return true }
                    return false
                }()
                if existingEmpty {
                    merged[k] = v
                }
            }
        }
        func firstStr(_ keys: [String]) -> String {
            for k in keys {
                if merged[k] is [String: Any] || merged[k] is [Any] { continue }
                let s = PlantReadingValue.clean(Net.str(merged, k))
                if !s.isEmpty { return s }
            }
            return ""
        }
        let name = firstStr(["parmname", "parmName", "mpointName", "mpointname", "pointName", "pointname", "name"])
        guard !name.isEmpty else { return nil }
        let nestedID = PlantReadingValue.clean(Net.str(nestedDict, "id"))
        let pid: String = {
            let explicit = firstStr(["mpointId", "mPointId", "mpointid", "pointId", "pointid", "measurePointId"])
            if !explicit.isEmpty { return explicit }
            if !nestedID.isEmpty { return nestedID }
            return firstStr(["id", "mpointcode"])
        }()
        let rawReading = firstStr(["parmvalue", "parmValue", "mpvalue", "mpValue", "value", "currentValue", "curValue", "realValue"])
        let reading: String = {
            let lower = rawReading.lowercased()
            if lower == "true" { return "1" }
            if lower == "false" { return "0" }
            return rawReading
        }()
        let rawUnit = firstStr(["unit", "parmunit", "parmUnit", "mpunit"])
        let signal = firstStr(["signalType", "signaltype", "signal_type", "dataType"]).uppercased()
        let valueMeaning = firstStr(["valuemeaning", "valueMeaning"])
        let bizType = firstStr(["biztype", "bizType", "mpointType"]).uppercased()
        let lowerName = name.lowercased()
        let analogKeywords = [
            "频率", "电流", "液位", "流量", "温度", "压力", "时间", "累计", "开度",
            "浓度", "溶解氧", "功率", "电压", "ph", "cod", "氨氮", "总磷", "总氮", "浊度"
        ]
        let digitalKeywords = [
            "运行", "停止", "停机", "故障", "报警", "告警", "远程", "就地", "本地",
            "手动", "自动", "开到位", "关到位", "启停", "状态"
        ]
        let looksAnalog = analogKeywords.contains { lowerName.contains($0) }
        let looksDigitalName = !looksAnalog && digitalKeywords.contains { lowerName.contains($0) }
        let isBinaryReading = ["0", "1", "0.0", "1.0", "0.00", "1.00"].contains(reading)
        let isDigitalSignal = signal == "DI" || signal == "DO" || signal == "开关量" || signal == "状态量"
            || (signal.isEmpty && rawUnit.isEmpty && ((!valueMeaning.isEmpty && isBinaryReading) || (looksDigitalName && (reading.isEmpty || isBinaryReading))))
        let stableID = pid.isEmpty ? "pt-\(index)-\(name)" : "\(pid)-\(index)"
        let bizTag: String = {
            if bizType.contains("EQP") || bizType == "E" { return "Eqp" }
            if bizType == "P" || bizType.contains("PROC") { return "P" }
            return ""
        }()
        return ParsedEquipmentPoint(
            id: stableID,
            pointID: pid,
            name: name,
            reading: reading,
            unit: rawUnit,
            digital: isDigitalSignal,
            bizTag: bizTag,
            valueMeaning: valueMeaning
        )
    }

    nonisolated static func matchesEquipmentName(pointName: String, equipmentName: String) -> Bool {
        let cleanPt = PlantReadingValue.clean(pointName)
        let cleanEq = PlantReadingValue.clean(equipmentName)
        guard !cleanPt.isEmpty, cleanEq.count >= 2 else { return false }

        let ptBase = PlantEquipmentAggregator.extractDeviceName(from: cleanPt)
        let ptKey = PlantEquipmentAggregator.normalizedDeviceKey(ptBase)
        let eqKey = PlantEquipmentAggregator.normalizedDeviceKey(cleanEq)
        guard !ptKey.isEmpty, !eqKey.isEmpty else { return false }
        if ptKey == eqKey { return true }

        // 若两端都带设备编号，严格要求编号完全一致（杜绝 1# 误匹配 11#）
        let ptParts = ptKey.split(separator: "#", maxSplits: 1).map(String.init)
        let eqParts = eqKey.split(separator: "#", maxSplits: 1).map(String.init)
        if ptParts.count == 2 && eqParts.count == 2 {
            guard ptParts[1] == eqParts[1] else { return false }
            let pBody = ptParts[0]
            let eBody = eqParts[0]
            return pBody.count >= 2 && eBody.count >= 2 && (pBody.contains(eBody) || eBody.contains(pBody))
        }
        if ptParts.count == 1 && eqParts.count == 1 {
            return ptKey.count >= 2 && eqKey.count >= 2 && (ptKey.contains(eqKey) || eqKey.contains(ptKey))
        }
        return false
    }

    private var pointTab: some View {
        let allPoints = resolvedEquipmentPoints
        let q = pointQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let points = q.isEmpty ? allPoints : allPoints.filter { $0.name.localizedCaseInsensitiveContains(q) }
        return VStack(spacing: 8) {
            if allPoints.count > 5 || !pointQuery.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.footnote)
                        .foregroundStyle(C.sub)
                    TextField("筛选本设备测量点（共 \(allPoints.count) 个）", text: $pointQuery)
                        .font(.system(size: 14))
                        .submitLabel(.search)
                        .disableAutocorrection(true)
                    if !pointQuery.isEmpty {
                        Button { pointQuery = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(C.sub)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除搜索")
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, pointQuery.isEmpty ? 12 : 0)
                .frame(minHeight: 44)
                .adaptiveSearchField()
            }

            if points.isEmpty {
                listStatus(
                    loading: ((loadingDetail && !hasLoadedDetail) || loadingFallbackPoints || (hasLoadedDetail && !hasLoadedFallbackPoints && detailError == nil)) && allPoints.isEmpty,
                    error: nil,
                    empty: q.isEmpty ? "暂无测量点" : "未找到匹配「\(q)」的测量点",
                    onRetry: nil
                )
            } else {
                let hasLimits = !limitStore.limits.isEmpty
                LazyVStack(spacing: 0) {
                    ForEach(Array(points.enumerated()), id: \.element.id) { idx, item in
                        let name = item.name
                        let id = item.pointID
                        let digital = item.digital
                        let reading = item.reading
                        let display = digital || reading.isEmpty ? reading : PlantReadingValue.withUnit(reading, unit: item.unit)
                        let violation = hasLimits ? limitStore.evaluate(valueText: display, digital: digital, pointID: id, name: name) : nil
                        let row = readingRow(name, violation: violation, showDivider: idx < points.count - 1) {
                            HStack(spacing: 6) {
                                if digital {
                                    digitalIndicator(for: item)
                                } else {
                                    PlantReadingValue(
                                        name: name,
                                        value: display,
                                        digital: false,
                                        valueColor: violation != nil ? C.dangerRed : C.bodyText,
                                        numberWeight: violation != nil ? .bold : .medium
                                    )
                                }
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
                            let ptUnit = PlantReadingValue.normalizeUnit(item.unit)
                            Button {
                                Haptics.selection()
                                activeRoute = .point(IdentifiablePoint(id: id, name: name, unit: ptUnit))
                            } label: {
                                row
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                            .accessibilityHint("查看历史曲线")
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .elevatedCard(cornerRadius: 14, shadowRadius: 5)
            }
        }
    }

    private func digitalIndicator(for item: ParsedEquipmentPoint) -> some View {
        let parsed = PlantEquipmentAggregator.parseDigitalValue(item.reading)
        let isOn = parsed.map { $0 > 0.5 }
        let name = item.name
        let isFault = name.contains("故障") || name.contains("报警") || name.contains("告警") || name.contains("异常")
        let labelText: String = {
            guard let isOn else {
                return item.reading.isEmpty ? "—" : item.reading
            }
            if !item.valueMeaning.isEmpty {
                let parts = item.valueMeaning
                    .replacingOccurrences(of: "；", with: ";")
                    .replacingOccurrences(of: "，", with: ",")
                    .split { $0 == ";" || $0 == "," || $0 == "/" }
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                for part in parts {
                    let kv = part.split(separator: ":", maxSplits: 1)
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    if kv.count == 2 {
                        let keyOn = (kv[0] == "1" || kv[0].lowercased() == "true")
                        let keyOff = (kv[0] == "0" || kv[0].lowercased() == "false")
                        if isOn && keyOn && !kv[1].isEmpty { return kv[1] }
                        if !isOn && keyOff && !kv[1].isEmpty { return kv[1] }
                    }
                }
            }
            if isFault { return isOn ? "故障" : "正常" }
            if name.contains("远程") || name.contains("就地") || name.contains("本地") {
                return (name.contains("就地") || name.contains("本地")) && !name.contains("远程")
                    ? (isOn ? "就地" : "远程")
                    : (isOn ? "远程" : "就地")
            }
            if name.contains("自动") || name.contains("手动") {
                return name.contains("手动") && !name.contains("自动")
                    ? (isOn ? "手动" : "自动")
                    : (isOn ? "自动" : "手动")
            }
            if name.contains("开到位") { return isOn ? "开到位" : "未到位" }
            if name.contains("关到位") { return isOn ? "关到位" : "未到位" }
            if name.contains("停止") && !name.contains("运行") { return isOn ? "停止" : "运行" }
            return isOn ? "运行" : "停止"
        }()
        let dotColor: Color = {
            guard let isOn else { return Color(uiColor: .systemGray3) }
            if isFault { return isOn ? C.dangerRed : C.okGreen }
            if name.contains("远程") || name.contains("就地") || name.contains("自动") || name.contains("手动") {
                return isOn ? C.barAccent : Color(uiColor: .systemGray3)
            }
            if name.contains("关到位") || (name.contains("停止") && !name.contains("运行")) {
                return isOn ? Color(uiColor: .systemGray3) : C.okGreen
            }
            return isOn ? C.okGreen : Color(uiColor: .systemGray3)
        }()
        return HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 8.5, height: 8.5)
            Text(labelText)
                .font(.footnote.weight(.medium))
                .foregroundStyle(isFault && isOn == true ? C.dangerRed : (dotColor == C.okGreen ? C.okGreen : C.sub))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func readingRow<Reading: View>(_ name: String, violation: SCADALimitViolation? = nil, showDivider: Bool = true, @ViewBuilder reading: () -> Reading) -> some View {
        let isLargeText = dynamicTypeSize >= .xxLarge
        let labelBlock = VStack(alignment: .leading, spacing: 3) {
            Text(name)
                .font(.system(size: 14.5, weight: violation != nil ? .semibold : .regular))
                .foregroundColor(violation != nil ? C.dangerRed : C.bodyText)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            if let violation {
                Text(violation.detailText)
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(isLargeText ? 2 : 1)
                    .minimumScaleFactor(0.80)
                    .foregroundColor(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(C.dangerRedSolid, in: Capsule())
            }
        }
        return VStack(spacing: 0) {
            Group {
                if isLargeText {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .top, spacing: 10) {
                            PlantReadingIcon(name: name, size: 28).equatable()
                            labelBlock
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        HStack {
                            Spacer(minLength: 38)
                            reading()
                        }
                    }
                } else {
                    HStack(spacing: 10) {
                        PlantReadingIcon(name: name, size: 28).equatable()
                        labelBlock
                            .frame(maxWidth: .infinity, alignment: .leading)
                        reading()
                            .layoutPriority(1)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            .background(violation != nil ? C.dangerRed.opacity(colorScheme == .dark ? 0.15 : 0.08) : Color.clear)
            if showDivider {
                Divider().padding(.leading, 50)
            }
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func listStatus(loading: Bool, error: String?, empty: String, onRetry: (() -> Void)? = nil) -> some View {
        if loading {
            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 36)
        } else {
            EmptyHint(
                text: error ?? empty,
                isError: error != nil,
                actionTitle: onRetry != nil ? "重试" : nil,
                action: onRetry
            )
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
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

    private func reload(includeRecords: Bool? = nil, forceRefresh: Bool = false) async {
        let shouldLoadRecords = includeRecords ?? (tab == 1 || hasLoadedRecords)
        async let users: Void = userDirectory.ensureLoaded()
        async let spareParts: Void = loadParts(forceRefresh: forceRefresh)
        if app.isAggregateUnit && reportTargetUnitId.isEmpty {
            await loadDetail(forceRefresh: forceRefresh)
            guard !Task.isCancelled else { return }
            let needsFallback = Self.extractMeasurementPoints(from: [detail, equipment]).isEmpty
            if shouldLoadRecords {
                async let repair: Void = loadRecords(forceRefresh: forceRefresh)
                if needsFallback {
                    async let fallback: Void = loadFallbackPoints(forceRefresh: forceRefresh)
                    _ = await (repair, fallback, spareParts, users)
                } else {
                    _ = await (repair, spareParts, users)
                }
            } else if needsFallback {
                async let fallback: Void = loadFallbackPoints(forceRefresh: forceRefresh)
                _ = await (fallback, spareParts, users)
            } else {
                _ = await (spareParts, users)
            }
        } else {
            if shouldLoadRecords {
                async let repair: Void = loadRecords(forceRefresh: forceRefresh)
                await loadDetail(forceRefresh: forceRefresh)
                if !Task.isCancelled && Self.extractMeasurementPoints(from: [detail, equipment]).isEmpty {
                    async let fallback: Void = loadFallbackPoints(forceRefresh: forceRefresh)
                    _ = await (fallback, repair, spareParts, users)
                } else {
                    _ = await (repair, spareParts, users)
                }
            } else {
                await loadDetail(forceRefresh: forceRefresh)
                if !Task.isCancelled && Self.extractMeasurementPoints(from: [detail, equipment]).isEmpty {
                    async let fallback: Void = loadFallbackPoints(forceRefresh: forceRefresh)
                    _ = await (fallback, spareParts, users)
                } else {
                    _ = await (spareParts, users)
                }
            }
        }
        if !Task.isCancelled {
            updatedAt = Date()
        }
    }

    private func loadFallbackPoints(forceRefresh: Bool = false) async {
        guard !equipmentId.isEmpty else {
            hasLoadedFallbackPoints = true
            return
        }
        let reqID = UUID()
        fallbackPointsRequestID = reqID
        let ns = DiskSWRCache.currentNamespace()
        let cacheKey = "eq_points_fb_v1|\(equipmentId)"
        if !forceRefresh && fallbackPoints.isEmpty,
           let cached = await DiskSWRCache.shared.loadRawData(namespace: ns, key: cacheKey, freshTTL: 60, maxStaleTTL: 12 * 3600) {
            let parsed = await Task.detached(priority: .userInitiated) {
                (try? JSONSerialization.jsonObject(with: cached.value)) as? [[String: Any]]
            }.value
            if let parsed, !parsed.isEmpty, fallbackPointsRequestID == reqID {
                fallbackPoints = parsed
                hasLoadedFallbackPoints = true
                if cached.isFresh { return }
            }
        }
        guard !Task.isCancelled, fallbackPointsRequestID == reqID else { return }
        if fallbackPoints.isEmpty { loadingFallbackPoints = true }
        defer {
            if fallbackPointsRequestID == reqID {
                loadingFallbackPoints = false
                hasLoadedFallbackPoints = true
            }
        }

        func extractRows(_ raw: Any?) -> [[String: Any]] {
            guard let raw else { return [] }
            if let direct = Net.objectRows(raw), !direct.isEmpty { return direct }
            let root = Net.dict(raw)
            let res = Net.dict(root["result"])
            let candidates: [Any?] = [
                root["mPoint4APP"], res["mPoint4APP"],
                root["rows"], res["rows"], res["list"],
                root["result"], root["data"]
            ]
            for c in candidates {
                if let arr = Net.objectRows(c), !arr.isEmpty { return arr }
            }
            return []
        }

        let targetUnit = reportTargetUnitId.isEmpty ? app.unit : reportTargetUnitId
        let eqName = field("equipmentname")
        var sectionCode = [
            field("processSection", "code"),
            field("processSection", "sectionCode"),
            field("processSectionCode"),
            field("processSection", "id")
        ].first { !$0.isEmpty } ?? ""

        func rowEquipmentMatches(_ row: [String: Any]) -> Bool {
            let nestedMP: [String: Any] = {
                if let d = (row["mPoint"] ?? row["mpoint"]) as? [String: Any] { return d }
                if let s = (row["mPoint"] ?? row["mpoint"]) as? String,
                   let data = s.data(using: .utf8),
                   let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return d }
                return [:]
            }()
            let candidates = [
                Net.str(row, "equipmentId"), Net.str(row, "equipmentid"),
                Net.str(row, "equId"), Net.str(row, "equid"),
                Net.str(Net.dict(row["equipment"]), "id"),
                Net.str(nestedMP, "equipmentId"), Net.str(nestedMP, "equipmentid"),
                Net.str(nestedMP, "equId"), Net.str(nestedMP, "equid")
            ].map(PlantReadingValue.clean)
            return candidates.contains(equipmentId)
        }

        // 1) 首选按设备 ID 直查测量点接口（兼容不同部署版本的服务端）
        var found: [[String: Any]] = []
        if let raw = try? await Net.shared.query(
            "SIPAIIS_DataCenter/work/processSection/getEquPointByEquId.do",
            ["equipmentId": equipmentId]
        ) {
            found = extractRows(raw)
        }
        guard !Task.isCancelled, fallbackPointsRequestID == reqID else { return }

        // 2) 回退 DataCenter 测点表按 equipmentId 查询（严防服务端忽略过滤参数返回全厂测点）
        if found.isEmpty, !targetUnit.isEmpty,
           let raw = try? await Net.shared.query(
               "SIPAIIS_DataCenter/work/mpoint/getlist.do",
               ["equipmentId": equipmentId, "equId": equipmentId, "unitId": targetUnit, "bizId": targetUnit, "bizid": targetUnit,
                "page": "1", "rows": "100", "sort": "ParmName", "order": "asc"]
           ) {
            let rows = extractRows(raw)
            let matchedByID = rows.filter { rowEquipmentMatches($0) }
            if !matchedByID.isEmpty {
                found = matchedByID
            } else if !eqName.isEmpty {
                found = rows.filter { row in
                    guard let pt = Self.parseMeasurementPoint(row, index: 0) else { return false }
                    return Self.matchesEquipmentName(pointName: pt.name, equipmentName: eqName)
                }
            }
        }
        guard !Task.isCancelled, fallbackPointsRequestID == reqID else { return }

        // 若工艺段编码为空或仅为 UUID，尝试通过 ProcessSectionStore 按工艺段名称或 ID 反查真实 sectionCode
        let needsLiveEnrichment = !found.isEmpty && found.allSatisfy { row in
            Self.parseMeasurementPoint(row, index: 0)?.reading.isEmpty ?? true
        }
        if (found.isEmpty || needsLiveEnrichment), !targetUnit.isEmpty {
            let rawSectionID = field("processSection", "id")
            let secName = resolvedSectionName
            if sectionCode.isEmpty || sectionCode == rawSectionID {
                let loadedSections = (try? await ProcessSectionStore.shared.fetch(unitId: targetUnit, forceRefresh: false))
                    ?? ProcessSectionStore.shared.peekCached(unitId: targetUnit)?.value
                    ?? []
                if let matched = loadedSections.first(where: {
                    (!rawSectionID.isEmpty && $0.id == rawSectionID)
                    || (!secName.isEmpty && $0.name == secName)
                }), !matched.code.isEmpty {
                    sectionCode = matched.code
                }
            }
        }
        guard !Task.isCancelled, fallbackPointsRequestID == reqID else { return }

        // 3) 若尚未找到测点，或 Step 2 返回的静态测点表缺少实时读数，从该工艺段实时测点补充/匹配
        if (found.isEmpty || needsLiveEnrichment), !targetUnit.isEmpty, !sectionCode.isEmpty, !eqName.isEmpty,
           let raw = try? await Net.shared.query(
               "SIPAIIS_DataCenter/work/processSection/getMPointByProcessSection4APP.do",
               ["bizid": targetUnit, "processSectionCode": sectionCode,
                "page": "1", "rows": "100", "sort": "ParmName", "signaltype": ""]
           ) {
            let rows = extractRows(raw)
            let liveMatched = rows.filter { row in
                if rowEquipmentMatches(row) { return true }
                guard let pt = Self.parseMeasurementPoint(row, index: 0) else { return false }
                return Self.matchesEquipmentName(pointName: pt.name, equipmentName: eqName)
            }
            if !liveMatched.isEmpty {
                if found.isEmpty {
                    found = liveMatched
                } else {
                    // 用实时读数覆盖 Step 2 静态行中的同测点 ID / 名称条目
                    var liveByID: [String: [String: Any]] = [:]
                    var liveByName: [String: [String: Any]] = [:]
                    for row in liveMatched {
                        if let pt = Self.parseMeasurementPoint(row, index: 0) {
                            if !pt.pointID.isEmpty { liveByID[pt.pointID] = row }
                            liveByName[pt.name] = row
                        }
                    }
                    found = found.map { existing in
                        guard let pt = Self.parseMeasurementPoint(existing, index: 0) else { return existing }
                        return (!pt.pointID.isEmpty ? liveByID[pt.pointID] : nil) ?? liveByName[pt.name] ?? existing
                    }
                }
            }
        }
        guard !Task.isCancelled, fallbackPointsRequestID == reqID else { return }
        if !found.isEmpty {
            fallbackPoints = found
            Task.detached(priority: .utility) {
                if JSONSerialization.isValidJSONObject(found),
                   let data = try? JSONSerialization.data(withJSONObject: found) {
                    DiskSWRCache.shared.saveRawData(data, namespace: ns, key: cacheKey)
                }
            }
        }
    }

    private func loadDetail(forceRefresh: Bool = false) async {
        guard !equipmentId.isEmpty else {
            loadingDetail = false
            hasLoadedDetail = true
            return
        }
        let reqID = UUID()
        detailRequestID = reqID
        var quiet = false
        let memKey = Self.detailMemKey(equipmentId: equipmentId)
        let diskKey = "eq_detail_v2|\(equipmentId)"
        if !forceRefresh && detail.isEmpty {
            if let mem = Self.detailMemoryCache[memKey], !mem.detail.isEmpty {
                detail = mem.detail
                hasLoadedDetail = true
                loadingDetail = false
                detailError = nil
                if Date().timeIntervalSince(mem.savedAt) <= 120 { return }
                quiet = true
            } else if let cached = await DiskSWRCache.shared.loadRawData(
                namespace: DiskSWRCache.currentNamespace(),
                key: diskKey,
                freshTTL: 120,
                maxStaleTTL: 24 * 3600
            ) {
                let parsed = await Task.detached(priority: .userInitiated) {
                    (try? JSONSerialization.jsonObject(with: cached.value)) as? [String: Any]
                }.value
                if let parsed, !parsed.isEmpty, detailRequestID == reqID {
                    detail = parsed
                    hasLoadedDetail = true
                    loadingDetail = false
                    detailError = nil
                    Self.detailMemoryCache[memKey] = (parsed, cached.savedAt)
                    if cached.isFresh { return }
                    quiet = true
                }
            }
        }
        guard !Task.isCancelled, detailRequestID == reqID else { return }
        if !quiet {
            loadingDetail = true
            detailError = nil
        }
        defer { if detailRequestID == reqID { loadingDetail = false } }
        let hasBasicListArchive = !value(equipment, "equipmentname").isEmpty
            || !value(equipment, "equipmentcardid").isEmpty
        do {
            func decodeDict(_ value: Any?) -> [String: Any] {
                let d = Net.dict(value)
                if !d.isEmpty { return d }
                if let s = value as? String,
                   let data = s.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    return obj
                }
                return [:]
            }
            func extractMatchingDetail(from raw: Any) -> [String: Any]? {
                let root = decodeDict(raw)
                let result = decodeDict(root["result"])
                let dataDict = decodeDict(root["data"])
                let resultEq = decodeDict(result["equipment"])
                let resultCard = decodeDict(result["equipmentCard"])
                let resultData = decodeDict(result["data"])
                let resultObj = decodeDict(result["obj"])
                let rootEq = decodeDict(root["equipment"])
                let rootCard = decodeDict(root["equipmentCard"])
                let rootObj = decodeDict(root["obj"])
                let siblingPoints = Self.extractMeasurementPoints(from: [result, root, dataDict, resultEq, resultCard, resultData, resultObj, rootEq, rootCard, rootObj])
                let payloads: [Any?] = [
                    root["rows"], result["rows"], resultEq, resultCard, resultData, resultObj,
                    rootEq, rootCard, rootObj, result, dataDict, raw
                ]
                for payload in payloads {
                    var row = Net.array(payload).first ?? Net.dict(payload)
                    let returnedId = [value(row, "id"), value(row, "equipmentId"), value(row, "equId")].first { !$0.isEmpty } ?? ""
                    let hasArchiveContent = !value(row, "equipmentname").isEmpty || !value(row, "equipmentcardid").isEmpty
                    if (returnedId == equipmentId && !returnedId.isEmpty) || hasArchiveContent {
                        if Self.extractMeasurementPoints(from: [row]).isEmpty && !siblingPoints.isEmpty {
                            row["mPoint4APP"] = siblingPoints
                        }
                        if Net.array(row, key: "equipmentCardPropList").isEmpty {
                            let siblingProps = Net.array(result, key: "equipmentCardPropList").isEmpty
                                ? Net.array(root, key: "equipmentCardPropList")
                                : Net.array(result, key: "equipmentCardPropList")
                            if !siblingProps.isEmpty {
                                row["equipmentCardPropList"] = siblingProps
                            }
                        }
                        return row
                    }
                }
                return nil
            }

            let postRaw = try? await Net.shared.query(
                "SIPAIIS_Equipment/equipment/doview4Id.do", ["id": equipmentId]
            )
            try Task.checkCancellation()
            guard detailRequestID == reqID else { return }

            var matchedRow = postRaw.flatMap(extractMatchingDetail(from:))
            var lastRaw: Any? = postRaw
            if matchedRow == nil {
                if let getRaw = try? await Net.shared.getQuery(
                    "SIPAIIS_Equipment/equipment/doview4Id.do", ["id": equipmentId]
                ) {
                    try Task.checkCancellation()
                    guard detailRequestID == reqID else { return }
                    lastRaw = getRaw
                    matchedRow = extractMatchingDetail(from: getRaw)
                }
            }

            if let row = matchedRow {
                detail = row
                detailError = nil
                hasLoadedDetail = true
                Self.detailMemoryCache[memKey] = (row, Date())
                if Self.detailMemoryCache.count > 24,
                   let oldest = Self.detailMemoryCache.min(by: { $0.value.savedAt < $1.value.savedAt })?.key,
                   oldest != memKey {
                    Self.detailMemoryCache.removeValue(forKey: oldest)
                }
                let ns = DiskSWRCache.currentNamespace()
                let rowToPersist = row
                Task.detached(priority: .utility) {
                    if JSONSerialization.isValidJSONObject(rowToPersist),
                       let data = try? JSONSerialization.data(withJSONObject: rowToPersist) {
                        DiskSWRCache.shared.saveRawData(data, namespace: ns, key: diskKey)
                    }
                }
                return
            }

            if hasBasicListArchive {
                // 列表传入的设备档案已完整（名称/编号/类型/工艺段等），后端详情接口无补充数据时直接展示，不弹误导性报错条
                detailError = nil
                hasLoadedDetail = true
                return
            }
            throw APIError.message(Net.message(lastRaw ?? [:], fallback: "未获取到设备档案"))
        } catch {
            if detailRequestID == reqID && !Task.isCancelled && !(error is CancellationError) {
                hasLoadedDetail = true
                if !quiet && detail.isEmpty && !hasBasicListArchive {
                    detailError = error.localizedDescription
                }
            }
        }
    }

    private func loadParts(forceRefresh: Bool = false) async {
        guard !equipmentId.isEmpty else { return }
        let reqID = UUID()
        partsRequestID = reqID
        let ns = DiskSWRCache.currentNamespace()
        let cardCacheKey = "eq_parts_card_v1|\(equipmentId)"
        if !forceRefresh,
           let cachedItems = await DiskSWRCache.shared.load([PartItem].self, namespace: ns, key: cardCacheKey, freshTTL: 120, maxStaleTTL: 24 * 3600) {
            guard !Task.isCancelled, partsRequestID == reqID else { return }
            parts = cachedItems.value
            if cachedItems.isFresh { return }
        } else if !forceRefresh, let cached = await EquipmentPartsCatalogCache.shared.load(equipmentId: equipmentId) {
            guard !Task.isCancelled, partsRequestID == reqID else { return }
            if parts.isEmpty {
                parts = cached.value.map { option in
                    let specParts = [
                        option.partsId.isEmpty ? "" : "编码 \(option.partsId)",
                        option.partsSpecification
                    ].filter { !$0.isEmpty }
                    return PartItem(id: option.id, name: option.partsName, spec: specParts.joined(separator: " · "), stock: "")
                }
            }
        }
        var rows: [[String: Any]] = []
        var succeeded = false
        if let raw = try? await Net.shared.getQuery(
            "SIPAIIS_Equipment/equipment/equipmentParts/selectEquipmentById.do",
            ["id": equipmentId]
        ) {
            let root = Net.dict(raw)
            let res = Net.dict(root["result"])
            let candidates: [Any?] = [res["equipmentPartsList"], root["rows"], res["rows"], root["result"]]
            if let parsed = candidates.lazy.compactMap({ Net.objectRows($0) }).first {
                rows = parsed
                succeeded = true
            }
        }
        guard !Task.isCancelled, partsRequestID == reqID else { return }
        // 仅当主接口失败/未返回数组时才回退 getList.do，避免无备件设备每次白发第 2 次串行请求
        if !succeeded {
            let unitId = reportTargetUnitId.isEmpty ? app.unit : reportTargetUnitId
            if let listRaw = try? await Net.shared.getQuery(
                "SIPAIIS_Equipment/equipment/equipmentParts/getList.do",
                ["equipmentId": equipmentId, "unit_id": unitId, "partsId": "", "search_name": "",
                 "rows": "50", "page": "1", "order": "asc", "sort": ""]
            ) {
                let root = Net.dict(listRaw)
                let res = Net.dict(root["result"])
                let candidates: [Any?] = [root["rows"], res["rows"], root["result"], listRaw]
                if let parsed = candidates.lazy.compactMap({ Net.objectRows($0) }).first {
                    rows = parsed
                    succeeded = true
                }
            }
        }
        guard !Task.isCancelled, partsRequestID == reqID, succeeded else { return }
        EquipmentPartsCatalogCache.shared.save(EquipmentPartOption.decodeRows(rows), equipmentId: equipmentId)
        var seen = Set<String>()
        let builtParts: [PartItem] = rows.enumerated().compactMap { idx, row in
            let pid = value(row, "partsId").isEmpty ? value(row, "id") : value(row, "partsId")
            let name = value(row, "partsName").isEmpty ? value(row, "name") : value(row, "partsName")
            guard !name.isEmpty else { return nil }
            let dedup = pid.isEmpty ? "\(idx)-\(name)" : pid
            guard seen.insert(dedup).inserted else { return nil }
            let modelSpec = [
                value(row, "partsSpecification"),
                value(row, "partsModel"),
                value(row, "spec"),
                value(row, "model")
            ].first { !$0.isEmpty } ?? ""
            let specParts = [
                pid.isEmpty ? "" : "编码 \(pid)",
                modelSpec
            ].filter { !$0.isEmpty }
            let spec = specParts.joined(separator: " · ")
            let num = [value(row, "partsNum"), value(row, "num"), value(row, "stockNum")].first { !$0.isEmpty } ?? ""
            let rawUnitStr = (row["unit"] is [String: Any]) ? "" : value(row, "unit")
            let unit = value(row, "partsUnit").isEmpty ? rawUnitStr : value(row, "partsUnit")
            let stock = num.isEmpty ? "" : (unit.isEmpty ? "数量 \(num)" : "\(num) \(unit)")
            return PartItem(id: dedup, name: name, spec: spec, stock: stock)
        }
        parts = builtParts
        DiskSWRCache.shared.save(builtParts, namespace: ns, key: cardCacheKey)
    }

    private func loadRecords(forceRefresh: Bool = false) async {
        guard !equipmentId.isEmpty else {
            loadingRecords = false
            hasLoadedRecords = true
            return
        }
        let reqID = UUID()
        recordsRequestID = reqID
        let ns = DiskSWRCache.currentNamespace()
        let diskKey = "eq_records_v1|\(equipmentId)"
        var hydratedQuiet = false
        if !forceRefresh && !hasLoadedRecords && records.isEmpty && maintainRecords.isEmpty,
           let cached = await DiskSWRCache.shared.loadRawData(namespace: ns, key: diskKey, freshTTL: 45, maxStaleTTL: 24 * 3600) {
            let parsed: (repair: [[String: Any]], maintain: [[String: Any]])? = await Task.detached(priority: .userInitiated) {
                guard let dict = (try? JSONSerialization.jsonObject(with: cached.value)) as? [String: Any] else { return nil }
                let rep = Net.objectRows(dict["repair"]) ?? []
                let mnt = Net.objectRows(dict["maintain"]) ?? []
                return (rep, mnt)
            }.value
            if let parsed, recordsRequestID == reqID {
                records = parsed.repair
                maintainRecords = parsed.maintain
                hasLoadedRecords = true
                loadingRecords = false
                userDirectory.learn(from: parsed.repair + parsed.maintain)
                if cached.isFresh { return }
                hydratedQuiet = true
            }
        }
        guard !Task.isCancelled, recordsRequestID == reqID else { return }
        if !hydratedQuiet {
            loadingRecords = true
        }
        repairError = nil
        maintainError = nil
        defer { if recordsRequestID == reqID { loadingRecords = false } }
        let targetUnit = reportTargetUnitId.isEmpty ? app.unit : reportTargetUnitId

        async let repairResult: Result<Any, Error> = {
            do {
                let raw = try await Net.shared.query(
                    "SIPAIIS_Equipment/maintenance/getMaintenanceDetailList.do",
                    ["page": "1", "rows": "50", "sort": "id", "type": "2", "order": "desc",
                     "unitId": targetUnit, "equipmentId": equipmentId]
                )
                return .success(raw)
            } catch {
                return .failure(error)
            }
        }()
        async let maintainResult: Result<Any, Error> = {
            do {
                let raw = try await Net.shared.query(
                    "SIPAIIS_Equipment/maintenance/getMaintenanceDetailList.do",
                    ["page": "1", "rows": "50", "sort": "id", "type": "1", "order": "desc",
                     "unitId": targetUnit, "equipmentId": equipmentId]
                )
                return .success(raw)
            } catch {
                return .failure(error)
            }
        }()
        let (rRes, mRes) = await (repairResult, maintainResult)
        guard !Task.isCancelled, recordsRequestID == reqID else { return }

        var repairOK = false
        switch rRes {
        case .success(let rRaw):
            let root = Net.dict(rRaw)
            let result = Net.dict(root["result"])
            if let parsed = Net.objectRows(root["rows"]) ?? Net.objectRows(result["rows"]) {
                records = parsed
                userDirectory.learn(from: parsed)
                repairOK = true
            } else if root["rows"] is NSNull || result["rows"] is NSNull || Net.isOK(rRaw) {
                records = []
                repairOK = true
            } else {
                repairError = Net.message(rRaw, fallback: "维修记录加载失败，可点击重试")
            }
        case .failure(let error):
            if !(error is CancellationError) {
                repairError = error.localizedDescription
            }
        }

        var maintainOK = false
        switch mRes {
        case .success(let mRaw):
            let root = Net.dict(mRaw)
            let result = Net.dict(root["result"])
            if let parsed = Net.objectRows(root["rows"]) ?? Net.objectRows(result["rows"]) {
                maintainRecords = parsed
                userDirectory.learn(from: parsed)
                maintainOK = true
            } else if root["rows"] is NSNull || result["rows"] is NSNull || Net.isOK(mRaw) {
                maintainRecords = []
                maintainOK = true
            } else {
                maintainError = Net.message(mRaw, fallback: "保养记录加载失败，可点击重试")
            }
        case .failure(let error):
            if !(error is CancellationError) {
                maintainError = error.localizedDescription
            }
        }

        // 部分厂区后端对 getMaintenanceDetailList.do(type=1) 报服务端异常，自动回退历史维保查询接口并按当前设备过滤
        if !maintainOK, !Task.isCancelled, recordsRequestID == reqID {
            let eqName = field("equipmentname")
            let eqCode = field("equipmentcardid")
            if let fbRaw = try? await Net.shared.query(
                "SIPAIIS_Equipment/maintenance/getMDetailList.do",
                ["page": "1", "rows": "50", "sort": "insdt", "order": "desc",
                 "type": "1", "search_code": targetUnit, "search_name": eqName, "status": ""]
            ) {
                guard !Task.isCancelled, recordsRequestID == reqID else { return }
                let root = Net.dict(fbRaw)
                let result = Net.dict(root["result"])
                if let rows = Net.objectRows(root["rows"]) ?? Net.objectRows(result["rows"]) {
                    let filtered = rows.filter { row in
                        let rEqID = [
                            value(row, "equipmentId"),
                            value(row, "equipmentid"),
                            value(Net.dict(row["equipment"]), "id")
                        ].first { !$0.isEmpty } ?? ""
                        if !rEqID.isEmpty { return rEqID == equipmentId }
                        let rCode = [value(row, "equipmentcardid"), value(Net.dict(row["equipment"]), "equipmentcardid")].first { !$0.isEmpty } ?? ""
                        if !rCode.isEmpty && !eqCode.isEmpty { return rCode == eqCode }
                        let rName = [value(row, "equipmentname"), value(row, "equipmentName"), value(Net.dict(row["equipment"]), "equipmentname")].first { !$0.isEmpty } ?? ""
                        return !eqName.isEmpty && rName.localizedCaseInsensitiveContains(eqName)
                    }
                    maintainRecords = filtered
                    userDirectory.learn(from: filtered)
                    maintainError = nil
                    maintainOK = true
                } else if root["rows"] is NSNull || result["rows"] is NSNull || Net.isOK(fbRaw) {
                    maintainRecords = []
                    maintainError = nil
                    maintainOK = true
                }
            }
        }
        hasLoadedRecords = true
        if repairOK && maintainOK {
            let payload: [String: Any] = ["repair": records, "maintain": maintainRecords]
            Task.detached(priority: .utility) {
                if JSONSerialization.isValidJSONObject(payload),
                   let data = try? JSONSerialization.data(withJSONObject: payload) {
                    DiskSWRCache.shared.saveRawData(data, namespace: ns, key: diskKey)
                }
            }
        }
    }
}
