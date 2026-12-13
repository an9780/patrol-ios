import QuartzCore
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

// MARK: - 配色（支持浅色 / 深色模式自动适配）

enum C {
    private static func adaptive(light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> Color {
        Color(UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            let alpha = traits.userInterfaceStyle == .dark ? darkAlpha : lightAlpha
            return UIColor(
                red: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: alpha
            )
        })
    }

    static let bar = adaptive(light: 0x2748F1, dark: 0x3D6EF7)
    static let headerTop = adaptive(light: 0x2F56F6, dark: 0x19191B)
    static let headerBottom = adaptive(light: 0x2748F1, dark: 0x111111)
    static var headerGradient: LinearGradient {
        LinearGradient(colors: [headerTop, headerBottom], startPoint: .top, endPoint: .bottom)
    }
    static let blue = adaptive(light: 0x419DE4, dark: 0x58B4F8)
    static let gradStart = adaptive(light: 0x4C76F8, dark: 0x1E2026)
    static let gradEnd = adaptive(light: 0x2541EF, dark: 0x111111)
    static let bgUIColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 17/255, green: 17/255, blue: 17/255, alpha: 1) // #111111 WeChat matte dark charcoal
            : .systemGroupedBackground
    }
    static let surface = adaptive(light: 0xFFFFFF, dark: 0x191919)
    static let pointUncom = surface
    static let pointCom = adaptive(light: 0xE2EDFB, dark: 0x1E2E48)
    static let pointArea = Color(uiColor: .secondaryLabel)
    static let errorYellow = Color(hex: 0xFF8400)
    static let grayText = Color(uiColor: .tertiaryLabel)
    static let tabSel = bar
    static let tabUnsel = Color(uiColor: .secondaryLabel)
    static let doingBg = adaptive(light: 0xE5F0FF, dark: 0x1D2E4C)
    static let tabTextGray = Color(uiColor: .tertiaryLabel)
    static let line = Color(uiColor: .separator)
    static let text = adaptive(light: 0x303133, dark: 0xE5E5EA)
    static let bodyText = adaptive(light: 0x454A54, dark: 0xD1D1D6)
    static let sub = adaptive(light: 0x868C96, dark: 0x8E8E93)
    static let bg = Color(uiColor: bgUIColor)
    // 兼容旧代码里的名字
    static let cyan = blue
    static let greenBar = bar
    static let cardBg = adaptive(light: 0xF2F2F7, dark: 0x242426)
    static let cardBorder = Color(uiColor: .separator)
    static let cardHairline = adaptive(light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.055, darkAlpha: 0.075)
    static let blueDark = headerBottom
    // Semantic status accents (high-contrast in both Light & Dark Mode)
    static let okGreen = adaptive(light: 0x0E8F4E, dark: 0x32D74B)
    static let infoTeal = adaptive(light: 0x00897B, dark: 0x40C8E0)
    static let warnOrange = adaptive(light: 0xD97706, dark: 0xFF9F0A)
    static let dangerRed = adaptive(light: 0xD92D20, dark: 0xFF453A)
    static let doneText = adaptive(light: 0x247A8C, dark: 0x64D2FF)
    static let partialText = adaptive(light: 0x9A4B09, dark: 0xFFB340)
    static let expiredText = adaptive(light: 0xBB3947, dark: 0xFF6961)
    static let errorText = adaptive(light: 0xA82D3A, dark: 0xFF6961)
    static let doneBand = adaptive(light: 0x5CCAE0, dark: 0x38B6D8)
    static let expiredBand = adaptive(light: 0xE95660, dark: 0xFF5A65)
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

// MARK: - 独立隔离的高频状态（切换 Tab / Toast 绝不触发四个主页面重绘，确保 120Hz 满帧滑动）

enum RootDestination: Identifiable {
    case patrol
    case faultReport
    case historyList(abnormal: Bool)
    case schedule
    case equipment
    case alarm
    case maintain
    case pipeline
    case pipelineLocation
    case video
    case productionBoard
    case pointHistory(id: String, name: String, interval: DateInterval? = nil)
    case about
    case knowledge
    case changePwd
    case custom(id: UUID, build: () -> AnyView)

