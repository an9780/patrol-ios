import CommonCrypto
import SwiftUI

// MARK: - 修改密码

struct ChangePasswordScreen: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss

    private enum Field: Hashable { case old, new, confirm, oldPlain, newPlain, confirmPlain }

    @State private var oldPwd = ""
    @State private var newPwd = ""
    @State private var confirmPwd = ""
    @State private var showPasswords = false
    @State private var busy = false
    @State private var message: String?
    @State private var ok = false
    @FocusState private var focused: Field?

    private var passwordCriteria: [(label: String, met: Bool)] {
        let scalars = Array(newPwd.unicodeScalars)
        let asciiOnly = !newPwd.isEmpty && scalars.allSatisfy { !$0.properties.isWhitespace && $0.isASCII && $0.value >= 0x21 && $0.value <= 0x7E }
        let lenOK = (8...20).contains(newPwd.count) && asciiOnly
        let upperOK = asciiOnly && scalars.contains { (0x41...0x5A).contains($0.value) }
        let lowerOK = asciiOnly && scalars.contains { (0x61...0x7A).contains($0.value) }
        let digitOK = asciiOnly && scalars.contains { (0x30...0x39).contains($0.value) }
        let symbolOK = asciiOnly && scalars.contains {
            !(0x41...0x5A).contains($0.value) && !(0x61...0x7A).contains($0.value) && !(0x30...0x39).contains($0.value)
        }
        return [
            ("8–20位", lenOK),
            ("大写", upperOK),
            ("小写", lowerOK),
            ("数字", digitOK),
            ("符号", symbolOK)
        ]
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "修改密码", back: {
                guard !busy else { return }
                UIApplication.shared.endEditing()
                dismiss()
            })
            Form {
                Section(header: Text("原密码")) {
                    HStack(spacing: 8) {
                        passwordField("请输入原密码", text: $oldPwd, field: .old, contentType: .password, submit: .next) {
                            focused = showPasswords ? .newPlain : .new
                        }
                        Button {
                            Haptics.selection()
                            let previousFocus = focused
                            showPasswords.toggle()
                            if let previousFocus {
                                let mapped: Field = {
                                    switch previousFocus {
                                    case .old, .oldPlain: return showPasswords ? .oldPlain : .old
                                    case .new, .newPlain: return showPasswords ? .newPlain : .new
                                    case .confirm, .confirmPlain: return showPasswords ? .confirmPlain : .confirm
                                    }
                                }()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                                    focused = mapped
                                }
                            }
                        } label: {
                            Image(systemName: showPasswords ? "eye.slash" : "eye")
                                .font(.subheadline)
                                .foregroundStyle(C.sub)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.vertical, -8)
                        .padding(.trailing, -8)
                        .accessibilityLabel(showPasswords ? "隐藏密码" : "显示密码")
                    }
                }
                .listRowBackground(C.surface)

                Section(header: Text("新密码"), footer: Text("8–20 位，须同时包含大写字母、小写字母、数字和特殊符号。")) {
                    passwordField("请输入新密码", text: $newPwd, field: .new, contentType: .newPassword, submit: .next) {
                        focused = showPasswords ? .confirmPlain : .confirm
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(passwordCriteria, id: \.label) { item in
                                HStack(spacing: 3) {
                                    Image(systemName: item.met ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 10, weight: .semibold))
                                    Text(item.label)
                                        .font(.caption2.weight(.medium))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                                .foregroundColor(item.met ? C.okGreen : C.sub)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background((item.met ? C.okGreen : C.sub).opacity(0.11), in: Capsule())
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    passwordField("请再次输入新密码", text: $confirmPwd, field: .confirm, contentType: .newPassword, submit: .done) {
                        focused = nil
                    }
                    if !confirmPwd.isEmpty && newPwd != confirmPwd {
                        Label("两次输入的新密码不一致", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundColor(C.dangerRed)
                    }
                }
                .listRowBackground(C.surface)
            }
            .disabled(busy)
            .hideScrollBackground()
            .background(C.bg)
            .compactFormTopPadding(8)
            .dismissKeyboardOnDrag()
            .onChange(of: oldPwd) { _ in if message != nil && !ok { message = nil } }
            .onChange(of: newPwd) { _ in if message != nil && !ok { message = nil } }
            .onChange(of: confirmPwd) { _ in if message != nil && !ok { message = nil } }
            .adaptiveBottomSubmitBar {
                WorkOrderSubmitBar(
                    title: ok ? "修改成功" : "确认修改",
                    busy: busy,
                    busyTitle: "修改中…",
                    disabled: busy || ok || oldPwd.isEmpty || newPwd.isEmpty || confirmPwd.isEmpty || newPwd != confirmPwd,
                    notice: message,
                    noticeIsError: !ok
                ) {
                    UIApplication.shared.endEditing()
                    Task { await submit() }
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .navigationPopGuard(disableEdgePop: busy || !oldPwd.isEmpty || !newPwd.isEmpty || !confirmPwd.isEmpty)
    }

    private func plainField(for field: Field) -> Field {
        switch field {
        case .old, .oldPlain: return .oldPlain
        case .new, .newPlain: return .newPlain
        case .confirm, .confirmPlain: return .confirmPlain
        }
    }

    @ViewBuilder
    private func passwordField(_ placeholder: String,
                               text: Binding<String>,
                               field: Field,
                               contentType: UITextContentType,
                               submit: SubmitLabel,
                               onSubmit: @escaping () -> Void) -> some View {
        ZStack(alignment: .leading) {
            TextField(placeholder, text: text)
                .textContentType(contentType)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focused, equals: plainField(for: field))
                .submitLabel(submit)
                .onSubmit(onSubmit)
                .opacity(showPasswords ? 1 : 0)
                .allowsHitTesting(showPasswords)
                .disabled(!showPasswords)
                .accessibilityHidden(!showPasswords)

            SecureField(placeholder, text: text)
                .textContentType(contentType)
                .focused($focused, equals: field)
                .submitLabel(submit)
                .onSubmit(onSubmit)
                .opacity(showPasswords ? 0 : 1)
                .allowsHitTesting(!showPasswords)
                .disabled(showPasswords)
                .accessibilityHidden(showPasswords)
        }
    }

    nonisolated static func isValidPassword(_ password: String) -> Bool {
        guard (8...20).contains(password.count) else { return false }
        var hasUpper = false
        var hasLower = false
        var hasDigit = false
        var hasSymbol = false
        for scalar in password.unicodeScalars {
            if scalar.properties.isWhitespace || !scalar.isASCII || scalar.value < 0x21 || scalar.value > 0x7E {
                return false
            }
            switch scalar.value {
            case 0x41...0x5A: hasUpper = true
            case 0x61...0x7A: hasLower = true
            case 0x30...0x39: hasDigit = true
            default: hasSymbol = true
            }
        }
        return hasUpper && hasLower && hasDigit && hasSymbol
    }

    private static func encryptPassword(_ plaintext: String) -> String? {
        let keyData = Data("#.?698m9TnCb1*aZ".utf8)
        let inputData = Data(plaintext.utf8)
        let bufferSize = inputData.count + kCCBlockSizeAES128
        var buffer = Data(count: bufferSize)
        var numBytesEncrypted: size_t = 0
        let status = buffer.withUnsafeMutableBytes { outPtr in
            inputData.withUnsafeBytes { inPtr in
                keyData.withUnsafeBytes { keyPtr in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                        keyPtr.baseAddress, kCCKeySizeAES128,
                        nil,
                        inPtr.baseAddress, inputData.count,
                        outPtr.baseAddress, bufferSize,
                        &numBytesEncrypted
                    )
                }
            }
        }
        guard status == kCCSuccess, numBytesEncrypted <= buffer.count else { return nil }
        buffer.removeSubrange(numBytesEncrypted..<buffer.count)
        return buffer.base64EncodedString()
    }

    private func submit() async {
        guard !busy else { return }
        focused = nil
        guard newPwd == confirmPwd else {
            Haptics.warning()
            message = "两次密码不一致"
            return
        }
        guard Self.isValidPassword(newPwd) else {
            Haptics.warning()
            message = "新密码须为 8–20 位，且同时包含大写字母、小写字母、数字和符号"
            return
        }
        guard let encOld = Self.encryptPassword(oldPwd),
              let encNew = Self.encryptPassword(newPwd),
              let encConfirm = Self.encryptPassword(confirmPwd) else {
            Haptics.error()
            message = "密码加密失败"
            return
        }
        let replacement = newPwd
        busy = true
        message = nil
        do {
            let raw = try await Net.shared.post(
                "SIPAIIS_Base/user/saveChangePassword.do",
                ["oldPassword": encOld, "newPassword": encNew, "comfirmPassword": encConfirm])
            let success = Net.isOK(raw)
            ok = success
            if success {
                Haptics.success()
                app.passwordDidChange(replacement)
                oldPwd = ""
                newPwd = ""
                confirmPwd = ""
                app.show("密码已修改")
                busy = false
                dismiss()
                return
            }
            Haptics.error()
            message = Net.message(raw, fallback: "密码修改失败")
        } catch {
            Haptics.error()
            message = error.localizedDescription
        }
        busy = false
    }
}

