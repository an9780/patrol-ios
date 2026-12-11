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

struct ScheduleCreateScreen: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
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
    @State private var loadingOptions = true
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
                    Button {
                        Task { await submit() }
                    } label: {
                        HStack(spacing: 8) {
                            if busy { ProgressView().tint(.white) }
                            Text(busy ? "提交中…" : "提交申请")
                                .font(.body.weight(.semibold))
                        }
                        .frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .adaptiveGlassButton(prominent: true, tint: C.bar)
                    .controlSize(.large)
                    .disabled(busy || loadingOptions)
                    .padding(.top, 4)
                    if loadingOptions { ProgressView() }
                    if let message = message {
                        VStack(spacing: 8) {
                            Text(message).font(.footnote).foregroundColor(.red)
                            if plants.isEmpty || types.isEmpty {
                                Button("重新加载选项") { Task { await loadOptions() } }
                                    .font(.footnote.weight(.medium))
                                    .buttonStyle(.bordered)
                            }
                        }
                    }
                }
                .font(.system(size: 15))
                .padding(12)
            }
            .softScrollEdges(.vertical)
            .dismissKeyboardOnDrag()
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .interactiveDismissDisabled(busy)
        .task { await loadOptions() }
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
        loadingOptions = true
        defer { loadingOptions = false }
        do {
            async let plantData = Net.shared.getQuery("SIPAIIS_Base/user/getUnitForTree_Workshop.do", [:])
            async let reviewerData = try? Net.shared.query("SIPAIIS_Base/user/getUnitForTree_User.do", [:])
            async let typeData = Net.shared.query("SIPAIIS_Base/base/dict/data.do",
                                                ["dictType": "Business_ProcessAdjustment", "unitId": app.unit])
            plants = try FormOption.treeOptions(from: await plantData, users: false)
            if let directory = await reviewerData {
                reviewers = FormOption.treeOptions(from: directory, users: true)
            }
            types = try Net.array(await typeData, key: "result").compactMap { row in
                let id = Net.str(row, "value")
                let name = Net.str(row, "label")
                guard !id.isEmpty, !name.isEmpty else { return nil }
                return FormOption(id: id, name: name)
            }
            type = types.first?.id ?? ""
            if plants.isEmpty || reviewerOptions.isEmpty || types.isEmpty {
                message = "厂区、审核人或调度类型未返回，请重新打开申请页重试。"
            }
        } catch {
            message = error.localizedDescription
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
            dismiss()
        } catch {
            message = error.localizedDescription
        }
    }
}