    var id: String {
        switch self {
        case .patrol: return "patrol"
        case .faultReport: return "faultReport"
        case let .historyList(abnormal): return "historyList:\(abnormal)"
        case .schedule: return "schedule"
        case .equipment: return "equipment"
        case .alarm: return "alarm"
        case .maintain: return "maintain"
        case .pipeline: return "pipeline"
        case .pipelineLocation: return "pipelineLocation"
        case .video: return "video"
        case .productionBoard: return "productionBoard"
        case let .pointHistory(id, name, _): return "pointHistory:\(id):\(name)"
        case .about: return "about"
        case .knowledge: return "knowledge"
        case .changePwd: return "changePwd"
        case let .custom(id, _): return "custom:\(id.uuidString)"
        }
    }
}

@MainActor
final class TabRouter: ObservableObject {
    @Published var selected = 0
    @Published var rootDestination: RootDestination? = nil
}

/// Runs a periodic background refresh ONLY while a specific root tab is active,
/// without making the host screen observe `TabRouter` (so dragging across tabs triggers 0 screen redraws).
struct TabScopedPoller<Key: Equatable>: View {
    @ObservedObject var tabRouter: TabRouter
    let activeTab: Int
    let enabled: Bool
    let key: Key
    let intervalSeconds: UInt64
    var runImmediately: Bool = false
    let action: @MainActor () async -> Void

    private struct PollToken: Equatable {
        let active: Bool
        let key: Key
    }

    var body: some View {
        let token = PollToken(active: enabled && tabRouter.selected == activeTab && tabRouter.rootDestination == nil, key: key)
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task(id: token) {
                guard token.active else { return }
                if runImmediately {
                    await action()
                }
                while !Task.isCancelled {
                    do { try await Task.sleep(nanoseconds: intervalSeconds * 1_000_000_000) } catch { return }
                    guard !Task.isCancelled else { return }
                    await action()
                }
            }
    }
}

@MainActor
final class ToastCenter: ObservableObject {
    @Published var message: String?
    private var dismissTask: Task<Void, Never>?

    func show(_ text: String) {
        dismissTask?.cancel()
        message = text
        let seconds: Double = text.count > 16 ? 2.6 : 1.8
        dismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            if self?.message == text { self?.message = nil }
        }
    }
}

// MARK: - 全局状态

@MainActor
final class AppState: ObservableObject {
    let tabRouter = TabRouter()
    let toastCenter = ToastCenter()

    var tab: Int {
        get { tabRouter.selected }
        set { if tabRouter.selected != newValue { tabRouter.selected = newValue } }
    }

    func pushRoot(_ destination: RootDestination) {
        tabRouter.rootDestination = destination
    }

    func pushRootView<V: View>(@ViewBuilder _ content: @escaping () -> V) {
        tabRouter.rootDestination = .custom(id: UUID(), build: { AnyView(content()) })
    }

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
    var topAggregateUnit: OrgUnit? { orgUnits.first(where: \.isAggregate) }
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
    @Published private(set) var rememberPassword: Bool
    @Published private(set) var autoLogin: Bool
    @Published private(set) var foregroundRefresh = 0
    @Published var faultListRevision = 0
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
        FloatingCameraPIPManager.shared.dismiss()
        FloatingCameraPIPManager.shared.returnTarget = nil
        AppOrientationDelegate.returnToPortrait()
        UserDirectoryCache.shared.resetForNewSession()
        FaultReportSectionCache.shared.clear()
        ScheduleOptionsCache.shared.clear()
        PersistedSession.clear()
        Net.shared.clear()
        tabRouter.rootDestination = nil
        tab = 0
        unit = ""
        caption = ""
        orgUnits = []
        plants = []
        plantError = nil
        totalLoginHours = ""
        lastLogin = ""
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
        toastCenter.show(m)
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
        let account = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, !account.isEmpty, !password.isEmpty else { return }
        if user != account { user = account }
        busy = true
        defer { busy = false }
        orgUnits = []
        plants = []
        unit = ""
        plantError = nil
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
            Haptics.success()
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
            let unitStillValid = !unit.isEmpty && (parsedTree.contains { $0.id == unit } || plants.contains { $0.id == unit })
            if !unitStillValid, let fallback = OrgUnit.defaultUnit(in: parsedTree, bizid: Net.shared.bizid) {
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
        FloatingCameraPIPManager.shared.dismiss()
        FloatingCameraPIPManager.shared.returnTarget = nil
        AppOrientationDelegate.returnToPortrait()
        UserDirectoryCache.shared.resetForNewSession()
        FaultReportSectionCache.shared.clear()
        ScheduleOptionsCache.shared.clear()
        if !Net.shared.userid.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.orgUnitsCacheKey(userid: Net.shared.userid))
        }
        PersistedSession.clear()
        tabRouter.rootDestination = nil
        tab = 0
        unit = ""
        caption = ""
        orgUnits = []
        plants = []
        plantError = nil
        totalLoginHours = ""
        lastLogin = ""
        Net.shared.endSession()
        loggedIn = false
    }
}