struct AboutScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private let displayName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "运营管理"
    private let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"

    private enum SubPage: String, Identifiable, Hashable {
        case features
        case changelog
        case disclaimer
        var id: String { rawValue }
    }

    @State private var activePage: SubPage?

    private var canvasBackground: Color {
        colorScheme == .dark ? Color(hex: 0x111111) : Color(hex: 0xFFFFFF)
    }

    private var rowSeparatorColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
    }

    var body: some View {
        VStack(spacing: 0) {
            // 极简无框返回栏（对齐微信「关于」页清爽留白风格）
            HStack {
                Button {
                    Haptics.selection()
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(C.text)
                        .frame(width: 44, height: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("返回")
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 4)

            GeometryReader { geo in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        // 品牌图标 + 名称 + 版本号（纯背景无多余外框与胶囊）
                        VStack(spacing: 10) {
                            Image("moudle_ipatrol_logo")
                                .resizable()
                                .scaledToFill()
                                .frame(width: 68, height: 68)
                                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .strokeBorder(C.cardHairline, lineWidth: 0.7)
                                )
                                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.30 : 0.08), radius: 8, y: 3)
                                .accessibilityHidden(true)

                            VStack(spacing: 5) {
                                Text(displayName)
                                    .font(.system(size: 22, weight: .semibold))
                                    .foregroundStyle(C.text)
                                    .accessibilityAddTraits(.isHeader)
                                Text(version == "—" ? "—" : "v\(version)")
                                    .font(.system(size: 15, weight: .regular).monospacedDigit())
                                    .foregroundStyle(C.sub)
                            }
                            .padding(.top, 4)
                        }
                        .padding(.top, verticalSizeClass == .compact ? 14 : 58)
                        .padding(.bottom, verticalSizeClass == .compact ? 22 : 52)

                        // 微信风极简细线列表项（标准右推二级页，告别底部弹窗动画）
                        VStack(spacing: 0) {
                            Rectangle()
                                .fill(rowSeparatorColor)
                                .frame(height: 0.5)
                            aboutRow(title: "功能介绍") {
                                activePage = .features
                            }
                            Rectangle()
                                .fill(rowSeparatorColor)
                                .frame(height: 0.5)
                            aboutRow(title: "更新日志") {
                                activePage = .changelog
                            }
                            Rectangle()
                                .fill(rowSeparatorColor)
                                .frame(height: 0.5)
                            aboutRow(title: "免责声明") {
                                activePage = .disclaimer
                            }
                            Rectangle()
                                .fill(rowSeparatorColor)
                                .frame(height: 0.5)
                        }
                        .padding(.horizontal, 42)
                        .frame(maxWidth: 460)

                        Spacer(minLength: verticalSizeClass == .compact ? 24 : 48)
                    }
                    .frame(maxWidth: .infinity, minHeight: max(1, geo.size.height))
                }
                .softScrollEdges(.bottom)
            }
        }
        .background(canvasBackground.ignoresSafeArea())
        .adaptiveCanvasStatusBar()
        .hideSystemNavBar()
        .push(item: $activePage) { page in
            switch page {
            case .features:
                AboutFeaturesScreen()
            case .changelog:
                AboutChangelogScreen(currentVersion: version)
            case .disclaimer:
                AboutDisclaimerScreen()
            }
        }
    }

    private func aboutRow(title: String, trailingText: String? = nil, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(C.text)
                Spacer()
                if let trailingText, !trailingText.isEmpty {
                    Text(trailingText)
                        .font(.system(size: 13.5).monospacedDigit())
                        .foregroundStyle(C.sub)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(C.sub.opacity(0.55))
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct AboutSubPageHeader: View {
    let title: String
    let back: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Text(title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(C.text)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                HStack {
                    Button {
                        Haptics.selection()
                        back()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 19, weight: .medium))
                            .foregroundStyle(C.text)
                            .frame(width: 44, height: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("返回")
                    Spacer()
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 4)
            .padding(.bottom, 4)

            Rectangle()
                .fill(colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.07))
                .frame(height: 0.5)
        }
    }
}

private struct AboutFeaturesScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    private struct FeatureItem: Identifiable {
        var id: String { title }
        let title: String
        let detail: String
    }

    private let features: [FeatureItem] = [
        FeatureItem(title: "巡检打卡", detail: "现场定位核验、日常与临时任务管理及设备点检"),
        FeatureItem(title: "生产监视", detail: "水质水量实时监测、历史趋势曲线与警戒线提醒"),
        FeatureItem(title: "视频监控", detail: "厂区摄像头实时预览、云台控制与录像回放"),
        FeatureItem(title: "异常工单", detail: "设备故障上报、维保工单处理与备件登记"),
        FeatureItem(title: "调度管理", detail: "调度申请发起、附件审批与流程追踪"),
        FeatureItem(title: "报警与知识库", detail: "历史报警追踪、数据异常报告与工艺规程查询")
    ]

    private var canvasBackground: Color {
        colorScheme == .dark ? Color(hex: 0x111111) : Color(hex: 0xFFFFFF)
    }

    private var separatorColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
    }

    var body: some View {
        VStack(spacing: 0) {
            AboutSubPageHeader(title: "功能介绍") { dismiss() }
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    ForEach(features) { item in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.title)
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(C.text)
                            Text(item.detail)
                                .font(.system(size: 14))
                                .foregroundStyle(C.sub)
                                .lineSpacing(3.5)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 16)

                        Rectangle()
                            .fill(separatorColor)
                            .frame(height: 0.5)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.top, 4)
                .padding(.bottom, 32)
            }
            .softScrollEdges(.bottom)
        }
        .background(canvasBackground.ignoresSafeArea())
        .adaptiveCanvasStatusBar()
        .hideSystemNavBar()
    }
}

private struct AboutChangelogScreen: View {
    let currentVersion: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    private struct ReleaseNote: Identifiable {
        var id: String { version }
        let version: String
        let items: [String]
    }

    private var releases: [ReleaseNote] {
        [
            ReleaseNote(
                version: currentVersion == "—" ? "1.62" : currentVersion,
                items: [
                    "修复了正常停泵误报「停机故障」的问题，故障报警开关仅作用于真实故障/报警通道",
                    "修复了启停记录条目较少时内容垂直居中留白的问题，改为顶部自然对齐"
                ]
            ),
            ReleaseNote(
                version: "1.61",
                items: [
                    "修复了 iOS 15 模糊控制/集控监视滑动卡顿回弹及带 PLC 前缀鼓风机频率未匹配问题",
                    "修复了视频监控切换厂区后未跟随首页所选厂区的问题",
                    "将水泵/风机等 0/1 开关量测点历史改为清晰「启停记录」列表（含筛选与运行时长）",
                    "新增设备/水泵「故障报警」开关，开启后设备跳故障将在首页顶部醒目报警",
                    "修复了登录页底部合规文字随键盘上移的问题"
                ]
            ),
            ReleaseNote(
                version: "1.60",
                items: [
                    "修复了登录页键盘双 Logo 重影、底部提示乱跳、悬浮完成按钮与退出登录闪屏重影",
                    "优化了巡检任务详情提示条为紧凑自适应胶囊（3 秒自动消失）",
                    "优化了工单历史跳转、缺陷详情流程完整展示与单号一键复制",
                    "优化了开关量历史曲线运行占比统计、模糊控制默认单位与授权厂区名称显示",
                    "隐藏了已完成调度单列表防误触删除按钮、零元费用及设备维保加载中占位数字"
                ]
            ),
            ReleaseNote(
                version: "1.59",
                items: [
                    "新增保养工单明细后台静默预取与顶栏新增入口，详情秒开无底栏遮挡",
                    "优化了集控厂站自然排序、模糊控制切换回顶、安全报警仪分组与大数千分位显示"
                ]
            ),
            ReleaseNote(
                version: "1.58",
                items: [
                    "优化了生产监视与模糊控制首屏排版及滑动流畅度",
                    "修复了设定值历史曲线限值误报与若干细节问题"
                ]
            ),
            ReleaseNote(
                version: "1.57",
                items: [
                    "优化了生产监视加载速度与模糊控制交互排版",
                    "接入现场设备实时运行状态并修复了若干已知问题"
                ]
            ),
            ReleaseNote(
                version: "1.56",
                items: [
                    "优化了部分页面排版与交互体验",
                    "修复了一些已知问题"
                ]
            ),
            ReleaseNote(
                version: "1.55",
                items: [
                    "优化了部分界面显示与操作流畅度",
                    "修复了若干已知问题"
                ]
            ),
            ReleaseNote(
                version: "1.54",
                items: [
                    "优化了数据加载速度与界面细节",
                    "修复了部分已知问题"
                ]
            ),
            ReleaseNote(
                version: "1.53",
                items: [
                    "优化了系统兼容性与运行稳定性",
                    "修复了一些已知问题"
                ]
            )
        ]
    }

    private var canvasBackground: Color {
        colorScheme == .dark ? Color(hex: 0x111111) : Color(hex: 0xFFFFFF)
    }

    private var separatorColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
    }

    var body: some View {
        VStack(spacing: 0) {
            AboutSubPageHeader(title: "更新日志") { dismiss() }
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    ForEach(Array(releases.enumerated()), id: \.element.id) { idx, release in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("v\(release.version)")
                                    .font(.system(size: 16, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(C.text)
                                if idx == 0 {
                                    Text("当前版本")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(C.sub)
                                }
                                Spacer(minLength: 0)
                            }
                            VStack(alignment: .leading, spacing: 5) {
                                ForEach(release.items, id: \.self) { line in
                                    Text("· \(line)")
                                        .font(.system(size: 14))
                                        .foregroundStyle(C.sub)
                                        .lineSpacing(3.5)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 16)

                        Rectangle()
                            .fill(separatorColor)
                            .frame(height: 0.5)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.top, 4)
                .padding(.bottom, 32)
            }
            .softScrollEdges(.bottom)
        }
        .background(canvasBackground.ignoresSafeArea())
        .adaptiveCanvasStatusBar()
        .hideSystemNavBar()
    }
}

