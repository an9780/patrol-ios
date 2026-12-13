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
    struct Entry {
        let plants: [FormOption]
        let reviewers: [FormOption]
        let types: [FormOption]
    }

    static let shared = ScheduleOptionsCache()
    private var entries: [String: Entry] = [:]

    private func key(for unit: String) -> String {
        "\(Net.server)|\(unit)"
    }

    func entry(for unit: String) -> Entry? {
        guard !unit.isEmpty else { return nil }
        return entries[key(for: unit)]
    }

    func store(_ entry: Entry, for unit: String) {
        guard !unit.isEmpty, !entry.plants.isEmpty, !entry.types.isEmpty, !entry.reviewers.isEmpty else { return }
        entries[key(for: unit)] = entry
    }

    func clear() {
        entries.removeAll()
    }
}

struct ScheduleCreateScreen: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    var onCreated: () -> Void = {}
    @State private var plants: [FormOption] = []
    @State private var reviewers: [FormOption] = []
    @State private var types: [FormOption] = []
    @State private var plant = ""
    @State private var selectedReviewer: String?
    @State private var type = ""
    @State private var level = "1"
    @State private var start: Date?
    @State private var end: Date?
    @State private var content = ""
    @State private var loadingOptions = false
    @State private var busy = false
    @State private var message: String?

    private var reviewer: String { selectedReviewer ?? app.currentUserOption?.id ?? "" }

    private var reviewerOptions: [FormOption] {
        guard let account = app.currentUserOption else { return reviewers }
        return [account] + reviewers.filter { $0.id != account.id }
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "调度单申请", back: { if !busy { dismiss() } })
            ScrollView {
                VStack(spacing: 12) {
                    optionsRow("调度厂区", options: plants, selection: $plant)
                        .background(C.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(C.cardHairline, lineWidth: 0.6)
                        )
                    VStack(spacing: 0) {
                        optionsRow("调度类型", options: types, selection: $type)
                        Divider().padding(.leading, 12)
                        optionsRow("调度等级", options: (1...3).map {
                            FormOption(id: String($0), name: "\($0)级")
                        }, selection: $level)
                        Divider().padding(.leading, 12)
                        dateRow("开始日期", selection: $start)
                        Divider().padding(.leading, 12)
                        dateRow("结束日期", selection: $end)
                        Divider().padding(.leading, 12)
                        VStack(alignment: .leading, spacing: 8) {
                            Text("调度内容：")
                            ZStack(alignment: .topLeading) {
                                TextEditor(text: $content)
                                    .frame(minHeight: 92)
                                    .hideScrollBackground()
                                    .padding(4)
                                    .background(
                                        C.cardBg,
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(C.cardHairline, lineWidth: 0.6)
                                    )
                                    .accessibilityLabel("调度内容")
                                if content.isEmpty {
                                    Text("填写调度内容").foregroundColor(C.sub)
                                        .padding(.leading, 10).padding(.top, 12)
                                        .allowsHitTesting(false)
                                }
                            }
                        }
                        .padding(12)
                        Divider().padding(.leading, 12)
                        optionsRow("审核人", options: reviewerOptions, selection: Binding(
                            get: { reviewer }, set: { selectedReviewer = $0 }
                        ))
                    }
                    .background(C.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(C.cardHairline, lineWidth: 0.6)
                    )
                }
                .font(.system(size: 15))
                .padding(12)
            }
            .softScrollEdges(.bottom)
            .dismissKeyboardOnDrag()
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 6) {
                    if let message = message {
                        VStack(spacing: 6) {
                            Text(message)
                                .font(.footnote)
                                .foregroundColor(C.dangerRed)
                                .multilineTextAlignment(.center)
                            if plants.isEmpty || types.isEmpty {
                                Button("重新加载选项") { Task { await loadOptions() } }
                                    .font(.footnote.weight(.medium))
                                    .buttonStyle(.bordered)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                    }
                    workOrderSubmit(busy ? "提交中…" : (loadingOptions ? "正在读取选项…" : "提交申请"), busy: busy || loadingOptions) {
                        Task { await submit() }
                    }
                    .disabled(busy || loadingOptions)
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .interactiveDismissDisabled(busy)
        .onAppear { applyCachedOptionsIfAvailable() }
        .task(id: app.unit) {
            if applyCachedOptionsIfAvailable() { return }
            await loadOptions()
        }
    }

    @discardableResult
    private func applyCachedOptionsIfAvailable() -> Bool {
        guard plants.isEmpty || types.isEmpty,
              let cached = ScheduleOptionsCache.shared.entry(for: app.unit) else {
            return !plants.isEmpty && !types.isEmpty
        }
        plants = cached.plants
        reviewers = cached.reviewers
        types = cached.types
        if type.isEmpty { type = types.first?.id ?? "" }
        loadingOptions = false
        return true
    }

    private func optionsRow(_ title: String, options: [FormOption], selection: Binding<String>) -> some View {
        HStack {
            Text(title + "：").frame(width: 104, alignment: .leading)
            Menu {
                ForEach(options) { option in
                    Button(option.name) { selection.wrappedValue = option.id }
                }
            } label: {
                let selectedName = options.first { $0.id == selection.wrappedValue }?.name
                HStack {
                    Text(selectedName ?? "点击选择")
                        .foregroundColor(selectedName == nil ? C.sub : C.text)
                    Spacer()
                    Image(systemName: "chevron.down").font(.system(size: 12)).foregroundColor(C.sub)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .disabled(options.isEmpty)
        }
        .padding(.horizontal, 12)
    }

    private func dateRow(_ title: String, selection: Binding<Date?>) -> some View {
        HStack {
            Text(title + "：").frame(width: 104, alignment: .leading)
            BusinessDateButton(title: title, date: selection.wrappedValue) {
                selection.wrappedValue = $0
            }
            Spacer()
        }
        .frame(minHeight: 44)
        .padding(.horizontal, 12)
    }

    private func loadOptions() async {
        guard !loadingOptions else { return }
        loadingOptions = true
        message = nil
        defer { loadingOptions = false }
        do {
            async let plantData = Net.shared.getQuery("SIPAIIS_Base/user/getUnitForTree_Workshop.do", [:])
            async let reviewerData = try? Net.shared.query("SIPAIIS_Base/user/getUnitForTree_User.do", [:])
            async let typeData = Net.shared.query("SIPAIIS_Base/base/dict/data.do",
                                                ["dictType": "Business_ProcessAdjustment", "unitId": app.unit])
            plants = try FormOption.treeOptions(from: await plantData, users: false)
            if let directory = await reviewerData {
                reviewers = FormOption.treeOptions(from: directory, users: true)
                for opt in reviewers {
                    UserDirectoryCache.shared.learn(id: opt.id, name: opt.name)
                }
            }
            types = try Net.array(await typeData, key: "result").compactMap { row in
                let id = Net.str(row, "value")
                let name = Net.str(row, "label")
                guard !id.isEmpty, !name.isEmpty else { return nil }
                return FormOption(id: id, name: name)
            }
            try Task.checkCancellation()
            type = types.first?.id ?? ""
            if !plants.isEmpty && !types.isEmpty && !reviewers.isEmpty {
                ScheduleOptionsCache.shared.store(
                    .init(plants: plants, reviewers: reviewers, types: types),
                    for: app.unit
                )
            }
            if plants.isEmpty || reviewerOptions.isEmpty || types.isEmpty {
                message = "厂区、审核人或调度类型未返回，请重新打开申请页重试。"
            }
        } catch {
            if !Task.isCancelled { message = error.localizedDescription }
        }
    }

    private func submit() async {
        guard !busy else { return }
        let description = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !plant.isEmpty, !reviewer.isEmpty, !type.isEmpty,
              let start = start, let end = end, !description.isEmpty else {
            message = "请填写调度厂区、类型、日期、内容和审核人。"
            return
        }
        guard DateRangeBar.calendar.startOfDay(for: end) >= DateRangeBar.calendar.startOfDay(for: start) else {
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
                message = Net.message(raw)
                return
            }
            Haptics.success()
            app.show("调度已创建")
            onCreated()
            dismiss()
        } catch {
            message = error.localizedDescription
        }
    }
}
