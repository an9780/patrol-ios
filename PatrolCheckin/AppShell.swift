import SwiftUI
import UIKit

// MARK: - 配色（全部取自 APK res/values/colors.xml）

enum C {
    static let bar = Color(hex: 0x2748F1)          // bar_color / task_top_blue / pro_task_tab_sel
    static let blue = Color(hex: 0x419DE4)         // blue / colorPrimary
    static let gradStart = Color(hex: 0x4C76F8)    // bg_patrol_task_detail 渐变起
    static let gradEnd = Color(hex: 0x2541EF)      // 渐变止
    static let pointUncom = Color(hex: 0xF9F9F9)   // bg_patrol_point_uncom
    static let pointCom = Color(hex: 0xE2EDFB)
    static let pointArea = Color(hex: 0x828585)    // bg_patrol_point_area
    static let errorYellow = Color(hex: 0xFF8400)  // error_yellow
    static let grayText = Color(hex: 0xA8A8A8)     // gray_text
    static let tabSel = Color(hex: 0x2748F1)       // pro_task_tab_sel
    static let tabUnsel = Color(hex: 0x797979)     // pro_task_tab_unsel
    static let doingBg = Color(hex: 0xE5F0FF)      // bg_task_doing
    static let tabTextGray = Color(hex: 0xD4DAE0)  // tab_text_gray
    static let line = Color(hex: 0xE5E5E5)
    static let text = Color.black
    static let sub = Color(hex: 0x666666)
    static let bg = Color(hex: 0xF6F6F6)
    // 兼容旧代码里的名字
    static let cyan = Color(hex: 0x419DE4)
    static let greenBar = Color(hex: 0x2748F1)
    static let cardBg = Color(hex: 0xF9F9F9)
    static let cardBorder = Color(hex: 0xE5E5E5)
    static let blueDark = Color(hex: 0x2541EF)
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: 1)
    }
}

// MARK: - 全局状态

@MainActor
final class AppState: ObservableObject {
    @Published var loggedIn = false
    @Published var caption = ""
    @Published private(set) var totalLoginHours = ""
    @Published private(set) var lastLogin = ""
    @Published var unit: String {
        didSet {
            if loggedIn && !unit.isEmpty {
                PersistedSession.updateUnit(unit)
            }
        }
    }
    @Published private(set) var orgUnits: [OrgUnit] = []
    @Published private(set) var plants: [FormOption] = []
    @Published private(set) var plantError: String?
    @Published private(set) var loadingPlants = false
    var currentOrgUnit: OrgUnit? { orgUnits.first { $0.id == unit } }
    var unitName: String {
        if let name = currentOrgUnit?.name, !name.isEmpty { return name }
        if let name = plants.first(where: { $0.id == unit })?.name, !name.isEmpty { return name }
        return orgUnits.isEmpty && plants.isEmpty ? "正在加载…" : unit
    }
    var isAggregateUnit: Bool { currentOrgUnit?.isAggregate == true }
    var showsRunOverview: Bool { currentOrgUnit?.showsRunOverview == true }
    var isGroupCompanyUnit: Bool { currentOrgUnit?.isGroupCompany == true }
    var hasMultipleUnits: Bool { orgUnits.count > 1 }
    @Published var user: String
    var currentUserName: String { caption.isEmpty ? user : caption }
    var currentUserOption: FormOption? {
        let id = Net.shared.userid
        guard loggedIn, !id.isEmpty else { return nil }
        return FormOption(id: id, name: currentUserName)
    }
    @Published private(set) var recentAccounts: [String]
    @Published var date: String
    @Published var busy = false
    @Published var toast: String?
    @Published var tab = 0
    @Published private(set) var rememberPassword: Bool
    @Published private(set) var autoLogin: Bool
    @Published private(set) var foregroundRefresh = 0
    private var attemptedAutoLogin = false