// MARK: - 屏幕方向控制（默认全 App 竖屏，仅监控全屏允许横屏）

final class AppOrientationDelegate: NSObject, UIApplicationDelegate {
    static var orientationMask: UIInterfaceOrientationMask = .portrait
    private static var landscapeWidenWork: DispatchWorkItem?

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.orientationMask
    }

    @MainActor
    static func enterLandscape() {
        landscapeWidenWork?.cancel()
        setOrientation(.landscapeRight, rotateTo: .landscapeRight)
        // Rotate deterministically to landscapeRight first, then allow either landscape side so the
        // Home Indicator (小白条) always sits naturally at the bottom edge of the landscape screen.
        let work = DispatchWorkItem {
            guard orientationMask == .landscapeRight else { return }
            orientationMask = [.landscapeLeft, .landscapeRight]
            refreshSupportedOrientations()
        }
        landscapeWidenWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42, execute: work)
    }

    @MainActor
    static func returnToPortrait() {
        landscapeWidenWork?.cancel()
        landscapeWidenWork = nil
        guard orientationMask != .portrait else { return }
        setOrientation(.portrait, rotateTo: .portrait)
    }

    @MainActor
    private static func refreshSupportedOrientations() {
        if #available(iOS 16.0, *) {
            for scene in UIApplication.shared.connectedScenes {
                if let windowScene = scene as? UIWindowScene {
                    for window in windowScene.windows {
                        var vc = window.rootViewController
                        while let current = vc {
                            current.setNeedsUpdateOfSupportedInterfaceOrientations()
                            vc = current.presentedViewController
                        }
                    }
                }
            }
        }
    }

    @MainActor
    static func setOrientation(_ mask: UIInterfaceOrientationMask, rotateTo target: UIInterfaceOrientation) {
        orientationMask = mask
        if #available(iOS 16.0, *) {
            refreshSupportedOrientations()
            for scene in UIApplication.shared.connectedScenes {
                if let windowScene = scene as? UIWindowScene {
                    windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
                }
            }
        } else {
            UIDevice.current.setValue(target.rawValue, forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }
}

// MARK: - 全局 ProMotion 120Hz 高刷引擎（交互/滚动/动画自动锁 120Hz，静止自动降频省电）

private final class ProMotionTouchObserverGesture: UIGestureRecognizer, UIGestureRecognizerDelegate {
    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        requiresExclusiveTouchType = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        ProMotion120Hz.shared.boost(duration: 1.3)
        state = .failed
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        ProMotion120Hz.shared.boost(duration: 1.3)
        state = .failed
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        ProMotion120Hz.shared.boost(duration: 1.0)
        state = .failed
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }
}

@MainActor
final class ProMotion120Hz: NSObject {
    static let shared = ProMotion120Hz()

    private var displayLink: CADisplayLink?
    private var boostUntil: CFTimeInterval = 0
    private var installed = false
    private let observedWindows = NSHashTable<UIWindow>.weakObjects()

    private override init() {
        super.init()
    }

    private var hardwareMaxFPS: Int {
        var best = 60
        for scene in UIApplication.shared.connectedScenes {
            if let ws = scene as? UIWindowScene {
                best = max(best, ws.screen.maximumFramesPerSecond)
            }
        }
        return best
    }

