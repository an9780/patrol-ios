import SwiftUI

// MARK: - 我的（照 res/layout/fragment_fifth.xml 还原）

struct MyScreen: View {
    private enum MyDestination: Identifiable {
        case about, knowledge, changePwd, aiSettings, aiHistory
        var id: Self { self }
    }

    @EnvironmentObject var app: AppState
    @ObservedObject private var aiConfig = AIConfigStore.shared
    @ObservedObject private var aiHistory = AIHistoryStore.shared
    @AppStorage("alarmSoundEnabled") private var voiceOn = true
    @AppStorage("appAppearanceMode") private var appearanceModeRaw = 0
    @State private var destination: MyDestination?
    @State private var confirmExit = false
    @State private var confirmClearCache = false
    @State private var cacheSizeText = "计算中…"

    private let titleColor = C.text
    private let lineColor = Color(uiColor: .separator)

    var body: some View {
        ZStack(alignment: .top) {
            C.bg.ignoresSafeArea(.container, edges: .bottom)
            ScrollView {
                VStack(spacing: 0) {
                    ZStack(alignment: .topLeading) {
                        Image("moudle_ic_default_man")
                            .resizable().scaledToFill()
                            .frame(width: 52, height: 52)
                            .clipShape(Circle())
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
                            .padding(.leading, 16)
                            .padding(.top, 14)
                    }
                    .frame(maxWidth: .infinity, minHeight: 84, alignment: .topLeading)
                    .background { HeaderArtwork(asset: "moudle_fifth_fg_bg") }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text(app.caption.isEmpty ? app.user : app.caption)
                                .font(.system(size: 20, weight: .bold))
                                .foregroundColor(C.text)
                            if let badge = app.currentOrgUnit?.levelBadge, app.isAggregateUnit {
                                Text(badge)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(C.bar)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(C.bar.opacity(0.14), in: Capsule())
                            }
                            if app.plants.count > 1 {
                                Text("管辖 \(app.plants.count) 厂")
                                    .font(.caption2.weight(.medium))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color(uiColor: .secondarySystemFill), in: Capsule())
                            }
                        }
                        if !app.unitName.isEmpty {
                            Label(app.unitName, systemImage: app.isAggregateUnit ? "building.2" : "building")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(C.bar)
                        }
                        Divider().padding(.vertical, 2)
                        Text("登录时长：  " + (app.totalLoginHours.isEmpty ? "—" : app.totalLoginHours + " 小时"))
                            .font(.system(size: 13))
                        Text("上次登录：  " + (app.lastLogin.isEmpty ? "—" : app.lastLogin))
                            .font(.system(size: 13))
                    }
                    .foregroundColor(C.sub)
                    .padding(.vertical, 13)
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .elevatedCard(cornerRadius: 13, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                    .padding(.horizontal, 12)
                    .padding(.top, -12)

                    VStack(spacing: 0) {
                        menuRow("关于软件", "moudle_about", showArrow: true) { destination = .about }
                        divider
                        menuRow("知识库", "moudle_doc", showArrow: true) { destination = .knowledge }
                        divider
                        Button {
                            Haptics.selection()
                            destination = .aiSettings
                        } label: {
                            HStack(spacing: 0) {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 22, height: 22)
                                    .background(
                                        LinearGradient(colors: [Color(hex: 0x3B82F6), Color(hex: 0x4F46E5)], startPoint: .topLeading, endPoint: .bottomTrailing),
                                        in: Circle()
                                    )
                                    .frame(width: 44, height: 44)
                                Text("AI 随身厂长设置")
                                    .font(.system(size: 16.5)).foregroundColor(titleColor)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text(aiConfig.statusSummary)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(aiConfig.isConfigured ? C.okGreen : C.warnOrange)
                                    .padding(.trailing, 6)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                    .padding(.trailing, 14)
                            }
                            .frame(height: 52)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                        divider
                        Button {
                            Haptics.selection()
                            destination = .aiHistory
                        } label: {
                            HStack(spacing: 0) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 22, height: 22)
                                    .background(C.infoTeal, in: Circle())
                                    .frame(width: 44, height: 44)
                                Text("AI 诊断记录")
                                    .font(.system(size: 16.5)).foregroundColor(titleColor)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text("\(aiHistory.entries.count) 条")
                                    .font(.system(size: 13).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .padding(.trailing, 6)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                    .padding(.trailing, 14)
                            }
                            .frame(height: 52)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                        divider
                        menuRow("修改密码", "moudle_switch", showArrow: true) { destination = .changePwd }
                        divider

                        HStack(spacing: 0) {
                            Image(systemName: "circle.lefthalf.filled")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 22, height: 22)
                                .background(C.bar, in: Circle())
                                .frame(width: 44, height: 44)
                            Text("外观模式")
                                .font(.system(size: 16.5)).foregroundColor(titleColor)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Picker("外观模式", selection: $appearanceModeRaw) {
                                ForEach(AppAppearanceMode.allCases) { mode in
                                    Text(mode.title).tag(mode.rawValue)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 152)
                            .padding(.trailing, 14)
                            .onChange(of: appearanceModeRaw) { _ in Haptics.selection() }
                        }
                        .frame(height: 52)
                        divider

                        HStack(spacing: 0) {
                            Image("moudle_ic_voice")
                                .resizable().scaledToFit()
                                .padding(11).frame(width: 44, height: 44)
                            Text("报警声音")
                                .font(.system(size: 16.5)).foregroundColor(titleColor)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Toggle("", isOn: $voiceOn)
                                .labelsHidden()
                                .tint(C.bar)
                                .padding(.trailing, 14)
                        }
                        .frame(height: 52)
                        divider

                        Button {
                            confirmClearCache = true
                        } label: {
                            HStack(spacing: 0) {
                                Image(systemName: "trash.fill")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 22, height: 22)
                                    .background(Color(uiColor: .systemGray), in: Circle())
                                    .frame(width: 44, height: 44)
                                Text("清理缓存")
                                    .font(.system(size: 16.5)).foregroundColor(titleColor)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text(cacheSizeText)
                                    .font(.system(size: 13).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .padding(.trailing, 6)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                    .padding(.trailing, 14)
                            }
                            .frame(height: 52)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                        divider

                        menuRow("退出登录", "moudle_exit", showArrow: true) { confirmExit = true }
                    }
                    .elevatedCard(cornerRadius: 13, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                    .padding(.horizontal, 12)
                    .padding(.top, 10)

                    Spacer(minLength: 30)
                }
            }
            .softScrollEdges(.bottom)
        }
        .hideSystemNavBar()
        .onAppear { refreshCacheSize() }
        .alert("清理缓存", isPresented: $confirmClearCache) {
            Button("取消", role: .cancel) {}
            Button("立即清理", role: .destructive) { clearLocalCache() }
        } message: {
            Text("将清理本地临时缓存与下载附件，不会退出登录或清除监控收藏。")
        }
        .alert("退出登录", isPresented: $confirmExit) {
            Button("取消", role: .cancel) {}
            Button("退出登录", role: .destructive) { app.logout() }
        } message: {
            Text("是否确认退出当前账号？")
        }
        .push(item: $destination) { target in
            switch target {
            case .about:
                AboutScreen()
            case .knowledge:
                KnowledgeTreeScreen().environmentObject(app)
            case .changePwd:
                ChangePasswordScreen().environmentObject(app)
            case .aiSettings:
                AISettingsScreen()
            case .aiHistory:
                AIHistoryScreen()
            }
        }
    }