    init() {
        let d = UserDefaults.standard
        unit = ""
        let previousUser = d.string(forKey: "user") ?? ""
        user = previousUser
        recentAccounts = d.stringArray(forKey: "recentAccounts") ?? (previousUser.isEmpty ? [] : [previousUser])
        date = AppState.today()
        let remember = d.bool(forKey: "rememberPassword")
        rememberPassword = remember
        autoLogin = remember && d.bool(forKey: "autoLogin")

        let isUITest = ProcessInfo.processInfo.arguments.contains("--patrol-ui-test")
            || ProcessInfo.processInfo.arguments.contains("--camera-playback-test")
        if !isUITest, let saved = PersistedSession.load() {
            Net.shared.restorePersistedSession(saved)
            user = saved.user
            unit = saved.unit
            caption = saved.caption
            totalLoginHours = saved.totalLoginHours
            lastLogin = saved.lastLogin
            let cachedUnits = Self.loadCachedOrgUnits(userid: saved.userid)
            if !cachedUnits.isEmpty {
                orgUnits = cachedUnits
                let leaf = cachedUnits.filter(\.isPlant).map { FormOption(id: $0.id, name: $0.name) }
                plants = leaf.isEmpty ? cachedUnits.map { FormOption(id: $0.id, name: $0.name) } : leaf
            }
            attemptedAutoLogin = true
            loggedIn = true
        }
        Net.shared.onSessionExpired = { [weak self] in
            guard let self, self.loggedIn else { return }
            self.handleExpiredSession()
        }
    }

    private func handleExpiredSession() {
        attemptedAutoLogin = true
        PersistedSession.clear()
        Net.shared.clear()
        tab = 0
        loggedIn = false
        show("登录会话已过期，请重新登录")
    }

    private static func orgUnitsCacheKey(userid: String) -> String {
        "com.patrol.checkin.orgUnits.\(Net.server).\(userid)"
    }

    private static func loadCachedOrgUnits(userid: String) -> [OrgUnit] {
        guard !userid.isEmpty,
              let data = UserDefaults.standard.data(forKey: orgUnitsCacheKey(userid: userid)),
              let decoded = try? JSONDecoder().decode([OrgUnit].self, from: data) else {
            return []
        }
        return decoded
    }

    private static func saveCachedOrgUnits(_ units: [OrgUnit], userid: String) {
        guard !userid.isEmpty, !units.isEmpty,
              let data = try? JSONEncoder().encode(units) else { return }
        UserDefaults.standard.set(data, forKey: orgUnitsCacheKey(userid: userid))
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func today() -> String {
        dayFormatter.string(from: Date())
    }

    func show(_ m: String) {
        toast = m
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            if self?.toast == m { self?.toast = nil }
        }
    }

    func setRememberPassword(_ enabled: Bool) {
        rememberPassword = enabled
        UserDefaults.standard.set(enabled, forKey: "rememberPassword")
        if !enabled {
            RememberedLogin.clear(user: user)
            setAutoLogin(false)
        }
    }

    func setAutoLogin(_ enabled: Bool) {
        if enabled && !rememberPassword { setRememberPassword(true) }
        autoLogin = enabled
        UserDefaults.standard.set(enabled, forKey: "autoLogin")
    }

    func savedPassword() -> String {
        guard rememberPassword else { return "" }
        return RememberedLogin.password(for: user) ?? ""
    }

    func chooseAccount(_ account: String) {
        guard account != user, recentAccounts.contains(account) else { return }
        rememberPassword = RememberedLogin.password(for: account) != nil
        user = account
        setAutoLogin(false)
    }

    func refreshAfterReturningToForeground() {
        guard loggedIn else { return }
        let today = Self.today()
        if date != today { date = today }
        foregroundRefresh += 1
    }

    func passwordDidChange(_ password: String) {
        Net.shared.updateSessionPassword(password, for: user)
        PersistedSession.updatePassword(password, for: user)
        if rememberPassword && !RememberedLogin.save(user: user, password: password) {
            RememberedLogin.clear(user: user)
            setAutoLogin(false)
            show("新密码未能保存到钥匙串。")
        }
    }

    func loginOnLaunch(password: String) async {
        guard !attemptedAutoLogin else { return }
        attemptedAutoLogin = true
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--patrol-ui-test") { return }
        #endif
        if autoLogin && !password.isEmpty { await login(password: password) }
    }

