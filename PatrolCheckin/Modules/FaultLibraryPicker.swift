import SwiftUI
import UIKit

/// 设备分类与故障库首页 SWR 缓存（故障库与设备查询共享设备分类列表）。
@MainActor
final class FaultLibraryCache {
    static let shared = FaultLibraryCache()
    static let classesDiskKey = "equipment_classes_v1"

    private let classFreshTTL: TimeInterval = 12 * 3600
    private let classMaxStaleTTL: TimeInterval = 7 * 86400
    private let pageFreshTTL: TimeInterval = 10 * 60
    private let pageMaxStaleTTL: TimeInterval = 24 * 3600

    struct CachedPage: Codable, Equatable, Sendable {
        let entries: [FaultLibraryEntry]
        let hasMore: Bool
    }

    private init() {}

    func loadCategories() async -> DiskSWRCache.EntryResult<[FormOption]>? {
        await DiskSWRCache.shared.load(
            [FormOption].self,
            namespace: DiskSWRCache.currentNamespace(),
            key: Self.classesDiskKey,
            freshTTL: classFreshTTL,
            maxStaleTTL: classMaxStaleTTL
        )
    }

    func saveCategories(_ categories: [FormOption]) {
        guard !categories.isEmpty else { return }
        DiskSWRCache.shared.save(
            categories,
            namespace: DiskSWRCache.currentNamespace(),
            key: Self.classesDiskKey
        )
    }

    func loadPage1(category: String) async -> DiskSWRCache.EntryResult<CachedPage>? {
        guard !category.isEmpty else { return nil }
        return await DiskSWRCache.shared.load(
            CachedPage.self,
            namespace: DiskSWRCache.currentNamespace(),
            key: "fault_lib_p1|\(category)",
            freshTTL: pageFreshTTL,
            maxStaleTTL: pageMaxStaleTTL
        )
    }

    func savePage1(_ page: CachedPage, category: String) {
        guard !category.isEmpty else { return }
        DiskSWRCache.shared.save(
            page,
            namespace: DiskSWRCache.currentNamespace(),
            key: "fault_lib_p1|\(category)"
        )
    }
}

struct FaultLibraryEntry: Identifiable, Codable, Equatable, Sendable {
    let option: FormOption
    let description: String
    let number: String
    var id: String { option.id }
}

struct FaultLibraryPicker: View {
    let selectedID: String?
    let onPick: (FormOption) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var categories: [FormOption] = []
    @State private var categoryID = ""
    @State private var entries: [FaultLibraryEntry] = []
    @State private var keyword = ""
    @State private var searchedKeyword = ""
    @State private var searchNonce = 0
    @State private var page = 1
    @State private var hasMore = false
    @State private var loading = false
    @State private var error: String?
    @State private var requestID = UUID()
    @State private var retryPage = 1
    @State private var loadMoreTask: Task<Void, Never>?

