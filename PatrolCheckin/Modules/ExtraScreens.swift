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
    private var entries: [String: Entry] = [:]

    private func key(for unit: String) -> String {
        "\(Net.server)|\(Net.shared.userid)|\(unit)"
    }

    func entry(for unit: String) -> Entry? {
        guard !unit.isEmpty else { return nil }
        return entries[key(for: unit)]
    }

    func loadDiskEntry(for unit: String) async -> Entry? {
        guard !unit.isEmpty else { return nil }
        if let mem = entry(for: unit) { return mem }
        let hit = await DiskSWRCache.shared.load(
            Entry.self,
            namespace: DiskSWRCache.currentNamespace(),
            key: "schedule_options|\(unit)",
            freshTTL: 30 * 60,
            maxStaleTTL: 7 * 86400
        )
        if let val = hit?.value {
            entries[key(for: unit)] = val
            return val
        }
        return nil
    }

    func store(_ entry: Entry, for unit: String) {
        guard !unit.isEmpty, !entry.plants.isEmpty, !entry.types.isEmpty, !entry.reviewers.isEmpty else { return }
        entries[key(for: unit)] = entry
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
    @State private var loadedUnit = ""
    @State private var busy = false
    @State private var message: String?
    @State private var showReviewerSheet = false
    @State private var reviewerQuery = ""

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
            BlueHeader(title: "调度单申请", back: { if !busy { dismiss() } })
            Form {
                Section("基本设置") {
                    optionsRow("调度厂区", options: plants, selection: $plant)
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
            .softScrollEdges(.bottom)
            .dismissKeyboardOnDrag()
            .disabled(busy)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                let needsReload = plants.isEmpty || types.isEmpty || reviewerOptions.isEmpty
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
                    Task { await submit() }
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .interactiveDismissDisabled(busy)
        .navigationPopGuard(disableEdgePop: busy || hasDraftContent)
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
        .sheet(isPresented: $showReviewerSheet) {
            reviewerPickerSheet
        }
        .task(id: app.unit) {
            if loadedUnit == app.unit && !plants.isEmpty && !types.isEmpty { return }
            if loadedUnit != app.unit {
                plants = []
                types = []
                loadedUnit = ""
            }
            if applyCachedOptionsIfAvailable() { return }
            if let diskHit = await ScheduleOptionsCache.shared.loadDiskEntry(for: app.unit) {
                guard !Task.isCancelled else { return }
                plants = diskHit.plants
                reviewers = diskHit.reviewers
                types = diskHit.types
                loadedUnit = app.unit
                if plant.isEmpty, plants.contains(where: { $0.id == app.unit }) { plant = app.unit }
                if type.isEmpty { type = types.first?.id ?? "" }
                return
            }
            await loadOptions()
        }
    }

    private var reviewerPickerRow: some View {
        let selectedName = reviewerOptions.first { $0.id == reviewer }?.name
        return Button {
            Haptics.selection()
            reviewerQuery = ""
            showReviewerSheet = true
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
            .frame(minHeight: 36)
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
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除搜索")
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, reviewerQuery.isEmpty ? 12 : 4)
                .frame(minHeight: 38)
                .adaptiveSearchField()
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

                List(filtered) { option in
                    Button {
                        Haptics.selection()
                        selectedReviewer = option.id
                        showReviewerSheet = false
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
                    Button("取消") { showReviewerSheet = false }
                }
            }
        }
    }

    @discardableResult
    private func applyCachedOptionsIfAvailable() -> Bool {
        let targetUnit = app.unit
        guard (loadedUnit != targetUnit || plants.isEmpty || types.isEmpty),
              let cached = ScheduleOptionsCache.shared.entry(for: targetUnit) else {
            return loadedUnit == targetUnit && !plants.isEmpty && !types.isEmpty
        }
        plants = cached.plants
        reviewers = cached.reviewers
        types = cached.types
        loadedUnit = targetUnit
        if plant.isEmpty, plants.contains(where: { $0.id == targetUnit }) {
            plant = targetUnit
        }
        if type.isEmpty { type = types.first?.id ?? "" }
        loadingOptions = false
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
            .frame(minHeight: 36)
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
        let pickerControl = HStack(spacing: 5) {
            BusinessDateButton(
                title: title,
                date: selection.wrappedValue,
                invalidMessage: invalidMessage,
                isValid: isValid
            ) {
                selection.wrappedValue = $0
            }
            Image(systemName: "calendar")
                .font(.caption.weight(.medium))
                .foregroundStyle(C.sub)
                .accessibilityHidden(true)
        }
        .frame(minHeight: 36)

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

    private func loadOptions() async {
        guard !loadingOptions else { return }
        let targetUnit = app.unit
        loadingOptions = true
        message = nil
        defer { loadingOptions = false }
        do {
            let cachedPlants = app.plants
            let cachedUsers = UserDirectoryCache.shared.cachedTreeUsers

            async let plantTask = fetchPlantsIfNeeded(cached: cachedPlants)
            async let reviewerResult: Result<[FormOption], Error> = {
                if !cachedUsers.isEmpty { return .success(cachedUsers) }
                do {
                    let tree = try await UserDirectoryCache.shared.loadTreeIfNeeded()
                    return .success(tree.users)
                } catch {
                    return .failure(error)
                }
            }()
            async let typeData = Net.shared.query("SIPAIIS_Base/base/dict/data.do",
                                                ["dictType": "Business_ProcessAdjustment", "unitId": targetUnit])
            let fetchedPlants = try await plantTask
            let revOutcome = await reviewerResult
            let fetchedTypes = try Net.array(await typeData, key: "result").compactMap { row -> FormOption? in
                let id = Net.str(row, "value")
                let name = Net.str(row, "label")
                guard !id.isEmpty, !name.isEmpty else { return nil }
                return FormOption(id: id, name: name)
            }
            try Task.checkCancellation()
            guard targetUnit == app.unit else { return }
            plants = fetchedPlants
            types = fetchedTypes
            var reviewerErr: String?
            switch revOutcome {
            case .success(let fetchedReviewers):
                reviewers = fetchedReviewers
                if cachedUsers.isEmpty {
                    UserDirectoryCache.shared.learn(pairs: fetchedReviewers.map { (id: $0.id, name: $0.name) })
                }
            case .failure(let err):
                if !(err is CancellationError) {
                    reviewerErr = err.localizedDescription
                }
            }
            loadedUnit = targetUnit
            if plant.isEmpty, plants.contains(where: { $0.id == targetUnit }) {
                plant = targetUnit
            }
            if type.isEmpty { type = types.first?.id ?? "" }
            if !plants.isEmpty && !types.isEmpty && !reviewers.isEmpty {
                ScheduleOptionsCache.shared.store(
                    .init(plants: plants, reviewers: reviewers, types: types),
                    for: targetUnit
                )
            }
            if plants.isEmpty || reviewerOptions.isEmpty || types.isEmpty {
                message = reviewerErr ?? "部分选项未加载成功，请点击「重试」。"
            }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) { message = error.localizedDescription }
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
            app.dispatchRevision += 1
            app.show("调度单已提交", style: .success)
            onCreated()
            dismiss()
        } catch {
            Haptics.error()
            message = error.localizedDescription
        }
    }
}