    func installIfNeeded() {
        guard !installed else {
            attachToCurrentWindows()
            return
        }
        installed = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWindowDidBecomeKey),
            name: UIWindow.didBecomeKeyNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        attachToCurrentWindows()
        boost(duration: 1.2)
    }

    func boost(duration: TimeInterval = 1.2) {
        guard hardwareMaxFPS > 60 else { return }
        ensureDisplayLink()
        let target = CACurrentMediaTime() + max(0.25, duration)
        if target > boostUntil { boostUntil = target }
        displayLink?.isPaused = false
    }

    func pauseNow() {
        boostUntil = 0
        displayLink?.isPaused = true
    }

    private func ensureDisplayLink() {
        guard displayLink == nil, hardwareMaxFPS > 60 else { return }
        let link = CADisplayLink(target: self, selector: #selector(handleTick(_:)))
        let maxFPS = Float(hardwareMaxFPS)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(80, maxFPS), maximum: maxFPS, preferred: maxFPS)
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func attachToCurrentWindows() {
        guard hardwareMaxFPS > 60 else { return }
        ensureDisplayLink()
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            for window in ws.windows where !observedWindows.contains(window) {
                window.addGestureRecognizer(ProMotionTouchObserverGesture())
                observedWindows.add(window)
            }
        }
    }

    @objc private func handleWindowDidBecomeKey() {
        attachToCurrentWindows()
    }

    @objc private func handleDidEnterBackground() {
        pauseNow()
    }

    @objc private func handleTick(_ link: CADisplayLink) {
        if CACurrentMediaTime() >= boostUntil {
            link.isPaused = true
        }
    }
}

// MARK: - 入口

@main
struct PatrolCheckinApp: App {
    @UIApplicationDelegateAdaptor(AppOrientationDelegate.self) private var appDelegate

    init() {
        // iOS 15 lacks `.scrollDismissesKeyboard(.interactively)` and `.scrollContentBackground(.hidden)`.
        // Configure UIKit appearances once at launch so iOS 15 users get native drag-to-dismiss and clean editors.
        if #unavailable(iOS 16.0) {
            UIScrollView.appearance().keyboardDismissMode = .onDrag
            UITextView.appearance().backgroundColor = .clear
        }
        // Preserve classic docked frosted UITabBar on iOS 15–25; leave UITabBar completely untouched
        // on iOS 26/27 so Apple's native 120Hz draggable Liquid Glass magnifying lens runs pure.
        if #unavailable(iOS 26.0) {
            let tabAppearance = UITabBarAppearance()
            tabAppearance.configureWithDefaultBackground()
            let fontAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 10, weight: .medium)]
            for layout in [tabAppearance.stackedLayoutAppearance, tabAppearance.inlineLayoutAppearance, tabAppearance.compactInlineLayoutAppearance] {
                layout.normal.titleTextAttributes = fontAttrs
                layout.selected.titleTextAttributes = fontAttrs
                layout.normal.titlePositionAdjustment = UIOffset(horizontal: 0, vertical: -2)
                layout.selected.titlePositionAdjustment = UIOffset(horizontal: 0, vertical: -2)
            }
            UITabBar.appearance().standardAppearance = tabAppearance
            UITabBar.appearance().scrollEdgeAppearance = tabAppearance
        }
    }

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

enum AppAppearanceMode: Int, CaseIterable, Identifiable {
    case system = 0
    case light = 1
    case dark = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .system: return "自动"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("appAppearanceMode") private var appearanceModeRaw = 0
    @StateObject private var app = AppState()
    @State private var wasInBackground = false

    private var preferredAppearance: ColorScheme? {
        AppAppearanceMode(rawValue: appearanceModeRaw)?.colorScheme
    }

