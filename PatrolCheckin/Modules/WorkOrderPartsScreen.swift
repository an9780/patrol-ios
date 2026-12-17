import SwiftUI

struct EquipmentPartOption: Identifiable, Equatable, Codable, Sendable {
    let id: String
    let partsId: String
    let partsName: String
    let partsSpecification: String

    var detailText: String {
        [partsSpecification, partsId].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    static func decodeRows(_ rows: [[String: Any]]) -> [EquipmentPartOption] {
        var seen = Set<String>()
        var result: [EquipmentPartOption] = []
        result.reserveCapacity(rows.count)
        for (idx, part) in rows.enumerated() {
            let pid = Net.str(part, "partsId").trimmingCharacters(in: .whitespacesAndNewlines)
            let pname = Net.str(part, "partsName").trimmingCharacters(in: .whitespacesAndNewlines)
            let spec = Net.str(part, "partsSpecification").trimmingCharacters(in: .whitespacesAndNewlines)
            let stableID = pid.isEmpty ? "part-\(idx)-\(pname)" : pid
            guard !stableID.isEmpty, seen.insert(stableID).inserted else { continue }
            result.append(EquipmentPartOption(
                id: stableID,
                partsId: pid,
                partsName: pname.isEmpty ? pid : pname,
                partsSpecification: spec
            ))
        }
        return result
    }
}

/// 设备备件列表共享 SWR 缓存（设备备件登记、故障部件登记、设备详情共享）。
@MainActor
final class EquipmentPartsCatalogCache {
    static let shared = EquipmentPartsCatalogCache()
    private let freshTTL: TimeInterval = 10 * 60
    private let maxStaleTTL: TimeInterval = 24 * 3600

    private init() {}

    private static func key(for equipmentId: String) -> String {
        "eq_parts_v1|\(equipmentId)"
    }

    func peek(equipmentId: String) -> DiskSWRCache.EntryResult<[EquipmentPartOption]>? {
        guard !equipmentId.isEmpty else { return nil }
        return DiskSWRCache.shared.peekMemory(
            [EquipmentPartOption].self,
            namespace: DiskSWRCache.currentNamespace(),
            key: Self.key(for: equipmentId),
            freshTTL: freshTTL,
            maxStaleTTL: maxStaleTTL
        )
    }

    func load(equipmentId: String) async -> DiskSWRCache.EntryResult<[EquipmentPartOption]>? {
        guard !equipmentId.isEmpty else { return nil }
        return await DiskSWRCache.shared.load(
            [EquipmentPartOption].self,
            namespace: DiskSWRCache.currentNamespace(),
            key: Self.key(for: equipmentId),
            freshTTL: freshTTL,
            maxStaleTTL: maxStaleTTL
        )
    }

    func save(_ parts: [EquipmentPartOption], equipmentId: String) {
        guard !equipmentId.isEmpty else { return }
        DiskSWRCache.shared.save(
            parts,
            namespace: DiskSWRCache.currentNamespace(),
            key: Self.key(for: equipmentId)
        )
    }

    func invalidate(equipmentId: String) {
        guard !equipmentId.isEmpty else { return }
        DiskSWRCache.shared.remove(
            namespace: DiskSWRCache.currentNamespace(),
            key: Self.key(for: equipmentId)
        )
    }
}

struct WorkOrderPartsScreen: View {
    var unitOverride: String = ""
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var equipment: FormOption?
    @State private var choosingEquipment = false
    @State private var parts: [EquipmentPartOption] = []
    @State private var name = ""
    @State private var code = ""
    @State private var specification = ""
    @State private var loading = false
    @State private var hasLoaded = false
    @State private var saving = false
    @State private var loadedEquipmentID = ""
    @State private var loadTrigger = 0
    private enum PartsAlert: Identifiable {
        case confirmSave
        case discardDraft
        var id: Self { self }
    }

    @State private var error: String?
    @State private var activeAlert: PartsAlert?
    private enum Field: Hashable { case name, code, specification }
    @FocusState private var focusedField: Field?

    private var targetUnit: String {
        unitOverride.isEmpty ? app.unit : unitOverride
    }

