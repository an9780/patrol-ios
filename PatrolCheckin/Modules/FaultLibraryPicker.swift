import SwiftUI

struct FaultLibraryPicker: View {
    let selectedID: String?
    let onPick: (FormOption) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var categories: [FormOption] = []
    @State private var categoryID = ""
    @State private var entries: [Entry] = []
    @State private var keyword = ""
    @State private var searchedKeyword = ""
    @State private var page = 1
    @State private var hasMore = false
    @State private var loading = false
    @State private var error: String?
    @State private var requestID = UUID()
    @State private var retryPage = 1

    private struct Entry: Identifiable {
        let option: FormOption
        let description: String
        let number: String
        var id: String { option.id }
    }

    var body: some View {
        StackNavigation {
            List {
                if !categories.isEmpty {
                    Picker("设备分类", selection: $categoryID) {
                        ForEach(categories) { Text($0.name).tag($0.id) }
                    }
                    HStack(spacing: 6) {
                        TextField("搜索故障名称", text: $keyword)
                            .submitLabel(.search)
                            .onSubmit { searchedKeyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines) }
                        if !keyword.isEmpty {
                            Button {
                                keyword = ""
                                searchedKeyword = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 32, height: 32)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清除搜索")
                        }
                    }
                }
                if loading && entries.isEmpty {
                    ProgressView("正在读取故障库")
                } else if let error, entries.isEmpty {
                    Text(error).foregroundStyle(.secondary)
                    Button("重试") {
                        Task {
                            if categories.isEmpty { await readCategories() }
                            else { await readEntries(category: categoryID, search: searchedKeyword, page: retryPage) }
                        }
                    }
                } else if entries.isEmpty {
                    Text("暂无故障条目").foregroundStyle(.secondary)
                }
                ForEach(entries) { entry in
                    Button {
                        onPick(entry.option)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(entry.option.name).foregroundStyle(.primary)
                                Spacer()
                                if entry.id == selectedID { Image(systemName: "checkmark") }
                            }
                            if !entry.number.isEmpty { Text(entry.number).font(.caption).foregroundStyle(.secondary) }
                            if !entry.description.isEmpty {
                                Text(entry.description).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if hasMore {
                    if loading && !entries.isEmpty {
                        ProgressView().frame(maxWidth: .infinity)
                    } else if let error, !entries.isEmpty {
                        Text(error).font(.footnote).foregroundStyle(.secondary)
                        Button("重试加载") {
                            Task { await readEntries(category: categoryID, search: searchedKeyword, page: retryPage) }
                        }
                    } else {
                        Button("加载更多") {
                            Task { await readEntries(category: categoryID, search: searchedKeyword, page: page + 1) }
                        }
                        .disabled(loading)
                    }
                }
            }
            .hideScrollBackground()
            .background(C.bg)
            .softScrollEdges(.vertical)
            .dismissKeyboardOnDrag()
            .navigationTitle("故障库")
            .navigationBarTitleDisplayMode(.inline)
            .keyboardDoneToolbar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            }
            .task { await readCategories() }
            .task(id: [categoryID, searchedKeyword]) {
                guard !categoryID.isEmpty else { return }
                entries = []
                page = 1
                hasMore = false
                await readEntries(category: categoryID, search: searchedKeyword, page: 1)
            }
        }
    }

    private func readCategories() async {
        loading = true
        error = nil
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_Equipment/equipment/equipmentClass/getEquipmentClassForSelect.do")
            try Task.checkCancellation()
            let root = Net.dict(raw)
            guard let rows = Net.objectRows(root["result"] ?? raw) else {
                throw APIError.message(Net.message(raw, fallback: "后台未返回设备分类"))
            }
            categories = rows.compactMap {
                let id = Net.str($0, "id")
                let name = Net.str($0, "text")
                return id.isEmpty || name.isEmpty ? nil : FormOption(id: id, name: name)
            }
            if let first = categories.first?.id {
                categoryID = first
            } else {
                categoryID = ""
                loading = false
            }
        } catch {
            loading = false
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func readEntries(category: String, search: String, page requestedPage: Int) async {
        let id = UUID()
        requestID = id
        retryPage = requestedPage
        loading = true
        error = nil
        defer { if requestID == id { loading = false } }
        do {
            let raw = try await Net.shared.query("SIPAIIS_Equipment/maintenance/faultLibrary/getList.do",
                ["page": String(requestedPage), "rows": "100", "sort": "unit_id", "order": "asc",
                 "pid": category, "search_name": search])
            try Task.checkCancellation()
            guard requestID == id, category == categoryID, search == searchedKeyword else { return }
            let root = Net.dict(raw)
            let payload = Net.dict(root["result"] ?? raw)
            guard let rows = Net.objectRows(payload["rows"]) else {
                throw APIError.message(Net.message(raw, fallback: "后台未返回故障条目"))
            }
            var ids = Set(requestedPage == 1 ? [] : entries.map(\.id))
            let received: [Entry] = rows.compactMap {
                let id = Net.str($0, "id")
                let name = Net.str($0, "faultName")
                guard !id.isEmpty, !name.isEmpty, ids.insert(id).inserted else { return nil }
                return Entry(option: FormOption(id: id, name: name), description: Net.str($0, "faultDescribe"),
                             number: Net.str($0, "faultNumber"))
            }
            if requestedPage == 1 { entries = received }
            else { entries.append(contentsOf: received) }
            page = requestedPage
            let total = Int(Net.str(payload, "total"))
            hasMore = !received.isEmpty && (total.map { requestedPage * 100 < $0 } ?? (rows.count == 100))
        } catch {
            if !Task.isCancelled, requestID == id { self.error = error.localizedDescription }
        }
    }
}