private struct AboutDisclaimerScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    private struct Clause: Identifiable {
        var id: String { title }
        let title: String
        let body: String
    }

    private let clauses: [Clause] = [
        Clause(
            title: "1. 个人学习自用与严禁传播",
            body: "本应用为个人独立编写的 iOS 端跨平台适配工具，仅限开发者本人用于技术学习、系统兼容性测试及合法权限范围内的个人日常辅助。严禁任何形式的公开传播、转发分享、二次分发、重新打包、上架应用商店或用于任何商业及盈利用途；如通过非本人授权途径获取，请立即停止使用并于 24 小时内彻底删除。"
        ),
        Clause(
            title: "2. 非官方性质与知识产权声明",
            body: "本应用为参照原安卓客户端业务交互进行的独立客户端适配实现，属于非官方第三方工具，与原软件开发方、运营方、企事业单位及官方平台均无隶属、授权、代理或合作关系。本应用不主张对原系统名称、商标、图标标识、接口协议及业务数据的任何知识产权，相关权益均归原权利人所有；如原权利人认为本应用涉及任何权益争议或不符合管理要求，一经告知将立即停止使用并彻底移除相关内容。"
        ),
        Clause(
            title: "3. 合法授权与合规边界",
            body: "本应用仅在用户本人持有合法账号与访问权限的前提下通过标准网络协议进行常规业务交互，不内置任何破解鉴权、绕过权限校验、篡改服务端数据或自动化批量抓取功能。使用者须自行评估并严格遵守所在单位信息安全规定及相关法律法规，严禁用于未授权访问、违规操作或处理、传输任何涉密及敏感信息。"
        ),
        Clause(
            title: "4. 数据准确性与现场核实",
            body: "应用内展示的实时监测数据、历史曲线、巡检定位及地图厂区坐标均来源于服务端返回或设备定位，受网络延迟、信号波动、仪表维护及坐标系差异影响，可能存在滞后、缺失或偏差。所有生产调度、工艺调整、设备操作及业务决策均须以现场仪表、中控室系统及官方正式平台为准。"
        ),
        Clause(
            title: "5. 提醒与告警局限性",
            body: "警戒线提醒、异常标记及本地报警记录仅作辅助参考，受系统后台调度策略、网络中断、设备权限或静音设置影响，不保证实时、持续或不遗漏送达，不得替代正常值守监盘、中控报警及既定安全生产监测机制。"
        ),
        Clause(
            title: "6. 本地存储与隐私说明",
            body: "本应用无自建第三方业务服务器，不会向任何无关第三方收集、上传、共享或出售用户的账号凭据、定位轨迹、图片附件及业务数据。必要的登录凭证与离线缓存仅保存在当前设备本地，用户可随时通过「清理缓存」或「退出登录」清除，请勿在非本人设备上启用「记住密码」或「自动登录」。"
        ),
        Clause(
            title: "7. 责任豁免与风险自担",
            body: "本应用按「现状（AS IS）」提供，不对其合法适用性、长期可用性、数据准确性或与原平台的一致性作出任何明示或暗示担保。因下载、安装、使用、无法使用本应用，或因误操作、接口变更、账号风控、违规传播、单位制度限制及第三方权益争议引发的一切直接或间接后果、损失及法律责任，均由使用者自行承担，开发者在法律允许的最大范围内不承担任何赔偿、违约或连带责任。"
        ),
        Clause(
            title: "8. 声明更新与确认",
            body: "本声明条款具有独立性，如部分内容依适用法律被认定无效，不影响其余条款效力。本声明可能随版本更新适时修订，继续使用本应用即视为您已充分阅读、理解并自愿遵守上述全部内容。"
        )
    ]

    private var canvasBackground: Color {
        colorScheme == .dark ? Color(hex: 0x111111) : Color(hex: 0xFFFFFF)
    }

    private var separatorColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
    }

    var body: some View {
        VStack(spacing: 0) {
            AboutSubPageHeader(title: "免责声明") { dismiss() }
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    ForEach(clauses) { clause in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(clause.title)
                                .font(.system(size: 15.5, weight: .semibold))
                                .foregroundStyle(C.text)
                            Text(clause.body)
                                .font(.system(size: 14))
                                .foregroundStyle(C.sub)
                                .lineSpacing(4)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 16)

                        Rectangle()
                            .fill(separatorColor)
                            .frame(height: 0.5)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.top, 4)
                .padding(.bottom, 32)
            }
            .softScrollEdges(.bottom)
        }
        .background(canvasBackground.ignoresSafeArea())
        .adaptiveCanvasStatusBar()
        .hideSystemNavBar()
    }
}

// MARK: - 知识库离线元数据缓存（断网时也可浏览已缓存分类、文档列表与已下载 PDF/文档）

@MainActor
enum KnowledgeOfflineCache {
    struct CachedCategory: Codable, Identifiable, Equatable {
        let id: String
        let name: String
        let depth: Int
        let childCount: Int
    }

    struct CachedDoc: Codable, Identifiable, Equatable {
        let id: String
        let title: String
        let subtitle: String
        let status: String
        let version: String
        let updatedAt: String
        let categoryName: String
        let fileCount: Int
    }

    struct CachedAttachment: Codable, Identifiable, Equatable {
        let id: Int
        let name: String
        let path: String
        let sizeBytes: Int64
    }

    struct CachedDocDetail: Codable, Equatable {
        let summary: String
        let version: String
        let updatedAt: String
        let attachments: [CachedAttachment]
    }

    private static var namespace: String {
        let uid = PlantReadingValue.clean(Net.shared.userid)
        return "\(Net.server)|\(uid)"
    }

    private static func treeKey(ns: String? = nil) -> String { "com.patrol.checkin.kb.tree.v1.\(ns ?? namespace)" }
    private static func docsKey(typeId: String, ns: String? = nil) -> String { "com.patrol.checkin.kb.docs.v1.\(ns ?? namespace).\(typeId.isEmpty ? "_all" : typeId)" }
    private static func detailKey(docId: String, ns: String? = nil) -> String { "com.patrol.checkin.kb.detail.v1.\(ns ?? namespace).\(docId)" }
    private static func detailIndexKey(ns: String? = nil) -> String { "com.patrol.checkin.kb.detailIndex.v1.\(ns ?? namespace)" }
    private static func favoritesKey(ns: String? = nil) -> String { "com.patrol.checkin.kb.favorites.v1.\(ns ?? namespace)" }

    static func saveCategories(_ categories: [CachedCategory], defaults: UserDefaults = .standard) {
        guard !categories.isEmpty, let data = try? JSONEncoder().encode(categories) else { return }
        defaults.set(data, forKey: treeKey())
    }

    static func loadCategories(defaults: UserDefaults = .standard) -> [CachedCategory] {
        guard let data = defaults.data(forKey: treeKey()),
              let decoded = try? JSONDecoder().decode([CachedCategory].self, from: data) else { return [] }
        return decoded
    }

    static func saveDocs(_ docs: [CachedDoc], forTypeId typeId: String, defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(docs) else { return }
        defaults.set(data, forKey: docsKey(typeId: typeId))
    }

    static func loadDocs(forTypeId typeId: String, defaults: UserDefaults = .standard) -> [CachedDoc] {
        guard let data = defaults.data(forKey: docsKey(typeId: typeId)),
              let decoded = try? JSONDecoder().decode([CachedDoc].self, from: data) else { return [] }
        return decoded
    }

    static func saveDetail(_ detail: CachedDocDetail, forDocId docId: String, defaults: UserDefaults = .standard) {
        guard !docId.isEmpty, let data = try? JSONEncoder().encode(detail) else { return }
        let prevDetail = loadDetail(forDocId: docId, defaults: defaults)
        defaults.set(data, forKey: detailKey(docId: docId))
        if defaults === UserDefaults.standard && isFavorite(docId: docId, defaults: defaults) {
            let oldKeys = Set((prevDetail?.attachments ?? []).map {
                RemoteAttachmentItem(source: .knowledge(path: $0.path), filename: $0.name).cacheKey
            })
            let newKeys = Set(detail.attachments.map {
                RemoteAttachmentItem(source: .knowledge(path: $0.path), filename: $0.name).cacheKey
            })
            for added in newKeys.subtracting(oldKeys) {
                AttachmentMediaCache.shared.pinKey(added)
            }
            for removed in oldKeys.subtracting(newKeys) {
                AttachmentMediaCache.shared.unpinKey(removed)
            }
        }
        var order = defaults.stringArray(forKey: detailIndexKey()) ?? []
        order.removeAll { $0 == docId }
        order.append(docId)
        let favs = favoriteDocIDs(defaults: defaults)
        // Bound detail entries in UserDefaults (max 40 non-favorited docs) so UserDefaults never bloats
        while order.count > 40 {
            guard let evictIdx = order.firstIndex(where: { !favs.contains($0) && $0 != docId }) else { break }
            let evicted = order.remove(at: evictIdx)
            defaults.removeObject(forKey: detailKey(docId: evicted))
        }
        defaults.set(order, forKey: detailIndexKey())
    }

    static func loadDetail(forDocId docId: String, defaults: UserDefaults = .standard) -> CachedDocDetail? {
        guard !docId.isEmpty,
              let data = defaults.data(forKey: detailKey(docId: docId)),
              let decoded = try? JSONDecoder().decode(CachedDocDetail.self, from: data) else { return nil }
        return decoded
    }

    private static var cachedFavoritesNamespace: String?
    private static var cachedFavoritesList: [CachedDoc]?
    private static var cachedFavoriteIDSet: Set<String>?
    private static var treeFetchedAtByNS: [String: Date] = [:]
    private static var docsFetchedAtByKey: [String: Date] = [:]

    static func clearMemory() {
        cachedFavoritesNamespace = nil
        cachedFavoritesList = nil
        cachedFavoriteIDSet = nil
        treeFetchedAtByNS.removeAll()
        docsFetchedAtByKey.removeAll()
    }

    static func isTreeFresh(ttl: TimeInterval = 300) -> Bool {
        guard let t = treeFetchedAtByNS[namespace] else { return false }
        return Date().timeIntervalSince(t) < ttl
    }

    static func markTreeFetched() {
        treeFetchedAtByNS[namespace] = Date()
    }