    private var canSave: Bool {
        equipment != nil && !saving && !targetUnit.isEmpty
            && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasDraftInput: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !specification.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(
                title: "设备备件",
                trailing: {
                    if #available(iOS 16.0, *) { return nil }
                    guard let selectedEquipment = equipment else { return nil }
                    return AnyView(
                        HeaderGlassCircleButton(systemName: "arrow.clockwise", accessibilityLabel: "刷新备件") {
                            Task { await load(selectedEquipment.id, quiet: true, forceRefresh: true) }
                        }
                    )
                }(),
                back: {
                    guard !saving else { return }
                    focusedField = nil
                    UIApplication.shared.endEditing()
                    if hasDraftInput {
                        activeAlert = .discardDraft
                    } else {
                        dismiss()
                    }
                }
            )
            Form {
                Section("设备") {
                    Button {
                        focusedField = nil
                        UIApplication.shared.endEditing()
                        choosingEquipment = true
                    } label: {
                        HStack(spacing: 8) {
                            Text(equipment?.name ?? "选择设备")
                                .foregroundStyle(equipment == nil ? C.barAccent : C.text)
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(saving)
                }
                .listRowBackground(C.surface)
                if let selectedEquipment = equipment {
                    Section("已登记备件") {
                        if loading && !hasLoaded && parts.isEmpty {
                            ProgressView("正在读取备件")
                        } else if !hasLoaded && parts.isEmpty && !loading, let err = error {
                            Text(err).font(.footnote).foregroundStyle(C.dangerRed)
                            Button("重新读取") {
                                Task { await load(selectedEquipment.id, forceRefresh: true) }
                            }
                            .foregroundStyle(C.barAccent)
                        } else if parts.isEmpty && !loading {
                            Text("暂无备件").foregroundStyle(.secondary)
                        }
                        ForEach(parts) { row in
                            workOrderValue(row.partsName, row.detailText.isEmpty ? "已登记" : row.detailText)
                        }
                    }
                    .listRowBackground(C.surface)
                    Section("新增备件") {
                        TextField("备件名称", text: $name)
                            .submitLabel(.next)
                            .focused($focusedField, equals: .name)
                            .onSubmit { focusedField = .code }
                        TextField("备件编号", text: $code)
                            .submitLabel(.next)
                            .focused($focusedField, equals: .code)
                            .onSubmit { focusedField = .specification }
                        TextField("规格型号", text: $specification)
                            .submitLabel(.done)
                            .focused($focusedField, equals: .specification)
                            .onSubmit { focusedField = nil }
                    }
                    .disabled(saving)
                    .listRowBackground(C.surface)
                }
            }
            .hideScrollBackground()
            .background(C.bg)
            .compactFormTopPadding(8)
            .softScrollEdges(.bottom)
            .formRefreshable { if let equipment { await load(equipment.id, quiet: true, forceRefresh: true) } }
            .dismissKeyboardOnDrag()
            .adaptiveBottomSubmitBar {
                if let equipment {
                    let showingInlineLoadError = !hasLoaded && parts.isEmpty && !loading && error != nil
                    WorkOrderSubmitBar(
                        title: saving ? "正在保存…" : "保存备件",
                        busy: saving,
                        busyTitle: "正在保存…",
                        disabled: !canSave,
                        notice: showingInlineLoadError ? nil : error,
                        noticeIsError: true,
                        noticeActionTitle: (!showingInlineLoadError && !hasLoaded && error != nil && !loading) ? "重新读取" : nil,
                        noticeAction: (!showingInlineLoadError && !hasLoaded && error != nil && !loading) ? { Task { await load(equipment.id, forceRefresh: true) } } : nil
                    ) {
                        focusedField = nil
                        UIApplication.shared.endEditing()
                        activeAlert = .confirmSave
                    }
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .navigationPopGuard(disableEdgePop: saving || hasDraftInput)
        .alert(item: $activeAlert) { alert in
            switch alert {
            case .confirmSave:
                return Alert(
                    title: Text("登记备件"),
                    message: Text("确认将备件登记到「\(equipment?.name ?? "")」？"),
                    primaryButton: .default(Text("确认保存")) {
                        if let equipment { Task { await save(for: equipment) } }
                    },
                    secondaryButton: .cancel(Text("取消"))
                )
            case .discardDraft:
                return Alert(
                    title: Text("放弃未保存的备件信息？"),
                    message: Text("已填写的备件内容尚未保存，返回后将丢失。"),
                    primaryButton: .destructive(Text("放弃并返回")) {
                        UIApplication.shared.endEditing()
                        dismiss()
                    },
                    secondaryButton: .cancel(Text("继续编辑"))
                )
            }
        }
        .push(isPresented: $choosingEquipment) {
            EquipmentSearchScreen(unitOverride: targetUnit, onSelect: { row in
                let id = Net.str(row, "id")
                guard !id.isEmpty else { return }
                let changed = equipment?.id != id
                equipment = FormOption(id: id, name: Net.str(row, "equipmentname"))
                if changed || error != nil {
                    if let mem = EquipmentPartsCatalogCache.shared.peek(equipmentId: id) {
                        parts = mem.value
                        hasLoaded = true
                        loading = false
                        loadedEquipmentID = mem.isFresh ? id : ""
                    } else {
                        parts = []
                        hasLoaded = false
                        loading = true
                        loadedEquipmentID = ""
                    }
                    loadTrigger &+= 1
                }
                error = nil
                if !hasDraftInput {
                    name = ""
                    code = ""
                    specification = ""
                }
            })
        }
        .task(id: "\(equipment?.id ?? "")|\(loadTrigger)") {
            if let equipment, (loadedEquipmentID != equipment.id || !hasLoaded || error != nil) {
                await load(equipment.id)
            }
        }
    }

    private func load(_ id: String, quiet: Bool = false, forceRefresh: Bool = false) async {
        var effectiveQuiet = quiet
        if !forceRefresh, let cached = await EquipmentPartsCatalogCache.shared.load(equipmentId: id) {
            guard equipment?.id == id else { return }
            parts = cached.value
            hasLoaded = true
            loadedEquipmentID = id
            error = nil
            if cached.isFresh {
                loading = false
                return
            }
            effectiveQuiet = true
        }
        if !effectiveQuiet { loading = true }
        defer { if equipment?.id == id { loading = false } }
        do {
            let raw = try await Net.shared.getQuery("SIPAIIS_Equipment/equipment/equipmentParts/getList.do", [
                "equipmentId": id, "unit_id": targetUnit, "partsId": "", "search_name": "",
                "rows": "50", "page": "1", "order": "asc", "sort": ""
            ])
            try Task.checkCancellation()
            guard equipment?.id == id else { return }
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            guard let rows = Net.objectRows(root["rows"] ?? result["rows"] ?? root["result"] ?? raw) else {
                throw APIError.message(Net.message(raw, fallback: "未获取到设备备件列表"))
            }
            let decoded = EquipmentPartOption.decodeRows(rows)
            parts = decoded
            hasLoaded = true
            loadedEquipmentID = id
            error = nil
            EquipmentPartsCatalogCache.shared.save(decoded, equipmentId: id)
        } catch {
            if !Task.isCancelled && !(error is CancellationError), equipment?.id == id {
                if !hasLoaded || !effectiveQuiet { self.error = error.localizedDescription }
            }
        }
    }

    private func save(for selected: FormOption) async {
        let partName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let partCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !saving, equipment?.id == selected.id, !partName.isEmpty, !partCode.isEmpty else { return }
        guard !targetUnit.isEmpty else {
            self.error = "未获取到所属厂区，请先选择具体厂区后再登记备件"
            return
        }
        saving = true
        error = nil
        do {
            let raw = try await Net.shared.post("SIPAIIS_Equipment/equipment/equipmentParts/save.do", [
                "equipmentId": selected.id, "unitId": targetUnit, "partsName": partName,
                "partsId": partCode, "partsSpecification": specification.trimmingCharacters(in: .whitespacesAndNewlines)
            ])
            guard Net.isOK(raw) else { throw APIError.message(Net.message(raw, fallback: "备件保存未完成，请重试")) }
            EquipmentPartsCatalogCache.shared.invalidate(equipmentId: selected.id)
            name = ""
            code = ""
            specification = ""
            saving = false
            Haptics.success()
            app.show("备件已保存")
            await load(selected.id, quiet: true, forceRefresh: true)
        } catch {
            saving = false
            if !(error is CancellationError) { self.error = error.localizedDescription }
        }
    }
}
