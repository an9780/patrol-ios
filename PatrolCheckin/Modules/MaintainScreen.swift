import SwiftUI

// MARK: - 维保列表（严格照 res/layout/item_maintenance.xml 还原）

@MainActor
final class MaintainStore: ObservableObject {
    @Published var rows: [GenericRow] = []
    @Published var loading = false
    @Published private(set) var loadingMore = false
    @Published var error: String?
    @Published private(set) var lastFailedWasNextPage = false
    @Published private(set) var hasMore = false
    @Published private(set) var updatedAt: Date?
    private var page = 0
    private let pageSize = 20
    private var requestNumber = 0
    private var lastFilter = ""

    private struct CacheEntry {
        let rows: [GenericRow]
        let hasMore: Bool
        let updatedAt: Date
    }

    private static var sharedCache: [String: CacheEntry] = [:]
    private static var diskKeysByUnit: [String: Set<String>] = [:]

    static func clearCache() {
        let ns = DiskSWRCache.currentNamespace()
        for keys in diskKeysByUnit.values {
            for dKey in keys {
                DiskSWRCache.shared.remove(namespace: ns, key: dKey)
            }
        }
        diskKeysByUnit.removeAll()
        sharedCache.removeAll()
    }

    static func invalidateUnitCache(_ unit: String) {
        let prefix = "\(Net.server)|\(Net.shared.userid)|\(unit)|"
        sharedCache = sharedCache.filter { !$0.key.hasPrefix(prefix) }
        if let keys = diskKeysByUnit.removeValue(forKey: unit) {
            let ns = DiskSWRCache.currentNamespace()
            for dKey in keys {
                DiskSWRCache.shared.remove(namespace: ns, key: dKey)
            }
        }
    }

    private static func cacheKey(for filterKey: String) -> String {
        "\(Net.server)|\(Net.shared.userid)|\(filterKey)"
    }

