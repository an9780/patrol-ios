import SwiftUI

// MARK: - 我的（照 res/layout/fragment_fifth.xml 还原）

struct MyScreen: View {
    @EnvironmentObject var app: AppState
    @AppStorage("alarmSoundEnabled") private var voiceOn = true
    @State private var showAbout = false
    @State private var showKnowledge = false
    @State private var showChangePwd = false
    @State private var confirmExit = false

    private let titleColor = Color(hex: 0x373A3D)
    private let lineColor = Color(hex: 0xE5E5E5)

    var body: some View {
        ZStack(alignment: .top) {
            Color(hex: 0xF5F7FA).ignoresSafeArea(.container, edges: .bottom)
            ScrollView {
                VStack(spacing: 0) {
                    ZStack(alignment: .topLeading) {
                        Image("moudle_ic_default_man")
                            .resizable().scaledToFill()
                            .frame(width: 55, height: 55)
                            .clipShape(Circle())
                            .padding(.leading, 20)
                            .padding(.top, 31)
                    }
                    .frame(maxWidth: .infinity, minHeight: 112, alignment: .topLeading)
                    .background { HeaderArtwork(asset: "moudle_fifth_fg_bg") }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Text(app.caption.isEmpty ? app.user : app.caption)
                                .font(.title3.weight(.semibold))
                                .foregroundColor(C.text)
                            if let badge = app.currentOrgUnit?.levelBadge, app.isAggregateUnit {
                                Text(badge)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(C.bar)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(C.bar.opacity(0.10), in: Capsule())
                            }
                        }
                        if !app.unitName.isEmpty {
                            Label(app.unitName, systemImage: app.isAggregateUnit ? "building.2" : "building")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(C.bar)
                        }
                        Divider().padding(.vertical, 2)
                        Text("登录时长：  " + (app.totalLoginHours.isEmpty ? "—" : app.totalLoginHours + " 小时"))
                        Text("上次登录：  " + (app.lastLogin.isEmpty ? "—" : app.lastLogin))
                    }
                    .font(.footnote)
                    .foregroundColor(C.sub)
                    .padding(.vertical, 16)
                    .padding(.horizontal, 18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .elevatedCard(cornerRadius: 18, shadowOpacity: 0.05, shadowRadius: 8, shadowY: 3)
                    .padding(.horizontal, 14)
                    .padding(.top, -16)

                    VStack(spacing: 0) {
                        menuRow("关于软件", "moudle_about", showArrow: true) { showAbout = true }
                        divider
                        menuRow("知识库", "moudle_doc", showArrow: true) { showKnowledge = true }
                        divider
                        menuRow("修改密码", "moudle_switch", showArrow: true) { showChangePwd = true }
                        divider

                        HStack(spacing: 0) {
                            Image("moudle_ic_voice")
                                .resizable().scaledToFit()
                                .padding(13).frame(width: 44, height: 44)
                            Text("报警声音")
                                .font(.system(size: 15)).foregroundColor(titleColor)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Toggle("", isOn: $voiceOn)
                                .labelsHidden()
                                .tint(C.bar)
                                .padding(.trailing, 14)
                        }
                        .frame(height: 52)
                        divider

                        menuRow("切换登录", "moudle_switch", showArrow: true) { app.logout() }
                        divider

                        menuRow("退出", "moudle_exit", showArrow: true) { confirmExit = true }
                    }
                    .elevatedCard(cornerRadius: 18, shadowOpacity: 0.05, shadowRadius: 8, shadowY: 3)
                    .padding(.horizontal, 14)
                    .padding(.top, 12)

                    Spacer(minLength: 30)
                }
            }
            .softScrollEdges(.bottom)
        }
        .navigationBarHidden(true)
        .confirmationDialog("是否确认退出？", isPresented: $confirmExit, titleVisibility: .visible) {
            Button("退出", role: .destructive) { app.logout() }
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
        Rectangle().fill(lineColor.opacity(0.75)).frame(height: 0.5).padding(.leading, 48)
    }

    private func menuRow(_ title: String, _ icon: String,
                         showArrow: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 0) {
                Image(icon)
                    .resizable().scaledToFit()
                    .padding(13).frame(width: 44, height: 44)
                Text(title)
                    .font(.system(size: 15)).foregroundColor(titleColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if showArrow {
                    Image("moudle_arrow_to_next")
                        .resizable().scaledToFit()
                        .padding(16).frame(width: 44, height: 44)
                }
            }
            .frame(height: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
    }
}

