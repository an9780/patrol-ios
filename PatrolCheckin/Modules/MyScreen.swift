import SwiftUI

// MARK: - 我的（照 res/layout/fragment_fifth.xml 还原）

struct MyScreen: View {
    var isTabActive: Bool = true
    @EnvironmentObject var app: AppState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @AppStorage("alarmSoundEnabled") private var voiceOn = true
    @AppStorage("appAppearanceMode") private var appearanceModeRaw = 0
    @State private var activeAlert: ActiveAlert?
    @State private var clearingCache = false
    @State private var cacheSizeText = "计算中…"
    @State private var cacheSizeTask: Task<Void, Never>?
    @State private var lastCacheScanAt: Date?

    private enum ActiveAlert: Identifiable {
        case clearCache
        case logout
        var id: Self { self }
    }

    private var displayName: String {
        app.caption.isEmpty ? app.user : app.caption
    }

    private var avatarInitial: String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "" }
        return String(first).uppercased()
    }

    var body: some View {
        let isCompactH = verticalSizeClass == .compact
        return ZStack(alignment: .top) {
            if colorScheme == .dark {
                C.bg.ignoresSafeArea()
                VStack(spacing: 0) {
                    LinearGradient(
                        colors: [Color(hex: 0x1A1E2B), C.bg],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 180)
                    Spacer(minLength: 0)
                }
                .ignoresSafeArea(edges: .top)
                .allowsHitTesting(false)
            } else {
                C.bg.ignoresSafeArea(.container, edges: .bottom)
                VStack(spacing: 0) {
                    C.headerTop.frame(height: isCompactH ? 260 : 380)
                    Spacer(minLength: 0)
                }
                .ignoresSafeArea(edges: .top)
                .allowsHitTesting(false)
            }
            ScrollView {
                VStack(spacing: 0) {
                    heroHeader(isCompactH: isCompactH)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background { HeaderArtwork(asset: "moudle_fifth_fg_bg", bottomFadeStart: 0.78) }

                    VStack(spacing: 12) {
                        profileStatsCard
                            .padding(.top, colorScheme == .dark ? 0 : -14)

                        VStack(spacing: 0) {
                            menuRow("关于软件", systemName: "info.circle.fill", accent: C.barAccent, showArrow: true) {
                                app.pushRoot(.about)
                            }
                            rowDivider
                            menuRow("知识库", systemName: "book.closed.fill", accent: C.barAccent, showArrow: true) {
                                app.pushRoot(.knowledge)
                            }
                            rowDivider
                            MyDataAnomalyMenuRow(
                                plantID: app.isMultiPlantLeader ? nil : (app.plants.first?.id ?? (app.unit.isEmpty ? nil : app.unit))
                            ) {
                                app.pushRoot(.dataAnomaly)
                            }
                            rowDivider
                            menuRow("修改密码", systemName: "key.fill", accent: C.barAccent, showArrow: true) {
                                app.pushRoot(.changePwd)
                            }
                            rowDivider
                            appearanceRow
                            rowDivider
                            alarmSoundRow
                            rowDivider
                            cacheRow
                        }
                        .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)

                        Button {
                            activeAlert = .logout
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "rectangle.portrait.and.arrow.right")
                                    .font(.subheadline.weight(.semibold))
                                Text("退出登录")
                                    .font(.headline)
                            }
                            .foregroundStyle(C.dangerRed)
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                        .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)

                        Spacer(minLength: 24)
                    }
                    .padding(.horizontal, 12)
                    .background(colorScheme == .dark ? Color.clear : C.bg)
                    .zIndex(1)
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if colorScheme != .dark {
                    C.headerTop
                        .frame(height: 1)
                        .background(C.headerTop.ignoresSafeArea(edges: .top))
                } else if !AppDesignSystem.usesLiquidGlass {
                    Color(hex: 0x1A1E2B).opacity(0.92)
                        .frame(height: 1)
                        .background(Color(hex: 0x1A1E2B).opacity(0.92).ignoresSafeArea(edges: .top))
                }
            }
            .softScrollEdges(colorScheme == .dark ? .vertical : .bottom)
        }
        .hideSystemNavBar()
        .onAppear {
            if isTabActive { refreshCacheSize() }
        }
        .onChange(of: isTabActive) { active in
            if active {
                refreshCacheSize()
            } else {
                cacheSizeTask?.cancel()
                cacheSizeTask = nil
            }
        }
        .onDisappear {
            cacheSizeTask?.cancel()
            cacheSizeTask = nil
        }
        .alert(item: $activeAlert) { alert in
            switch alert {
            case .clearCache:
                return Alert(
                    title: Text("清理缓存"),
                    message: Text("将清理本地临时缓存、非收藏附件与动检录像缓存，不会退出登录、清除知识库离线收藏、监控收藏或数据异常报告档案。"),
                    primaryButton: .destructive(Text("立即清理")) { clearLocalCache() },
                    secondaryButton: .cancel(Text("取消"))
                )
            case .logout:
                return Alert(
                    title: Text("退出登录"),
                    message: Text("是否确认退出当前账号？"),
                    primaryButton: .destructive(Text("退出登录")) { app.logout() },
                    secondaryButton: .cancel(Text("取消"))
                )
            }
        }
    }

    private func heroHeader(isCompactH: Bool) -> some View {
        HStack(alignment: .center, spacing: 14) {
            monogramAvatar
            VStack(alignment: .leading, spacing: 6) {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(displayName)
                            .font(.title3.bold())
                            .foregroundStyle(.white)
                            .lineLimit(2)
                        if let badge = heroRoleBadge {
                            Text(badge)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.white.opacity(colorScheme == .dark ? 0.16 : 0.22), in: Capsule())
                                .overlay(Capsule().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.6))
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        Text(displayName)
                            .font(.system(size: 21, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                        if let badge = heroRoleBadge {
                            Text(badge)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.white.opacity(colorScheme == .dark ? 0.16 : 0.22), in: Capsule())
                                .overlay(Capsule().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.6))
                        }
                    }
                }
                if !app.unitName.isEmpty {
                    HStack(spacing: 5) {
                        Image(systemName: app.isAggregateUnit ? "building.2.fill" : "building.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text(app.unitName)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .foregroundStyle(Color.white.opacity(0.92))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(colorScheme == .dark ? 0.12 : 0.16), in: Capsule())
                }
            }
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 16)
        .padding(.top, isCompactH ? 10 : 16)
        .padding(.bottom, colorScheme == .dark ? (isCompactH ? 14 : 18) : (isCompactH ? 22 : 28))
    }

    private var heroRoleBadge: String? {
        if let badge = app.currentOrgUnit?.levelBadge, app.isAggregateUnit {
            return badge
        }
        if app.plants.count > 1 {
            return "管辖 \(app.plants.count) 厂"
        }
        return "厂区运维"
    }

    private var monogramAvatar: some View {
        ZStack {
            Circle()
                .fill(
                    LinearGradient(
                        colors: colorScheme == .dark
                            ? [C.bar.opacity(0.55), C.bar.opacity(0.28)]
                            : [Color.white.opacity(0.32), Color.white.opacity(0.16)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            Circle()
                .strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.30 : 0.55), lineWidth: 1.2)
            if avatarInitial.isEmpty {
                Image(systemName: "person.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.white)
            } else {
                Text(avatarInitial)
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 58, height: 58)
        .shadow(color: Color.black.opacity(0.14), radius: 6, y: 2)
        .accessibilityHidden(true)
    }

    private var formattedLastLogin: String {
        let cleaned = app.lastLogin
            .replacingOccurrences(of: "T", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned.hasPrefix("1900-") || cleaned.hasPrefix("0000-") { return "—" }
        return cleaned.count > 16 ? String(cleaned.prefix(16)) : cleaned
    }

    private var loginDurationPrimary: String {
        let raw = app.totalLoginHours.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "—" }
        if let hours = Double(raw), hours.isFinite {
            if hours >= 24 {
                let days = Int(floor(hours / 24.0))
                return "\(days) 天"
            }
            return "\(raw) 小时"
        }
        return raw
    }

    private var secondaryStatInfo: (icon: String, accent: Color, title: String, value: String, subtitle: String?)? {
        let last = formattedLastLogin
        if last != "—" {
            return ("calendar.badge.clock", C.okGreen, "上次登录", last, nil)
        }
        if app.plants.count > 1 {
            return ("building.2.fill", Color(hex: 0x6366F1), "管辖规模", "\(app.plants.count) 座厂区", app.isAggregateUnit ? "多厂区汇总权限" : "可切换全部厂区")
        }
        return nil
    }

    private var profileStatsCard: some View {
        let secondary = secondaryStatInfo
        return Group {
            if let secondary {
                if dynamicTypeSize >= .xLarge {
                    VStack(alignment: .leading, spacing: 12) {
                        profileMetricColumn(
                            icon: "clock.fill",
                            accent: C.barAccent,
                            title: "累计在线",
                            value: loginDurationPrimary,
                            subtitle: nil
                        )
                        Divider()
                        profileMetricColumn(
                            icon: secondary.icon,
                            accent: secondary.accent,
                            title: secondary.title,
                            value: secondary.value,
                            subtitle: secondary.subtitle
                        )
                    }
                } else {
                    HStack(spacing: 12) {
                        profileMetricColumn(
                            icon: "clock.fill",
                            accent: C.barAccent,
                            title: "累计在线",
                            value: loginDurationPrimary,
                            subtitle: nil,
                            compactWidth: true
                        )
                        Rectangle()
                            .fill(Color(uiColor: .separator).opacity(0.55))
                            .frame(width: 0.7, height: 34)
                        profileMetricColumn(
                            icon: secondary.icon,
                            accent: secondary.accent,
                            title: secondary.title,
                            value: secondary.value,
                            subtitle: secondary.subtitle
                        )
                    }
                }
            } else {
                HStack(spacing: 10) {
                    AdaptiveIconBadge(content: .symbol("clock.fill"), accent: C.barAccent, size: 28)
                    Text("累计在线")
                        .font(.body)
                        .foregroundStyle(C.text)
                    Spacer(minLength: 8)
                    Text(loginDurationPrimary)
                        .font(.system(.headline, design: .rounded).bold().monospacedDigit())
                        .foregroundStyle(C.barAccent)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            }
        }
        .padding(.vertical, 13)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .elevatedCard(cornerRadius: 14, shadowOpacity: 0.05, shadowRadius: 7, shadowY: 2)
    }

    private func profileMetricColumn(icon: String, accent: Color, title: String, value: String, subtitle: String?, compactWidth: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(accent)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(C.sub)
            }
            Text(value)
                .font(.system(.headline, design: .rounded).bold().monospacedDigit())
                .foregroundStyle(C.text)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(C.sub)
                    .lineLimit(1)
            }
        }
        .frame(minWidth: compactWidth ? 88 : nil, maxWidth: compactWidth ? nil : .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var appearanceRow: some View {
        let modeTitles = AppAppearanceMode.allCases.map(\.title)
        let pickerControl = MonitoringTabs(
            titles: modeTitles,
            selection: $appearanceModeRaw,
            horizontalPadding: 0,
            verticalPadding: 0,
            accessibilityTitle: "外观模式",
            backgroundColor: .clear
        )

        if dynamicTypeSize >= .xxLarge {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    AdaptiveIconBadge(content: .symbol("circle.lefthalf.filled"), accent: C.barAccent, size: 28)
                    Text("外观模式")
                        .font(.body)
                        .foregroundColor(C.text)
                }
                pickerControl
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        } else {
            HStack(spacing: 12) {
                AdaptiveIconBadge(content: .symbol("circle.lefthalf.filled"), accent: C.barAccent, size: 28)
                Text("外观模式")
                    .font(.body)
                    .foregroundColor(C.text)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                pickerControl
                    .frame(minWidth: 156, maxWidth: 184)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 52)
        }
    }

    private var alarmSoundRow: some View {
        HStack(spacing: 12) {
            AdaptiveIconBadge(content: .symbol("speaker.wave.2.fill"), accent: C.barAccent, size: 28)
            Text("报警声音")
                .font(.body)
                .foregroundColor(C.text)
                .frame(maxWidth: .infinity, alignment: .leading)
            Toggle("", isOn: $voiceOn)
                .labelsHidden()
                .tint(C.barAccent)
                .accessibilityLabel("报警声音")
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 52)
    }

    private var cacheRow: some View {
        Button {
            guard !clearingCache else { return }
            activeAlert = .clearCache
        } label: {
            HStack(spacing: 12) {
                AdaptiveIconBadge(content: .symbol("trash.fill"), accent: C.sub, size: 28)
                Text("清理缓存")
                    .font(.body)
                    .foregroundColor(C.text)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if clearingCache {
                    ProgressView()
                        .scaleEffect(0.85)
                } else {
                    Text(cacheSizeText)
                        .font(.footnote.monospacedDigit())
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(C.sub)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
        .disabled(clearingCache)
    }

    private var rowDivider: some View {
        Divider().padding(.leading, 54)
    }

    private func menuRow(_ title: String, systemName: String, accent: Color,
                         showArrow: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                AdaptiveIconBadge(content: .symbol(systemName), accent: accent, size: 28)
                Text(title)
                    .font(.body)
                    .foregroundColor(C.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if showArrow {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
    }

    private func refreshCacheSize(force: Bool = false) {
        guard !clearingCache else { return }
        if !force, let last = lastCacheScanAt, Date().timeIntervalSince(last) < 30, cacheSizeText != "计算中…" {
            return
        }
        cacheSizeTask?.cancel()
        cacheSizeTask = Task {
            let text = await Task.detached(priority: .utility) {
                let fm = FileManager.default
                var bytes = DiskSWRCache.shared.diskUsageBytes()
                    + Self.directoryByteSize(fm.temporaryDirectory)
                    + Int64(URLCache.shared.currentDiskUsage)
                if Task.isCancelled { return "" }
                if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
                    let thumbs = caches.appendingPathComponent("PatrolCameraThumbs", isDirectory: true)
                    let attachments = caches.appendingPathComponent(AttachmentMediaCache.diskFolderName, isDirectory: true)
                    let motionEvents = caches.appendingPathComponent("PatrolMotionEvents", isDirectory: true)
                    bytes += Self.directoryByteSize(thumbs)
                        + Self.directoryByteSize(attachments)
                        + Self.directoryByteSize(motionEvents)
                }
                return Self.formatByteSize(bytes)
            }.value
            guard !Task.isCancelled, !text.isEmpty else { return }
            if !clearingCache {
                cacheSizeText = text
                lastCacheScanAt = Date()
            }
        }
    }

    private func clearLocalCache() {
        guard !clearingCache else { return }
        clearingCache = true
        cacheSizeTask?.cancel()
        cacheSizeText = "清理中…"
        Task {
            // 同步清理内存缓存（保留知识库离线收藏清单与监控收藏）
            UserDirectoryCache.shared.resetForNewSession()
            HomePlantReadings.clearMemoryCache()
            DispatchStore.clearDetailCache()
            PatrolStore.clearCache()
            UserPickerScreen.clearCache()
            PointHistoryScreen.clearCompareOptionsCache()
            EquipmentSearchScreen.clearClassCache()
            EquipmentCardScreen.clearCache()
            PipelineMapScreen.clearCache()
            KnowledgeOfflineCache.clear(forServer: Net.server, userID: Net.shared.userid, preserveFavorites: true)
            MaintainStore.clearCache()
            FaultReportSectionCache.shared.clear()
            ScheduleOptionsCache.shared.clear()
            ProcessSectionStore.shared.clear()
            FaultAuditDetailCache.shared.clear()
            WorkOrderAttachmentListCache.shared.clear()
            MaintainDetailCache.shared.clear()
            ScheduleAuditScreen.clearAuditDetailCache()
            AlarmStore.clearMemoryCache()
            VideoCatalogScreen.clearSessionCaches(clearDisk: false)

            // 并行等待全部磁盘缓存落盘清理完成（保护知识库离线收藏对应附件），再统一统计剩余体积
            async let clearSWR: Void = DiskSWRCache.shared.clearAllDiskAndWait()
            async let clearThumbs: Void = VideoCatalogScreen.clearThumbnailCacheAndWait()
            async let clearAttachments: Void = AttachmentMediaCache.shared.clearAllCacheAndWait(preservePinned: true)
            async let clearMotion: Void = CameraMotionEventStore.shared.clearAllAndWait()
            async let remainingTmpBytes: Int64 = Task.detached(priority: .utility) {
                let fm = FileManager.default
                let tmp = fm.temporaryDirectory
                let now = Date()
                var remaining: Int64 = 0
                if let entries = try? fm.contentsOfDirectory(
                    at: tmp,
                    includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey]
                ) {
                    for url in entries {
                        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey])
                        // 跳过 60 秒内刚刚写入的临时文件，避免误删进行中的录屏/上传/分享文件
                        if let mod = values?.contentModificationDate,
                           abs(now.timeIntervalSince(mod)) < 60 {
                            if values?.isDirectory == true {
                                remaining += Self.directoryByteSize(url)
                            } else if let size = values?.fileSize {
                                remaining += Int64(size)
                            }
                            continue
                        }
                        try? fm.removeItem(at: url)
                    }
                }
                URLCache.shared.removeAllCachedResponses()
                struct FavDocStub: Decodable { let id: String }
                let defaults = UserDefaults.standard
                let allKeys = Array(defaults.dictionaryRepresentation().keys)
                let favPrefix = "com.patrol.checkin.kb.favorites.v1."
                let detailIndexPrefix = "com.patrol.checkin.kb.detailIndex.v1."
                var favIDsByNS: [String: Set<String>] = [:]
                var preservedDetailKeys = Set<String>()
                for key in allKeys where key.hasPrefix(favPrefix) {
                    let ns = String(key.dropFirst(favPrefix.count))
                    if let data = defaults.data(forKey: key),
                       let favDocs = try? JSONDecoder().decode([FavDocStub].self, from: data) {
                        let ids = Set(favDocs.map(\.id).filter { !$0.isEmpty })
                        favIDsByNS[ns] = ids
                        for id in ids {
                            preservedDetailKeys.insert("com.patrol.checkin.kb.detail.v1.\(ns).\(id)")
                        }
                    }
                }
                let kbCachePrefixes = [
                    "com.patrol.checkin.kb.tree.v1.",
                    "com.patrol.checkin.kb.docs.v1.",
                    "com.patrol.checkin.kb.detail.v1."
                ]
                for key in allKeys {
                    if key.hasPrefix(detailIndexPrefix) {
                        let ns = String(key.dropFirst(detailIndexPrefix.count))
                        let favs = favIDsByNS[ns] ?? []
                        if favs.isEmpty {
                            defaults.removeObject(forKey: key)
                        } else if let existing = defaults.stringArray(forKey: key) {
                            let kept = existing.filter { favs.contains($0) }
                            if kept.isEmpty {
                                defaults.removeObject(forKey: key)
                            } else {
                                defaults.set(kept, forKey: key)
                            }
                        }
                        continue
                    }
                    if preservedDetailKeys.contains(key) { continue }
                    if key.hasPrefix("com.patrol.checkin.homeSummary.")
                        || key.hasPrefix("com.patrol.checkin.homeReadings.")
                        || key.hasPrefix("com.patrol.checkin.aggregateOverview.")
                        || key.hasPrefix("com.patrol.checkin.userDirectory.v1.")
                        || kbCachePrefixes.contains(where: { key.hasPrefix($0) }) {
                        defaults.removeObject(forKey: key)
                    }
                }
                return remaining
            }.value

            _ = await (clearSWR, clearThumbs, clearAttachments, clearMotion)
            let tmpLeftover = await remainingTmpBytes
            let pinnedAttachmentBytes: Int64 = await Task.detached(priority: .utility) {
                let fm = FileManager.default
                guard let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else { return 0 }
                let attachments = caches.appendingPathComponent(AttachmentMediaCache.diskFolderName, isDirectory: true)
                return Self.directoryByteSize(attachments)
            }.value
            clearingCache = false
            cacheSizeText = Self.formatByteSize(tmpLeftover + pinnedAttachmentBytes)
            lastCacheScanAt = Date()
            Haptics.success()
            app.show("缓存已清理")
        }
    }

    nonisolated private static func directoryByteSize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return 0
        }
        var total: Int64 = 0
        var count = 0
        for case let fileURL as URL in enumerator {
            count += 1
            if (count & 63) == 0 && Task.isCancelled { return total }
            if let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
               values.isRegularFile == true,
               let size = values.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    nonisolated private static func formatByteSize(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(max(0, bytes)) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024 { return String(format: "%.0f KB", kb) }
        let mb = kb / 1024.0
        if mb < 1024 { return String(format: "%.1f MB", mb) }
        return String(format: "%.2f GB", mb / 1024.0)
    }
}

private struct MyDataAnomalyMenuRow: View {
    @ObservedObject private var anomalyStore = DataAnomalyStore.shared
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let plantID: String?
    let action: () -> Void

    var body: some View {
        let count = anomalyStore.effectiveCount(forMonth: anomalyStore.currentMonthKey, plantID: plantID)
        Button {
            Haptics.selection()
            action()
        } label: {
            HStack(spacing: 12) {
                AdaptiveIconBadge(content: .symbol("waveform.path.ecg"), accent: C.barAccent, size: 28)
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("数据异常报告")
                            .font(.body)
                            .foregroundColor(C.text)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("本月 \(count) 份")
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(count > 0 ? C.barAccent : .secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text("数据异常报告")
                        .font(.body)
                        .foregroundColor(C.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("本月 \(count) 份")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(count > 0 ? C.barAccent : .secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("数据异常报告，本月 \(count) 份")
    }
}