    func login(password: String) async {
        guard !busy, !user.isEmpty, !password.isEmpty else { return }
        busy = true
        defer { busy = false }
        let account = user
        do {
            let r = try await Net.shared.login(user: account, password: password)
            await loadPlants()
            let initialUnitID = OrgUnit.defaultUnit(in: orgUnits, bizid: r.bizid)?.id
                ?? plants.first(where: { $0.id == r.bizid })?.id
                ?? plants.first?.id
                ?? (r.bizid.isEmpty ? nil : r.bizid)
            guard let initialUnitID else {
                Net.shared.clear()
                throw APIError.message("账号未返回所属单位，请联系管理员核对角色。")
            }
            unit = initialUnitID
            date = AppState.today()
            caption = r.caption
            totalLoginHours = r.totalLoginHours
            lastLogin = r.lastLogin
            if rememberPassword && !RememberedLogin.save(user: account, password: password) {
                RememberedLogin.clear(user: account)
                setAutoLogin(false)
                show("登录成功，密码未能保存到钥匙串。")
            }
            recentAccounts.removeAll { $0 == account }
            recentAccounts.insert(account, at: 0)
            UserDefaults.standard.set(recentAccounts, forKey: "recentAccounts")
            UserDefaults.standard.set(rememberPassword, forKey: "rememberPassword")
            UserDefaults.standard.set(account, forKey: "user")
            PersistedSession.save(PersistedSession(
                server: Net.server,
                user: account,
                password: password,
                token: r.token,
                userid: r.userid,
                caption: r.caption,
                bizid: r.bizid,
                roleIDs: r.roleIDs,
                unit: initialUnitID,
                totalLoginHours: r.totalLoginHours,
                lastLogin: r.lastLogin
            ))
            loggedIn = true
        } catch {
            show("登录失败：\(error.localizedDescription)")
        }
    }

    func loadPlants() async {
        guard !loadingPlants else { return }
        loadingPlants = true
        plantError = nil
        defer { loadingPlants = false }
        do {
            let data = try await Net.shared.getQuery("SIPAIIS_Base/user/getUnitForTree_Workshop.do", [:])
            let parsedTree = OrgUnit.parseTree(from: data)
            orgUnits = parsedTree
            Self.saveCachedOrgUnits(parsedTree, userid: Net.shared.userid)
            let leafPlants = FormOption.treeOptions(from: data, users: false)
            plants = leafPlants.isEmpty ? parsedTree.map { FormOption(id: $0.id, name: $0.name) } : leafPlants
            if unit.isEmpty, let fallback = OrgUnit.defaultUnit(in: parsedTree, bizid: Net.shared.bizid) {
                unit = fallback.id
            }
            if orgUnits.isEmpty && plants.isEmpty { plantError = "暂无可选厂区" }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) {
                plantError = error.localizedDescription
            }
        }
    }

    func logout() {
        attemptedAutoLogin = true
        setAutoLogin(false)
        if !Net.shared.userid.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.orgUnitsCacheKey(userid: Net.shared.userid))
        }
        PersistedSession.clear()
        tab = 0
        orgUnits = []
        plants = []
        totalLoginHours = ""
        lastLogin = ""
        Net.shared.endSession()
        loggedIn = false
    }
}

// MARK: - 屏幕方向控制（默认全 App 竖屏，仅监控全屏允许横屏）

final class AppOrientationDelegate: NSObject, UIApplicationDelegate {
    static var orientationMask: UIInterfaceOrientationMask = .portrait

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.orientationMask
    }

    @MainActor
    static func setOrientation(_ mask: UIInterfaceOrientationMask, rotateTo target: UIInterfaceOrientation) {
        orientationMask = mask
        if #available(iOS 16.0, *) {
            for scene in UIApplication.shared.connectedScenes {
                if let windowScene = scene as? UIWindowScene {
                    for window in windowScene.windows {
                        window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
                    }
                    windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
                }
            }
        } else {
            UIDevice.current.setValue(target.rawValue, forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }
}

// MARK: - 入口

@main
struct PatrolCheckinApp: App {
    @UIApplicationDelegateAdaptor(AppOrientationDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--camera-playback-test") {
                CameraPlaybackPreview()
            } else {
                RootView()
            }
            #else
            RootView()
            #endif
        }
    }
}

struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var app = AppState()
    @State private var wasInBackground = false

    var body: some View {
        Group {
            if app.loggedIn { MainTabView().environmentObject(app) }
            else { LoginView().environmentObject(app) }
        }
        .overlay {
            if let t = app.toast {
                Text(t).font(.subheadline).foregroundColor(.white)
                    .padding(.horizontal, 18).padding(.vertical, 12)
                    .background(Color.black.opacity(0.82))
                    .cornerRadius(12)
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.18), value: app.toast)
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                wasInBackground = true
            } else if phase == .active && wasInBackground {
                wasInBackground = false
                app.refreshAfterReturningToForeground()
            }
        }
    }
}

// MARK: - 登录页

struct LoginView: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var password = ""
    @State private var showPassword = false
    @State private var showSettings = false
    @State private var showAbout = false
    private enum LoginPreview: String, Identifiable {
        case patrol, schedule
        var id: Self { self }
    }
    @State private var preview: LoginPreview?
    @State private var requestedPreview: LoginPreview?

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 22) {
                    Spacer(minLength: 18)
                    VStack(spacing: 12) {
                        Image("moudle_ipatrol_logo")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 62, height: 62)
                            .accessibilityHidden(true)
                        Text("运营管理")
                            .font(.title2.weight(.semibold))
                            .foregroundColor(.white)
                            .accessibilityAddTraits(.isHeader)
                    }

                    loginForm
                    Spacer(minLength: 18)

                    Text("本平台为互联网非涉密平台，严禁处理、传输国家秘密")
                        .font(.footnote)
                        .foregroundColor(Color(hex: 0xFFE5D5))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                }
                .frame(maxWidth: 360)
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .dismissKeyboardOnDrag()
        }
        .keyboardDoneToolbar()
        .background {
            LinearGradient(colors: [Color(hex: 0x155FBF), Color(hex: 0x237BDC)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(.container)
        }
        .preferredColorScheme(.dark)
        .task {
            password = app.savedPassword()
            await app.loginOnLaunch(password: password)
        }
        .onChange(of: app.user) { _ in password = app.savedPassword() }
        .sheet(isPresented: $showSettings, onDismiss: {
            preview = requestedPreview
            requestedPreview = nil
        }) {
            StackNavigation {
                List {
                    Section(header: Text("服务器环境")) {
                        Text(Net.shared.base)
                        Text("当前已连接正式运营平台").font(.footnote).foregroundColor(.secondary)
                    }
                    Button("关于软件") { showAbout = true }
                    #if DEBUG
                    if ProcessInfo.processInfo.arguments.contains("--patrol-ui-test") {
                        Button("本地巡检演示") {
                            requestedPreview = .patrol
                            showSettings = false
                        }
                        Button("调度审核预览") {
                            requestedPreview = .schedule
                            showSettings = false
                        }
                    }
                    #endif
                }
                .navigationTitle("设置")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { showSettings = false }
                    }
                }
            }
            .environmentObject(app)
            .fullScreenCover(isPresented: $showAbout) { AboutScreen() }
        }
        .fullScreenCover(item: $preview) { selection in
            if selection == .schedule {
                ScheduleAuditScreen(
                    taskId: "", businessId: "",
                    previewContents: "下班前请测量药剂投加量，并上传图片。",
                    previewOrder: ["targetCompany": ["name": "演示厂区"], "typeName": "其他调度",
                                   "adjustmentLevel": "2", "stdt": app.date, "eddt": app.date],
                    previewOnly: true
                ).environmentObject(app)
            } else {
                patrolPreview
            }
        }
    }

    private var patrolPreview: some View {
        VStack(spacing: 0) {
            HStack { Spacer(); Button("退出演示") { preview = nil }.padding(.horizontal) }
            PatrolScreen(demonstration: true).environmentObject(app)
        }
    }

    private var loginForm: some View {
        let canLogin = !app.busy && !app.user.isEmpty && !password.isEmpty
        return VStack(spacing: 12) {
            Label("外网", systemImage: "globe")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white.opacity(0.85))
                .frame(maxWidth: .infinity, alignment: .leading)

            loginField(icon: "person") {
                TextField("账号", text: $app.user)
                    .textContentType(.username)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                Menu {
                    if app.recentAccounts.isEmpty { Text("暂无登录过的账号") }
                    ForEach(app.recentAccounts, id: \.self) { account in
                        Button {
                            app.chooseAccount(account)
                            showPassword = false
                        } label: {
                            if account == app.user { Label(account, systemImage: "checkmark") }
                            else { Text(account) }
                        }
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.footnote.weight(.semibold))
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("选择账号")
            }
            loginField(icon: "lock") {
                Group {
                    if showPassword {
                        TextField("密码", text: $password)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                    } else {
                        SecureField("密码", text: $password)
                    }
                }
                .textContentType(.password)

                Button {
                    showPassword.toggle()
                } label: {
                    Image(systemName: showPassword ? "eye.slash" : "eye")
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showPassword ? "隐藏密码" : "显示密码")
            }

            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 0) {
                    rememberPasswordOption
                    autoLoginOption
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack {
                    rememberPasswordOption
                    Spacer(minLength: 4)
                    autoLoginOption
                }
            }

            Button {
                Task { await app.login(password: password) }
            } label: {
                HStack(spacing: 8) {
                    if app.busy { ProgressView().tint(.white) }
                    Text("登录").font(.body.weight(.semibold))
                }
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(
                    RoundedRectangle(cornerRadius: 9)
                        .fill(canLogin ? Color(hex: 0xFFFFFF) : .white.opacity(0.25))
                )
                .foregroundColor(canLogin ? Color(hex: 0x155FBF) : .white)
            }
            .buttonStyle(.plain)
            .disabled(!canLogin)

            Button { showSettings = true } label: {
                Text("设置")
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(
                        RoundedRectangle(cornerRadius: 9)
                            .strokeBorder(.white.opacity(0.45), lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
        }
        .foregroundColor(.white)
        .disabled(app.busy)
    }

    private var rememberPasswordOption: some View {
        loginOption("记住密码", checked: app.rememberPassword) {
            app.setRememberPassword(!app.rememberPassword)
        }
    }

    private var autoLoginOption: some View {
        loginOption("自动登录", checked: app.autoLogin) {
            app.setAutoLogin(!app.autoLogin)
        }
    }

    private func loginField<Content: View>(icon: String,
                                          @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 20)
                .accessibilityHidden(true)
            content()
                .font(.body)
                .foregroundColor(.white)
        }
        .padding(.leading, 13)
        .padding(.trailing, 5)
        .frame(minHeight: 49)
        .background(
            RoundedRectangle(cornerRadius: 9).fill(.white.opacity(0.14))
        )
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.white.opacity(0.28), lineWidth: 1))
    }

    private func loginOption(_ title: String, checked: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: checked ? "checkmark.square.fill" : "square")
                .font(.system(size: 14))
                .foregroundColor(.white.opacity(checked ? 1 : 0.82))
                .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(checked ? .isSelected : [])
    }

}