    var body: some View {
        Group {
            if app.loggedIn {
                MainTabView(tabRouter: app.tabRouter)
                    .environmentObject(app)
                    .preferredColorScheme(preferredAppearance)
            } else {
                LoginView().environmentObject(app)
            }
        }
        .overlay(alignment: .bottom) {
            ToastOverlay(toastCenter: app.toastCenter, loggedIn: app.loggedIn)
                .preferredColorScheme(app.loggedIn ? preferredAppearance : .dark)
        }
        .onAppear {
            ProMotion120Hz.shared.installIfNeeded()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                wasInBackground = true
                ProMotion120Hz.shared.pauseNow()
            } else if phase == .active {
                ProMotion120Hz.shared.installIfNeeded()
                if wasInBackground {
                    wasInBackground = false
                    app.refreshAfterReturningToForeground()
                }
            }
        }
    }
}

private struct ToastOverlay: View {
    @ObservedObject var toastCenter: ToastCenter
    let loggedIn: Bool

    var body: some View {
        Group {
            if let message = toastCenter.message {
                toastBanner(message)
                    .padding(.horizontal, 24)
                    .padding(.bottom, toastBottomPadding)
                    .allowsHitTesting(false)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.30, dampingFraction: 0.86), value: toastCenter.message)
    }