    private static let dateFormatter: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "Asia/Shanghai")
        format.dateFormat = "yyyy-MM-dd"
        return format
    }()

    /// 切换状态页签或重进页面时同步命中内存缓存，避免无谓闪现骨架屏或 1 帧空态
    func prepareFilter(unit: String, start: Date, end: Date, status: String) {
        let format = Self.dateFormatter
        let filterKey = "\(unit)|\(format.string(from: start))|\(format.string(from: end))|\(status)"
        guard filterKey != lastFilter || (rows.isEmpty && updatedAt == nil && error == nil && !loading) else { return }
        requestNumber += 1
        loadingMore = false
        lastFilter = filterKey
        page = 0
        hasMore = false
        error = nil
        lastFailedWasNextPage = false
        if let cached = Self.sharedCache[Self.cacheKey(for: filterKey)] {
            rows = cached.rows
            updatedAt = cached.updatedAt
            hasMore = cached.hasMore
            page = cached.rows.isEmpty ? 0 : 1
            loading = false
        } else {
            rows = []
            updatedAt = nil
            loading = true
        }
    }

    func isCacheFresh(unit: String, start: Date, end: Date, status: String, maxAge: TimeInterval = 45) -> Bool {
        let format = Self.dateFormatter
        let filterKey = "\(unit)|\(format.string(from: start))|\(format.string(from: end))|\(status)"
        guard let cached = Self.sharedCache[Self.cacheKey(for: filterKey)] else { return false }
        return Date().timeIntervalSince(cached.updatedAt) <= maxAge
    }

    private static func diskKey(for filterKey: String) -> String {
        "maintain_list_v1|\(filterKey)"
    }

    func load(unit: String, start: Date, end: Date, status: String, nextPage: Bool = false, force: Bool = false) async {
        guard DateRangeBar.calendar.compare(start, to: end, toGranularity: .day) != .orderedDescending else {
            error = "开始日期不能晚于结束日期"
            loading = false
            return
        }
        let format = Self.dateFormatter
        let from = format.string(from: start)
        let through = format.string(from: end)
        let filterKey = "\(unit)|\(from)|\(through)|\(status)"
        if nextPage {
            guard filterKey == lastFilter, !loading, hasMore else { return }
        }
        if filterKey != lastFilter {
            prepareFilter(unit: unit, start: start, end: end, status: status)
        }
        let requestedPage = nextPage ? page + 1 : 1
        requestNumber += 1
        let request = requestNumber
        loading = true
        loadingMore = nextPage
        error = nil
        lastFailedWasNextPage = false
        defer {
            if requestNumber == request {
                loading = false
                loadingMore = false
            }
        }
        let ns = DiskSWRCache.currentNamespace()
        let dKey = Self.diskKey(for: filterKey)
        if !nextPage && rows.isEmpty {
            if let hit = await DiskSWRCache.shared.loadRawData(namespace: ns, key: dKey, freshTTL: 45, maxStaleTTL: 24 * 3600) {
                let pageSize = self.pageSize
                let rawData = hit.value
                let decoded: (rows: [GenericRow], hasMore: Bool)? = await Task.detached(priority: .userInitiated) {
                    guard let obj = try? JSONSerialization.jsonObject(with: rawData) else { return nil }
                    let root = Net.dict(obj)
                    let result = Net.dict(root["result"])
                    guard let rawRows = Net.objectRows(root["rows"] ?? result["rows"] ?? obj) else { return nil }
                    let mapped = rawRows.enumerated().map { GenericRow.from($0.element, index: $0.offset) }
                    let total = max(Net.int(root, "total"), Net.int(result, "total"))
                    let more = !mapped.isEmpty && (total > 0 ? pageSize < total : mapped.count == pageSize)
                    return (mapped, more)
                }.value
                if requestNumber == request, rows.isEmpty, let decoded {
                    rows = decoded.rows
                    updatedAt = hit.savedAt
                    page = decoded.rows.isEmpty ? 0 : 1
                    hasMore = decoded.hasMore
                    Self.sharedCache[Self.cacheKey(for: filterKey)] = CacheEntry(rows: decoded.rows, hasMore: decoded.hasMore, updatedAt: hit.savedAt)
                    Self.diskKeysByUnit[unit, default: []].insert(dKey)
                    if !force && hit.isFresh {
                        return
                    }
                }
            }
        }
        do {
            var fields = ["page": String(requestedPage), "rows": String(pageSize), "sort": "insdt", "order": "desc",
                          "companyid": unit, "begin_time": from,
                          "end_time": through]
            if !status.isEmpty { fields["status"] = status }
            let raw = try await Net.shared.getQuery("SIPAIIS_Equipment/maintenance/getListMaintenance.do", fields)
            try Task.checkCancellation()
            guard requestNumber == request else { return }
            let baseOffset = (requestedPage - 1) * pageSize
            let pageSize = self.pageSize
            let parsed: (incoming: [GenericRow], nextHasMore: Bool)? = await Task.detached(priority: .userInitiated) {
                let root = Net.dict(raw)
                let result = Net.dict(root["result"])
                let records = root["rows"] ?? result["rows"] ?? raw
                guard let rawRows = Net.objectRows(records) else { return nil }
                let incoming = rawRows.enumerated().map { GenericRow.from($0.element, index: baseOffset + $0.offset) }
                let total = max(Net.int(root, "total"), Net.int(result, "total"))
                let nextHasMore = !incoming.isEmpty && (total > 0 ? requestedPage * pageSize < total : incoming.count == pageSize)
                return (incoming, nextHasMore)
            }.value
            try Task.checkCancellation()
            guard requestNumber == request else { return }
            guard let parsed else {
                throw APIError.message(Net.message(raw, fallback: "未获取到维保工单"))
            }
            let incoming = parsed.incoming
            let nextHasMore = parsed.nextHasMore
            if nextPage {
                var seen = Set(rows.map(\.id))
                rows.append(contentsOf: incoming.filter { seen.insert($0.id).inserted })
            } else {
                var seen = Set<String>()
                let unique = incoming.filter { seen.insert($0.id).inserted }
                let now = Date()
                rows = unique
                updatedAt = now
                if Self.sharedCache.count >= 24 {
                    if let oldest = Self.sharedCache.min(by: { $0.value.updatedAt < $1.value.updatedAt })?.key {
                        Self.sharedCache.removeValue(forKey: oldest)
                    }
                }
                Self.sharedCache[Self.cacheKey(for: filterKey)] = CacheEntry(rows: unique, hasMore: nextHasMore, updatedAt: now)
                Self.diskKeysByUnit[unit, default: []].insert(dKey)
                Task.detached(priority: .utility) {
                    if JSONSerialization.isValidJSONObject(raw),
                       let data = try? JSONSerialization.data(withJSONObject: raw) {
                        DiskSWRCache.shared.saveRawData(data, namespace: ns, key: dKey)
                    }
                }
            }
            page = requestedPage
            hasMore = nextHasMore
        } catch {
            if requestNumber == request && !Task.isCancelled && !(error is CancellationError) {
                self.error = error.localizedDescription
                self.lastFailedWasNextPage = nextPage
            }
        }
    }
}