// MARK: - 主框架（照 activity_main_app.xml 还原：4 个 Tab，50dp 高）

struct TabItem {
    let title: String
    let iconFull: String
    let iconEmpty: String
}

struct MainTabView: View {
    @EnvironmentObject var app: AppState
    @State private var visitedTabs: Set<Int> = []

    private let tabs = [
        TabItem(title: "主页", iconFull: "moudle_tab_main_full", iconEmpty: "moudle_tab_main_empty"),
        TabItem(title: "异常处理", iconFull: "moudle_tab_fault_full", iconEmpty: "moudle_tab_fault_empty"),
        TabItem(title: "生产监视", iconFull: "moudle_tab_pro_full", iconEmpty: "moudle_tab_pro_empty"),
        TabItem(title: "我的", iconFull: "moudle_tab_self_full", iconEmpty: "moudle_tab_self_empty"),
    ]

    var body: some View {
        ZStack(alignment: .top) {
            Color.white.ignoresSafeArea()
            C.bar.frame(height: 1).background(C.bar, ignoresSafeAreaEdges: .top)
            StackNavigation {
                tabContent.navigationBarHidden(true)
                    .background(NavigationTransitionBackground())
            }
        }
        .task {
            await app.loadPlants()
        }
    }

    private var tabContent: some View {
        VStack(spacing: 0) {
            ZStack {
                ForEach(tabs.indices, id: \.self) { index in
                    if index == app.tab || visitedTabs.contains(index) {
                        let isActive = index == app.tab
                        tabScreen(index)
                            .opacity(isActive ? 1 : 0)
                            .allowsHitTesting(isActive)
                            .accessibilityHidden(!isActive)
                            .zIndex(isActive ? 1 : 0)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(spacing: 0) {
                Rectangle()
                    .fill(Color.black.opacity(0.08))
                    .frame(height: 0.5)
                HStack(spacing: 0) {
                    ForEach(0..<4) { i in
                        Button {
                            guard app.tab != i else { return }
                            Haptics.selection()
                            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                             to: nil, from: nil, for: nil)
                            visitedTabs.insert(app.tab)
                            app.tab = i
                        } label: {
                            VStack(spacing: 1) {
                                Image(app.tab == i ? tabs[i].iconFull : tabs[i].iconEmpty)
                                    .resizable().scaledToFit()
                                    .frame(height: 25)
                                    .padding(.horizontal, 4)
                                Text(tabs[i].title)
                                    .font(.system(size: 11, weight: app.tab == i ? .semibold : .regular))
                                    .foregroundColor(app.tab == i ? C.bar : Color(hex: 0x6E7681))
                                    .frame(height: 17)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(app.tab == i ? .isSelected : [])
                    }
                }
                .frame(height: 50)
            }
            .background(Color.white, ignoresSafeAreaEdges: .bottom)
        }
        .background(alignment: .top) {
            Color.clear.frame(height: 1).background(C.bar, ignoresSafeAreaEdges: .top)
        }
    }

    @ViewBuilder private func tabScreen(_ index: Int) -> some View {
        switch index {
        case 0: HomeScreen()
        case 1: FaultScreen()
        case 3: MyScreen()
        default: ProductionMonitoringScreen()
        }
    }
}

private struct NavigationTransitionBackground: UIViewRepresentable {
    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) {}

    final class Probe: UIView, UIGestureRecognizerDelegate {
        private weak var attachedNavigation: UINavigationController?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            var responder: UIResponder? = self
            while let current = responder {
                if let navigation = (current as? UINavigationController) ?? (current as? UIViewController)?.navigationController {
                    navigation.view.backgroundColor = .systemBackground
                    attachedNavigation = navigation
                    navigation.interactivePopGestureRecognizer?.isEnabled = true
                    navigation.interactivePopGestureRecognizer?.delegate = self
                    return
                }
                responder = current.next
            }
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let nav = attachedNavigation,
                  gestureRecognizer === nav.interactivePopGestureRecognizer else {
                return super.gestureRecognizerShouldBegin(gestureRecognizer)
            }
            return nav.viewControllers.count > 1
                && nav.transitionCoordinator == nil
                && AppOrientationDelegate.orientationMask == .portrait
        }
    }
}

@MainActor
enum Haptics {
    static func selection() {
        let gen = UISelectionFeedbackGenerator()
        gen.selectionChanged()
    }

    static func light() {
        let gen = UIImpactFeedbackGenerator(style: .light)
        gen.impactOccurred()
    }

    static func success() {
        let gen = UINotificationFeedbackGenerator()
        gen.notificationOccurred(.success)
    }
}

struct StackNavigation<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 16.0, *) {
            NavigationStack(root: content)
        } else {
            NavigationView(content: content)
                .navigationViewStyle(.stack)
        }
    }
}