    private var toastBottomPadding: CGFloat {
        if #available(iOS 26.0, *) {
            return loggedIn ? 92 : 40
        } else {
            return loggedIn ? 74 : 36
        }
    }

    @ViewBuilder
    private func toastBanner(_ message: String) -> some View {
        if #available(iOS 26.0, *) {
            Text(message)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18)
                .padding(.vertical, 11)
                .liquidGlassChrome(in: Capsule(), shadowOpacity: 0.14)
        } else {
            Text(message)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background {
                    ZStack {
                        Capsule().fill(.ultraThinMaterial).environment(\.colorScheme, .dark)
                        Capsule().fill(Color.black.opacity(0.62))
                    }
                    .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
                }
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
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
    private enum LoginField: Hashable { case account, password }
    @FocusState private var focusedField: LoginField?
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
        .overlay(alignment: .topTrailing) {
            HeaderGlassCircleButton(systemName: "gearshape", accessibilityLabel: "设置", fontSize: 16) {
                showSettings = true
            }
            .padding(.top, 8)
            .padding(.trailing, 12)
        }
        .background {
            ZStack {
                LinearGradient(colors: [Color(hex: 0x114EA8), Color(hex: 0x1F6FD3), Color(hex: 0x2748F1)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                RadialGradient(colors: [Color.white.opacity(0.18), .clear],
                               center: .top, startRadius: 12, endRadius: 340)
            }
            .ignoresSafeArea(.container)
        }
        .preferredColorScheme(.dark)
        .task {
            password = app.savedPassword()
            await app.loginOnLaunch(password: password)
        }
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
                .hideScrollBackground()
                .background(C.bg)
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
            loginField(icon: "person") {
                TextField("账号", text: $app.user)
                    .textContentType(.username)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .submitLabel(.next)
                    .focused($focusedField, equals: .account)
                    .onSubmit { focusedField = .password }
                Menu {
                    if app.recentAccounts.isEmpty { Text("暂无登录过的账号") }
                    ForEach(app.recentAccounts, id: \.self) { account in
                        Button {
                            app.chooseAccount(account)
                            password = app.savedPassword()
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
                .submitLabel(.go)
                .focused($focusedField, equals: .password)
                .onSubmit {
                    guard canLogin else { return }
                    focusedField = nil
                    Task { await app.login(password: password) }
                }

                Button {
                    let wasFocused = focusedField == .password
                    showPassword.toggle()
                    if wasFocused {
                        DispatchQueue.main.async { focusedField = .password }
                    }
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
                focusedField = nil
                Task { await app.login(password: password) }
            } label: {
                let activeFill = canLogin || app.busy
                HStack(spacing: 8) {
                    if app.busy { ProgressView().tint(Color(hex: 0x155FBF)) }
                    Text(app.busy ? "登录中…" : "登录").font(.body.weight(.semibold))
                }
                .frame(maxWidth: .infinity, minHeight: 50)
                .background {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(activeFill ? Color(hex: 0xFFFFFF) : .white.opacity(0.24))
                        .shadow(color: activeFill ? .black.opacity(0.12) : .clear, radius: 10, y: 4)
                }
                .foregroundColor(activeFill ? Color(hex: 0x155FBF) : .white)
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.97))
            .disabled(!canLogin)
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
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .frame(minHeight: 50)
        .liquidGlassVividHeader(
            in: RoundedRectangle(cornerRadius: 14, style: .continuous),
            interactive: false,
            fillOpacity: 0.15
        )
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

// MARK: - 主框架（原生系统 TabView：iOS 26/27 真正 120Hz 可拖动液态玻璃放大镜；iOS 15–25 原生经典底栏）

struct MainTabView: View {
    @EnvironmentObject var app: AppState
    @ObservedObject var tabRouter: TabRouter

    var body: some View {
        ZStack {
            tabScaffold
                .tint(C.bar)
            FloatingCameraPIPReturnHost()
                .environmentObject(app)
            FloatingCameraPIPOverlay()
        }
        .onChange(of: tabRouter.selected) { _ in
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                 to: nil, from: nil, for: nil)
            }
            .task {
                if app.orgUnits.isEmpty || app.plants.isEmpty {
                    await app.loadPlants()
                } else {
                    Task { await app.loadPlants() }
                }
                Task { await UserDirectoryCache.shared.ensureLoaded() }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled else { return }
                VideoCatalogScreen.prewarmPlayer()
            }
    }

    private static let compactTabIcons: [String: UIImage] = {
        let config = UIImage.SymbolConfiguration(pointSize: 16, weight: .regular, scale: .medium)
        var map: [String: UIImage] = [:]
        for name in ["house", "wrench", "chart.bar", "person"] {
            if let img = UIImage(systemName: name, withConfiguration: config)?.withRenderingMode(.alwaysTemplate) {
                map[name] = img
            }
        }
        return map
    }()

    @ViewBuilder
    private func tabLabel(_ title: String, systemName: String) -> some View {
        if #available(iOS 26.0, *) {
            // Vector SF Symbols scale crisply under iOS 26/27 Liquid Glass lens & auto-switch to active `.fill` variants.
            Label {
                Text(title)
            } icon: {
                Image(systemName: systemName)
                    .font(.system(size: 16, weight: .regular))
            }
        } else {
            Label {
                Text(title)
            } icon: {
                Image(uiImage: Self.compactTabIcons[systemName] ?? UIImage())
                    .renderingMode(.template)
            }
        }
    }

    @ViewBuilder
    private var tabScaffold: some View {
        // Outer NavigationStack wrapping native TabView (identical to WeChat's UINavigationController -> UITabBarController):
        // - Root 4 tabs display the genuine 120Hz draggable Liquid Glass TabBar on iOS 26/27 & native UITabBar on iOS 15–25.
        // - Pushing ANY subpage slides the root TabView + TabBar off to the left together as one 120Hz layer.
        // - Interactive edge-swipe back slides the TabBar smoothly back in locked pixel-for-pixel to your finger (0ms delay, zero pop-in, zero leak onto subpages).
        StackNavigation {
            tabBarRoot
                .hideSystemNavBar()
                .background(alignment: .top) {
                    Color.clear.frame(height: 1).background(C.headerTop, ignoresSafeAreaEdges: .top)
                }
                .background(NavigationTransitionBackground())
                .push(item: $tabRouter.rootDestination) { target in
                    rootDestinationView(for: target)
                        .id(target.id)
                }
        }
    }

    @ViewBuilder
    private var tabBarRoot: some View {
        if #available(iOS 18.0, *) {
            TabView(selection: $tabRouter.selected) {
                Tab(value: 0) {
                    HomeScreen().hideSystemNavBar()
                } label: {
                    tabLabel("主页", systemName: "house")
                }
                Tab(value: 1) {
                    FaultScreen().hideSystemNavBar()
                } label: {
                    tabLabel("异常", systemName: "wrench")
                }
                Tab(value: 2) {
                    ProductionMonitoringScreen().hideSystemNavBar()
                } label: {
                    tabLabel("监视", systemName: "chart.bar")
                }
                Tab(value: 3) {
                    MyScreen().hideSystemNavBar()
                } label: {
                    tabLabel("我的", systemName: "person")
                }
            }
        } else {
            TabView(selection: $tabRouter.selected) {
                HomeScreen()
                    .hideSystemNavBar()
                    .tabItem { tabLabel("主页", systemName: "house") }
                    .tag(0)
                FaultScreen()
                    .hideSystemNavBar()
                    .tabItem { tabLabel("异常", systemName: "wrench") }
                    .tag(1)
                ProductionMonitoringScreen()
                    .hideSystemNavBar()
                    .tabItem { tabLabel("监视", systemName: "chart.bar") }
                    .tag(2)
                MyScreen()
                    .hideSystemNavBar()
                    .tabItem { tabLabel("我的", systemName: "person") }
                    .tag(3)
            }
        }
    }

    @ViewBuilder
    private func rootDestinationView(for target: RootDestination) -> some View {
        switch target {
        case .patrol:
            PatrolScreen().environmentObject(app)
        case .faultReport:
            FaultReportScreen().environmentObject(app)
        case let .historyList(abnormal):
            HistoryListScreen(abnormal: abnormal).environmentObject(app)
        case .schedule:
            ScheduleListScreen().environmentObject(app)
        case .equipment:
            EquipmentSearchScreen().environmentObject(app)
        case .alarm:
            AlarmScreen().environmentObject(app)
        case .maintain:
            MaintainScreen().environmentObject(app)
        case .pipeline:
            PipelineMapScreen(unit: app.unit, plant: app.unitName, date: app.date).environmentObject(app)
        case .pipelineLocation:
            PipelineMapScreen(unit: app.unit, plant: app.unitName, date: app.date, locationOnly: true).environmentObject(app)
        case .video:
            VideoCatalogScreen().environmentObject(app)
        case .productionBoard:
            ProductionBoardScreen().environmentObject(app)
        case let .pointHistory(id, name, interval):
            PointHistoryScreen(pointId: id, pointName: name, initialInterval: interval).environmentObject(app)
        case .about:
            AboutScreen()
        case .knowledge:
            KnowledgeTreeScreen().environmentObject(app)
        case .changePwd:
            ChangePasswordScreen().environmentObject(app)
        case let .custom(_, build):
            build().environmentObject(app)
        }
    }
}

private struct NavigationTransitionBackground: UIViewRepresentable {
    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) {
        view.attachIfNeeded()
    }

    final class Probe: UIView, UIGestureRecognizerDelegate {
        private weak var attachedNavigation: UINavigationController?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attachIfNeeded()
        }

        func attachIfNeeded() {
            guard window != nil else { return }
            var navigation = attachedNavigation
            if navigation == nil {
                var responder: UIResponder? = self
                while let current = responder {
                    if let found = (current as? UINavigationController) ?? (current as? UIViewController)?.navigationController {
                        navigation = found
                        break
                    }
                    responder = current.next
                }
            }
            guard let navigation else { return }
            let newlyAttached = (attachedNavigation !== navigation)
            attachedNavigation = navigation
            if navigation.view.backgroundColor != C.bgUIColor {
                navigation.view.backgroundColor = C.bgUIColor
            }
            if let edgePop = navigation.interactivePopGestureRecognizer {
                if newlyAttached && AppOrientationDelegate.orientationMask == .portrait && !edgePop.isEnabled {
                    edgePop.isEnabled = true
                }
                if edgePop.delegate !== self { edgePop.delegate = self }
            }
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let nav = attachedNavigation,
                  gestureRecognizer === nav.interactivePopGestureRecognizer else {
                return super.gestureRecognizerShouldBegin(gestureRecognizer)
            }
            return nav.viewControllers.count > 1
                && nav.transitionCoordinator == nil
                && nav.presentedViewController == nil
                && AppOrientationDelegate.orientationMask == .portrait
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let nav = attachedNavigation,
                  gestureRecognizer === nav.interactivePopGestureRecognizer else { return false }
            // Preserve iOS 26+ native full-content swipe-back (`interactiveContentPopGestureRecognizer`)
            // without forcing it to stall waiting for the edge recognizer to fail first.
            if #available(iOS 26.0, *) {
                let contentPop: UIGestureRecognizer? = nav.interactiveContentPopGestureRecognizer
                if let contentPop, otherGestureRecognizer === contentPop {
                    return false
                }
            }
            return otherGestureRecognizer is UIPanGestureRecognizer
        }
    }
}