    static func isDocsFresh(forTypeId typeId: String, ttl: TimeInterval = 120) -> Bool {
        let key = "\(namespace)|\(typeId)"
        guard let t = docsFetchedAtByKey[key] else { return false }
        return Date().timeIntervalSince(t) < ttl
    }

    static func markDocsFetched(forTypeId typeId: String) {
        docsFetchedAtByKey["\(namespace)|\(typeId)"] = Date()
    }

    static func favoriteDocs(defaults: UserDefaults = .standard) -> [CachedDoc] {
        let isStd = (defaults === UserDefaults.standard)
        let ns = namespace
        if isStd, cachedFavoritesNamespace == ns, let cached = cachedFavoritesList {
            return cached
        }
        let decoded: [CachedDoc]
        if let data = defaults.data(forKey: favoritesKey()),
           let list = try? JSONDecoder().decode([CachedDoc].self, from: data) {
            decoded = list
        } else {
            decoded = []
        }
        if isStd {
            cachedFavoritesNamespace = ns
            cachedFavoritesList = decoded
            cachedFavoriteIDSet = Set(decoded.map(\.id))
        }
        return decoded
    }

    static func favoriteDocIDs(defaults: UserDefaults = .standard) -> Set<String> {
        let isStd = (defaults === UserDefaults.standard)
        let ns = namespace
        if isStd, cachedFavoritesNamespace == ns, let cachedIDs = cachedFavoriteIDSet {
            return cachedIDs
        }
        return Set(favoriteDocs(defaults: defaults).map(\.id))
    }

    static func isFavorite(docId: String, defaults: UserDefaults = .standard) -> Bool {
        guard !docId.isEmpty else { return false }
        return favoriteDocIDs(defaults: defaults).contains(docId)
    }

    @discardableResult
    static func toggleFavorite(_ doc: CachedDoc, defaults: UserDefaults = .standard) -> Bool {
        guard !doc.id.isEmpty else { return false }
        var list = favoriteDocs(defaults: defaults)
        let nowFavorite: Bool
        if let idx = list.firstIndex(where: { $0.id == doc.id }) {
            list.remove(at: idx)
            nowFavorite = false
            if let detail = loadDetail(forDocId: doc.id, defaults: defaults) {
                for att in detail.attachments {
                    let item = RemoteAttachmentItem(source: .knowledge(path: att.path), filename: att.name, subtitle: doc.title)
                    AttachmentMediaCache.shared.unpinKey(item.cacheKey)
                }
            }
        } else {
            list.insert(doc, at: 0)
            nowFavorite = true
            if let detail = loadDetail(forDocId: doc.id, defaults: defaults) {
                for att in detail.attachments {
                    let item = RemoteAttachmentItem(source: .knowledge(path: att.path), filename: att.name, subtitle: doc.title)
                    AttachmentMediaCache.shared.pinKey(item.cacheKey)
                }
            }
        }
        if defaults === UserDefaults.standard {
            cachedFavoritesNamespace = namespace
            cachedFavoritesList = list
            cachedFavoriteIDSet = Set(list.map(\.id))
        }
        if let data = try? JSONEncoder().encode(list) {
            defaults.set(data, forKey: favoritesKey())
        }
        return nowFavorite
    }

    static func clear(forServer server: String, userID: String, preserveFavorites: Bool = false, defaults: UserDefaults = .standard) {
        let uid = PlantReadingValue.clean(userID)
        let ns = "\(server)|\(uid)"
        if defaults === UserDefaults.standard {
            if cachedFavoritesNamespace == ns && !preserveFavorites {
                cachedFavoritesNamespace = nil
                cachedFavoritesList = nil
                cachedFavoriteIDSet = nil
            }
            treeFetchedAtByNS.removeValue(forKey: ns)
            for k in Array(docsFetchedAtByKey.keys) where k.hasPrefix("\(ns)|") {
                docsFetchedAtByKey.removeValue(forKey: k)
            }
        }
        let favKey = "com.patrol.checkin.kb.favorites.v1.\(ns)"
        let detailIndex = "com.patrol.checkin.kb.detailIndex.v1.\(ns)"
        var preservedFavIDs = Set<String>()
        var preservedDetailKeys = Set<String>()
        if preserveFavorites,
           let favData = defaults.data(forKey: favKey),
           let favDocs = try? JSONDecoder().decode([CachedDoc].self, from: favData) {
            preservedFavIDs = Set(favDocs.map(\.id).filter { !$0.isEmpty })
            for fid in preservedFavIDs {
                preservedDetailKeys.insert("com.patrol.checkin.kb.detail.v1.\(ns).\(fid)")
            }
        }
        var prefixes = [
            "com.patrol.checkin.kb.tree.v1.\(ns)",
            "com.patrol.checkin.kb.docs.v1.\(ns).",
            "com.patrol.checkin.kb.detail.v1.\(ns)."
        ]
        if !preserveFavorites {
            prefixes.append(detailIndex)
            prefixes.append(favKey)
        }
        for key in defaults.dictionaryRepresentation().keys {
            if preserveFavorites && key == detailIndex {
                if preservedFavIDs.isEmpty {
                    defaults.removeObject(forKey: key)
                } else if let existing = defaults.stringArray(forKey: key) {
                    let kept = existing.filter { preservedFavIDs.contains($0) }
                    if kept.isEmpty {
                        defaults.removeObject(forKey: key)
                    } else {
                        defaults.set(kept, forKey: key)
                    }
                }
                continue
            }
            if preserveFavorites && preservedDetailKeys.contains(key) {
                continue
            }
            if prefixes.contains(where: { key == $0 || key.hasPrefix($0) }) {
                defaults.removeObject(forKey: key)
            }
        }
    }
}

// MARK: - 知识库分类树

struct KnowledgeTreeScreen: View {
    private typealias CategoryNode = KnowledgeOfflineCache.CachedCategory

    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var types: [CategoryNode] = []
    @State private var selectedType: CategoryNode?
    @State private var loading = false
    @State private var hasLoaded = false
    @State private var showingOfflineCache = false
    @State private var loadRequestID = UUID()
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "知识库", back: { dismiss() })
            Group {
                if loading && !hasLoaded && types.isEmpty {
                    ProgressView("正在读取知识分类…").font(.footnote).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if types.isEmpty && (!hasLoaded || error != nil) {
                    EmptyHint(
                        text: error ?? "暂无知识分类",
                        systemImage: error != nil ? "exclamationmark.triangle" : "books.vertical",
                        isError: error != nil,
                        actionTitle: "重试",
                        action: { Task { await load() } }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    PullRefreshScrollView(softEdges: .vertical, refresh: {
                        let task = Task { await load(quiet: true) }
                        await task.value
                    }) {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            if let error {
                                HStack(spacing: 8) {
                                    Text(showingOfflineCache ? "离线模式：正在展示上次缓存的知识分类" : error)
                                        .font(.footnote)
                                        .foregroundColor(showingOfflineCache ? C.warnOrange : C.dangerRed)
                                    Spacer()
                                    Button("重试") { Task { await load(quiet: true) } }
                                        .font(.footnote.weight(.medium))
                                        .foregroundColor(C.barAccent)
                                        .frame(minWidth: 44, minHeight: 44)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                            }

                            Button {
                                selectedType = CategoryNode(id: "", name: "全部文档", depth: 0, childCount: 0)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "doc.text.magnifyingglass")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(C.barAccent)
                                        .frame(width: 22, alignment: .center)
                                    Text("全部文档")
                                        .font(.body)
                                        .foregroundStyle(C.text)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 14)
                                .frame(minHeight: 48)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                            .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)

                            VStack(alignment: .leading, spacing: 6) {
                                Text("知识分类")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(C.sub)
                                    .padding(.horizontal, 4)
                                VStack(spacing: 0) {
                                    if types.isEmpty {
                                        Text("暂无细分知识分类，可点上方查看全部文档")
                                            .font(.footnote)
                                            .foregroundStyle(C.sub)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(14)
                                    } else {
                                        ForEach(Array(types.enumerated()), id: \.element.id) { idx, t in
                                            Button {
                                                selectedType = t
                                            } label: {
                                                HStack(spacing: 10) {
                                                    Image(systemName: t.depth == 0 ? "folder.fill" : "folder")
                                                        .font(.subheadline)
                                                        .foregroundStyle(t.depth == 0 ? C.barAccent : C.sub)
                                                        .frame(width: 22, alignment: .center)
                                                    Text(t.name)
                                                        .font(.body)
                                                        .foregroundStyle(C.text)
                                                        .multilineTextAlignment(.leading)
                                                    Spacer()
                                                    if t.childCount > 0 {
                                                        Text("\(t.childCount) 子类")
                                                            .font(.caption2.monospacedDigit())
                                                            .foregroundColor(C.sub)
                                                            .lineLimit(1)
                                                            .fixedSize(horizontal: true, vertical: false)
                                                            .padding(.horizontal, 7)
                                                            .padding(.vertical, 2)
                                                            .background(C.cardBg, in: Capsule())
                                                    }
                                                    Image(systemName: "chevron.right")
                                                        .font(.caption.weight(.semibold))
                                                        .foregroundStyle(.tertiary)
                                                }
                                                .padding(.leading, 14 + CGFloat(min(t.depth, 4)) * 16)
                                                .padding(.trailing, 14)
                                                .padding(.vertical, 12)
                                                .frame(minHeight: 46)
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.99))
                                            if idx + 1 < types.count {
                                                Divider().padding(.leading, 46)
                                            }
                                        }
                                    }
                                }
                                .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04, shadowRadius: 5, shadowY: 2)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 10)
                        .padding(.bottom, 22)
                    }
                    .background(C.bg)
                }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .push(item: $selectedType) { t in
            KnowledgeDocScreen(typeId: t.id, typeName: t.name)
        }
        .onAppear {
            if types.isEmpty {
                let cached = KnowledgeOfflineCache.loadCategories()
                if !cached.isEmpty {
                    types = cached
                }
            }
        }
        .task {
            if !hasLoaded {
                if !types.isEmpty && KnowledgeOfflineCache.isTreeFresh() {
                    hasLoaded = true
                } else {
                    await load(quiet: !types.isEmpty)
                }
            }
        }
    }

    private func load(quiet: Bool = false) async {
        let reqID = UUID()
        loadRequestID = reqID
        if !quiet || (!hasLoaded && types.isEmpty) { loading = true }
        error = nil
        showingOfflineCache = false
        defer { if loadRequestID == reqID { loading = false } }
        do {
            let raw = try await Net.shared.getQuery(
                "SIPAIIS_LIBRARY/knowledgeType/tree", ["type": "active"])
            try Task.checkCancellation()
            guard loadRequestID == reqID else { return }
            let roots = Self.extractNodes(raw, depth: 0)
            var flattened: [CategoryNode] = []
            var seen = Set<String>()
            func walk(_ nodes: [[String: Any]], depth: Int) {
                guard depth < 32 else { return }
                for node in nodes {
                    let id = Net.str(node, "id")
                    let rawName = Net.str(node, "name")
                    let label = rawName.isEmpty ? Net.str(node, "label") : rawName
                    let text = label.isEmpty ? Net.str(node, "text") : label
                    let children = Self.extractNodes(node["children"] as Any, depth: 0)
                    if !id.isEmpty && seen.insert(id).inserted {
                        flattened.append(CategoryNode(id: id, name: text.isEmpty ? id : text, depth: depth, childCount: children.count))
                    }
                    if !children.isEmpty {
                        walk(children, depth: depth + 1)
                    }
                }
            }
            walk(roots, depth: 0)
            if flattened.isEmpty && !Net.isOK(raw) && !(raw is [Any]) {
                throw APIError.message(Net.message(raw, fallback: "读取知识分类失败"))
            }
            types = flattened
            KnowledgeOfflineCache.saveCategories(flattened)
            KnowledgeOfflineCache.markTreeFetched()
            hasLoaded = true
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && loadRequestID == reqID {
                let cached = KnowledgeOfflineCache.loadCategories()
                if types.isEmpty && !cached.isEmpty {
                    types = cached
                }
                showingOfflineCache = !types.isEmpty
                self.error = error.localizedDescription
            }
        }
    }

    private static func extractNodes(_ value: Any, depth: Int) -> [[String: Any]] {
        guard depth < 32 else { return [] }
        if let arr = Net.objectRows(value) { return arr }
        if let str = value as? String,
           let data = str.data(using: .utf8),
           let decoded = try? JSONSerialization.jsonObject(with: data) {
            return extractNodes(decoded, depth: depth + 1)
        }
        if let dict = value as? [String: Any] {
            for key in ["result", "rows", "data", "list"] {
                if let nested = dict[key] {
                    let parsed = extractNodes(nested, depth: depth + 1)
                    if !parsed.isEmpty { return parsed }
                }
            }
            if !Net.str(dict, "id").isEmpty { return [dict] }
        }
        return []
    }
}