    private let pageSize = 40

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
                            .onChange(of: keyword) { newValue in
                                if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !searchedKeyword.isEmpty {
                                    searchedKeyword = ""
                                    searchNonce &+= 1
                                }
                            }
                        if !keyword.isEmpty {
                            Button {
                                keyword = ""
                                searchedKeyword = ""
                                searchNonce &+= 1
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清除搜索")
                        }
                        Button("搜索") { triggerSearch() }
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(C.barAccent)
                            .frame(minHeight: 44)
                            .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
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
                            .pickerStyle(.menu)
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
                                        else { await readEntries(category: categoryID, search: searchedKeyword, page: retryPage, forceRefresh: true) }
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
                                    triggerLoadMore(targetPage: page + 1)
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
                                triggerLoadMore(targetPage: error == nil ? page + 1 : retryPage)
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
                loadMoreTask?.cancel()
                loadMoreTask = nil
                guard !categoryID.isEmpty else { return }
                page = 1
                hasMore = false
                if searchedKeyword.isEmpty,
                   let cached = await FaultLibraryCache.shared.loadPage1(category: categoryID) {
                    entries = cached.value.entries
                    hasMore = cached.value.hasMore
                    error = nil
                    if cached.isFresh {
                        loading = false
                        return
                    }
                    await readEntries(category: categoryID, search: searchedKeyword, page: 1, quiet: true)
                } else {
                    entries = []
                    await readEntries(category: categoryID, search: searchedKeyword, page: 1)
                }
            }
            .onDisappear {
                loadMoreTask?.cancel()
                loadMoreTask = nil
            }
        }
    }

    private func triggerSearch() {
        UIApplication.shared.endEditing()
        searchedKeyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        searchNonce &+= 1
    }

    private func triggerLoadMore(targetPage: Int) {
        loadMoreTask?.cancel()
        let cat = categoryID
        let q = searchedKeyword
        loadMoreTask = Task {
            await readEntries(category: cat, search: q, page: targetPage)
        }
    }

    private func readCategories() async {
        var quiet = false
        if let cached = await FaultLibraryCache.shared.loadCategories(), !cached.value.isEmpty {
            categories = cached.value
            if categoryID.isEmpty, let first = categories.first?.id {
                categoryID = first
            }
            error = nil
            if cached.isFresh {
                loading = false
                return
            }
            quiet = true
        }
        if !quiet {
            loading = true
            error = nil
        }
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_Equipment/equipment/equipmentClass/getEquipmentClassForSelect.do")
            try Task.checkCancellation()
            let root = Net.dict(raw)
            guard let rows = Net.objectRows(root["result"] ?? raw) else {
                throw APIError.message(Net.message(raw, fallback: "未获取到设备分类"))
            }
            let decoded = rows.compactMap { row -> FormOption? in
                let id = Net.str(row, "id")
                let name = Net.str(row, "text")
                return id.isEmpty || name.isEmpty ? nil : FormOption(id: id, name: name)
            }
            categories = decoded
            FaultLibraryCache.shared.saveCategories(decoded)
            if let first = categories.first?.id {
                if categoryID.isEmpty || !categories.contains(where: { $0.id == categoryID }) {
                    categoryID = first
                } else if !quiet {
                    await readEntries(category: categoryID, search: searchedKeyword, page: 1)
                }
            } else {
                categoryID = ""
                loading = false
            }
        } catch {
            if !quiet && !Task.isCancelled {
                loading = false
            }
            if !Task.isCancelled && !(error is CancellationError) && categories.isEmpty {
                self.error = error.localizedDescription
            }
        }
    }

    private func readEntries(category: String, search: String, page requestedPage: Int, quiet: Bool = false, forceRefresh: Bool = false) async {
        let id = UUID()
        requestID = id
        retryPage = requestedPage
        if !quiet {
            loading = true
            error = nil
        }
        defer { if requestID == id { loading = false } }
        do {
            let raw = try await Net.shared.query("SIPAIIS_Equipment/maintenance/faultLibrary/getList.do",
                ["page": String(requestedPage), "rows": String(pageSize), "sort": "unit_id", "order": "asc",
                 "pid": category, "search_name": search])
            try Task.checkCancellation()
            guard requestID == id, category == categoryID, search == searchedKeyword else { return }
            let root = Net.dict(raw)
            let payload = Net.dict(root["result"] ?? raw)
            guard let rows = Net.objectRows(payload["rows"]) else {
                throw APIError.message(Net.message(raw, fallback: "未获取到故障条目"))
            }
            var ids = Set(requestedPage == 1 ? [] : entries.map(\.id))
            let received: [FaultLibraryEntry] = rows.compactMap {
                let id = Net.str($0, "id")
                let name = Net.str($0, "faultName")
                guard !id.isEmpty, !name.isEmpty, ids.insert(id).inserted else { return nil }
                return FaultLibraryEntry(option: FormOption(id: id, name: name), description: Net.str($0, "faultDescribe"),
                             number: Net.str($0, "faultNumber"))
            }
            if requestedPage == 1 { entries = received }
            else { entries.append(contentsOf: received) }
            page = requestedPage
            let total = Net.int(payload, "total")
            hasMore = !received.isEmpty && (total > 0 ? requestedPage * pageSize < total : rows.count == pageSize)
            if requestedPage == 1 && search.isEmpty {
                FaultLibraryCache.shared.savePage1(
                    FaultLibraryCache.CachedPage(entries: received, hasMore: hasMore),
                    category: category
                )
            }
        } catch {
            if !Task.isCancelled && !(error is CancellationError), requestID == id {
                if !quiet || entries.isEmpty || forceRefresh {
                    self.error = error.localizedDescription
                }
            }
        }
    }
}