@MainActor
enum Haptics {
    private static let selectionGenerator = UISelectionFeedbackGenerator()
    private static let lightGenerator = UIImpactFeedbackGenerator(style: .light)
    private static let notificationGenerator = UINotificationFeedbackGenerator()

    static func selection() {
        selectionGenerator.selectionChanged()
    }

    static func light() {
        lightGenerator.impactOccurred()
    }

    static func success() {
        notificationGenerator.notificationOccurred(.success)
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
            navigationDestination(isPresented: isPresented) {
                destination()
                    .hideTabBar()
                    .hideSystemNavBar()
            }
        } else {
            background {
                NavigationLink(isActive: isPresented) {
                    destination()
                        .hideTabBar()
                        .hideSystemNavBar()
                } label: { EmptyView() }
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
                ZStack {
                    if let selected = item ?? lastItem {
                        destination(selected)
                            .hideTabBar()
                            .hideSystemNavBar()
                    }
                }
                .hideTabBar()
                .hideSystemNavBar()
            }
            .onChange(of: item != nil) { active in
                if active {
                    lastItem = item
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                        if item == nil { lastItem = nil }
                    }
                }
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
            if let selected = item ?? lastItem {
                destination(selected)
                    .hideTabBar()
                    .hideSystemNavBar()
            }
        } label: { EmptyView() }
        .accessibilityHidden(true)
        .onChange(of: isActive) { active in
            if active {
                lastItem = item
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    if item == nil { lastItem = nil }
                }
            }
        }
    }
}