// MARK: - 知识库文档

struct KnowledgeDocScreen: View {
    private typealias CachedDoc = KnowledgeOfflineCache.CachedDoc

    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    let typeId: String
    let typeName: String

    @State private var docs: [CachedDoc] = []
    @State private var selectedDoc: CachedDoc?
    @State private var query = ""
    @State private var appliedQuery = ""
    @State private var page = 0
    @State private var hasMore = false
    @State private var loading = false
    @State private var loadingMore = false
    @State private var hasLoaded = false
    @State private var showingOfflineCache = false
    @State private var updatedAt: Date?
    @State private var loadRequestID = UUID()
    @State private var error: String?
    @State private var lastFailedWasNextPage = false
    @State private var favoritesOnly = false
    @State private var favoriteIDs: Set<String> = []
    @State private var favoriteDocs: [CachedDoc] = []
    private let pageSize = 50

    private var visibleDocs: [CachedDoc] {
        let base: [CachedDoc] = favoritesOnly ? favoriteDocs : docs
        let q = appliedQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (showingOfflineCache || favoritesOnly), !q.isEmpty else { return base }
        return base.filter {
            $0.title.localizedCaseInsensitiveContains(q)
                || RichHTMLFormatter.plainPreview($0.subtitle, maxLength: 320).localizedCaseInsensitiveContains(q)
                || $0.categoryName.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        let displayed = visibleDocs
        return VStack(spacing: 0) {
            BlueHeader(title: typeName, back: { dismiss() })
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索文档", text: $query)
                    .submitLabel(.search)
                    .disableAutocorrection(true)
                    .onSubmit {
                        appliedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !favoritesOnly {
                            Task { await load() }
                        }
                    }
                    .onChange(of: query) { newValue in
                        if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !appliedQuery.isEmpty {
                            appliedQuery = ""
                            if !favoritesOnly {
                                Task { await load() }
                            }
                        }
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                        let hadApplied = !appliedQuery.isEmpty
                        appliedQuery = ""
                        if !favoritesOnly && hadApplied {
                            Task { await load() }
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, query.isEmpty ? 14 : 0)
            .frame(minHeight: 44)
            .adaptiveSearchField()
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 4)

            HStack(spacing: 8) {
                Button {
                    Haptics.selection()
                    favoritesOnly = false
                } label: {
                    Text("全部文档")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(!favoritesOnly ? C.barAccent : C.text)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 34)
                        .liquidGlassChip(selected: !favoritesOnly, tint: C.barAccent)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))

                Button {
                    Haptics.selection()
                    favoriteDocs = KnowledgeOfflineCache.favoriteDocs()
                    favoriteIDs = Set(favoriteDocs.map(\.id))
                    favoritesOnly = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: favoritesOnly ? "star.fill" : "star")
                            .font(.caption2.weight(.semibold))
                        Text(favoriteIDs.isEmpty ? "离线收藏" : "离线收藏(\(favoriteIDs.count))")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(favoritesOnly ? C.partialText : C.text)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 34)
                    .liquidGlassChip(selected: favoritesOnly, tint: C.warnOrange)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 4)
            .onAppear {
                favoriteDocs = KnowledgeOfflineCache.favoriteDocs()
                favoriteIDs = Set(favoriteDocs.map(\.id))
            }