extension View {
    @ViewBuilder
    func push<Destination: View>(isPresented: Binding<Bool>,
                                 @ViewBuilder destination: @escaping () -> Destination) -> some View {
        if #available(iOS 16.0, *) {
            navigationDestination(isPresented: isPresented, destination: destination)
        } else {
            background {
                NavigationLink(isActive: isPresented) { destination() } label: { EmptyView() }
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder
    func push<Item, Destination: View>(item: Binding<Item?>,
                                       @ViewBuilder destination: @escaping (Item) -> Destination) -> some View {
        if #available(iOS 16.0, *) {
            modifier(NavigationDestinationItemModifier(item: item, destination: destination))
        } else {
            background {
                RetainedNavigationLink(item: item, destination: destination)
            }
        }
    }

    func keyboardDoneToolbar() -> some View {
        toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") {
                    UIApplication.shared.sendAction(
                        #selector(UIResponder.resignFirstResponder),
                        to: nil, from: nil, for: nil
                    )
                }
            }
        }
    }

    @ViewBuilder
    func dismissKeyboardOnDrag() -> some View {
        if #available(iOS 16.0, *) {
            scrollDismissesKeyboard(.interactively)
        } else {
            self
        }
    }
}

@available(iOS 16.0, *)
private struct NavigationDestinationItemModifier<Item, Destination: View>: ViewModifier {
    @Binding var item: Item?
    let destination: (Item) -> Destination
    @State private var lastItem: Item?