// MARK: - 主页


// MARK: - 通用组件

struct HeaderArtwork: View {
    @Environment(\.colorScheme) private var colorScheme
    let asset: String
    var bottomCornerRadius: CGFloat = 0

    var body: some View {
        GeometryReader { bounds in
            ZStack {
                if colorScheme == .dark {
                    // Dark Mode uses the unified #19191B -> #111111 top backdrop on the parent screen
                    // so status bar, Dynamic Island, and header flow seamlessly with zero black seam.
                    Color.clear
                } else {
                    C.headerTop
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
            }
            .clipShape(RoundCorners(corners: [.bottomLeft, .bottomRight], radius: colorScheme == .dark ? 0 : bottomCornerRadius))
        }
        .accessibilityHidden(true)
    }
}

struct BlueHeader: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    var subtitle: String? = nil
    var trailing: AnyView? = nil
    var back: (() -> Void)? = nil

    static var standardHeight: CGFloat {
        if #available(iOS 26.0, *) { return 46 }
        return 44
    }

    var body: some View {
        ZStack {
            Text(title)
                .font(.system(size: 17.5, weight: .semibold)).foregroundColor(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.78)
                .padding(.horizontal, trailing == nil ? 56 : 96)
            HStack {
                if let back = back {
                    HeaderGlassCircleButton(systemName: "chevron.left", accessibilityLabel: "返回", fontSize: 16, action: back)
                        .padding(.leading, 6)
                }
                Spacer()
                if let t = trailing {
                    AdaptiveGlassContainer(spacing: 8) {
                        t
                    }
                }
            }
            .padding(.trailing, 10)
        }
        .frame(height: Self.standardHeight)
        .background(
            C.headerGradient,
            ignoresSafeAreaEdges: .top
        )
        .overlay(alignment: .bottom) {
            if colorScheme == .dark {
                Rectangle()
                    .fill(Color.white.opacity(0.08))
                    .frame(height: 0.5)
            }
        }
    }
}

struct StatusPill: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundColor(color)
            .padding(.horizontal, 9)
            .padding(.vertical, 3.5)
            .frame(minHeight: 22)
            .background(color.opacity(0.12), in: Capsule())
    }
}

struct EmptyHint: View {
    @Environment(\.colorScheme) private var colorScheme
    let text: String
    var body: some View {
        VStack(spacing: 8) {
            Image("blankpage_ico_default")
                .resizable().scaledToFit()
                .frame(width: 64, height: 64)
                .opacity(colorScheme == .dark ? 0.68 : 0.86)
            Text(text)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 40)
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
        .softScrollEdges(.vertical)
        .background(C.bg)
    }
}
