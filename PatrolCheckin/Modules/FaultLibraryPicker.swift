import SwiftUI
import UIKit

struct FaultLibraryPicker: View {
    let selectedID: String?
    let onPick: (FormOption) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var categories: [FormOption] = []
    @State private var categoryID = ""
    @State private var entries: [Entry] = []
    @State private var keyword = ""
    @State private var searchedKeyword = ""
    @State private var searchNonce = 0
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
        StackNavigation(lightStatusBar: false) {
            VStack(spacing: 0) {
                if !categories.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        TextField("搜索故障名称", text: $keyword)
                            .font(.subheadline)
                            .disableAutocorrection(true)
                            .submitLabel(.search)
                            .onSubmit { triggerSearch() }
                        if !keyword.isEmpty {
                            Button {
                                keyword = ""
                                searchedKeyword = ""
                                searchNonce &+= 1
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 32, height: 32)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清除搜索")
                        }
                        Button("搜索") { triggerSearch() }
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(C.barAccent)
                            .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 38)
                    .adaptiveSearchField()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }

                List {
                    if !categories.isEmpty {
                        Section("设备分类") {
                            Picker("设备分类", selection: $categoryID) {
                                ForEach(categories) { Text($0.name).tag($0.id) }
                            }
                            .onChange(of: categoryID) { _ in Haptics.selection() }
                        }
                        .listRowBackground(C.surface)
                    }

                    Section(entries.isEmpty ? "" : "故障条目") {
                        if loading && entries.isEmpty {
                            HStack {
                                Spacer()
                                ProgressView("正在读取故障库…")
                                    .font(.footnote)
                                Spacer()
                            }
                            .padding(.vertical, 16)
                        } else if let error, entries.isEmpty {
                            EmptyHint(
                                text: error,
                                systemImage: "exclamationmark.triangle",
                                isError: true,
                                actionTitle: "重试",
                                action: {
                                    Task {
                                        if categories.isEmpty { await readCategories() }
                                        else { await readEntries(category: categoryID, search: searchedKeyword, page: retryPage) }
                                    }
                                }
                            )
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                        } else if entries.isEmpty {
                            EmptyHint(
                                text: searchedKeyword.isEmpty ? "暂无故障条目" : "未找到包含「\(searchedKeyword)」的故障条目",
                                systemImage: "wrench.and.screwdriver",
                                actionTitle: searchedKeyword.isEmpty ? nil : "清除搜索",
                                action: searchedKeyword.isEmpty ? nil : {
                                    keyword = ""
                                    searchedKeyword = ""
                                    searchNonce &+= 1
                                }
                            )
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                        }
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                            let isSelected = entry.id == selectedID
                            Button {
                                Haptics.selection()
                                onPick(entry.option)
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 8) {
                                        Text(entry.option.name)
                                            .font(.body)
                                            .foregroundStyle(.primary)
                                            .multilineTextAlignment(.leading)
                                        Spacer()
                                        if isSelected {
                                            Image(systemName: "checkmark")
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(C.barAccent)
                                        }
                                    }
                                    if !entry.number.isEmpty {
                                        Text(entry.number)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                    if !entry.description.isEmpty {
                                        Text(entry.description)
                                            .font(.footnote)
                                            .foregroundStyle(.secondary)
                                            .multilineTextAlignment(.leading)
                                    }
                                }
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                            }
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                            .onAppear {
                                if hasMore && !loading && error == nil && index >= entries.count - 3 {
                                    Task { await readEntries(category: categoryID, search: searchedKeyword, page: page + 1) }
                                }
                            }
                        }
                    }
                    .listRowBackground(C.surface)

                    if !entries.isEmpty {
                        ListPaginationFooter(
                            loadingMore: loading && !entries.isEmpty,
                            hasMore: hasMore,
                            error: error,
                            count: entries.count,
                            itemUnit: "条故障",
                            onLoadMore: {
                                Task { await readEntries(category: categoryID, search: searchedKeyword, page: error == nil ? page + 1 : retryPage) }
                            }
                        )
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                }
                .listStyle(.insetGrouped)
                .hideScrollBackground()
                .background(C.bg)
                .softScrollEdges(.vertical)
                .dismissKeyboardOnDrag()
            }
            .background(C.bg)
            .navigationTitle("故障库")
            .navigationBarTitleDisplayMode(.inline)
            .keyboardDoneToolbar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            }
            .task { await readCategories() }
            .task(id: "\(categoryID)|\(searchedKeyword)|\(searchNonce)") {
                guard !categoryID.isEmpty else { return }
                entries = []
                page = 1
                hasMore = false
                await readEntries(category: categoryID, search: searchedKeyword, page: 1)
            }
        }
    }

    private func triggerSearch() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        searchedKeyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        searchNonce &+= 1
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
                throw APIError.message(Net.message(raw, fallback: "未获取到设备分类"))
            }
            categories = rows.compactMap {
                let id = Net.str($0, "id")
                let name = Net.str($0, "text")
                return id.isEmpty || name.isEmpty ? nil : FormOption(id: id, name: name)
            }
            if let first = categories.first?.id {
                let unchanged = (categoryID == first)
                categoryID = first
                if unchanged {
                    await readEntries(category: first, search: searchedKeyword, page: 1)
                }
            } else {
                categoryID = ""
                loading = false
            }
        } catch {
            loading = false
            if !Task.isCancelled && !(error is CancellationError) { self.error = error.localizedDescription }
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
                throw APIError.message(Net.message(raw, fallback: "未获取到故障条目"))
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
            let total = Net.int(payload, "total")
            hasMore = !received.isEmpty && (total > 0 ? requestedPage * 100 < total : rows.count == 100)
        } catch {
            if !Task.isCancelled && !(error is CancellationError), requestID == id { self.error = error.localizedDescription }
        }
    }
}