            PullRefreshScrollView(
                updatedAt: updatedAt,
                centerShortContent: !(loading && displayed.isEmpty) && displayed.isEmpty,
                refresh: { await load(quiet: true) }
            ) {
                if loading && displayed.isEmpty {
                    WorkOrderSkeletonList(count: 4)
                } else if displayed.isEmpty {
                    VStack(spacing: 10) {
                        if favoritesOnly {
                            EmptyHint(
                                text: appliedQuery.isEmpty ? "暂无离线收藏文档，点击右侧星标可离线收藏" : "未找到包含「\(appliedQuery)」的收藏文档",
                                systemImage: appliedQuery.isEmpty ? "star" : "magnifyingglass"
                            )
                            if !appliedQuery.isEmpty {
                                Button("清除搜索") {
                                    query = ""
                                    appliedQuery = ""
                                }
                                .buttonStyle(.bordered)
                                .tint(C.barAccent)
                            }
                        } else {
                            EmptyHint(
                                text: error ?? (appliedQuery.isEmpty ? "该分类下暂无文档" : "未找到包含「\(appliedQuery)」的文档")
                            )
                            if error != nil {
                                Button("重试") { Task { await load() } }
                                    .buttonStyle(.bordered)
                                    .tint(C.barAccent)
                            } else if !appliedQuery.isEmpty {
                                Button("清除搜索") {
                                    query = ""
                                    appliedQuery = ""
                                    Task { await load() }
                                }
                                .buttonStyle(.bordered)
                                .tint(C.barAccent)
                            }
                        }
                    }
                } else {
                    LazyVStack(spacing: 10) {
                        if let error, !favoritesOnly, !lastFailedWasNextPage {
                            HStack(spacing: 8) {
                                Text(showingOfflineCache ? "离线模式：正在展示上次缓存的文档（已下载附件可直接查看）" : error)
                                    .font(.footnote)
                                    .foregroundColor(showingOfflineCache ? C.warnOrange : C.dangerRed)
                                Spacer(minLength: 4)
                                Button("重试") { Task { await load(quiet: true) } }
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .buttonStyle(.bordered)
                                    .tint(C.barAccent)
                            }
                            .padding(.horizontal, 4)
                        }
                        ForEach(Array(displayed.enumerated()), id: \.element.id) { index, r in
                            HStack(alignment: .center, spacing: 6) {
                                Button {
                                    selectedDoc = r
                                } label: {
                                    HStack(alignment: .center, spacing: 10) {
                                        AdaptiveIconBadge(
                                            content: .symbol("doc.text.fill"),
                                            accent: C.barAccent,
                                            size: 32
                                        )
                                        VStack(alignment: .leading, spacing: 4) {
                                            HStack(spacing: 6) {
                                                Text(r.title)
                                                    .font(.system(size: 15.5, weight: .medium)).foregroundColor(C.text)
                                                    .lineLimit(2)
                                                    .multilineTextAlignment(.leading)
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                                if !r.version.isEmpty {
                                                    Text(r.version.lowercased().hasPrefix("v") ? r.version : "v\(r.version)")
                                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                                        .foregroundColor(C.barAccent)
                                                        .lineLimit(1)
                                                        .fixedSize(horizontal: true, vertical: false)
                                                        .padding(.horizontal, 6)
                                                        .padding(.vertical, 2)
                                                        .background(C.barAccent.opacity(0.14), in: Capsule())
                                                }
                                                if !r.status.isEmpty && r.status != "1" {
                                                    let statusLabel = r.status == "0" ? "草稿" : r.status
                                                    StatusPill(text: statusLabel, color: C.sub)
                                                }
                                            }
                                            let previewText = RichHTMLFormatter.plainPreview(r.subtitle, maxLength: 180)
                                            if !previewText.isEmpty {
                                                Text(previewText)
                                                    .font(.system(size: 13)).foregroundColor(C.sub)
                                                    .lineLimit(2)
                                                    .multilineTextAlignment(.leading)
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                            }
                                            if !r.categoryName.isEmpty || !r.updatedAt.isEmpty || r.fileCount > 0 {
                                                HStack(spacing: 8) {
                                                    if !r.categoryName.isEmpty && r.categoryName != typeName {
                                                        Text(r.categoryName)
                                                            .font(.caption2)
                                                            .foregroundStyle(C.barAccent)
                                                            .lineLimit(1)
                                                            .minimumScaleFactor(0.84)
                                                    }
                                                    if !r.updatedAt.isEmpty {
                                                        Text(r.updatedAt)
                                                            .font(.caption2.monospacedDigit())
                                                            .foregroundStyle(C.sub)
                                                            .lineLimit(1)
                                                            .fixedSize(horizontal: true, vertical: false)
                                                    }
                                                    if r.fileCount > 0 {
                                                        Label("\(r.fileCount) 附件", systemImage: "paperclip")
                                                            .font(.caption2.monospacedDigit())
                                                            .foregroundStyle(C.sub)
                                                            .lineLimit(1)
                                                            .fixedSize(horizontal: true, vertical: false)
                                                    }
                                                }
                                            }
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(r.id.isEmpty)

                                Button {
                                    Haptics.selection()
                                    let starred = KnowledgeOfflineCache.toggleFavorite(r)
                                    favoriteDocs = KnowledgeOfflineCache.favoriteDocs()
                                    favoriteIDs = Set(favoriteDocs.map(\.id))
                                    app.show(starred ? "已加入离线收藏" : "已取消离线收藏", style: starred ? .success : .info)
                                } label: {
                                    Image(systemName: favoriteIDs.contains(r.id) ? "star.fill" : "star")
                                        .font(.subheadline)
                                        .foregroundStyle(favoriteIDs.contains(r.id) ? C.warnOrange : C.mutedIcon)
                                        .frame(width: 44, height: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(favoriteIDs.contains(r.id) ? "取消收藏 \(r.title)" : "离线收藏 \(r.title)")

                                Button {
                                    selectedDoc = r
                                } label: {
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                        .frame(width: 22, height: 44, alignment: .trailing)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(r.id.isEmpty)
                                .accessibilityHidden(true)
                            }
                            .padding(.leading, 12)
                            .padding(.trailing, 10)
                            .padding(.vertical, 10)
                            .elevatedCard(cornerRadius: 14, shadowRadius: 5)
                            .onAppear {
                                if !showingOfflineCache && !favoritesOnly && hasMore && !loading && error == nil && index >= displayed.count - 3 {
                                    Task { await load(nextPage: true) }
                                }
                            }
                        }
                        if !showingOfflineCache && !favoritesOnly {
                            ListPaginationFooter(
                                loadingMore: loadingMore,
                                hasMore: hasMore,
                                error: lastFailedWasNextPage ? error : nil,
                                count: displayed.count,
                                itemUnit: "份文档",
                                onLoadMore: { Task { await load(nextPage: true) } }
                            )
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
            }
            .softScrollEdges(.bottom)
            .dismissKeyboardOnDrag()
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .push(item: $selectedDoc) { doc in
            KnowledgeAttachmentScreen(
                documentID: doc.id,
                title: doc.title,
                initialSummary: doc.subtitle,
                initialVersion: doc.version,
                initialUpdatedAt: doc.updatedAt
            )
        }
        .onAppear {
            if docs.isEmpty {
                let cached = KnowledgeOfflineCache.loadDocs(forTypeId: typeId)
                if !cached.isEmpty { docs = cached }
            }
        }
        .task {
            if !hasLoaded {
                if !docs.isEmpty && KnowledgeOfflineCache.isDocsFresh(forTypeId: typeId) {
                    page = 1
                    hasMore = docs.count >= pageSize
                    hasLoaded = true
                } else {
                    await load(quiet: !docs.isEmpty)
                }
            }
        }
    }

    private func decodeDoc(_ item: [String: Any], index: Int) -> CachedDoc {
        let generic = GenericRow.from(item, index: index)
        let id = Net.str(item, "id")
        let version = PlantReadingValue.clean(Net.str(item, "version").isEmpty ? Net.str(item, "versionNum") : Net.str(item, "version"))
        let updatedRaw = [Net.str(item, "updt"), Net.str(item, "updateTime"), Net.str(item, "updatedt"), Net.str(item, "insdt")]
            .map { WorkOrderIssuerInfo.cleanTimestamp($0) }
            .first { !$0.isEmpty } ?? ""
        let updatedDate = updatedRaw.isEmpty ? "" : String(updatedRaw.prefix(10))
        let catName = PlantReadingValue.clean(
            Net.str(item, "typeName").isEmpty
                ? Net.str(Net.dict(item["knowledgeType"]), "name")
                : Net.str(item, "typeName")
        )
        let fileCount = Net.optionalInt(item, "fileCount")
            ?? Net.optionalInt(item, "attachmentCount")
            ?? (Net.array(item, key: "_files").count > 0 ? Net.array(item, key: "_files").count : Net.array(item, key: "files").count)
        let summary = [Net.str(item, "comment"), Net.str(item, "summary"), Net.str(item, "remark"), generic.subtitle]
            .map { PlantReadingValue.clean($0) }
            .first { !$0.isEmpty && $0 != generic.title } ?? ""
        return CachedDoc(
            id: id.isEmpty ? generic.id : id,
            title: generic.title,
            subtitle: summary,
            status: generic.status,
            version: version,
            updatedAt: updatedDate,
            categoryName: catName,
            fileCount: fileCount
        )
    }

    private func load(quiet: Bool = false, nextPage: Bool = false) async {
        if nextPage && (loading || !hasMore) { return }
        let reqID = UUID()
        loadRequestID = reqID
        let requestedPage = nextPage ? page + 1 : 1
        if !quiet || (!hasLoaded && docs.isEmpty) || nextPage { loading = true }
        loadingMore = nextPage
        error = nil
        lastFailedWasNextPage = false
        showingOfflineCache = false
        defer {
            if loadRequestID == reqID {
                loading = false
                loadingMore = false
            }
        }
        do {
            let trimmed = appliedQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            let raw = try await Net.shared.getQuery(
                "SIPAIIS_LIBRARY/knowledge/searchDocument",
                ["typeId": typeId, "page": String(requestedPage), "rows": String(pageSize), "status": "1",
                 "roleIds": Net.shared.roleIDs.joined(separator: ","),
                 "versiontag": "latest", "comment": trimmed, "sort": "insdt", "isAsc": "false"])
            try Task.checkCancellation()
            guard loadRequestID == reqID else { return }
            let arr = Self.extractRows(raw, depth: 0)
            if arr.isEmpty && !Net.isOK(raw) && !(raw is [Any]) {
                throw APIError.message(Net.message(raw, fallback: "读取文档列表失败"))
            }
            let baseOffset = (requestedPage - 1) * pageSize
            let incoming = arr.enumerated().map { decodeDoc($0.element, index: baseOffset + $0.offset) }
            if nextPage {
                var seen = Set(docs.map(\.id))
                docs.append(contentsOf: incoming.filter { seen.insert($0.id).inserted })
            } else {
                var seen = Set<String>()
                let unique = incoming.filter { seen.insert($0.id).inserted }
                docs = unique
                if trimmed.isEmpty {
                    KnowledgeOfflineCache.saveDocs(unique, forTypeId: typeId)
                    KnowledgeOfflineCache.markDocsFetched(forTypeId: typeId)
                }
                updatedAt = Date()
            }
            page = requestedPage
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            let total = max(Net.int(root, "total"), Net.int(result, "total"))
            hasMore = !arr.isEmpty && (total > 0 ? page * pageSize < total : arr.count == pageSize)
            hasLoaded = true
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && loadRequestID == reqID {
                var hydratedOffline = false
                if !nextPage && docs.isEmpty {
                    let cached = KnowledgeOfflineCache.loadDocs(forTypeId: typeId)
                    if !cached.isEmpty {
                        docs = cached
                        hydratedOffline = true
                    }
                }
                showingOfflineCache = !nextPage && !docs.isEmpty && (hydratedOffline || updatedAt == nil)
                self.error = error.localizedDescription
                self.lastFailedWasNextPage = nextPage
            }
        }
    }

    private static func extractRows(_ value: Any, depth: Int) -> [[String: Any]] {
        guard depth < 32 else { return [] }
        if let arr = Net.objectRows(value) { return arr }
        if let str = value as? String,
           let data = str.data(using: .utf8),
           let decoded = try? JSONSerialization.jsonObject(with: data) {
            return extractRows(decoded, depth: depth + 1)
        }
        if let d = value as? [String: Any] {
            for k in ["rows", "result", "list", "data"] {
                if let nested = d[k] {
                    let parsed = extractRows(nested, depth: depth + 1)
                    if !parsed.isEmpty { return parsed }
                }
            }
        }
        return []
    }
}

// MARK: - 设备查询

struct EquipmentSearchScreen: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    var unitOverride = ""
    var sectionId = ""
    var sectionName = ""
    var onSelect: (([String: Any]) -> Void)? = nil
    @State private var keyword = ""
    @State private var equipmentClass = ""
    @State private var classes: [FormOption] = []
    @State private var rows: [[String: Any]] = []
    @State private var indexedRows: [IdentifiableEquipmentRow] = []
    @State private var totalCount = 0
    @State private var page = 0
    @State private var hasMore = false
    @State private var activeKeyword = ""
    @State private var activeClass = ""
    @State private var activeUnit = ""
    @State private var loading = false
    @State private var loadingMore = false
    @State private var error: String?
    @State private var lastFailedWasNextPage = false
    @State private var updatedAt: Date?
    @State private var lastLoadedKey = ""
    @State private var isScreenVisible = false
    @State private var pendingForegroundReload = false
    @State private var searchRequestID = UUID()
    @State private var selectedEquipment: IdentifiableEquipmentRow?

    @MainActor
    private static var defaultPage1MemoryCache: [String: (rows: [[String: Any]], total: Int, savedAt: Date)] = [:]

    @MainActor
    private static func page1MemKey(diskKey: String) -> String {
        "\(DiskSWRCache.currentNamespace())|\(diskKey)"
    }

    private let pageSize = 20

    private var effectiveUnit: String {
        unitOverride.isEmpty ? app.unit : unitOverride
    }

    private struct IdentifiableEquipmentRow: Identifiable {
        let id: String
        let index: Int
        let data: [String: Any]
    }

    private func rebuildIndexedRows(from list: [[String: Any]]) -> [IdentifiableEquipmentRow] {
        var seen = Set<String>()
        return list.enumerated().map { idx, row in
            let rawID = Net.str(row, "id")
            let stableID = (!rawID.isEmpty && seen.insert(rawID).inserted) ? rawID : "eq-\(idx)"
            return IdentifiableEquipmentRow(id: stableID, index: idx, data: row)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            SearchBlueHeader(
                placeholder: "搜索设备名称",
                text: $keyword,
                onBack: { dismiss() },
                onSubmit: { Task { await search() } },
                onClear: {}
            )
            if !sectionName.isEmpty {
                Label(sectionName, systemImage: "mappin")
                    .font(.subheadline).foregroundColor(C.sub)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.top, 8)
            }
            HStack(spacing: 8) {
                let classLabel = HStack {
                    Text(classes.first { $0.id == equipmentClass }?.name ?? "全部类型")
                        .font(.subheadline)
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(C.sub)
                }
                .foregroundColor(.primary)
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .adaptiveInputControl(in: Capsule(), legacyCornerRadius: 10)

                Menu {
                    Button { selectClass("") } label: {
                        if equipmentClass.isEmpty { Label("全部类型", systemImage: "checkmark") }
                        else { Text("全部类型") }
                    }
                    ForEach(classes) { item in
                        Button { selectClass(item.id) } label: {
                            if equipmentClass == item.id { Label(item.name, systemImage: "checkmark") }
                            else { Text(item.name) }
                        }
                    }
                } label: {
                    classLabel
                }
                .accessibilityLabel("设备类型")
                .accessibilityValue(classes.first { $0.id == equipmentClass }?.name ?? "全部类型")

                if onSelect == nil && unitOverride.isEmpty && app.orgUnits.count > 1 {
                    let unitLabel = HStack(spacing: 4) {
                        Text(app.unitName)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(C.barAccent)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: 132, minHeight: 44)
                    .adaptiveInputControl(in: Capsule(), legacyCornerRadius: 10)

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
                        unitLabel
                    }
                    .accessibilityLabel("切换厂区")
                    .accessibilityValue(app.unitName)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            let showInitialLoading = updatedAt == nil && error == nil && rows.isEmpty
            PullRefreshScrollView(updatedAt: updatedAt,
                                  centerShortContent: !showInitialLoading && rows.isEmpty,
                                  refresh: {
                                      if classes.isEmpty { Task { await loadClasses() } }
                                      await search(quiet: true)
                                  }) {
                if showInitialLoading {
                    WorkOrderSkeletonList()
                } else if rows.isEmpty {
                    if let error = error {
                        EmptyHint(
                            text: error,
                            systemImage: "exclamationmark.triangle",
                            isError: true,
                            actionTitle: "重试",
                            action: {
                                Task {
                                    if classes.isEmpty { await loadClasses() }
                                    await search()
                                }
                            }
                        )
                    } else if hasMore {
                        EmptyHint(
                            text: "当前页设备均已过滤，可继续加载下一页",
                            systemImage: "gearshape.2",
                            actionTitle: "加载下一页",
                            action: { Task { await search(nextPage: true) } }
                        )
                    } else {
                        EmptyHint(
                            text: onSelect != nil && !sectionId.isEmpty && activeKeyword.isEmpty
                                ? "该工艺段暂无可选设备" : "未找到设备",
                            systemImage: "gearshape.2"
                        )
                    }
                } else {
                    let items = indexedRows
                    LazyVStack(spacing: 10) {
                        if let err = error, !lastFailedWasNextPage {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.footnote)
                                    .foregroundColor(C.dangerRed)
                                Text(err)
                                    .font(.footnote)
                                    .foregroundColor(C.dangerRed)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button("重试") {
                                    Task { await search(quiet: true) }
                                }
                                .font(.footnote.weight(.semibold))
                                .foregroundColor(C.barAccent)
                                .frame(minWidth: 44, minHeight: 44)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                            .background(C.dangerRed.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        if totalCount > 0 {
                            HStack {
                                Text("共 \(totalCount) 台设备")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(C.sub)
                                Spacer()
                            }
                            .padding(.horizontal, 2)
                        }
                        ForEach(items) { item in
                            let row = item.data
                            let name = Net.str(row, "equipmentname")
                            Button {
                                Haptics.selection()
                                if let onSelect = onSelect {
                                    onSelect(row)
                                    dismiss()
                                } else {
                                    selectedEquipment = item
                                }
                            } label: {
                                equipmentRow(row, name: name)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.985))
                            .onAppear {
                                if hasMore && !loading && error == nil && item.index >= items.count - 3 {
                                    Task { await search(nextPage: true) }
                                }
                            }
                        }
                        ListPaginationFooter(
                            loadingMore: loadingMore,
                            hasMore: hasMore,
                            error: lastFailedWasNextPage ? error : nil,
                            count: items.count,
                            itemUnit: "台设备",
                            onLoadMore: {
                                Task { await search(nextPage: error == nil ? true : lastFailedWasNextPage, quiet: error != nil && !lastFailedWasNextPage) }
                            }
                        )
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 16)
                }
            }
            .softScrollEdges(.bottom)
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .onChange(of: keyword) { newValue in
            if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !activeKeyword.isEmpty {
                Task { await search() }
            }
        }
        .push(item: $selectedEquipment) { item in
            EquipmentCardScreen(equipment: item.data)
                .environmentObject(app)
        }
        .onAppear {
            isScreenVisible = true
            if rows.isEmpty && updatedAt == nil && keyword.isEmpty && equipmentClass.isEmpty {
                let dKey = "eq_search_p1_v1|\(effectiveUnit)|\(sectionId)"
                if let mem = Self.defaultPage1MemoryCache[Self.page1MemKey(diskKey: dKey)] {
                    rows = mem.rows
                    indexedRows = rebuildIndexedRows(from: mem.rows)
                    page = mem.rows.isEmpty ? 0 : 1
                    activeKeyword = ""
                    activeClass = ""
                    activeUnit = effectiveUnit
                    totalCount = mem.total > 0 ? mem.total : mem.rows.count
                    hasMore = !mem.rows.isEmpty && (mem.total > 0 ? pageSize < mem.total : mem.rows.count == pageSize)
                    updatedAt = mem.savedAt
                    loading = false
                }
            }
            if pendingForegroundReload {
                pendingForegroundReload = false
                Task { await search(quiet: !rows.isEmpty) }
            }
        }
        .onDisappear {
            isScreenVisible = false
        }
        .onChange(of: app.foregroundRefresh) { _ in
            if isScreenVisible {
                Task { await search(quiet: !rows.isEmpty) }
            } else {
                pendingForegroundReload = true
            }
        }
        .task(id: effectiveUnit) {
            let key = effectiveUnit
            if updatedAt != nil && error == nil && lastLoadedKey == key { return }
            let isQuiet = updatedAt != nil && activeUnit == effectiveUnit
            async let list: Void = search(quiet: isQuiet)
            if classes.isEmpty {
                async let filters: Void = loadClasses()
                _ = await (list, filters)
            } else {
                await list
            }
            if !Task.isCancelled && error == nil {
                lastLoadedKey = key
            }
        }
    }

    private func selectClass(_ id: String) {
        guard equipmentClass != id else { return }
        Haptics.selection()
        equipmentClass = id
        Task { await search() }
    }

    private func equipmentRow(_ row: [String: Any], name: String) -> some View {
        let level = Net.str(Net.dict(row["equipmentLevel"]), "levelname")
        let configuredType = Net.str(Net.dict(row["equipmentTypeNumber"]), "name")
        let type = configuredType.isEmpty ? Net.str(Net.dict(row["equipmentClass"]), "name") : configuredType
        let section = Net.str(Net.dict(row["processSection"]), "name")
        let statuses = ["0": "停用", "1": "在用", "2": "封存", "3": "报废待处理"]
        let status = statuses[Net.str(row, "equipmentstatus")] ?? "未知"
        let runCode = PlantReadingValue.clean(Net.str(row, "runningStatus"))
        let runMap: [String: (text: String, color: Color)] = [
            "0": ("停止", C.sub),
            "1": ("运行中", C.okGreen),
            "2": ("故障", C.dangerRed),
            "3": ("检修", C.warnOrange)
        ]
        let runBadge = runMap[runCode]
        let plantOrPos: (label: String, val: String) = {
            let pos = PlantReadingValue.clean(Net.str(row, "installposition").isEmpty ? Net.str(row, "installationposition") : Net.str(row, "installposition"))
            let plant = PlantReadingValue.clean(Net.str(Net.dict(row["unit"]), "name").isEmpty ? Net.str(row, "unitName") : Net.str(Net.dict(row["unit"]), "name"))
            if (app.isAggregateUnit || app.orgUnits.count > 1) && !plant.isEmpty {
                return ("所属厂区", plant)
            }
            return ("安装位置", pos.isEmpty ? plant : pos)
        }()
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 8) {
                    Text(name)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 6)
                    StatusPill(text: status, color: status == "在用" ? C.infoTeal : C.sub)
                    if onSelect == nil {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .padding(.top, 4)
                            .accessibilityHidden(true)
                    }
                }
                if runBadge != nil || !level.isEmpty {
                    HStack(spacing: 6) {
                        if let runBadge { StatusPill(text: runBadge.text, color: runBadge.color) }
                        if !level.isEmpty { StatusPill(text: level, color: C.barAccent) }
                    }
                }
            }
            .padding(12)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    equipmentField("设备编号", Net.str(row, "equipmentcardid"), monospaced: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    equipmentField("设备类型", type)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(alignment: .top, spacing: 12) {
                    equipmentField("工艺位置", section)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    equipmentField("规格型号", Net.str(row, "equipmentmodelname"))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(alignment: .top, spacing: 12) {
                    equipmentField("制造厂家", Net.str(row, "equipmentmanufacturer"))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    equipmentField(plantOrPos.label, plantOrPos.val)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(12)
        }
        .foregroundColor(C.text)
        .elevatedCard(cornerRadius: 14, shadowOpacity: 0.04)
    }

    private func equipmentField(_ label: String, _ value: String, monospaced: Bool = false) -> some View {
        let cleaned = PlantReadingValue.clean(value)
        return VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundColor(C.sub)
            Group {
                if monospaced {
                    Text(cleaned.isEmpty ? "—" : cleaned).font(.system(size: 14).monospacedDigit())
                } else {
                    Text(cleaned.isEmpty ? "—" : cleaned).font(.system(size: 14))
                }
            }
            .foregroundColor(cleaned.isEmpty ? C.sub : C.text)
            .multilineTextAlignment(.leading)
        }
    }

    @MainActor
    private static var cachedClassesEntry: (server: String, classes: [FormOption], savedAt: Date)?

    @MainActor
    static func clearClassCache() {
        cachedClassesEntry = nil
        defaultPage1MemoryCache.removeAll()
    }

    private func loadClasses() async {
        let server = Net.server
        if let cached = Self.cachedClassesEntry,
           cached.server == server,
           Date().timeIntervalSince(cached.savedAt) < 600,
           !cached.classes.isEmpty {
            classes = cached.classes
            return
        }
        if let disk = await DiskSWRCache.shared.load(
            [FormOption].self,
            namespace: DiskSWRCache.currentNamespace(),
            key: "eq_class_tree_v1",
            freshTTL: 12 * 3600,
            maxStaleTTL: 7 * 86400
        ), !disk.value.isEmpty {
            classes = disk.value
            Self.cachedClassesEntry = (server, disk.value, disk.savedAt)
            if disk.isFresh { return }
        }
        do {
            let data = try await Net.shared.getQuery(
                "SIPAIIS_Equipment/equipment/equipmentClass/getEquipmentClassTree.do", [:], background: true)
            try Task.checkCancellation()
            let parsed = FormOption.treeOptions(from: data, users: false).filter { FormOption.showsProcessItem($0.name) }
            classes = parsed
            if !parsed.isEmpty {
                Self.cachedClassesEntry = (server, parsed, Date())
                DiskSWRCache.shared.save(parsed, namespace: DiskSWRCache.currentNamespace(), key: "eq_class_tree_v1")
            }
        } catch {
            // 保留已加载的设备分类，避免瞬时网络抖动清空筛选项
        }
    }

    private func search(nextPage: Bool = false, quiet: Bool = false) async {
        if nextPage && loading { return }
        let reqID = UUID()
        searchRequestID = reqID
        defer {
            if searchRequestID == reqID {
                loading = false
                loadingMore = false
            }
        }
        let targetUnit = effectiveUnit
        let targetClass = equipmentClass
        let requestedNextPage = nextPage && targetUnit == activeUnit && targetClass == activeClass
        let requestedPage = requestedNextPage ? page + 1 : 1
        let query = requestedNextPage ? activeKeyword : keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        let filterChanged = query != activeKeyword || targetClass != activeClass || targetUnit != activeUnit
        let defaultDiskKey = (requestedPage == 1 && query.isEmpty && targetClass.isEmpty)
            ? "eq_search_p1_v1|\(targetUnit)|\(sectionId)"
            : nil
        var effectiveQuiet = quiet
        if let diskKey = defaultDiskKey, (rows.isEmpty || filterChanged) {
            let mKey = Self.page1MemKey(diskKey: diskKey)
            if let mem = Self.defaultPage1MemoryCache[mKey] {
                rows = mem.rows
                indexedRows = rebuildIndexedRows(from: mem.rows)
                page = mem.rows.isEmpty ? 0 : 1
                activeKeyword = ""
                activeClass = ""
                activeUnit = targetUnit
                totalCount = mem.total > 0 ? mem.total : mem.rows.count
                hasMore = !mem.rows.isEmpty && (mem.total > 0 ? pageSize < mem.total : mem.rows.count == pageSize)
                updatedAt = mem.savedAt
                error = nil
                effectiveQuiet = true
                if Date().timeIntervalSince(mem.savedAt) <= 60 && !quiet {
                    loading = false
                    return
                }
            } else {
                if rows.isEmpty { loading = true }
                if let hit = await DiskSWRCache.shared.loadRawData(
                    namespace: DiskSWRCache.currentNamespace(),
                    key: diskKey,
                    freshTTL: 60,
                    maxStaleTTL: 24 * 3600
                ) {
                    let decoded: (rows: [[String: Any]], total: Int)? = await Task.detached(priority: .userInitiated) {
                        guard let obj = try? JSONSerialization.jsonObject(with: hit.value) as? [String: Any],
                              let list = Net.objectRows(obj["rows"]) else { return nil }
                        return (list, Net.int(obj, "total"))
                    }.value
                    if let decoded, searchRequestID == reqID {
                        rows = decoded.rows
                        indexedRows = rebuildIndexedRows(from: decoded.rows)
                        page = 1
                        activeKeyword = ""
                        activeClass = ""
                        activeUnit = targetUnit
                        totalCount = decoded.total > 0 ? decoded.total : decoded.rows.count
                        hasMore = !decoded.rows.isEmpty && (decoded.total > 0 ? pageSize < decoded.total : decoded.rows.count == pageSize)
                        updatedAt = hit.savedAt
                        error = nil
                        effectiveQuiet = true
                        Self.defaultPage1MemoryCache[mKey] = (decoded.rows, decoded.total, hit.savedAt)
                        if hit.isFresh && !quiet {
                            loading = false
                            return
                        }
                    }
                }
            }
        }
        guard !Task.isCancelled, searchRequestID == reqID else { return }
        if !requestedNextPage && (!effectiveQuiet || (filterChanged && rows.isEmpty)) {
            rows = []
            indexedRows = []
            page = 0
            hasMore = false
            updatedAt = nil
        }
        if !effectiveQuiet || requestedNextPage { loading = true }
        loadingMore = requestedNextPage
        error = nil
        lastFailedWasNextPage = false
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_Equipment/equipment/getList.do",
                ["unitId": targetUnit, "search_name": query, "page": String(requestedPage),
                 "rows": String(pageSize), "pSectionId": sectionId, "equipmentCardClass": targetClass,
                 "sort": "insdt", "order": "desc"])
            try Task.checkCancellation()
            guard searchRequestID == reqID else { return }
            let root = Net.dict(raw)
            let result = Net.dict(root["result"])
            let records: Any = result["rows"] ?? root["rows"] ?? result["list"] ?? raw
            guard let received = Net.objectRows(records) else {
                throw APIError.message("未获取到设备列表")
            }
            var current = requestedNextPage ? rows : []
            var ids = Set(current.map { Net.str($0, "id") })
            current.append(contentsOf: received.filter {
                let id = Net.str($0, "id")
                let name = Net.str($0, "equipmentname")
                let section = Net.str(Net.dict($0["processSection"]), "name")
                return !id.isEmpty && FormOption.showsProcessItem(name) && FormOption.showsProcessItem(section)
                    && ids.insert(id).inserted
            })
            rows = current
            indexedRows = rebuildIndexedRows(from: current)
            page = requestedPage
            activeKeyword = query
            activeClass = targetClass
            activeUnit = targetUnit
            if !requestedNextPage { updatedAt = Date() }
            let total = max(Net.int(root, "total"), Net.int(result, "total"))
            totalCount = total > 0 ? total : current.count
            hasMore = !received.isEmpty && (total > 0 ? page * pageSize < total : received.count == pageSize)
            if let diskKey = defaultDiskKey {
                let mKey = Self.page1MemKey(diskKey: diskKey)
                Self.defaultPage1MemoryCache[mKey] = (current, totalCount, updatedAt ?? Date())
                if Self.defaultPage1MemoryCache.count > 12,
                   let oldest = Self.defaultPage1MemoryCache.min(by: { $0.value.savedAt < $1.value.savedAt })?.key,
                   oldest != mKey {
                    Self.defaultPage1MemoryCache.removeValue(forKey: oldest)
                }
                let ns = DiskSWRCache.currentNamespace()
                let payload: [String: Any] = ["rows": current, "total": totalCount]
                Task.detached(priority: .utility) {
                    if JSONSerialization.isValidJSONObject(payload),
                       let data = try? JSONSerialization.data(withJSONObject: payload) {
                        DiskSWRCache.shared.saveRawData(data, namespace: ns, key: diskKey)
                    }
                }
            }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) && searchRequestID == reqID {
                if !effectiveQuiet || rows.isEmpty {
                    self.error = error.localizedDescription
                }
                self.lastFailedWasNextPage = requestedNextPage
            }
        }
    }
}