    private var isPresented: Binding<Bool> {
        Binding(
            get: { item != nil },
            set: { active in
                if !active, let selected = item {
                    lastItem = selected
                    item = nil
                }
            }
        )
    }

    func body(content: Content) -> some View {
        content
            .navigationDestination(isPresented: isPresented) {
                if let selected = item ?? lastItem {
                    destination(selected)
                }
            }
            .onChange(of: item != nil) { active in
                if active { lastItem = item }
            }
    }
}

private struct RetainedNavigationLink<Item, Destination: View>: View {
    @Binding var item: Item?
    let destination: (Item) -> Destination
    @State private var lastItem: Item?

    private var isActive: Bool { item != nil }

    var body: some View {
        NavigationLink(isActive: Binding(get: { isActive }, set: { active in
            if !active, let selected = item { lastItem = selected; item = nil }
        })) {
            if let selected = item ?? lastItem { destination(selected) }
        } label: { EmptyView() }
        .accessibilityHidden(true)
        .onChange(of: isActive) { active in
            if active { lastItem = item }
        }
    }
}

// MARK: - 主页


// MARK: - 通用组件

struct HeaderArtwork: View {
    let asset: String
    var bottomCornerRadius: CGFloat = 0

    var body: some View {
        GeometryReader { bounds in
            ZStack {
                C.bar
                Image(asset)
                    .resizable()
                    .scaledToFill()
                    .frame(width: bounds.size.width, height: bounds.size.height)
                    .clipped()
                    .mask(LinearGradient(stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: 0.42)
                    ], startPoint: .top, endPoint: .bottom))
            }
            .clipShape(RoundCorners(corners: [.bottomLeft, .bottomRight], radius: bottomCornerRadius))
        }
        .accessibilityHidden(true)
    }
}

struct BlueHeader: View {
    let title: String
    var subtitle: String? = nil
    var trailing: AnyView? = nil
    var back: (() -> Void)? = nil

    var body: some View {
        ZStack {
            C.bar
            Text(title)
                .font(.system(size: 16, weight: .medium)).foregroundColor(.white)
                .lineLimit(1)
                .padding(.horizontal, 52)
            HStack {
                if let back = back {
                    Button(action: back) {
                        Image(systemName: "arrow.left").foregroundColor(.white)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("返回")
                }
                Spacer()
                if let t = trailing { t }
            }
            .padding(.trailing, 12)
        }
        .frame(height: 50)
        .background(C.bar, ignoresSafeAreaEdges: .top)
    }
}

struct StatusPill: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundColor(color)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(color.opacity(0.12))
            .cornerRadius(11)
    }
}

struct EmptyHint: View {
    let text: String
    var body: some View {
        VStack(spacing: 8) {
            Image("blankpage_ico_default").resizable().scaledToFit().frame(width: 80, height: 80)
            Text(text).font(.system(size: 18)).foregroundColor(C.blue)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 60)
    }
}

struct LoadableList<Item: Identifiable, Row: View>: View {
    let items: [Item]
    let empty: String
    let row: (Item) -> Row

    init(items: [Item], empty: String, @ViewBuilder row: @escaping (Item) -> Row) {
        self.items = items
        self.empty = empty
        self.row = row
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if items.isEmpty {
                    EmptyHint(text: empty)
                } else {
                    ForEach(items) { i in row(i) }
                }
            }
            .padding(12)
        }
        .background(C.bg)
    }
}
