import SwiftUI

// MARK: - 我的（照 res/layout/fragment_fifth.xml 还原）

struct MyScreen: View {
    @EnvironmentObject var app: AppState
    @AppStorage("alarmSoundEnabled") private var voiceOn = true
    @AppStorage("appAppearanceMode") private var appearanceModeRaw = 0
    @State private var showAbout = false
    @State private var showKnowledge = false
    @State private var showChangePwd = false
    @State private var confirmExit = false
    @State private var confirmClearCache = false
    @State private var cacheSizeText = "计算中…"

    private let titleColor = Color(uiColor: .label)
    private let lineColor = Color(uiColor: .separator)

    var body: some View {
        ZStack(alignment: .top) {
            Color(uiColor: .systemGroupedBackground).ignoresSafeArea(.container, edges: .bottom)
            ScrollView {
                VStack(spacing: 0) {
                    ZStack(alignment: .topLeading) {
                        Image("moudle_ic_default_man")
                            .resizable().scaledToFill()
                            .frame(width: 44, height: 44)
                            .clipShape(Circle())
                            .padding(.leading, 16)
                            .padding(.top, 16)
                    }
                    .frame(maxWidth: .infinity, minHeight: 76, alignment: .topLeading)
                    .background { HeaderArtwork(asset: "moudle_fifth_fg_bg") }

                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            Text(app.caption.isEmpty ? app.user : app.caption)
                                .font(.headline)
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
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(C.bar)
                        }
                        Divider().padding(.vertical, 1)
                        Text("登录时长：  " + (app.totalLoginHours.isEmpty ? "—" : app.totalLoginHours + " 小时"))
                        Text("上次登录：  " + (app.lastLogin.isEmpty ? "—" : app.lastLogin))
                    }
                    .font(.footnote)
                    .foregroundColor(C.sub)
                    .padding(.vertical, 10)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .elevatedCard(cornerRadius: 13, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                    .padding(.horizontal, 12)
                    .padding(.top, -12)

                    VStack(spacing: 0) {
                        menuRow("关于软件", "moudle_about", showArrow: true) { showAbout = true }
                        divider
                        menuRow("知识库", "moudle_doc", showArrow: true) { showKnowledge = true }
                        divider
                        menuRow("修改密码", "moudle_switch", showArrow: true) { showChangePwd = true }
                        divider

                        HStack(spacing: 0) {
                            Image(systemName: "circle.lefthalf.filled")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(C.bar)
                                .frame(width: 38, height: 38)
                            Text("外观模式")
                                .font(.system(size: 15)).foregroundColor(titleColor)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Picker("外观模式", selection: $appearanceModeRaw) {
                                ForEach(AppAppearanceMode.allCases) { mode in
                                    Text(mode.title).tag(mode.rawValue)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 146)
                            .padding(.trailing, 12)
                            .onChange(of: appearanceModeRaw) { _ in Haptics.selection() }
                        }
                        .frame(height: 45)
                        divider

                        HStack(spacing: 0) {
                            Image("moudle_ic_voice")
                                .resizable().scaledToFit()
                                .padding(10).frame(width: 38, height: 38)
                            Text("报警声音")
                                .font(.system(size: 15)).foregroundColor(titleColor)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Toggle("", isOn: $voiceOn)
                                .labelsHidden()
                                .tint(C.bar)
                                .padding(.trailing, 14)
                        }
                        .frame(height: 45)
                        divider

                        Button {
                            confirmClearCache = true
                        } label: {
                            HStack(spacing: 0) {
                                Image(systemName: "trash")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 38, height: 38)
                                Text("清理缓存")
                                    .font(.system(size: 15)).foregroundColor(titleColor)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text(cacheSizeText)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .padding(.trailing, 6)
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                    .padding(.trailing, 14)
                            }
                            .frame(height: 45)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                        divider

                        menuRow("退出登录", "moudle_exit", showArrow: true) { confirmExit = true }
                    }
                    .elevatedCard(cornerRadius: 13, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                    .padding(.horizontal, 12)
                    .padding(.top, 9)

                    Spacer(minLength: 30)
                }
            }
            .softScrollEdges(.bottom)
        }
        .navigationBarHidden(true)
        .onAppear { refreshCacheSize() }
        .confirmationDialog("清理本地临时缓存与下载附件？不会退出登录或清除监控收藏。", isPresented: $confirmClearCache, titleVisibility: .visible) {
            Button("立即清理", role: .destructive) { clearLocalCache() }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("是否确认退出当前账号？", isPresented: $confirmExit, titleVisibility: .visible) {
            Button("退出登录", role: .destructive) { app.logout() }
            Button("取消", role: .cancel) {}
        }
        .push(isPresented: $showAbout) {
            AboutScreen().navigationBarHidden(true)
        }
        .push(isPresented: $showKnowledge) {
            KnowledgeTreeScreen().environmentObject(app).navigationBarHidden(true)
        }
        .sheet(isPresented: $showChangePwd) {
            ChangePasswordScreen().environmentObject(app)
        }
    }

    private var divider: some View {
        Rectangle().fill(lineColor.opacity(0.75)).frame(height: 0.5).padding(.leading, 44)
    }

    private func menuRow(_ title: String, _ icon: String,
                         showArrow: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 0) {
                Image(icon)
                    .resizable().scaledToFit()
                    .padding(10).frame(width: 38, height: 38)
                Text(title)
                    .font(.system(size: 15)).foregroundColor(titleColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if showArrow {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .padding(.trailing, 14)
                }
            }
            .frame(height: 45)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
    }

    private func refreshCacheSize() {
        Task {
            let text = await Task.detached(priority: .utility) {
                let bytes = Self.directoryByteSize(FileManager.default.temporaryDirectory)
                    + Int64(URLCache.shared.currentDiskUsage)
                return Self.formatByteSize(bytes)
            }.value
            cacheSizeText = text
        }
    }

    private func clearLocalCache() {
        Task {
            await Task.detached(priority: .utility) {
                let fm = FileManager.default
                let tmp = fm.temporaryDirectory
                if let entries = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) {
                    for url in entries {
                        try? fm.removeItem(at: url)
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

