import SwiftUI
import UIKit

// MARK: - 流程节点选择（转下一节点）
// 接口：SIPAIIS_Base/activiti/workflow/getRoutesForSelect2.do { id, taskId, passFlag }

struct RouteOption: Identifiable {
    let id: String
    let name: String
}

// MARK: - 新建排班
// 接口：processAdjustment/dostart.do { id }

@MainActor
final class ScheduleOptionsCache {
    struct Entry: Codable {
        let plants: [FormOption]
        let reviewers: [FormOption]
        let types: [FormOption]
    }

    static let shared = ScheduleOptionsCache()
    private var entries: [String: (entry: Entry, savedAt: Date)] = [:]
    private let freshTTL: TimeInterval = 30 * 60

    private func key(for unit: String) -> String {
        "\(Net.server)|\(Net.shared.userid)|\(unit)"
    }

    func entry(for unit: String) -> Entry? {
        guard !unit.isEmpty else { return nil }
        return entries[key(for: unit)]?.entry
    }

    func entryWithFreshness(for unit: String) -> (entry: Entry, isFresh: Bool)? {
        guard !unit.isEmpty, let hit = entries[key(for: unit)] else { return nil }
        return (hit.entry, Date().timeIntervalSince(hit.savedAt) <= freshTTL)
    }

    func loadDiskEntry(for unit: String) async -> (entry: Entry, isFresh: Bool)? {
        guard !unit.isEmpty else { return nil }
        if let mem = entryWithFreshness(for: unit) { return mem }
        let hit = await DiskSWRCache.shared.load(
            Entry.self,
            namespace: DiskSWRCache.currentNamespace(),
            key: "schedule_options|\(unit)",
            freshTTL: freshTTL,
            maxStaleTTL: 7 * 86400
        )
        if let hit {
            entries[key(for: unit)] = (hit.value, hit.savedAt)
            return (hit.value, hit.isFresh)
        }
        return nil
    }

    func store(_ entry: Entry, for unit: String) {
        guard !unit.isEmpty, !entry.plants.isEmpty, !entry.types.isEmpty, !entry.reviewers.isEmpty else { return }
        entries[key(for: unit)] = (entry, Date())
        DiskSWRCache.shared.save(entry, namespace: DiskSWRCache.currentNamespace(), key: "schedule_options|\(unit)")
    }

    func clear() {
        entries.removeAll()
    }
}