    private var divider: some View {
        Rectangle().fill(lineColor.opacity(0.65)).frame(height: 0.5).padding(.leading, 48)
    }

    private func menuRow(_ title: String, _ icon: String,
                         showArrow: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 0) {
                Image(icon)
                    .resizable().scaledToFit()
                    .padding(11).frame(width: 44, height: 44)
                Text(title)
                    .font(.system(size: 16.5)).foregroundColor(titleColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if showArrow {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .padding(.trailing, 14)
                }
            }
            .frame(height: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
    }

    private func refreshCacheSize() {
        Task {
            let text = await Task.detached(priority: .utility) {
                let fm = FileManager.default
                var bytes = Self.directoryByteSize(fm.temporaryDirectory)
                    + Int64(URLCache.shared.currentDiskUsage)
                if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
                    let thumbs = caches.appendingPathComponent("PatrolCameraThumbs", isDirectory: true)
                    bytes += Self.directoryByteSize(thumbs)
                }
                return Self.formatByteSize(bytes)
            }.value
            cacheSizeText = text
        }
    }

    private func clearLocalCache() {
        Task {
            VideoCatalogScreen.clearThumbnailCache()
            await Task.detached(priority: .utility) {
                let fm = FileManager.default
                let tmp = fm.temporaryDirectory
                if let entries = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) {
                    for url in entries {
                        try? fm.removeItem(at: url)
                    }
                }
                if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
                    let thumbs = caches.appendingPathComponent("PatrolCameraThumbs", isDirectory: true)
                    if let entries = try? fm.contentsOfDirectory(at: thumbs, includingPropertiesForKeys: nil) {
                        for url in entries { try? fm.removeItem(at: url) }
                    }
                }
                URLCache.shared.removeAllCachedResponses()
                let defaults = UserDefaults.standard
                for key in defaults.dictionaryRepresentation().keys {
                    if key.hasPrefix("com.patrol.checkin.homeSummary.")
                        || key.hasPrefix("com.patrol.checkin.homeReadings.")
                        || key.hasPrefix("com.patrol.checkin.aggregateOverview.") {
                        defaults.removeObject(forKey: key)
                    }
                }
            }.value
            Haptics.success()
            cacheSizeText = "0 KB"
            app.show("缓存已清理")
        }
    }

    nonisolated private static func directoryByteSize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    nonisolated private static func formatByteSize(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(max(0, bytes)) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024 { return String(format: "%.0f KB", kb) }
        return String(format: "%.1f MB", kb / 1024.0)
    }
}