struct MaintainScreen: View {
    @EnvironmentObject var app: AppState
    @StateObject private var store = MaintainStore()
    @ObservedObject private var userDirectory = UserDirectoryCache.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var status = ""
    @State private var start = DateRangeBar.calendar.dateInterval(of: .month, for: Date())?.start ?? Date()
    @State private var end = Date()
    @State private var lastLoadedTaskKey = ""
    @State private var lastRevisionKey = ""
    @State private var isVisible = false
    @State private var selectedOrder: GenericRow?
    @State private var showUnitPicker = false

    @ViewBuilder
    private var unitSwitchControl: some View {
        let pillLabel = HeaderGlassPill(subtlePillOnLegacy: true) {
            HStack(spacing: 3) {
                Text(app.unitName)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .frame(maxWidth: 84, alignment: .trailing)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .fixedSize()
                    .accessibilityHidden(true)
            }
            .foregroundColor(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .frame(minHeight: 44)

        if app.orgUnits.count > 6 || app.plants.count > 6 {
            Button {
                Haptics.selection()
                showUnitPicker = true
            } label: {
                pillLabel
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.95))
            .accessibilityLabel("切换厂区")
            .accessibilityValue(app.unitName)
        } else {
            Menu {
                ForEach(app.orgUnits) { node in
                    Button {
                        if app.unit != node.id {
                            Haptics.selection()
                            app.unit = node.id
                        }
                    } label: {
                        let indent = String(repeating: "　", count: min(node.depth, 3))
                        let prefix = node.isAggregate ? "[\(node.levelBadge)] " : ""
                        let label = "\(indent)\(prefix)\(node.name)"
                        if app.unit == node.id { Label(label, systemImage: "checkmark") }
                        else { Text(label) }
                    }
                }
            } label: {
                pillLabel
            }
            .accessibilityLabel("切换厂区")
            .accessibilityValue(app.unitName)
        }
    }

    private func reload(nextPage: Bool = false, force: Bool = false) async {
        await store.load(unit: app.unit, start: start, end: end, status: status, nextPage: nextPage, force: force)
        userDirectory.learn(from: store.rows.map(\.raw))
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(
                title: "保养工单",
                trailing: app.orgUnits.count > 1 ? AnyView(unitSwitchControl) : nil,
                back: { dismiss() }
            )

            VStack(spacing: 4) {
                DateRangeBar(start: $start, end: $end)
                Group {
                    if !AppDesignSystem.usesLegacyIOS15Fallbacks {
                        Picker("工单状态", selection: $status) {
                            Text("全部").tag("")
                            Text("已开始").tag("1")
                            Text("处理中").tag("2")
                            Text("已完成").tag("3")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(height: 32)
                        .fixedSize(horizontal: false, vertical: true)
                    } else {
                        let statusItems: [(tag: String, title: String)] = [("", "全部"), ("1", "已开始"), ("2", "处理中"), ("3", "已完成")]
                        HStack(spacing: 2) {
                            ForEach(statusItems, id: \.tag) { item in
                                let selected = (status == item.tag)
                                Button {
                                    guard status != item.tag else { return }
                                    status = item.tag
                                } label: {
                                    Text(item.title)
                                        .font(.system(size: 13.5, weight: selected ? .semibold : .medium))
                                        .foregroundStyle(selected ? C.text : C.sub)
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity, minHeight: 30)
                                        .background {
                                            if selected {
                                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                                    .fill(colorScheme == .dark ? Color(hex: 0x3A3A3C) : C.surface)
                                                    .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.28 : 0.10), radius: 2, x: 0, y: 1)
                                            }
                                        }
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(selected ? [.isSelected] : [])
                            }
                        }
                        .padding(2)
                        .frame(height: 34)
                        .background(Color(UIColor.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .animation(.easeInOut(duration: 0.16), value: status)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
                .onChange(of: status) { newStatus in
                    Haptics.selection()
                    store.prepareFilter(unit: app.unit, start: start, end: end, status: newStatus)
                }
            }
            .background(C.bg)
            .zIndex(10)

            if let error = store.error, !store.rows.isEmpty, !store.lastFailedWasNextPage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundColor(C.dangerRed)
                    Text(error).font(.footnote).foregroundColor(C.dangerRed)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("重试") { Task { await reload(nextPage: false, force: true) } }
                        .font(.footnote.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundColor(C.barAccent)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(C.dangerRed.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, 12)
                .padding(.top, 4)
            }

            let showInitialLoading = (store.loading || store.updatedAt == nil) && store.rows.isEmpty && store.error == nil
            PullRefreshScrollView(updatedAt: store.updatedAt,
                                  centerShortContent: !showInitialLoading && store.rows.isEmpty,
                                  refresh: { await reload(force: true) }) {
                if showInitialLoading {
                    WorkOrderSkeletonList()
                } else if store.rows.isEmpty {
                    EmptyHint(
                        text: store.error ?? "暂无保养工单",
                        isError: store.error != nil,
                        actionTitle: store.error != nil ? "重新加载" : nil,
                        action: store.error != nil ? { Task { await reload(force: true) } } : nil
                    )
                } else {
                    LazyVStack(spacing: 10) {
                        ForEach(store.rows) { r in
                            Button {
                                selectedOrder = r
                            } label: {
                                maintainCard(r)
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                            .onAppear {
                                if store.hasMore && !store.loading && store.error == nil && r.id == store.rows.last?.id {
                                    Task { await reload(nextPage: true) }
                                }
                            }
                        }
                        ListPaginationFooter(
                            loadingMore: store.loadingMore,
                            hasMore: store.hasMore,
                            error: store.lastFailedWasNextPage ? store.error : nil,
                            count: store.rows.count,
                            onLoadMore: { Task { await reload(nextPage: true) } }
                        )
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .sheet(isPresented: $showUnitPicker) {
            OrgUnitPickerSheet(
                orgUnits: app.orgUnits,
                plants: app.plants,
                selectedUnitID: app.unit
            ) { nextID in
                if app.unit != nextID {
                    app.unit = nextID
                }
            }
        }
        .push(item: $selectedOrder) { order in
            MaintainDetailScreen(order: order)
                .environmentObject(app)
        }
        .onAppear {
            isVisible = true
            store.prepareFilter(unit: app.unit, start: start, end: end, status: status)
        }
        .onDisappear {
            isVisible = false
        }
        .task(id: "\(app.unit)|\(start.timeIntervalSince1970)|\(end.timeIntervalSince1970)|\(status)|\(app.foregroundRefresh)|\(app.maintainRevision)|\(isVisible)") {
            guard isVisible else { return }
            Task { await userDirectory.ensureLoaded() }
            let revKey = "\(app.foregroundRefresh)|\(app.maintainRevision)"
            let key = "\(app.unit)|\(start.timeIntervalSince1970)|\(end.timeIntervalSince1970)|\(status)|\(revKey)"
            if store.updatedAt != nil && store.error == nil && lastLoadedTaskKey == key { return }
            let fgChanged = !lastRevisionKey.isEmpty && lastRevisionKey.split(separator: "|").first.map(String.init) != String(app.foregroundRefresh)
            let revisionChanged = !lastRevisionKey.isEmpty && lastRevisionKey != revKey
            if fgChanged {
                MaintainStore.clearCache()
            } else if revisionChanged {
                MaintainStore.invalidateUnitCache(app.unit)
            }
            store.prepareFilter(unit: app.unit, start: start, end: end, status: status)
            // 仅在非前台/修订强制刷新且命中 45s 热缓存时直接秒出，避免反复切换状态标签重复打接口
            if !revisionChanged && store.isCacheFresh(unit: app.unit, start: start, end: end, status: status, maxAge: 45) {
                lastLoadedTaskKey = key
                lastRevisionKey = revKey
                return
            }
            await reload(force: revisionChanged)
            if !Task.isCancelled && store.error == nil {
                lastLoadedTaskKey = key
                lastRevisionKey = revKey
            }
        }
    }

    private func maintainCard(_ row: GenericRow) -> some View {
        let meta = MaintainOrderMeta(order: row, fallbackPlant: app.unitName, userDirectory: userDirectory.namesByID)
        let badgeColor = statusColor(meta.statusCode)
        let issuerInfo = WorkOrderIssuerInfo(person: meta.issuer, time: meta.issuedAt)
        let primaryTitle = meta.orderTitle.isEmpty ? meta.plantName : meta.orderTitle
        let showPlantSubtitle = !meta.plantName.isEmpty && meta.plantName != primaryTitle && (app.orgUnits.count > 1 || app.isAggregateUnit)
        let waitDuration: String = (meta.statusCode != "3" && !meta.issuedAt.isEmpty) ? WorkOrderIssuerInfo.elapsedDurationText(from: meta.issuedAt) : ""
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Text(primaryTitle)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(C.text)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                StatusPill(text: meta.statusText, color: badgeColor)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 3)
                    .accessibilityHidden(true)
            }
            if !meta.monthText.isEmpty {
                HStack(spacing: 6) {
                    StatusPill(text: meta.monthText, color: C.barAccent)
                    Spacer(minLength: 0)
                }
            }
            if showPlantSubtitle || !meta.assignee.isEmpty || !waitDuration.isEmpty {
                HStack(spacing: 8) {
                    if showPlantSubtitle {
                        Text(meta.plantName)
                            .font(.caption)
                            .foregroundStyle(C.sub)
                            .lineLimit(1)
                    }
                    if !meta.assignee.isEmpty {
                        Text("负责：\(meta.assignee)")
                            .font(.caption)
                            .foregroundStyle(C.sub)
                            .lineLimit(1)
                    }
                    if !waitDuration.isEmpty {
                        Text("已等 \(waitDuration)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(C.sub)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    Spacer(minLength: 0)
                }
            }
            if !meta.planWindow.isEmpty || !meta.orderNo.isEmpty {
                HStack(spacing: 8) {
                    if !meta.planWindow.isEmpty {
                        Text(meta.planWindow)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(C.sub)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if !meta.orderNo.isEmpty {
                        Text(meta.orderNo)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(C.sub)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .layoutPriority(1)
                    }
                }
            }
            if !issuerInfo.isEmpty {
                Divider()
                WorkOrderIssuerLine(label: "下发", info: issuerInfo)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .elevatedCard(cornerRadius: 14, shadowRadius: 5)
        .accessibilityElement(children: .combine)
    }

    private func statusColor(_ s: String) -> Color {
        switch s {
        case "1": return C.barAccent
        case "2": return C.warnOrange
        case "3": return C.okGreen
        default:  return .secondary
        }
    }
}