struct ScheduleCreateScreen: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var onCreated: () -> Void = {}
    @State private var plants: [FormOption] = []
    @State private var reviewers: [FormOption] = []
    @State private var types: [FormOption] = []
    @State private var plant = ""
    @State private var selectedReviewer: String?
    @State private var type = ""
    @State private var level = "1"
    @State private var start: Date? = Date()
    @State private var end: Date? = Date()
    @State private var content = ""
    @State private var loadingOptions = false
    @State private var loadGeneration = 0
    @State private var loadedUnit = ""
    @State private var busy = false
    @State private var message: String?
    @State private var reviewerLoadFailed = false
    @State private var activeSheet: ActiveSheet?
    @State private var reviewerQuery = ""
    @State private var confirmDiscard = false

    private enum ActiveSheet: Identifiable {
        case reviewer
        case plant
        var id: Self { self }
    }

    private var reviewer: String { selectedReviewer ?? app.currentUserOption?.id ?? "" }

    private var reviewerOptions: [FormOption] {
        guard let account = app.currentUserOption else { return reviewers }
        return [account] + reviewers.filter { $0.id != account.id }
    }

    private static let levelOptions: [FormOption] = [
        FormOption(id: "1", name: "一级"),
        FormOption(id: "2", name: "二级"),
        FormOption(id: "3", name: "三级")
    ]

    private var hasDraftContent: Bool {
        !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "调度单申请", back: {
                guard !busy else { return }
                if hasDraftContent {
                    confirmDiscard = true
                } else {
                    dismiss()
                }
            })
            Form {
                Section("基本设置") {
                    plantPickerRow
                    optionsRow("调度类型", options: types, selection: $type)
                    optionsRow("调度等级", options: Self.levelOptions, selection: $level)
                }
                .listRowBackground(C.surface)

                Section("执行日期") {
                    dateRow("开始日期", selection: $start)
                    dateRow("结束日期", selection: $end, invalidMessage: "结束日期不能早于开始日期", isValid: { chosen in
                        guard let s = start else { return true }
                        return DateRangeBar.calendar.startOfDay(for: chosen) >= DateRangeBar.calendar.startOfDay(for: s)
                    })
                }
                .listRowBackground(C.surface)

                Section("调度内容") {
                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $content)
                            .font(.body)
                            .frame(minHeight: 100)
                            .hideScrollBackground()
                            .accessibilityLabel("调度内容")
                        if content.isEmpty {
                            Text("请填写调度要求或执行说明…")
                                .font(.body)
                                .foregroundColor(C.sub)
                                .padding(.top, 8)
                                .padding(.leading, 4)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .listRowBackground(C.surface)

                Section("审批人") {
                    reviewerPickerRow
                }
                .listRowBackground(C.surface)
            }
            .hideScrollBackground()
            .background(C.bg)
            .compactFormTopPadding(8)
            .softScrollEdges(.bottom)
            .dismissKeyboardOnDrag()
            .disabled(busy)
            .adaptiveBottomSubmitBar {
                let needsReload = plants.isEmpty || types.isEmpty || reviewers.isEmpty || reviewerLoadFailed
                let canShowRetry = message != nil && needsReload && !loadingOptions
                WorkOrderSubmitBar(
                    title: busy ? "提交中…" : (loadingOptions ? "正在读取选项…" : "提交申请"),
                    busy: busy || loadingOptions,
                    busyTitle: loadingOptions ? "正在读取选项…" : "提交中…",
                    disabled: busy || loadingOptions,
                    notice: message,
                    noticeIsError: true,
                    noticeActionTitle: canShowRetry ? "重试" : nil,
                    noticeAction: canShowRetry ? { Task { await loadOptions() } } : nil
                ) {
                    UIApplication.shared.endEditing()
                    Task { await submit() }
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .interactiveDismissDisabled(busy)
        .navigationPopGuard(disableEdgePop: busy || hasDraftContent)
        .alert("放弃当前编辑？", isPresented: $confirmDiscard) {
            Button("继续编辑", role: .cancel) {}
            Button("放弃并返回", role: .destructive) { dismiss() }
        } message: {
            Text("已填写的调度内容尚未提交，返回后将不会保留。")
        }
        .onChange(of: start) { newStart in
            if let newStart, let curEnd = end,
               DateRangeBar.calendar.startOfDay(for: curEnd) < DateRangeBar.calendar.startOfDay(for: newStart) {
                end = newStart
            }
        }
        .onChange(of: end) { newEnd in
            if let curStart = start, let newEnd,
               DateRangeBar.calendar.startOfDay(for: newEnd) < DateRangeBar.calendar.startOfDay(for: curStart) {
                end = curStart
            }
        }
        .onAppear { applyCachedOptionsIfAvailable() }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .reviewer:
                reviewerPickerSheet
            case .plant:
                OrgUnitPickerSheet(
                    orgUnits: [],
                    plants: plants,
                    selectedUnitID: plant,
                    title: "选择调度厂区",
                    plantSectionTitle: "调度厂区"
                ) { nextID in
                    plant = nextID
                }
            }
        }
        .task(id: app.unit) {
            if loadedUnit == app.unit && !plants.isEmpty && !types.isEmpty { return }
            if let mem = ScheduleOptionsCache.shared.entryWithFreshness(for: app.unit) {
                applyOptions(mem.entry, for: app.unit, markLoaded: mem.isFresh)
                if mem.isFresh { return }
                await loadOptions(quiet: true)
                return
            }
            if loadedUnit != app.unit {
                plants = []
                types = []
                reviewers = []
                plant = ""
                type = ""
                loadedUnit = ""
            }
            if let diskHit = await ScheduleOptionsCache.shared.loadDiskEntry(for: app.unit) {
                guard !Task.isCancelled else { return }
                applyOptions(diskHit.entry, for: app.unit, markLoaded: diskHit.isFresh)
                if diskHit.isFresh { return }
                await loadOptions(quiet: true)
                return
            }
            await loadOptions()
        }
    }

    @ViewBuilder
    private var plantPickerRow: some View {
        if plants.count > 6 {
            let selectedName = plants.first { $0.id == plant }?.name
            Button {
                UIApplication.shared.endEditing()
                Haptics.selection()
                activeSheet = .plant
            } label: {
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("调度厂区").foregroundStyle(C.text)
                            HStack(spacing: 4) {
                                Text(selectedName ?? (loadingOptions ? "加载中…" : "请选择"))
                                    .foregroundStyle(selectedName == nil ? C.sub : C.barAccent)
                                    .lineLimit(1)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            Text("调度厂区")
                                .foregroundStyle(C.text)
                                .fixedSize(horizontal: true, vertical: false)
                            Spacer(minLength: 8)
                            Text(selectedName ?? (loadingOptions ? "加载中…" : "请选择"))
                                .foregroundStyle(selectedName == nil ? C.sub : C.barAccent)
                                .lineLimit(1)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(plants.isEmpty)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("调度厂区")
            .accessibilityValue(selectedName ?? "未选择")
        } else {
            optionsRow("调度厂区", options: plants, selection: $plant)
        }
    }

    private var reviewerPickerRow: some View {
        let selectedName = reviewerOptions.first { $0.id == reviewer }?.name
        return Button {
            UIApplication.shared.endEditing()
            Haptics.selection()
            reviewerQuery = ""
            activeSheet = .reviewer
        } label: {
            HStack(spacing: 8) {
                Text("审核人")
                    .foregroundStyle(C.text)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                Text(selectedName ?? (loadingOptions ? "加载中…" : "请选择"))
                    .foregroundStyle(selectedName == nil ? C.sub : C.barAccent)
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(reviewerOptions.isEmpty)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("审核人")
        .accessibilityValue(selectedName ?? "未选择")
    }

    private var reviewerPickerSheet: some View {
        let trimmed = reviewerQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = trimmed.isEmpty
            ? reviewerOptions
            : reviewerOptions.filter { $0.name.localizedCaseInsensitiveContains(trimmed) }
        return StackNavigation(lightStatusBar: false) {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索审核人姓名", text: $reviewerQuery)
                        .font(.subheadline)
                        .submitLabel(.search)
                        .disableAutocorrection(true)
                    if !reviewerQuery.isEmpty {
                        Button { reviewerQuery = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除搜索")
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, reviewerQuery.isEmpty ? 12 : 0)
                .frame(minHeight: 44)
                .adaptiveSearchField()
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                List(filtered) { option in
                    Button {
                        Haptics.selection()
                        selectedReviewer = option.id
                        activeSheet = nil
                    } label: {
                        HStack {
                            Text(option.name).foregroundStyle(C.text)
                            Spacer()
                            if reviewer == option.id {
                                Image(systemName: "checkmark")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(C.barAccent)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .listRowBackground(C.surface)
                }
                .listStyle(.plain)
                .hideScrollBackground()
                .background(C.bg)
                .dismissKeyboardOnDrag()
            }
            .background(C.bg)
            .navigationTitle("选择审核人")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { activeSheet = nil }
                }
            }
        }
    }

    private func applyOptions(_ cached: ScheduleOptionsCache.Entry, for targetUnit: String, markLoaded: Bool = true) {
        plants = cached.plants
        reviewers = cached.reviewers
        types = cached.types
        if markLoaded {
            loadedUnit = targetUnit
        }
        if plant.isEmpty || !plants.contains(where: { $0.id == plant }) {
            plant = plants.contains(where: { $0.id == targetUnit }) ? targetUnit : (plants.first?.id ?? "")
        }
        if type.isEmpty || !types.contains(where: { $0.id == type }) {
            type = types.first?.id ?? ""
        }
        loadingOptions = false
    }

    @discardableResult
    private func applyCachedOptionsIfAvailable() -> Bool {
        let targetUnit = app.unit
        guard (loadedUnit != targetUnit || plants.isEmpty || types.isEmpty),
              let hit = ScheduleOptionsCache.shared.entryWithFreshness(for: targetUnit) else {
            return loadedUnit == targetUnit && !plants.isEmpty && !types.isEmpty
        }
        applyOptions(hit.entry, for: targetUnit, markLoaded: hit.isFresh)
        return true
    }

    private func optionsRow(_ title: String, options: [FormOption], selection: Binding<String>) -> some View {
        let selectedName = options.first { $0.id == selection.wrappedValue }?.name
        let menuControl = Menu {
            ForEach(options) { option in
                Button {
                    Haptics.selection()
                    selection.wrappedValue = option.id
                } label: {
                    if selection.wrappedValue == option.id {
                        Label(option.name, systemImage: "checkmark")
                    } else {
                        Text(option.name)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(selectedName ?? (loadingOptions ? "加载中…" : "请选择"))
                    .foregroundColor(selectedName == nil ? C.sub : C.barAccent)
                    .lineLimit(1)
                    .multilineTextAlignment(.trailing)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(C.sub)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .disabled(options.isEmpty)

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).foregroundStyle(C.text)
                    menuControl
                }
            } else {
                HStack(spacing: 8) {
                    Text(title)
                        .foregroundStyle(C.text)
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 8)
                    menuControl
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityValue(selectedName ?? "未选择")
    }

    private func dateRow(
        _ title: String,
        selection: Binding<Date?>,
        invalidMessage: String = "请选择有效日期",
        isValid: @escaping (Date) -> Bool = { _ in true }
    ) -> some View {
        let pickerControl = BusinessDateButton(
            title: title,
            date: selection.wrappedValue,
            invalidMessage: invalidMessage,
            isValid: isValid
        ) {
            selection.wrappedValue = $0
        }
        .frame(minHeight: 44)

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).foregroundStyle(C.text)
                    pickerControl
                }
            } else {
                HStack(spacing: 8) {
                    Text(title)
                        .foregroundStyle(C.text)
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 8)
                    pickerControl
                }
            }
        }
    }

    private func fetchPlantsIfNeeded(cached: [FormOption]) async throws -> [FormOption] {
        if !cached.isEmpty { return cached }
        let data = try await Net.shared.getQuery("SIPAIIS_Base/user/getUnitForTree_Workshop.do", [:])
        return FormOption.treeOptions(from: data, users: false)
    }

    private enum OptionBatchResult {
        case plants(Result<[FormOption], Error>)
        case types(Result<[FormOption], Error>)
        case reviewers(Result<[FormOption], Error>)
    }

    private func loadOptions(quiet: Bool = false) async {
        loadGeneration &+= 1
        let gen = loadGeneration
        let targetUnit = app.unit
        if !quiet {
            loadingOptions = true
            message = nil
        }
        reviewerLoadFailed = false
        defer {
            if loadGeneration == gen {
                loadingOptions = false
            }
        }
        let cachedPlants = app.plants
        let cachedUsers = UserDirectoryCache.shared.cachedTreeUsers
        if !cachedPlants.isEmpty && plants.isEmpty {
            plants = cachedPlants
            if plant.isEmpty, plants.contains(where: { $0.id == targetUnit }) {
                plant = targetUnit
            }
        }
        if !cachedUsers.isEmpty && reviewers.isEmpty {
            reviewers = cachedUsers
        }

        // 真正渐进式 TaskGroup：三组选项并发请求，谁先返回立刻刷新对应下拉项，绝不串行等待慢接口
        var firstErr: String?
        await withTaskGroup(of: OptionBatchResult.self) { group in
            group.addTask {
                if !cachedPlants.isEmpty { return .plants(.success(cachedPlants)) }
                do {
                    let data = try await Net.shared.getQuery("SIPAIIS_Base/user/getUnitForTree_Workshop.do", [:])
                    return .plants(.success(FormOption.treeOptions(from: data, users: false)))
                } catch {
                    return .plants(.failure(error))
                }
            }
            group.addTask {
                do {
                    let raw = try await Net.shared.query(
                        "SIPAIIS_Base/base/dict/data.do",
                        ["dictType": "Business_ProcessAdjustment", "unitId": targetUnit]
                    )
                    let parsed = Net.array(raw, key: "result").compactMap { row -> FormOption? in
                        let id = Net.str(row, "value")
                        let name = Net.str(row, "label")
                        guard !id.isEmpty, !name.isEmpty else { return nil }
                        return FormOption(id: id, name: name)
                    }
                    return .types(.success(parsed))
                } catch {
                    return .types(.failure(error))
                }
            }
            group.addTask {
                if !cachedUsers.isEmpty { return .reviewers(.success(cachedUsers)) }
                do {
                    let tree = try await UserDirectoryCache.shared.loadTreeIfNeeded()
                    return .reviewers(.success(tree.users))
                } catch {
                    return .reviewers(.failure(error))
                }
            }

            for await result in group {
                guard !Task.isCancelled, loadGeneration == gen, targetUnit == app.unit else { return }
                switch result {
                case .plants(.success(let fetchedPlants)):
                    if !fetchedPlants.isEmpty {
                        plants = fetchedPlants
                        if plant.isEmpty, plants.contains(where: { $0.id == targetUnit }) {
                            plant = targetUnit
                        }
                    }
                case .plants(.failure(let err)):
                    if !(err is CancellationError) && firstErr == nil { firstErr = err.localizedDescription }
                case .types(.success(let fetchedTypes)):
                    if !fetchedTypes.isEmpty {
                        types = fetchedTypes
                        if type.isEmpty { type = types.first?.id ?? "" }
                    }
                case .types(.failure(let err)):
                    if !(err is CancellationError) && firstErr == nil { firstErr = err.localizedDescription }
                case .reviewers(.success(let fetchedReviewers)):
                    if !fetchedReviewers.isEmpty {
                        reviewers = fetchedReviewers
                        if cachedUsers.isEmpty {
                            UserDirectoryCache.shared.learn(pairs: fetchedReviewers.map { (id: $0.id, name: $0.name) })
                        }
                    }
                case .reviewers(.failure(let err)):
                    if !(err is CancellationError) {
                        reviewerLoadFailed = true
                        if firstErr == nil { firstErr = err.localizedDescription }
                    }
                }
            }
        }
        guard !Task.isCancelled, loadGeneration == gen, targetUnit == app.unit else { return }
        loadedUnit = targetUnit
        if !plants.isEmpty && !types.isEmpty && !reviewers.isEmpty {
            ScheduleOptionsCache.shared.store(
                .init(plants: plants, reviewers: reviewers, types: types),
                for: targetUnit
            )
        }
        if !quiet {
            if plants.isEmpty || types.isEmpty || (reviewers.isEmpty && reviewerLoadFailed) {
                message = firstErr ?? "部分选项未加载成功，请点击「重试」。"
            } else if reviewerLoadFailed && reviewers.isEmpty {
                message = "审核人列表加载失败（当前仅可选本人），可点击「重试」。"
            }
        }
    }

    private func submit() async {
        guard !busy else { return }
        let description = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !plant.isEmpty, !reviewer.isEmpty, !type.isEmpty,
              let start = start, let end = end, !description.isEmpty else {
            Haptics.warning()
            message = "请完善调度厂区、类型、日期、内容和审核人。"
            return
        }
        guard DateRangeBar.calendar.startOfDay(for: end) >= DateRangeBar.calendar.startOfDay(for: start) else {
            Haptics.warning()
            message = "结束日期不能早于开始日期。"
            return
        }
        busy = true
        message = nil
        defer { busy = false }
        do {
            let raw = try await Net.shared.get(
                "SIPAIIS_DataCenter/work/processAdjustment/dostart.do",
                ["id": "", "unitId": app.unit, "targetcompanyid": plant,
                 "type": type, "status": "0", "adjustmentLevel": level,
                 "stdt": DateRangeBar.display(start, includesTime: false) + " 00:00:00",
                 "eddt": DateRangeBar.display(end, includesTime: false) + " 00:00:00",
                 "contents": description, "targetuser": reviewer])
            guard Net.isOK(raw) else {
                Haptics.error()
                message = Net.message(raw)
                return
            }
            Haptics.success()
            DispatchStore.invalidateAllCaches(businessId: nil, unitIDs: [app.unit, plant])
            app.dispatchRevision += 1
            app.show("调度单已提交", style: .success)
            onCreated()
            dismiss()
        } catch {
            Haptics.error()
            if Net.isUnconfirmedNetworkError(error) {
                message = "提交结果未确认，请返回调度列表刷新查看，避免重复提交。"
            } else {
                message = error.localizedDescription
            }
        }
    }
}
