import ObjectiveC.runtime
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

    static let bar = adaptive(light: 0x2748F1, dark: 0x2E5CE6)
    static let headerTop = adaptive(light: 0x2F56F6, dark: 0x19191B)
    static let headerBottom = adaptive(light: 0x2748F1, dark: 0x111111)
    static var headerGradient: LinearGradient {
        LinearGradient(colors: [headerTop, headerBottom], startPoint: .top, endPoint: .bottom)
    }
    static let blue = adaptive(light: 0x1668B8, dark: 0x58B4F8)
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
    static let errorYellow = warnOrange
    static let grayText = sub
    static let tabSel = barAccent
    static let tabUnsel = Color(uiColor: .secondaryLabel)
    static let doingBg = adaptive(light: 0xE5F0FF, dark: 0x1D2E4C)
    static let tabTextGray = sub
    static let line = Color(uiColor: .separator)
    static let text = adaptive(light: 0x303133, dark: 0xE5E5EA)
    static let bodyText = adaptive(light: 0x454A54, dark: 0xD1D1D6)
    static let sub = adaptive(light: 0x646A74, dark: 0x98989F)
    static let bg = Color(uiColor: bgUIColor)
    // 兼容旧代码里的名字
    static let cyan = blue
    static let greenBar = bar
    static let cardBg = adaptive(light: 0xF2F2F7, dark: 0x242426)
    static let cardBorder = Color(uiColor: .separator)
    static let cardHairline = adaptive(light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.075, darkAlpha: 0.10)
    static let controlBorder = adaptive(light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.13, darkAlpha: 0.16)
    static let trackBg = adaptive(light: 0xE5E5EA, dark: 0x2C2C2E)
    static let mutedIcon = adaptive(light: 0x6B7280, dark: 0x909098)
    static let barAccent = adaptive(light: 0x2748F1, dark: 0x60A5FA)
    static let blueDark = headerBottom
    // Semantic status accents (WCAG AA >= 4.5:1 on both C.surface & C.cardBg in Light and OLED Dark Mode)
    static let okGreen = adaptive(light: 0x086837, dark: 0x32D74B)
    static let infoTeal = adaptive(light: 0x00635A, dark: 0x40C8E0)
    static let warnOrange = adaptive(light: 0xB45309, dark: 0xFF9F0A)
    static let dangerRed = adaptive(light: 0xB91C1C, dark: 0xFF746B)
    // Solid-badge fills guaranteed >= 4.9:1 with pure white foreground text in BOTH Light & Dark Mode
    static let okGreenSolid = adaptive(light: 0x0A703B, dark: 0x1E7E3E)
    static let warnOrangeSolid = adaptive(light: 0xB45309, dark: 0xA85507)
    static let dangerRedSolid = adaptive(light: 0xC02218, dark: 0xB82924)
    static let doneText = adaptive(light: 0x166375, dark: 0x64D2FF)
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
    case dataAnomaly
    case pointHistory(id: String, name: String, interval: DateInterval? = nil, unit: String = "", isControlOrDigital: Bool = false)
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
        case .dataAnomaly: return "dataAnomaly"
        case let .pointHistory(id, name, interval, _, _):
            let span: String = {
                guard let interval else { return "" }
                return ":\(Int(interval.start.timeIntervalSince1970))-\(Int(interval.end.timeIntervalSince1970))"
            }()
            return "pointHistory:\(id):\(name)\(span)"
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
                    let info = ProcessInfo.processInfo
                    let throttle = info.isLowPowerModeEnabled || info.thermalState == .serious || info.thermalState == .critical
                    let effectiveInterval = throttle ? max(intervalSeconds * 3, 90) : intervalSeconds
                    do { try await Task.sleep(nanoseconds: effectiveInterval * 1_000_000_000) } catch { return }
                    guard !Task.isCancelled else { return }
                    await action()
                }
            }
    }
}

@MainActor
final class ToastCenter: ObservableObject {
    enum Style: Equatable {
        case info, success, warning, error

        var iconName: String {
            switch self {
            case .success: return "checkmark.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .error: return "xmark.circle.fill"
            case .info: return "info.circle.fill"
            }
        }

        var tintColor: Color {
            switch self {
            case .success: return C.okGreen
            case .warning: return C.warnOrange
            case .error: return C.dangerRed
            case .info: return C.barAccent
            }
        }

        var darkSurfaceTintColor: Color {
            switch self {
            case .success: return Color(hex: 0x32D74B)
            case .warning: return Color(hex: 0xFF9F0A)
            case .error: return Color(hex: 0xFF746B)
            case .info: return Color(hex: 0x60A5FA)
            }
        }

        static func infer(from text: String) -> Style {
            let errorKeys = ["失败", "错误", "无法", "超时", "无效", "过期", "失效", "不能", "超出", "拒绝"]
            if errorKeys.contains(where: { text.contains($0) }) { return .error }
            let warnKeys = ["请先", "请填写", "请选择", "请输入", "尚未", "暂无", "未找到", "不可", "未能", "权限已关闭", "未开启", "请前往设置"]
            if warnKeys.contains(where: { text.contains($0) }) { return .warning }
            let successKeys = ["成功", "已完成", "已保存", "已复制", "已清理", "已提交", "已删除", "已确认", "已上报", "已发送", "已更新", "已关闭", "已开启", "已收藏", "已取消", "已恢复", "已补充", "已生成", "已领取", "已转派", "已修改", "已添加"]
            if successKeys.contains(where: { text.contains($0) }) { return .success }
            return .info
        }
    }

    struct Item: Equatable {
        let id = UUID()
        let message: String
        let style: Style
    }

    @Published var item: Item?
    var message: String? { item?.message }
    private var dismissTask: Task<Void, Never>?

    func show(_ text: String, style: Style? = nil) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        dismissTask?.cancel()
        let resolvedStyle = style ?? Style.infer(from: cleaned)
        let next = Item(message: cleaned, style: resolvedStyle)
        item = next
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .announcement, argument: cleaned)
        }
        let seconds: Double = cleaned.count > 16 ? 2.8 : 2.0
        dismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            if self?.item?.id == next.id { self?.item = nil }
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
        if let existing = tabRouter.rootDestination {
            if existing.id == destination.id { return }
            // Avoid swapping a parent view under active pushed child views: pop cleanly to root first,
            // then push the new destination on the next runloop beat.
            tabRouter.rootDestination = nil
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 450_000_000)
                guard let self, self.loggedIn, self.tabRouter.rootDestination == nil else { return }
                self.tabRouter.rootDestination = destination
            }
            return
        }
        tabRouter.rootDestination = destination
    }

    func pushRootView<V: View>(@ViewBuilder _ content: @escaping () -> V) {
        pushRoot(.custom(id: UUID(), build: { AnyView(content()) }))
    }

    #if DEBUG
    func configureVisualAuditFixture(unitID: String) {
        let units: [OrgUnit] = [
            OrgUnit(id: "audit-group", name: "粤西环保运营片区", type: "B", depth: 0, hasChildren: true),
            OrgUnit(id: unitID, name: "电白霞洞镇水质净化厂", type: "W", depth: 1, hasChildren: false),
            OrgUnit(id: "audit-plant-2", name: "电白那霍镇水质净化厂", type: "W", depth: 1, hasChildren: false)
        ]
        orgUnits = units
        plants = [
            FormOption(id: unitID, name: "电白霞洞镇水质净化厂"),
            FormOption(id: "audit-plant-2", name: "电白那霍镇水质净化厂")
        ]
        unit = unitID
        caption = "林值班"
        user = "audit_demo"
        totalLoginHours = "9694"
        lastLogin = ""
        hasFreshPlantsInSession = true
        loggedIn = true
    }
    #endif

    @Published private(set) var sessionNonce = UUID()
    private(set) var hasFreshPlantsInSession = false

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
    /// 是否具备多厂区领导查看权限（管辖多个厂区或当前位于公司/片区/集团汇总层级）
    var isMultiPlantLeader: Bool {
        let leafFromPlants = Set(plants.map(\.id).filter { !$0.isEmpty })
        if leafFromPlants.count > 1 { return true }
        let leafFromTree = Set(orgUnits.filter(\.isPlant).map(\.id).filter { !$0.isEmpty })
        if leafFromTree.count > 1 { return true }
        return isAggregateUnit
    }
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
    @Published var maintainRevision = 0
    @Published var patrolRevision = 0
    @Published var dispatchRevision = 0
    @Published var sessionExpiredMessage: String? = nil
    private var attemptedAutoLogin = false
    private var loadPlantsTask: Task<Void, Never>?
    private var loadPlantsRequestID = UUID()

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
            AlarmHiddenStore.shared.syncNamespaceIfNeeded()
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
                if unit.isEmpty || !cachedUnits.contains(where: { $0.id == unit }) {
                    if let fallback = OrgUnit.defaultUnit(in: cachedUnits, bizid: saved.bizid)?.id, !fallback.isEmpty {
                        unit = fallback
                    }
                }
                hasFreshPlantsInSession = Self.isCachedOrgUnitsFresh(userid: saved.userid)
            }
            attemptedAutoLogin = true
            loggedIn = true
            syncAuthorizedAnomalyPlants()
        }
        Net.shared.onSessionExpired = { [weak self] in
            guard let self, self.loggedIn else { return }
            self.handleExpiredSession()
        }
    }

    func syncAuthorizedAnomalyPlants() {
        let uid = Net.shared.userid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uid.isEmpty else { return }
        var ids = Set<String>()
        // 严格收集当前账号可管辖的实体厂区 ID：普通单厂账号仅纳入本厂 1 个 ID，高权限领导账号纳入所辖全部厂区 ID
        for u in orgUnits where u.isPlant && !u.id.isEmpty { ids.insert(u.id) }
        for p in plants where !p.id.isEmpty { ids.insert(p.id) }
        if !unit.isEmpty {
            let unitNode = orgUnits.first(where: { $0.id == unit })
            if ids.isEmpty || unitNode?.isPlant == true {
                ids.insert(unit)
            }
        }
        guard !ids.isEmpty else { return }
        DataAnomalyStore.shared.bindAccountSession(
            server: Net.server,
            userID: uid,
            authorizedPlantIDs: ids,
            isMultiPlantLeader: isMultiPlantLeader
        )
    }

    #if DEBUG
    func applyDemoOrgUnitsForPreview(_ units: [OrgUnit], activeUnitID: String) {
        orgUnits = units
        plants = units.filter(\.isPlant).map { FormOption(id: $0.id, name: $0.name) }
        unit = activeUnitID
    }
    #endif

    private func resetSession(sendServerLogout: Bool, expiredMessage: String?) {
        let previousUserID = Net.shared.userid
        attemptedAutoLogin = true
        hasFreshPlantsInSession = false
        loadPlantsTask?.cancel()
        loadPlantsTask = nil
        loadPlantsRequestID = UUID()
        loadingPlants = false

        // 1. 先停媒体、释放常亮与横屏锁定
        UIApplication.shared.isIdleTimerDisabled = false
        AppOrientationDelegate.returnToPortrait()

        // 2. 先清空认证态（确保 Net.shared.userid/token 先置空，再清各类用户隔离缓存）
        if sendServerLogout {
            setAutoLogin(false)
            if !previousUserID.isEmpty {
                UserDefaults.standard.removeObject(forKey: Self.orgUnitsCacheKey(userid: previousUserID))
                UserDefaults.standard.removeObject(forKey: Self.orgUnitsSavedAtKey(userid: previousUserID))
            }
            toastCenter.item = nil
        }
        PersistedSession.clear()
        if sendServerLogout {
            Net.shared.endSession()
        } else {
            Net.shared.clear()
        }

        // 3. 彻底清空所有跨账号单例缓存、磁盘附件与动检事件（仅主动登出清盘，会话过期保留磁盘缓存加速重登）
        VideoCatalogScreen.clearSessionCaches(clearDisk: sendServerLogout)
        CameraMotionEventStore.shared.resetForNewSession(clearDisk: sendServerLogout)
        AttachmentMediaCache.shared.resetForNewSession(clearDisk: sendServerLogout)
        if sendServerLogout {
            DiskSWRCache.shared.clearAllDisk()
        } else {
            DiskSWRCache.shared.clearMemory()
        }
        UserDirectoryCache.shared.resetForNewSession()
        SCADALimitStore.shared.resetForNewSession()
        AlarmHiddenStore.shared.syncNamespaceIfNeeded()
        ProcessSectionStore.shared.clear()
        FaultReportSectionCache.shared.clear()
        ScheduleOptionsCache.shared.clear()
        HomePlantReadings.clearMemoryCache()
        DispatchStore.clearDetailCache()
        PatrolStore.clearCache()
        UserPickerScreen.clearCache()
        PointHistoryScreen.clearCompareOptionsCache()
        EquipmentSearchScreen.clearClassCache()
        EquipmentCardScreen.clearCache()
        PipelineMapScreen.clearCache()
        KnowledgeOfflineCache.clearMemory()
        MaintainStore.clearCache()
        FaultAuditDetailCache.shared.clear()
        WorkOrderAttachmentListCache.shared.clear()
        MaintainDetailCache.shared.clear()
        ScheduleAuditScreen.clearAuditDetailCache()
        AlarmStore.clearMemoryCache()
        DataAnomalyStore.shared.resetSessionTransientState()
        PatrolAlarmLiveActivityManager.shared.endAllImmediately()
        if sendServerLogout {
            let server = Net.server
            let uid = previousUserID
            Task.detached(priority: .utility) {
                let defaults = UserDefaults.standard
                let allKeys = Array(defaults.dictionaryRepresentation().keys)
                // 精准清理知识库列表/详情缓存，严禁误删用户主动收藏的 kb.favorites.v1 列表
                let kbCachePrefixes = [
                    "com.patrol.checkin.kb.tree.v1.",
                    "com.patrol.checkin.kb.docs.v1.",
                    "com.patrol.checkin.kb.detail.v1.",
                    "com.patrol.checkin.kb.detailIndex.v1."
                ]
                let userDirPrefix = "com.patrol.checkin.userDirectory.v1."
                let homePrefixes = [
                    "com.patrol.checkin.homeSummary.",
                    "com.patrol.checkin.homeReadings.",
                    "com.patrol.checkin.aggregateOverview."
                ]
                for key in allKeys {
                    if kbCachePrefixes.contains(where: { key.hasPrefix($0) }) && key.contains("\(server)|\(uid)") {
                        defaults.removeObject(forKey: key)
                    } else if key.hasPrefix(userDirPrefix) && key.contains(server) {
                        defaults.removeObject(forKey: key)
                    } else if !uid.isEmpty && homePrefixes.contains(where: { key.hasPrefix($0) }) && key.contains(uid) {
                        defaults.removeObject(forKey: key)
                    }
                }
            }
        }

        // 4. 重置导航与全局状态
        tabRouter.rootDestination = nil
        tab = 0
        unit = ""
        caption = ""
        orgUnits = []
        plants = []
        plantError = nil
        totalLoginHours = ""
        lastLogin = ""
        sessionNonce = UUID()
        sessionExpiredMessage = expiredMessage
        loggedIn = false
    }

    private func handleExpiredSession() {
        resetSession(sendServerLogout: false, expiredMessage: "登录会话已过期，请重新登录")
        Haptics.warning()
        show("登录会话已过期，请重新登录", style: .warning)
    }

    private static func orgUnitsCacheKey(userid: String) -> String {
        "com.patrol.checkin.orgUnits.\(Net.server).\(userid)"
    }

    private static func orgUnitsSavedAtKey(userid: String) -> String {
        "com.patrol.checkin.orgUnitsAt.\(Net.server).\(userid)"
    }

    private static func isCachedOrgUnitsFresh(userid: String) -> Bool {
        guard !userid.isEmpty else { return false }
        let ts = UserDefaults.standard.double(forKey: orgUnitsSavedAtKey(userid: userid))
        guard ts > 0 else { return false }
        return Date().timeIntervalSince1970 - ts < 6 * 60 * 60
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
        guard !userid.isEmpty, !units.isEmpty else { return }
        let key = orgUnitsCacheKey(userid: userid)
        let tsKey = orgUnitsSavedAtKey(userid: userid)
        let now = Date().timeIntervalSince1970
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(units) {
                UserDefaults.standard.set(data, forKey: key)
                UserDefaults.standard.set(now, forKey: tsKey)
            }
        }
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

    func show(_ m: String, style: ToastCenter.Style? = nil) {
        toastCenter.show(m, style: style)
    }

    func setRememberPassword(_ enabled: Bool) {
        rememberPassword = enabled
        UserDefaults.standard.set(enabled, forKey: "rememberPassword")
        if !enabled {
            let trimmed = user.trimmingCharacters(in: .whitespacesAndNewlines)
            RememberedLogin.clear(user: trimmed)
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
        return RememberedLogin.password(for: user.trimmingCharacters(in: .whitespacesAndNewlines)) ?? ""
    }

    func savedPasswordAsync() async -> String {
        guard rememberPassword else { return "" }
        return await RememberedLogin.passwordAsync(for: user.trimmingCharacters(in: .whitespacesAndNewlines)) ?? ""
    }

    func chooseAccount(_ account: String) {
        guard account != user, recentAccounts.contains(account) else { return }
        let hasSaved = RememberedLogin.password(for: account) != nil
        rememberPassword = hasSaved
        UserDefaults.standard.set(hasSaved, forKey: "rememberPassword")
        user = account
        sessionExpiredMessage = nil
        setAutoLogin(false)
    }

    func chooseAccountAsync(_ account: String) async -> String {
        guard account != user, recentAccounts.contains(account) else {
            return await savedPasswordAsync()
        }
        user = account
        sessionExpiredMessage = nil
        setAutoLogin(false)
        let saved = await RememberedLogin.passwordAsync(for: account) ?? ""
        guard user == account else { return "" }
        let hasSaved = !saved.isEmpty
        rememberPassword = hasSaved
        UserDefaults.standard.set(hasSaved, forKey: "rememberPassword")
        return saved
    }

    func refreshAfterReturningToForeground() {
        guard loggedIn else { return }
        let today = Self.today()
        if date != today { date = today }
        foregroundRefresh += 1
    }

    func passwordDidChange(_ password: String) {
        let trimmed = user.trimmingCharacters(in: .whitespacesAndNewlines)
        Net.shared.updateSessionPassword(password, for: trimmed)
        let shouldRemember = rememberPassword
        Task { @MainActor [weak self] in
            if shouldRemember {
                let ok = await RememberedLogin.saveAsyncResult(user: trimmed, password: password)
                if !ok, let self {
                    RememberedLogin.clear(user: trimmed)
                    self.setAutoLogin(false)
                    self.show("新密码未能保存到钥匙串。", style: .warning)
                }
            } else {
                RememberedLogin.clear(user: trimmed)
            }
            await Net.shared.refreshSessionAfterPasswordChange()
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
        sessionExpiredMessage = nil
        defer { busy = false }
        orgUnits = []
        plants = []
        unit = ""
        plantError = nil
        do {
            let r = try await Net.shared.login(user: account, password: password)
            DataAnomalyStore.shared.resetSessionTransientState()
            UserDirectoryCache.shared.resetForNewSession()
            DispatchStore.clearDetailCache()
            SCADALimitStore.shared.resetForNewSession()
            AlarmHiddenStore.shared.syncNamespaceIfNeeded()
            // 优先命中本地缓存厂区树（或登录返回的 bizid）立刻放行进首页，免去登录态串行阻塞等待第 2 个 RTT
            let cachedUnits = Self.loadCachedOrgUnits(userid: r.userid)
            if !cachedUnits.isEmpty {
                orgUnits = cachedUnits
                let leaf = cachedUnits.filter(\.isPlant).map { FormOption(id: $0.id, name: $0.name) }
                plants = leaf.isEmpty ? cachedUnits.map { FormOption(id: $0.id, name: $0.name) } : leaf
                hasFreshPlantsInSession = Self.isCachedOrgUnitsFresh(userid: r.userid)
            } else if r.bizid.isEmpty {
                await loadPlants(force: true)
            } else {
                hasFreshPlantsInSession = false
            }
            try Task.checkCancellation()
            guard !Net.shared.token.isEmpty, Net.shared.userid == r.userid else { return }
            let initialUnitID = OrgUnit.defaultUnit(in: orgUnits, bizid: r.bizid)?.id
                ?? plants.first(where: { $0.id == r.bizid })?.id
                ?? plants.first?.id
                ?? (r.bizid.isEmpty ? nil : r.bizid)
            guard let initialUnitID else {
                let reason = plantError ?? "账号未返回所属单位，请联系管理员核对角色。"
                orgUnits = []
                plants = []
                Net.shared.endSession()
                AlarmHiddenStore.shared.syncNamespaceIfNeeded()
                throw APIError.message(reason)
            }
            unit = initialUnitID
            syncAuthorizedAnomalyPlants()
            date = AppState.today()
            caption = r.caption
            totalLoginHours = r.totalLoginHours
            lastLogin = r.lastLogin
            if rememberPassword {
                RememberedLogin.saveAsync(user: account, password: password)
            } else {
                RememberedLogin.clear(user: account)
            }
            recentAccounts.removeAll { $0 == account }
            recentAccounts.insert(account, at: 0)
            UserDefaults.standard.set(recentAccounts, forKey: "recentAccounts")
            UserDefaults.standard.set(rememberPassword, forKey: "rememberPassword")
            UserDefaults.standard.set(account, forKey: "user")
            PersistedSession.saveAsync(PersistedSession(
                server: Net.server,
                user: account,
                password: "",
                token: r.token,
                userid: r.userid,
                caption: r.caption,
                bizid: r.bizid,
                roleIDs: r.roleIDs,
                unit: initialUnitID,
                totalLoginHours: r.totalLoginHours,
                lastLogin: r.lastLogin
            ))
            sessionNonce = UUID()
            Haptics.success()
            loggedIn = true
        } catch {
            Haptics.error()
            show("登录失败：\(error.localizedDescription)", style: .error)
        }
    }

    func loadPlants(force: Bool = false) async {
        if force {
            loadPlantsTask?.cancel()
            loadPlantsTask = nil
            loadingPlants = false
        } else if let existing = loadPlantsTask {
            await existing.value
            return
        } else if loadingPlants {
            return
        }
        let reqID = UUID()
        loadPlantsRequestID = reqID
        loadingPlants = true
        plantError = nil
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.loadPlantsRequestID == reqID {
                    self.loadingPlants = false
                    self.loadPlantsTask = nil
                }
            }
            do {
                let runInBackground = !force && !self.orgUnits.isEmpty
                let data = try await Net.shared.getQuery(
                    "SIPAIIS_Base/user/getUnitForTree_Workshop.do",
                    [:],
                    background: runInBackground
                )
                try Task.checkCancellation()
                guard self.loadPlantsRequestID == reqID else { return }
                let parsedTree = OrgUnit.parseTree(from: data)
                // Never wipe already-restored cached orgUnits with an empty tree on a transient backend hiccup
                if !parsedTree.isEmpty || self.orgUnits.isEmpty {
                    self.orgUnits = parsedTree
                    if !parsedTree.isEmpty {
                        Self.saveCachedOrgUnits(parsedTree, userid: Net.shared.userid)
                    }
                    let leafPlants = parsedTree.filter(\.isPlant).map { FormOption(id: $0.id, name: $0.name) }
                    self.plants = leafPlants.isEmpty ? parsedTree.map { FormOption(id: $0.id, name: $0.name) } : leafPlants
                    let unitStillValid = !self.unit.isEmpty && (parsedTree.contains { $0.id == self.unit } || self.plants.contains { $0.id == self.unit })
                    if !unitStillValid, let fallback = OrgUnit.defaultUnit(in: parsedTree, bizid: Net.shared.bizid) {
                        self.unit = fallback.id
                    }
                    self.hasFreshPlantsInSession = true
                    self.syncAuthorizedAnomalyPlants()
                }
                if self.orgUnits.isEmpty && self.plants.isEmpty { self.plantError = "暂无可选厂区" }
            } catch {
                if self.loadPlantsRequestID == reqID && !Task.isCancelled && !(error is CancellationError) {
                    self.plantError = error.localizedDescription
                }
            }
        }
        loadPlantsTask = task
        await task.value
    }

    func logout() {
        resetSession(sendServerLogout: true, expiredMessage: nil)
    }
}

// MARK: - 屏幕方向控制（默认全 App 竖屏，仅监控全屏允许横屏）

@MainActor
final class AppOrientationDelegate: NSObject, UIApplicationDelegate {
    static var orientationMask: UIInterfaceOrientationMask = .portrait
    private static var landscapeWidenTask: Task<Void, Never>?
    private static var geometryRetryTask: Task<Void, Never>?

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.orientationMask
    }

    func applicationDidReceiveMemoryWarning(_ application: UIApplication) {
        AttachmentMediaCache.shared.clearMemoryCache()
        VideoCatalogScreen.clearMemoryCaches()
        CameraMotionEventStore.shared.clearMemoryCache()
        DiskSWRCache.shared.clearMemory()
        PipelineMapScreen.clearCache()
        PointHistoryScreen.clearMemoryCaches()
        PointHistoryScreen.clearCompareOptionsCache()
        HomePlantReadings.clearMemoryCache()
        PatrolStore.clearCache()
        AlarmStore.clearMemoryCache()
        DispatchStore.clearDetailCache()
        MaintainStore.clearCache()
        EquipmentCardScreen.clearCache()
        EquipmentSearchScreen.clearClassCache()
        KnowledgeOfflineCache.clearMemory()
        FaultAuditDetailCache.shared.clear()
        WorkOrderAttachmentListCache.shared.clear()
        MaintainDetailCache.shared.clear()
        ScheduleAuditScreen.clearAuditDetailCache()
        DispatchQueue.global(qos: .utility).async {
            URLCache.shared.removeAllCachedResponses()
        }
    }

    static var isAnySceneLandscape: Bool {
        for scene in UIApplication.shared.connectedScenes {
            if let windowScene = scene as? UIWindowScene {
                if #available(iOS 16.0, *) {
                    if windowScene.effectiveGeometry.interfaceOrientation.isLandscape { return true }
                } else if windowScene.interfaceOrientation.isLandscape {
                    return true
                }
            }
        }
        return false
    }

    private static func matchesOrientationIntent(current: UIInterfaceOrientationMask, requested: UIInterfaceOrientationMask) -> Bool {
        if requested == .portrait {
            return current == .portrait
        }
        return current != .portrait
    }

    static func enterLandscape() {
        landscapeWidenTask?.cancel()
        // Respect physical device hold side: UIDevice.landscapeRight corresponds to UIInterfaceOrientation.landscapeLeft.
        let preferLeft = UIDevice.current.orientation == .landscapeRight
        let initialMask: UIInterfaceOrientationMask = preferLeft ? .landscapeLeft : .landscapeRight
        let initialTarget: UIInterfaceOrientation = preferLeft ? .landscapeLeft : .landscapeRight
        setOrientation(initialMask, rotateTo: initialTarget)
        landscapeWidenTask = Task { @MainActor in
            // 务必先等待场景真正进入横屏（最多轮询 1.5s），再放宽为双侧横屏，绝不提前改写 mask 打断在途旋转重试
            for _ in 0..<7 {
                try? await Task.sleep(nanoseconds: 220_000_000)
                guard !Task.isCancelled, matchesOrientationIntent(current: orientationMask, requested: initialMask) else { return }
                if isAnySceneLandscape {
                    break
                }
            }
            guard !Task.isCancelled, matchesOrientationIntent(current: orientationMask, requested: initialMask) else { return }
            orientationMask = [.landscapeLeft, .landscapeRight]
            refreshSupportedOrientations()
            if #unavailable(iOS 16.0) {
                UIViewController.attemptRotationToDeviceOrientation()
            }
        }
    }

    static func returnToPortrait() {
        landscapeWidenTask?.cancel()
        landscapeWidenTask = nil
        geometryRetryTask?.cancel()
        geometryRetryTask = nil
        guard orientationMask != .portrait || isAnySceneLandscape else { return }
        setOrientation(.portrait, rotateTo: .portrait)
    }

    private static func refreshSupportedOrientations() {
        if #available(iOS 16.0, *) {
            func notifyTree(_ vc: UIViewController) {
                vc.setNeedsUpdateOfSupportedInterfaceOrientations()
                for child in vc.children {
                    notifyTree(child)
                }
                if let presented = vc.presentedViewController {
                    notifyTree(presented)
                }
            }
            for scene in UIApplication.shared.connectedScenes {
                if let windowScene = scene as? UIWindowScene {
                    for window in windowScene.windows {
                        if let root = window.rootViewController {
                            notifyTree(root)
                        }
                    }
                }
            }
        }
    }

    static func setOrientation(_ mask: UIInterfaceOrientationMask, rotateTo target: UIInterfaceOrientation, retriesRemaining: Int = 3) {
        geometryRetryTask?.cancel()
        geometryRetryTask = nil
        orientationMask = mask
        if #available(iOS 16.0, *) {
            refreshSupportedOrientations()
            for scene in UIApplication.shared.connectedScenes {
                if let windowScene = scene as? UIWindowScene {
                    windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in
                        guard retriesRemaining > 0 else { return }
                        Task { @MainActor in
                            guard Self.matchesOrientationIntent(current: Self.orientationMask, requested: mask) else { return }
                            Self.scheduleOrientationRetry(mask: mask, target: target, retriesRemaining: retriesRemaining - 1, delayMs: 220)
                        }
                    }
                }
            }
            // iOS 16–26 在 fullScreenCover 关闭动画期间可能静默忽略 requestGeometryUpdate 且不回调 errorHandler；
            // 无论是否报错均在 320ms 后核验真实窗口方向，未到位则自动补发，杜绝退出监控后页面卡死在横屏。
            if retriesRemaining > 0 {
                scheduleOrientationRetry(mask: mask, target: target, retriesRemaining: retriesRemaining - 1, delayMs: 320)
            }
        } else {
            // iOS 15：若 UIDevice 当前值恰好等于 target，先写入 .unknown 强制触发 UIKit 旋转管线，并复用核验重试
            if UIDevice.current.orientation.rawValue == target.rawValue {
                UIDevice.current.setValue(UIDeviceOrientation.unknown.rawValue, forKey: "orientation")
            }
            UIDevice.current.setValue(target.rawValue, forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
            if retriesRemaining > 0 {
                scheduleOrientationRetry(mask: mask, target: target, retriesRemaining: retriesRemaining - 1, delayMs: 320)
            }
        }
    }

    private static func scheduleOrientationRetry(mask: UIInterfaceOrientationMask, target: UIInterfaceOrientation, retriesRemaining: Int, delayMs: UInt64) {
        geometryRetryTask?.cancel()
        geometryRetryTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            guard !Task.isCancelled, Self.matchesOrientationIntent(current: Self.orientationMask, requested: mask) else { return }
            let needsPortrait = (mask == .portrait && Self.isAnySceneLandscape)
            let needsLandscape = (mask != .portrait && !Self.isAnySceneLandscape)
            guard needsPortrait || needsLandscape else { return }
            Self.setOrientation(mask, rotateTo: target, retriesRemaining: retriesRemaining)
        }
    }
}

// MARK: - 全局 ProMotion 120Hz 高刷引擎（仅滑动/拖拽期间短时锁定 120Hz，低电量/发热/静止立即降频省电）

private final class ProMotionTouchObserverGesture: UIGestureRecognizer, UIGestureRecognizerDelegate {
    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        requiresExclusiveTouchType = false
        delegate = self
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        ProMotion120Hz.shared.boost(duration: 0.45)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        let allFinished = event.allTouches?.allSatisfy { $0.phase == .ended || $0.phase == .cancelled } ?? true
        if allFinished {
            state = .failed
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        let allFinished = event.allTouches?.allSatisfy { $0.phase == .ended || $0.phase == .cancelled } ?? true
        if allFinished {
            state = .failed
        }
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
    private var pauseTask: Task<Void, Never>?
    private var installed = false
    private var cachedMaxFPS = 60
    private let observedWindows = NSHashTable<UIWindow>.weakObjects()

    private override init() {
        super.init()
    }

    private var shouldThrottleForPowerOrThermal: Bool {
        let info = ProcessInfo.processInfo
        return info.isLowPowerModeEnabled || info.thermalState == .serious || info.thermalState == .critical
    }

    private func refreshHardwareMaxFPS() {
        var best = 60
        for scene in UIApplication.shared.connectedScenes {
            if let ws = scene as? UIWindowScene {
                best = max(best, ws.screen.maximumFramesPerSecond)
            }
        }
        cachedMaxFPS = best
    }

    func installIfNeeded() {
        refreshHardwareMaxFPS()
        guard !installed else {
            attachToCurrentWindows()
            return
        }
        installed = true
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(handleWindowDidBecomeKey), name: UIWindow.didBecomeKeyNotification, object: nil)
        nc.addObserver(self, selector: #selector(handlePauseNotification), name: UIApplication.didEnterBackgroundNotification, object: nil)
        nc.addObserver(self, selector: #selector(handlePauseNotification), name: UIApplication.willResignActiveNotification, object: nil)
        nc.addObserver(self, selector: #selector(handlePowerOrThermalChange), name: .NSProcessInfoPowerStateDidChange, object: nil)
        nc.addObserver(self, selector: #selector(handlePowerOrThermalChange), name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        attachToCurrentWindows()
    }

    func boost(duration: TimeInterval = 0.6) {
        guard cachedMaxFPS > 60, !shouldThrottleForPowerOrThermal else {
            pauseNow()
            return
        }
        ensureDisplayLink()
        let now = CACurrentMediaTime()
        let target = now + max(0.25, duration)
        let shouldReschedulePause = pauseTask == nil || (target - boostUntil) > 0.12
        if target > boostUntil { boostUntil = target }
        if displayLink?.isPaused != false {
            displayLink?.isPaused = false
        }
        if shouldReschedulePause {
            schedulePauseCheck()
        }
    }

    private func schedulePauseCheck() {
        pauseTask?.cancel()
        pauseTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                let remaining = self.boostUntil - CACurrentMediaTime()
                if remaining <= 0 || self.shouldThrottleForPowerOrThermal {
                    self.displayLink?.isPaused = true
                    self.pauseTask = nil
                    return
                }
                let sleepNs = UInt64(max(0.05, remaining) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: sleepNs)
            }
        }
    }

    func pauseNow() {
        boostUntil = 0
        pauseTask?.cancel()
        pauseTask = nil
        displayLink?.isPaused = true
    }

    private func ensureDisplayLink() {
        guard displayLink == nil, cachedMaxFPS > 60 else { return }
        let link = CADisplayLink(target: self, selector: #selector(handleTick(_:)))
        let maxFPS = Float(cachedMaxFPS)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, maxFPS), maximum: maxFPS, preferred: maxFPS)
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func attachToCurrentWindows() {
        refreshHardwareMaxFPS()
        guard cachedMaxFPS > 60 else { return }
        ensureDisplayLink()
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            for window in ws.windows where window.windowLevel == .normal && !observedWindows.contains(window) {
                window.addGestureRecognizer(ProMotionTouchObserverGesture())
                observedWindows.add(window)
            }
        }
    }

    @objc nonisolated private func handleWindowDidBecomeKey() {
        Task { @MainActor in self.attachToCurrentWindows() }
    }

    @objc nonisolated private func handlePauseNotification() {
        Task { @MainActor in self.pauseNow() }
    }

    @objc nonisolated private func handlePowerOrThermalChange() {
        Task { @MainActor in
            if self.shouldThrottleForPowerOrThermal {
                self.pauseNow()
            }
        }
    }

    @objc nonisolated private func handleTick(_ link: CADisplayLink) {
        // 零每帧 Task 分配：CADisplayLink 仅维持 ProMotion 高刷提示，停帧由单次可取消 pauseTask 精准调度
    }
}

// MARK: - 入口

@main
struct PatrolCheckinApp: App {
    @UIApplicationDelegateAdaptor(AppOrientationDelegate.self) private var appDelegate

    init() {
        // 卸载后重装时清空本机残留的系统钥匙串登录态，覆盖更新则保留已有登录
        AppInstallGuard.purgeKeychainIfFreshInstall()
        // iOS 15 lacks `.scrollDismissesKeyboard(.interactively)` and `.scrollContentBackground(.hidden)`.
        // Avoid mutating global `UITableView.appearance().backgroundColor` (which leaks into system UIKit pickers);
        // per-view `.hideScrollBackground()` (`LegacyScrollBackgroundClearer`) clears SwiftUI List/Form tables safely.
        if #unavailable(iOS 16.0) {
            UIScrollView.appearance().keyboardDismissMode = .onDrag
            UITextView.appearance().keyboardDismissMode = .none
            UITextView.appearance().backgroundColor = .clear
        }
        // Polished classic docked frosted UITabBar on iOS 15–25 (and `--legacy-ios-ui-preview` debug mode);
        // leave UITabBar completely untouched on real iOS 26/27 so Apple's native Liquid Glass lens runs pure.
        if !AppDesignSystem.usesLiquidGlass {
            Self.applyLegacyTabBarAppearanceGlobally()
        }
    }

    @MainActor
    static func makeLegacyTabBarAppearance() -> (appearance: UITabBarAppearance, selected: UIColor, normal: UIColor) {
        let tabAppearance = UITabBarAppearance()
        tabAppearance.configureWithDefaultBackground()
        tabAppearance.backgroundEffect = UIBlurEffect(style: .systemChromeMaterial)
        tabAppearance.shadowColor = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor.white.withAlphaComponent(0.10)
                : UIColor.black.withAlphaComponent(0.08)
        }
        let selectedColor = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0x60/255, green: 0xA5/255, blue: 0xFA/255, alpha: 1)
                : UIColor(red: 0x27/255, green: 0x48/255, blue: 0xF1/255, alpha: 1)
        }
        let normalColor = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor.white.withAlphaComponent(0.56)
                : UIColor(red: 0x64/255, green: 0x6A/255, blue: 0x74/255, alpha: 1)
        }
        let normalAttrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: normalColor
        ]
        let selectedAttrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: selectedColor
        ]
        for layout in [tabAppearance.stackedLayoutAppearance, tabAppearance.inlineLayoutAppearance, tabAppearance.compactInlineLayoutAppearance] {
            layout.normal.iconColor = normalColor
            layout.normal.titleTextAttributes = normalAttrs
            layout.selected.iconColor = selectedColor
            layout.selected.titleTextAttributes = selectedAttrs
        }
        return (tabAppearance, selectedColor, normalColor)
    }

    @MainActor
    static func applyLegacyTabBarAppearanceGlobally() {
        let (tabAppearance, selectedColor, normalColor) = makeLegacyTabBarAppearance()
        UITabBar.appearance().standardAppearance = tabAppearance
        UITabBar.appearance().scrollEdgeAppearance = tabAppearance
        UITabBar.appearance().tintColor = selectedColor
        UITabBar.appearance().unselectedItemTintColor = normalColor
    }

    @MainActor
    static func refreshLiveLegacyTabBars(in view: UIView) {
        let (_, selectedColor, normalColor) = makeLegacyTabBarAppearance()
        func resizeLabels(in root: UIView) {
            if let label = root as? UILabel {
                label.sizeToFit()
            }
            for sub in root.subviews { resizeLabels(in: sub) }
        }
        func walk(_ v: UIView) {
            if let bar = v as? UITabBar {
                bar.tintColor = selectedColor
                bar.unselectedItemTintColor = normalColor
                bar.setNeedsLayout()
                bar.layoutIfNeeded()
                resizeLabels(in: bar)
            }
            for sub in v.subviews { walk(sub) }
        }
        walk(view)
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--camera-playback-test") {
                CameraPlaybackPreview()
            } else if ProcessInfo.processInfo.arguments.contains("--ui-visual-audit") {
                UIVisualAuditRootView()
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("appAppearanceMode") private var appearanceModeRaw = 0
    @StateObject private var app = AppState()
    @State private var backgroundedAt: Date? = nil
    @State private var lastForegroundRefreshUptime: TimeInterval = 0
    @State private var foregroundResumeTask: Task<Void, Never>? = nil
    @State private var pendingAnomalyDeepLink = false
    @State private var pendingAckAnomalyDeepLink = false

    private var preferredAppearance: ColorScheme? {
        AppAppearanceMode(rawValue: appearanceModeRaw)?.colorScheme
    }

    private func applyWindowAppearance() {
        let style: UIUserInterfaceStyle
        if !app.loggedIn {
            // 登录页采用深蓝背景配深色视觉体系，未登录时保持窗口暗色避免状态栏与系统弹窗反差错乱
            style = .dark
        } else {
            switch AppAppearanceMode(rawValue: appearanceModeRaw) ?? .system {
            case .system: style = .unspecified
            case .light: style = .light
            case .dark: style = .dark
            }
        }
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            for window in ws.windows {
                if window.overrideUserInterfaceStyle != style {
                    window.overrideUserInterfaceStyle = style
                }
                if !AppDesignSystem.usesLiquidGlass {
                    PatrolCheckinApp.refreshLiveLegacyTabBars(in: window)
                }
            }
        }
    }

    var body: some View {
        ZStack {
            if app.loggedIn {
                MainTabView(tabRouter: app.tabRouter)
                    .id(app.sessionNonce)
                    .environmentObject(app)
                    .preferredColorScheme(preferredAppearance)
                    .zIndex(0)
            } else {
                LoginView()
                    .environmentObject(app)
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: app.loggedIn)
        .overlay(alignment: .bottom) {
            if app.loggedIn {
                ToastOverlay(toastCenter: app.toastCenter, loggedIn: true)
            } else {
                ToastOverlay(toastCenter: app.toastCenter, loggedIn: false)
                    .environment(\.colorScheme, .dark)
            }
        }
        .onAppear {
            ProMotion120Hz.shared.installIfNeeded()
            applyWindowAppearance()
            if !app.loggedIn {
                PatrolAlarmLiveActivityManager.shared.endAllImmediately()
            }
        }
        .onChange(of: appearanceModeRaw) { _ in
            applyWindowAppearance()
        }
        .onChange(of: app.loggedIn) { isLoggedIn in
            if !isLoggedIn {
                foregroundResumeTask?.cancel()
                foregroundResumeTask = nil
                pendingAnomalyDeepLink = false
                pendingAckAnomalyDeepLink = false
            } else {
                if pendingAckAnomalyDeepLink {
                    pendingAckAnomalyDeepLink = false
                    acknowledgeOngoingAlarmsFromDeepLink()
                }
                if pendingAnomalyDeepLink {
                    pendingAnomalyDeepLink = false
                    openDataAnomalyFromDeepLink()
                }
            }
            applyWindowAppearance()
        }
        .onOpenURL { url in
            guard url.scheme?.lowercased() == "patrolcheckin" else { return }
            let host = (url.host ?? "").lowercased()
            let path = url.path.lowercased()
            if host == "ack-anomaly" || path.contains("ack-anomaly") {
                PatrolAlarmLiveActivityManager.shared.endAllImmediately()
                if app.loggedIn {
                    acknowledgeOngoingAlarmsFromDeepLink()
                } else {
                    pendingAckAnomalyDeepLink = true
                }
                return
            }
            guard host == "data-anomaly" || path.contains("data-anomaly") else { return }
            if app.loggedIn {
                openDataAnomalyFromDeepLink()
            } else {
                pendingAnomalyDeepLink = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: DispatchQueue.main)) { _ in
            let today = AppState.today()
            if app.date != today {
                app.date = today
                let nowUp = ProcessInfo.processInfo.systemUptime
                if app.loggedIn && (nowUp - lastForegroundRefreshUptime) > 2.0 {
                    lastForegroundRefreshUptime = nowUp
                    app.refreshAfterReturningToForeground()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification).receive(on: DispatchQueue.main)) { _ in
            AttachmentMediaCache.shared.handleMemoryPressure(isBackground: false)
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                backgroundedAt = Date()
                foregroundResumeTask?.cancel()
                ProMotion120Hz.shared.pauseNow()
                VideoCatalogScreen.clearPrefetchedStreamURLs()
                AttachmentMediaCache.shared.handleMemoryPressure(isBackground: true)
                DispatchQueue.global(qos: .utility).async {
                    CameraMP4Recorder.cleanupStaleTempFiles(olderThanSeconds: 900)
                }
                DataAnomalyStore.shared.handleAppBackgrounded()
            } else if phase == .active {
                ProMotion120Hz.shared.installIfNeeded()
                if app.loggedIn, !app.unit.isEmpty, (!app.orgUnits.isEmpty || !app.plants.isEmpty) {
                    app.syncAuthorizedAnomalyPlants()
                    DataAnomalyStore.shared.syncLiveActivity(activePlantID: nil)
                } else if !app.loggedIn {
                    PatrolAlarmLiveActivityManager.shared.endAllImmediately()
                }
                if let bgAt = backgroundedAt {
                    backgroundedAt = nil
                    let elapsed = Date().timeIntervalSince(bgAt)
                    Net.shared.handleForegroundResume(elapsed: elapsed)
                    let dayChanged = app.date != AppState.today()
                    // Avoid thundering-herd reloads & pagination resets on brief <25s app switches (e.g. Maps/WeChat)
                    if elapsed >= 25 || dayChanged {
                        foregroundResumeTask?.cancel()
                        foregroundResumeTask = Task { @MainActor in
                            // 仅短暂让出 40ms 等网卡就绪后直接刷新当前可见页，不再串行阻塞等待弃用组织树接口
                            try? await Task.sleep(nanoseconds: 40_000_000)
                            guard !Task.isCancelled else { return }
                            let nowUp = ProcessInfo.processInfo.systemUptime
                            guard (nowUp - lastForegroundRefreshUptime) > 2.0 else { return }
                            lastForegroundRefreshUptime = nowUp
                            app.refreshAfterReturningToForeground()
                        }
                    }
                }
            }
        }
    }

    private func openDataAnomalyFromDeepLink() {
        AppOrientationDelegate.returnToPortrait()
        // Dismiss any active presented UIKit modal/fullScreenCover before navigating to dataAnomaly.
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            for window in ws.windows where window.isKeyWindow {
                if let root = window.rootViewController, root.presentedViewController != nil {
                    root.dismiss(animated: false)
                }
            }
        }
        Task { @MainActor in
            // Allow LoginView->MainTabView fade (0.24s) & iOS 15 NavigationView mount to settle cleanly.
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard app.loggedIn else { return }
            if app.tabRouter.rootDestination?.id == RootDestination.dataAnomaly.id {
                app.tabRouter.rootDestination = nil
                try? await Task.sleep(nanoseconds: 450_000_000)
                guard app.loggedIn else { return }
            }
            app.pushRoot(.dataAnomaly)
        }
    }

    private func acknowledgeOngoingAlarmsFromDeepLink() {
        DataAnomalyStore.shared.acknowledgeAllOngoingAlarms()
        Haptics.success()
        app.show("已确认知悉，灵动岛已收起，记录仍保留在异常报告中")
    }
}

private struct ToastOverlay: View {
    @ObservedObject var toastCenter: ToastCenter
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    let loggedIn: Bool

    var body: some View {
        Group {
            if let item = toastCenter.item {
                toastBanner(item)
                    .padding(.horizontal, 20)
                    .padding(.bottom, toastBottomPadding)
                    .allowsHitTesting(false)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.30, dampingFraction: 0.86), value: toastCenter.item?.id)
    }

    private var toastBottomPadding: CGFloat {
        if verticalSizeClass == .compact { return loggedIn ? 54 : 18 }
        if AppDesignSystem.usesLiquidGlass {
            return loggedIn ? 94 : 42
        } else {
            return loggedIn ? 76 : 36
        }
    }

    @ViewBuilder
    private func toastBanner(_ item: ToastCenter.Item) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let usesDarkSurface: Bool = {
            if AppDesignSystem.usesLiquidGlass { return !loggedIn }
            return true
        }()
        let row = HStack(alignment: .center, spacing: 8) {
            Image(systemName: item.style.iconName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(usesDarkSurface ? item.style.darkSurfaceTintColor : item.style.tintColor)
                .accessibilityHidden(true)
            Text(item.message)
                .font(.subheadline.weight(.medium))
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)

        if #available(iOS 26.0, *), AppDesignSystem.usesLiquidGlass {
            if loggedIn {
                row
                    .foregroundStyle(.primary)
                    .liquidGlassChrome(in: shape, shadowOpacity: 0.14)
            } else {
                row
                    .foregroundStyle(.white)
                    .liquidGlassMedia(in: shape, tint: Color.black.opacity(0.42), interactive: false)
            }
        } else {
            row
                .foregroundStyle(.white)
                .liquidGlassMedia(
                    in: shape,
                    tint: Color.black.opacity(reduceTransparency ? 0.88 : 0.68),
                    interactive: false,
                    fallbackFill: reduceTransparency ? Color(white: 0.14) : Color.black.opacity(0.68)
                )
                .shadow(color: .black.opacity(0.20), radius: 12, y: 4)
        }
    }
}

// MARK: - 登录页

struct LoginView: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var keyboard = KeyboardVisibilityObserver.shared
    @State private var password = ""
    @State private var passwordFromKeychain = false
    @State private var showPassword = false
    @State private var showSettings = false
    @State private var showAbout = false
    private enum LoginField: Hashable { case account, password, passwordPlain }
    @FocusState private var focusedField: LoginField?
    private enum LoginPreview: String, Identifiable {
        case patrol, schedule, anomaly
        var id: Self { self }
    }
    @State private var preview: LoginPreview?
    @State private var requestedPreview: LoginPreview?

    var body: some View {
        let isLandscapeCompact = verticalSizeClass == .compact
        GeometryReader { geometry in
            loginScrollContent(
                viewportWidth: max(1, geometry.size.width),
                viewportHeight: max(1, geometry.size.height),
                isLandscapeCompact: isLandscapeCompact
            )
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if ProcessInfo.processInfo.arguments.contains("--patrol-ui-test") {
                HStack {
                    Spacer()
                    HeaderGlassCircleButton(
                        systemName: "gearshape",
                        accessibilityLabel: "设置",
                        fontSize: 16,
                        forceVividBackdrop: true
                    ) {
                        showSettings = true
                    }
                }
                .padding(.top, isLandscapeCompact ? 2 : 4)
                .padding(.trailing, 12)
            }
        }
        .background {
            ZStack {
                LinearGradient(colors: [Color(hex: 0x114EA8), Color(hex: 0x1F6FD3), Color(hex: 0x2748F1)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                RadialGradient(colors: [Color.white.opacity(0.18), .clear],
                               center: .top, startRadius: 12, endRadius: 340)
            }
            .ignoresSafeArea()
            .overlay(alignment: .bottom) {
                if !isLandscapeCompact {
                    Text("本平台为互联网非涉密平台，严禁处理、传输国家秘密")
                        .font(.footnote)
                        .foregroundColor(Color(hex: 0xFFE5D5))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                        .padding(.bottom, 16)
                        .allowsHitTesting(false)
                }
            }
            .ignoresSafeArea(.keyboard)
        }
        .environment(\.colorScheme, .dark)
        .task {
            let initialUser = app.user
            let saved = await app.savedPasswordAsync()
            guard !Task.isCancelled, app.user == initialUser, password.isEmpty else { return }
            password = saved
            passwordFromKeychain = !saved.isEmpty
            await app.loginOnLaunch(password: password)
        }
        .background(
            Color.clear
                .sheet(isPresented: $showSettings, onDismiss: {
                    guard let next = requestedPreview else { return }
                    requestedPreview = nil
                    DispatchQueue.main.async { preview = next }
                }) {
                    settingsSheetContent
                }
        )
        .background(
            Color.clear
                .fullScreenCover(item: $preview) { selection in
                    if selection == .schedule {
                        ScheduleAuditScreen(
                            taskId: "", businessId: "",
                            previewContents: "下班前请测量药剂投加量，并上传图片。",
                            previewOrder: ["targetCompany": ["name": "演示厂区"], "typeName": "其他调度",
                                           "adjustmentLevel": "2", "stdt": app.date, "eddt": app.date],
                            previewOnly: true
                        ).environmentObject(app)
                    } else if selection == .anomaly {
                        #if DEBUG
                        anomalyDemoPreview
                            .environment(\.colorScheme, .light)
                        #else
                        patrolPreview
                        #endif
                    } else {
                        patrolPreview
                    }
                }
        )
    }

    @ViewBuilder
    private var settingsSheetContent: some View {
        let baseSheet = StackNavigation(lightStatusBar: false) {
            List {
                Section(
                    header: Text("服务器环境"),
                    footer: Text("当前已连接正式运营平台，所有业务请求均通过加密通道传输。")
                ) {
                    LabeledContentRowView(label: "服务地址", value: Net.shared.base)
                        .listRowBackground(C.surface)
                }
                Section {
                    Button {
                        showAbout = true
                    } label: {
                        HStack {
                            Text("关于软件")
                                .foregroundStyle(C.text)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                    }
                    .listRowBackground(C.surface)
                }
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--patrol-ui-test") {
                    Section("界面演示") {
                        Button("本地巡检演示") {
                            requestedPreview = .patrol
                            showSettings = false
                        }
                        .listRowBackground(C.surface)
                        Button("调度审核预览") {
                            requestedPreview = .schedule
                            showSettings = false
                        }
                        .listRowBackground(C.surface)
                        Button("数据异常报表预览") {
                            seedAnomalyDemoFixture()
                            requestedPreview = .anomaly
                            showSettings = false
                        }
                        .listRowBackground(C.surface)
                    }
                }
                #endif
            }
            .listStyle(.insetGrouped)
            .hideScrollBackground()
            .background(C.bg)
            .compactFormTopPadding(8)
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showSettings = false }
                }
            }
        }
        .environmentObject(app)
        .fullScreenCover(isPresented: $showAbout) {
            StackNavigation(lightStatusBar: false) {
                AboutScreen()
            }
        }

        if #available(iOS 16.0, *) {
            baseSheet.presentationDragIndicator(.visible)
        } else {
            baseSheet
        }
    }

    private var patrolPreview: some View {
        VStack(spacing: 0) {
            HStack {
                Text("本地巡检演示")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Spacer()
                Button("退出演示") { preview = nil }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 34)
                    .background(Color.white.opacity(0.18), in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(C.headerTop, ignoresSafeAreaEdges: .top)
            PatrolScreen(demonstration: true).environmentObject(app)
        }
    }

    #if DEBUG
    private var anomalyDemoPreview: some View {
        StackNavigation {
            DataAnomalyScreen()
                .environmentObject(app)
        }
    }

    private func seedAnomalyDemoFixture() {
        let units: [OrgUnit] = [
            OrgUnit(id: "co-demo", name: "粤西区域中心", type: "C", depth: 0, hasChildren: true),
            OrgUnit(id: "sec-db", name: "电白广业环境", type: "B", depth: 1, hasChildren: true),
            OrgUnit(id: "p-xd", name: "霞洞镇", type: "W", depth: 2, hasChildren: false),
            OrgUnit(id: "p-nh", name: "那霍镇", type: "W", depth: 2, hasChildren: false),
            OrgUnit(id: "p-al", name: "安乐厂", type: "W", depth: 2, hasChildren: false),
            OrgUnit(id: "p-lt", name: "林头镇", type: "W", depth: 2, hasChildren: false),
            OrgUnit(id: "sec-gz", name: "高州环保科技", type: "B", depth: 1, hasChildren: true),
            OrgUnit(id: "p-cp", name: "长坡石龙圩", type: "W", depth: 2, hasChildren: false),
            OrgUnit(id: "p-da", name: "东岸大潮圩", type: "W", depth: 2, hasChildren: false),
            OrgUnit(id: "p-gz", name: "根子镇", type: "W", depth: 2, hasChildren: false)
        ]
        app.applyDemoOrgUnitsForPreview(units, activeUnitID: "co-demo")

        let store = DataAnomalyStore.shared
        let plantIDs = Set(app.plants.map(\.id))
        store.bindAccountSession(
            server: "https://preview.local",
            userID: "leader-ui-audit",
            authorizedPlantIDs: plantIDs,
            isMultiPlantLeader: true,
            loadSynchronously: true
        )
        store.config.autoScanEnabled = false
        store.config.alarmAlertEnabled = false
        store.config.flatlineHours = 6
        _ = store.clearAllRecords(plantIDs: nil)

        let cal = DataAnomalyRecord.shanghaiCalendar
        let curComps = cal.dateComponents([.year, .month], from: Date())
        let yr = curComps.year ?? 2026
        let curMonth = curComps.month ?? 12

        func makeDate(month: Int, day: Int, hour: Int, minute: Int) -> Date {
            var c = DateComponents()
            c.timeZone = TimeZone(identifier: "Asia/Shanghai")
            c.year = yr
            c.month = max(1, min(12, month))
            c.day = max(1, min(28, day))
            c.hour = hour
            c.minute = minute
            return cal.date(from: c) ?? Date()
        }

        func addSample(
            id: String, plantID: String, plantName: String,
            pointName: String, kind: DataAnomalyRecord.Kind,
            month: Int, day: Int, hour: Int, durMin: Int,
            obs: String, threshold: String, recVal: String,
            recovered: Bool = true,
            hourlyAvg: Double? = nil, hourlyCompliant: Bool? = nil, hourlyDetail: String = ""
        ) {
            let s = makeDate(month: month, day: day, hour: hour, minute: 15)
            let e = s.addingTimeInterval(Double(durMin) * 60)
            let rec = DataAnomalyRecord(
                id: id, dedupKey: id, kind: kind, source: .autoScan, status: .pending,
                plantID: plantID, plantName: plantName, pointID: "pt-\(id)", pointName: pointName,
                unitText: pointName.contains("PH") ? "" : "mg/L",
                startedAt: s, endedAt: e,
                recoveredAt: recovered ? e : nil,
                recoveredValue: recovered ? recVal : "",
                peakNumeric: kind == .exceedance ? 18.5 : 1.54,
                violatedUpper: !pointName.contains("PH"),
                hourlyAverage: hourlyAvg,
                hourlyAverageCompliant: hourlyCompliant,
                hourlyAverageDetail: hourlyDetail,
                detectedAt: s, durationMinutes: durMin, sampleCount: 6,
                observedValue: obs, thresholdText: threshold, reason: "", operatorName: "演示"
            )
            _ = store.upsert(rec, persistImmediately: false)
        }

        // 当月数据（含超标、>=6h 同值、出水 pH 小时均值 <6 真超标；瞬时跌落但小时均值在 6~9 内的 pH 不建档）
        addSample(id: "demo-1", plantID: "p-xd", plantName: "霞洞镇", pointName: "出水 TN", kind: .exceedance,
                  month: curMonth, day: 15, hour: 16, durMin: 120, obs: "峰值 18.42 mg/L", threshold: "一级A ≤15", recVal: "11.2 mg/L")
        addSample(id: "demo-2", plantID: "p-xd", plantName: "霞洞镇", pointName: "出水 TP", kind: .exceedance,
                  month: curMonth, day: 12, hour: 19, durMin: 95, obs: "峰值 0.64 mg/L", threshold: "一级A ≤0.5", recVal: "0.31 mg/L")
        addSample(id: "demo-3", plantID: "p-xd", plantName: "霞洞镇", pointName: "出水氨氮", kind: .flatline,
                  month: curMonth, day: 11, hour: 2, durMin: 480, obs: "1.54 mg/L", threshold: "连续 ≥6 小时同值无变化", recVal: "1.48 mg/L")
        addSample(id: "demo-4", plantID: "p-xd", plantName: "霞洞镇", pointName: "出水 PH", kind: .exceedance,
                  month: curMonth, day: 6, hour: 15, durMin: 22, obs: "谷值 0", threshold: "国标 pH 6~9", recVal: "6.95",
                  hourlyAvg: 5.44, hourlyCompliant: false, hourlyDetail: "15时均值 5.44(超标) · 16时均值 6.18(正常)")
        addSample(id: "demo-6", plantID: "p-nh", plantName: "那霍镇", pointName: "出水 TP", kind: .exceedance,
                  month: curMonth, day: 14, hour: 14, durMin: 75, obs: "峰值 0.58 mg/L", threshold: "一级A ≤0.5", recVal: "0.28 mg/L")
        addSample(id: "demo-7", plantID: "p-al", plantName: "安乐厂", pointName: "进水氨氮", kind: .flatline,
                  month: curMonth, day: 13, hour: 8, durMin: 540, obs: "22.6 mg/L", threshold: "连续 ≥6 小时同值无变化", recVal: "24.1 mg/L")
        addSample(id: "demo-8", plantID: "p-cp", plantName: "长坡石龙圩", pointName: "出水 COD", kind: .exceedance,
                  month: curMonth, day: 10, hour: 11, durMin: 60, obs: "峰值 46.8 mg/L", threshold: "一级A ≤40", recVal: "22.4 mg/L")
        addSample(id: "demo-9", plantID: "p-da", plantName: "东岸大潮圩", pointName: "出水 TN", kind: .exceedance,
                  month: curMonth, day: 9, hour: 18, durMin: 110, obs: "峰值 16.9 mg/L", threshold: "一级A ≤15", recVal: "13.1 mg/L")

        // 历史月份数据（确保 1月–12月全年柱图都有清晰数据分布）
        if curMonth > 1 {
            addSample(id: "demo-m1", plantID: "p-xd", plantName: "霞洞镇", pointName: "出水 TP", kind: .exceedance,
                      month: 1, day: 15, hour: 9, durMin: 80, obs: "峰值 0.55 mg/L", threshold: "一级A ≤0.5", recVal: "0.33 mg/L")
            addSample(id: "demo-m3", plantID: "p-nh", plantName: "那霍镇", pointName: "出水 COD", kind: .exceedance,
                      month: min(3, curMonth - 1), day: 12, hour: 13, durMin: 90, obs: "峰值 44.2 mg/L", threshold: "一级A ≤40", recVal: "26.0 mg/L")
            addSample(id: "demo-m6", plantID: "p-cp", plantName: "长坡石龙圩", pointName: "出水 TN", kind: .exceedance,
                      month: min(6, curMonth - 1), day: 18, hour: 16, durMin: 120, obs: "峰值 17.5 mg/L", threshold: "一级A ≤15", recVal: "12.8 mg/L")
            addSample(id: "demo-m9", plantID: "p-xd", plantName: "霞洞镇", pointName: "出水 TP", kind: .exceedance,
                      month: min(9, curMonth - 1), day: 20, hour: 20, durMin: 65, obs: "峰值 0.61 mg/L", threshold: "一级A ≤0.5", recVal: "0.29 mg/L")
        }
    }
    #endif

    @ViewBuilder
    private func loginScrollContent(
        viewportWidth: CGFloat,
        viewportHeight: CGFloat,
        isLandscapeCompact: Bool
    ) -> some View {
        let formWidth = min(360, max(240, viewportWidth - 48))
        let sidePad = max(24, (viewportWidth - formWidth) / 2)
        let topSpacerHeight: CGFloat = isLandscapeCompact
            ? 8
            : (keyboard.isVisible ? 16 : max(28, min(84, viewportHeight * 0.10)))
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: isLandscapeCompact ? 14 : 22) {
                Color.clear.frame(height: topSpacerHeight)
                loginLogoHeader(isLandscapeCompact: isLandscapeCompact)
                if let expired = app.sessionExpiredMessage, !expired.isEmpty {
                    sessionExpiredBanner(expired)
                }
                loginForm
                if isLandscapeCompact {
                    Text("本平台为互联网非涉密平台，严禁处理、传输国家秘密")
                        .font(.footnote)
                        .foregroundColor(Color(hex: 0xFFE5D5))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 4)
                }
            }
            .padding(.horizontal, sidePad)
            .padding(.top, isLandscapeCompact ? 8 : 14)
            .padding(.bottom, isLandscapeCompact ? 12 : 44)
            .frame(width: viewportWidth)
            .frame(minHeight: viewportHeight, alignment: isLandscapeCompact ? .center : .top)
            .contentShape(Rectangle())
            .onTapGesture {
                if focusedField != nil {
                    focusedField = nil
                }
            }
            .background(
                LoginVerticalScrollLock()
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            )
            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: keyboard.isVisible)
        }
        .frame(width: viewportWidth, height: viewportHeight)
        .dismissKeyboardOnDrag()
    }

    private func loginLogoHeader(isLandscapeCompact: Bool) -> some View {
        let logoSide: CGFloat = isLandscapeCompact ? 36 : 64
        return Group {
            if isLandscapeCompact {
                HStack(spacing: 10) {
                    Image("moudle_ipatrol_logo")
                        .resizable()
                        .scaledToFit()
                        .frame(width: logoSide, height: logoSide)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8)
                        )
                        .shadow(color: .black.opacity(0.16), radius: 6, y: 2)
                        .accessibilityHidden(true)
                    Text("运营管理")
                        .font(.title3.weight(.semibold))
                        .foregroundColor(.white)
                        .accessibilityAddTraits(.isHeader)
                }
            } else {
                VStack(spacing: 12) {
                    Image("moudle_ipatrol_logo")
                        .resizable()
                        .scaledToFit()
                        .frame(width: logoSide, height: logoSide)
                        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 15, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8)
                        )
                        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                        .accessibilityHidden(true)
                    Text("运营管理")
                        .font(.title2.weight(.semibold))
                        .foregroundColor(.white)
                        .accessibilityAddTraits(.isHeader)
                }
            }
        }
    }

    private func sessionExpiredBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.footnote.weight(.semibold))
                .foregroundColor(Color(hex: 0xFFD166))
            Text(message)
                .font(.footnote.weight(.medium))
                .foregroundColor(.white)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.black.opacity(0.26), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(hex: 0xFFD166).opacity(0.45), lineWidth: 0.7)
        )
    }

    private var loginForm: some View {
        let canLogin = !app.busy && !app.user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty
        return VStack(spacing: 12) {
            loginField(icon: "person") {
                TextField(
                    "账号",
                    text: Binding(
                        get: { app.user },
                        set: { newValue in
                            if newValue != app.user {
                                app.user = newValue
                                if app.sessionExpiredMessage != nil { app.sessionExpiredMessage = nil }
                                if passwordFromKeychain {
                                    password = ""
                                    passwordFromKeychain = false
                                }
                            }
                        }
                    ),
                    prompt: Text("账号").foregroundColor(.white.opacity(0.76))
                )
                    .textContentType(.username)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .tint(.white)
                    .submitLabel(.next)
                    .focused($focusedField, equals: .account)
                    .onSubmit { focusedField = showPassword ? .passwordPlain : .password }
                    .frame(minWidth: 0, maxWidth: .infinity)
                if !app.recentAccounts.isEmpty {
                    Menu {
                        ForEach(app.recentAccounts, id: \.self) { account in
                            Button {
                                Haptics.selection()
                                showPassword = false
                                Task { @MainActor in
                                    let saved = await app.chooseAccountAsync(account)
                                    guard app.user == account else { return }
                                    password = saved
                                    passwordFromKeychain = !saved.isEmpty
                                }
                            } label: {
                                if account == app.user { Label(account, systemImage: "checkmark") }
                                else { Text(account) }
                            }
                        }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.88))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("选择账号")
                }
            }
            loginField(icon: "lock") {
                let passwordBinding = Binding(
                    get: { password },
                    set: { newValue in
                        password = newValue
                        passwordFromKeychain = false
                    }
                )
                ZStack(alignment: .leading) {
                    TextField(
                        "密码",
                        text: passwordBinding,
                        prompt: Text("密码").foregroundColor(.white.opacity(0.76))
                    )
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .textContentType(.password)
                    .tint(.white)
                    .submitLabel(.go)
                    .focused($focusedField, equals: .passwordPlain)
                    .opacity(showPassword ? 1 : 0)
                    .allowsHitTesting(showPassword)
                    .disabled(!showPassword)
                    .accessibilityHidden(!showPassword)
                    .onSubmit {
                        guard canLogin else { return }
                        UIApplication.shared.endEditing()
                        Task { await app.login(password: password) }
                    }

                    SecureField(
                        "密码",
                        text: passwordBinding,
                        prompt: Text("密码").foregroundColor(.white.opacity(0.76))
                    )
                    .textContentType(.password)
                    .tint(.white)
                    .submitLabel(.go)
                    .focused($focusedField, equals: .password)
                    .opacity(showPassword ? 0 : 1)
                    .allowsHitTesting(!showPassword)
                    .disabled(showPassword)
                    .accessibilityHidden(showPassword)
                    .onSubmit {
                        guard canLogin else { return }
                        UIApplication.shared.endEditing()
                        Task { await app.login(password: password) }
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity)

                if !passwordFromKeychain {
                    Button {
                        let wasFocused = (focusedField == .password || focusedField == .passwordPlain)
                        showPassword.toggle()
                        if wasFocused {
                            let nextField: LoginField = showPassword ? .passwordPlain : .password
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                                focusedField = nextField
                            }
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
            }

            if dynamicTypeSize >= .xxLarge {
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
                UIApplication.shared.endEditing()
                Task { await app.login(password: password) }
            } label: {
                let activeFill = canLogin || app.busy
                HStack(spacing: 8) {
                    if app.busy { ProgressView().tint(Color(hex: 0x154DB8)) }
                    Text(app.busy ? "登录中…" : "登录").font(.headline)
                }
                .frame(maxWidth: .infinity, minHeight: 50)
                .background {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(activeFill ? Color(hex: 0xF5F8FF) : Color.white.opacity(0.28))
                        .shadow(color: activeFill ? .black.opacity(0.16) : .clear, radius: 10, y: 4)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.white.opacity(activeFill ? 0.55 : 0.34), lineWidth: 0.75)
                }
                .foregroundColor(activeFill ? Color(hex: 0x154DB8) : .white.opacity(0.92))
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.97))
            .disabled(!canLogin)
        }
        .foregroundColor(.white)
        .disabled(app.busy)
    }

    private var rememberPasswordOption: some View {
        loginOption("记住密码", checked: app.rememberPassword) {
            Haptics.selection()
            app.setRememberPassword(!app.rememberPassword)
        }
    }

    private var autoLoginOption: some View {
        loginOption("自动登录", checked: app.autoLogin) {
            Haptics.selection()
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
        .padding(.trailing, 10)
        .frame(minHeight: 50)
        .adaptiveVividInputField(
            in: RoundedRectangle(cornerRadius: 14, style: .continuous),
            fillOpacity: 0.16
        )
    }

    private func loginOption(_ title: String, checked: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: checked ? "checkmark.square.fill" : "square")
                .font(.subheadline)
                .foregroundColor(.white.opacity(checked ? 1 : 0.88))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(checked ? .isSelected : [])
    }

}

/// 锁死登录页外层 `UIScrollView` 水平偏移恒为 0：根治 iOS 15 呼出键盘时 `UITextField` 聚焦触发横向偏移导致整张登录表单左偏的问题。
private struct LoginVerticalScrollLock: UIViewRepresentable {
    final class ProbeView: UIView {
        private weak var observedScrollView: UIScrollView?
        private var offsetObservation: NSKeyValueObservation?
        private var isClamping = false

        deinit {
            detach()
        }

        func detach() {
            offsetObservation?.invalidate()
            offsetObservation = nil
            observedScrollView = nil
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil {
                detach()
            } else {
                attachIfNeeded()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            attachIfNeeded()
            clampHorizontalOffset()
        }

        func attachIfNeeded() {
            var cursor: UIView? = superview
            while let view = cursor {
                if let sv = view as? UIScrollView {
                    if observedScrollView !== sv {
                        offsetObservation?.invalidate()
                        observedScrollView = sv
                        sv.alwaysBounceHorizontal = false
                        sv.showsHorizontalScrollIndicator = false
                        sv.isDirectionalLockEnabled = true
                        offsetObservation = sv.observe(\.contentOffset, options: [.new]) { [weak self] _, change in
                            guard let self, !self.isClamping, let pt = change.newValue, abs(pt.x) > 0.5 else { return }
                            if Thread.isMainThread {
                                self.clampHorizontalOffset()
                            } else {
                                DispatchQueue.main.async {
                                    self.clampHorizontalOffset()
                                }
                            }
                        }
                    }
                    clampHorizontalOffset()
                    return
                }
                cursor = view.superview
            }
        }

        private func clampHorizontalOffset() {
            guard !isClamping, let sv = observedScrollView else { return }
            isClamping = true
            defer { isClamping = false }
            if sv.alwaysBounceHorizontal { sv.alwaysBounceHorizontal = false }
            if sv.showsHorizontalScrollIndicator { sv.showsHorizontalScrollIndicator = false }
            if abs(sv.contentOffset.x) > 0.5 {
                sv.contentOffset = CGPoint(x: 0, y: sv.contentOffset.y)
            }
        }
    }

    func makeUIView(context: Context) -> ProbeView {
        let v = ProbeView()
        v.backgroundColor = .clear
        v.isUserInteractionEnabled = false
        return v
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.attachIfNeeded()
    }

    static func dismantleUIView(_ uiView: ProbeView, coordinator: ()) {
        uiView.detach()
    }
}

private struct LabeledContentRowView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let label: String
    let value: String
    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                Text(label).foregroundStyle(C.text)
                Text(value)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            HStack(spacing: 8) {
                Text(label).foregroundStyle(C.text)
                Spacer(minLength: 8)
                Text(value)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }
}

// MARK: - 主框架（原生系统 TabView：iOS 26/27 真正 120Hz 可拖动液态玻璃放大镜；iOS 15–25 原生经典底栏）

struct MainTabView: View {
    @EnvironmentObject var app: AppState
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var tabRouter: TabRouter

    var body: some View {
        ZStack {
            tabScaffold
            DataAnomalyAlertToastBridge()
                .environmentObject(app)
        }
        .tint(C.barAccent)
        .onChange(of: tabRouter.selected) { _ in
                Haptics.selection()
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                 to: nil, from: nil, for: nil)
            }
            .task {
                CameraMP4Recorder.cleanupStaleTempFiles(olderThanSeconds: 60)
                if app.orgUnits.isEmpty || app.plants.isEmpty {
                    if app.unit.isEmpty {
                        await app.loadPlants()
                    } else {
                        Task { await app.loadPlants() }
                    }
                } else if !app.hasFreshPlantsInSession {
                    Task { await app.loadPlants() }
                }
                // 延迟 900ms 后台预热 VLC 引擎与人员目录，再在网络空闲时按需预热常用模块缓存，让首开工单/监视秒出
                try? await Task.sleep(nanoseconds: 900_000_000)
                guard !Task.isCancelled else { return }
                VideoCatalogScreen.prewarmPlayer()
                await UserDirectoryCache.shared.ensureLoaded()
                try? await Task.sleep(nanoseconds: 900_000_000)
                guard !Task.isCancelled, app.loggedIn, !app.unit.isEmpty else { return }
                // 仅在单厂且网络与图片下载均空闲时走后台通道静默预热工艺段目录，绝不挤占主交互通道
                if !app.isAggregateUnit && !Net.shared.hasActiveForegroundTraffic && !AttachmentMediaCache.shared.hasActiveUserDownload {
                    let targetUnit = app.unit
                    let cached = await ProcessSectionStore.shared.loadCached(unitId: targetUnit)
                    if cached == nil || cached?.isFresh == false {
                        _ = try? await ProcessSectionStore.shared.fetch(unitId: targetUnit, background: true)
                    }
                }
            }
            .task(id: "\(app.unit)|\(app.loggedIn)|\(app.orgUnits.count)|\(app.plants.count)") {
                guard app.loggedIn, !app.unit.isEmpty, (!app.orgUnits.isEmpty || !app.plants.isEmpty) else { return }
                app.syncAuthorizedAnomalyPlants()
                let resolvedPlantName = app.unitName == "正在加载…" ? "" : app.unitName
                DataAnomalyStore.shared.syncLiveActivity(activePlantID: nil)
                DataAnomalyStore.shared.scheduleAutoScanIfNeeded(
                    plantID: app.unit,
                    plantName: resolvedPlantName,
                    operatorName: app.currentUserName,
                    orgUnits: app.orgUnits,
                    isAggregate: app.isAggregateUnit
                )
            }
    }

    @ViewBuilder
    private func tabLabel(_ title: String, systemName: String, tag: Int) -> some View {
        if #available(iOS 26.0, *), AppDesignSystem.usesLiquidGlass {
            // Vector SF Symbols scale crisply under iOS 26/27 Liquid Glass lens & auto-switch to active `.fill` variants.
            Label {
                Text(title)
            } icon: {
                Image(systemName: systemName)
                    .font(.system(size: 16, weight: .regular))
            }
        } else {
            Label(title, systemImage: systemName)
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
                .push(item: $tabRouter.rootDestination) { target in
                    rootDestinationView(for: target)
                        .id(target.id)
                }
        }
    }

    @ViewBuilder
    private var tabBarRoot: some View {
        let rootOverlayOpen = tabRouter.rootDestination != nil
        if #available(iOS 18.0, *) {
            TabView(selection: $tabRouter.selected) {
                Tab(value: 0) {
                    HomeScreen(isTabActive: tabRouter.selected == 0 && !rootOverlayOpen).hideSystemNavBar()
                } label: {
                    tabLabel("主页", systemName: "house", tag: 0)
                }
                Tab(value: 1) {
                    FaultScreen(isTabActive: tabRouter.selected == 1 && !rootOverlayOpen).hideSystemNavBar()
                } label: {
                    tabLabel("工单", systemName: "wrench", tag: 1)
                }
                Tab(value: 2) {
                    ProductionMonitoringScreen(isTabActive: tabRouter.selected == 2 && !rootOverlayOpen).hideSystemNavBar()
                } label: {
                    tabLabel("监视", systemName: "chart.bar", tag: 2)
                }
                Tab(value: 3) {
                    MyScreen(isTabActive: tabRouter.selected == 3 && !rootOverlayOpen).hideSystemNavBar()
                } label: {
                    tabLabel("我的", systemName: "person", tag: 3)
                }
            }
            .tabViewStyle(.tabBarOnly)
        } else {
            TabView(selection: $tabRouter.selected) {
                HomeScreen(isTabActive: tabRouter.selected == 0 && !rootOverlayOpen)
                    .hideSystemNavBar()
                    .tabItem { tabLabel("主页", systemName: "house", tag: 0) }
                    .tag(0)
                FaultScreen(isTabActive: tabRouter.selected == 1 && !rootOverlayOpen)
                    .hideSystemNavBar()
                    .tabItem { tabLabel("工单", systemName: "wrench", tag: 1) }
                    .tag(1)
                ProductionMonitoringScreen(isTabActive: tabRouter.selected == 2 && !rootOverlayOpen)
                    .hideSystemNavBar()
                    .tabItem { tabLabel("监视", systemName: "chart.bar", tag: 2) }
                    .tag(2)
                MyScreen(isTabActive: tabRouter.selected == 3 && !rootOverlayOpen)
                    .hideSystemNavBar()
                    .tabItem { tabLabel("我的", systemName: "person", tag: 3) }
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
        case .dataAnomaly:
            DataAnomalyScreen().environmentObject(app)
        case let .pointHistory(id, name, interval, unit, isControlOrDigital):
            PointHistoryScreen(pointId: id, pointName: name, unit: unit, initialInterval: interval, isControlOrDigital: isControlOrDigital).environmentObject(app)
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

private var pcLightStatusBarAssocKey: UInt8 = 0
private var pcEdgePopDelegateAssocKey: UInt8 = 0
private var pcAdaptiveStatusBarDepth: Int = 0

/// Forces `.lightContent` status bar style on hidden-navbar dark-blue header hierarchies across iOS 15–27
/// while preserving `.default` status bar appearance on Light/Dark modal sheets (`lightStatusBar: false`).
@MainActor
private enum StatusBarAppearanceBridge {
    private static var patchedClasses: Set<ObjectIdentifier> = []

    static func apply(lightStatusBar: Bool?, on vc: UIViewController) {
        let previous = objc_getAssociatedObject(vc, &pcLightStatusBarAssocKey) as? Bool
        if previous == lightStatusBar {
            return
        }
        if let lightStatusBar {
            objc_setAssociatedObject(vc, &pcLightStatusBarAssocKey, lightStatusBar, .OBJC_ASSOCIATION_COPY_NONATOMIC)
        } else {
            objc_setAssociatedObject(vc, &pcLightStatusBarAssocKey, nil, .OBJC_ASSOCIATION_ASSIGN)
        }
        if lightStatusBar == true {
            patchClassIfNeeded(type(of: vc))
        }
        vc.setNeedsStatusBarAppearanceUpdate()
    }

    private static func patchClassIfNeeded(_ cls: AnyClass) {
        guard patchedClasses.insert(ObjectIdentifier(cls)).inserted else { return }
        patchPreferredStatusBarStyle(on: cls)
        patchChildForStatusBarStyle(on: cls)
    }

    static func pushAdaptiveDefault() {
        pcAdaptiveStatusBarDepth += 1
        refreshActiveWindows()
    }

    static func popAdaptiveDefault() {
        pcAdaptiveStatusBarDepth = max(0, pcAdaptiveStatusBarDepth - 1)
        refreshActiveWindows()
    }

    private static func refreshActiveWindows() {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        for window in windows {
            if let root = window.rootViewController {
                refreshStatusBar(on: root)
            }
        }
    }

    private static func refreshStatusBar(on vc: UIViewController) {
        if let nav = vc as? UINavigationController {
            let wantsLight = (objc_getAssociatedObject(nav, &pcLightStatusBarAssocKey) as? Bool) == true
            nav.navigationBar.barStyle = (pcAdaptiveStatusBarDepth > 0) ? .default : (wantsLight ? .black : .default)
        }
        vc.setNeedsStatusBarAppearanceUpdate()
        for child in vc.children {
            refreshStatusBar(on: child)
        }
        if let presented = vc.presentedViewController {
            refreshStatusBar(on: presented)
        }
    }

    private static func patchPreferredStatusBarStyle(on cls: AnyClass) {
        let sel = #selector(getter: UIViewController.preferredStatusBarStyle)
        guard let method = class_getInstanceMethod(cls, sel) else { return }
        let origIMP = method_getImplementation(method)
        typealias OrigFn = @convention(c) (AnyObject, Selector) -> Int
        let origFn = unsafeBitCast(origIMP, to: OrigFn.self)
        let block: @convention(block) (AnyObject) -> Int = { obj in
            if pcAdaptiveStatusBarDepth > 0 {
                return UIStatusBarStyle.default.rawValue
            }
            if (objc_getAssociatedObject(obj, &pcLightStatusBarAssocKey) as? Bool) == true {
                return UIStatusBarStyle.lightContent.rawValue
            }
            return origFn(obj, sel)
        }
        let newIMP = imp_implementationWithBlock(block)
        if !class_addMethod(cls, sel, newIMP, method_getTypeEncoding(method)) {
            method_setImplementation(method, newIMP)
        }
    }

    private static func patchChildForStatusBarStyle(on cls: AnyClass) {
        let sel = #selector(getter: UIViewController.childForStatusBarStyle)
        guard let method = class_getInstanceMethod(cls, sel) else { return }
        let origIMP = method_getImplementation(method)
        typealias OrigFn = @convention(c) (AnyObject, Selector) -> Unmanaged<UIViewController>?
        let origFn = unsafeBitCast(origIMP, to: OrigFn.self)
        let block: @convention(block) (AnyObject) -> UIViewController? = { obj in
            if pcAdaptiveStatusBarDepth > 0 {
                return nil
            }
            if (objc_getAssociatedObject(obj, &pcLightStatusBarAssocKey) as? Bool) == true {
                return nil
            }
            return origFn(obj, sel)?.takeUnretainedValue()
        }
        let newIMP = imp_implementationWithBlock(block)
        if !class_addMethod(cls, sel, newIMP, method_getTypeEncoding(method)) {
            method_setImplementation(method, newIMP)
        }
    }
}

private struct AdaptiveCanvasStatusBarModifier: ViewModifier {
    @State private var active = false
    func body(content: Content) -> some View {
        content
            .onAppear {
                guard !active else { return }
                active = true
                StatusBarAppearanceBridge.pushAdaptiveDefault()
            }
            .onDisappear {
                guard active else { return }
                active = false
                StatusBarAppearanceBridge.popAdaptiveDefault()
            }
    }
}

extension View {
    func adaptiveCanvasStatusBar() -> some View {
        modifier(AdaptiveCanvasStatusBarModifier())
    }
}

/// Persistent edge-pop delegate retained on the `UINavigationController` via associated object.
/// Never resets `interactivePopGestureRecognizer.delegate` to `nil` (which permanently wedges root-VC navigation on iOS 15–18).
private final class PersistentEdgePopDelegate: NSObject, UIGestureRecognizerDelegate {
    private weak var navigation: UINavigationController?

    init(navigation: UINavigationController) {
        self.navigation = navigation
        super.init()
    }

    private func hasActiveModalPresentation(in nav: UINavigationController) -> Bool {
        if nav.topViewController?.presentedViewController != nil { return true }
        var current: UIViewController? = nav
        while let vc = current {
            if vc.presentedViewController != nil { return true }
            current = vc.parent
        }
        return false
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let nav = navigation,
              gestureRecognizer === nav.interactivePopGestureRecognizer else {
            return true
        }
        return nav.viewControllers.count > 1
            && nav.transitionCoordinator == nil
            && !hasActiveModalPresentation(in: nav)
            && !NavigationPopGuardRegistry.policy(for: nav.topViewController).disableEdge
            && AppOrientationDelegate.orientationMask == .portrait
            && !AppOrientationDelegate.isAnySceneLandscape
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let nav = navigation,
              gestureRecognizer === nav.interactivePopGestureRecognizer else { return false }
        guard nav.viewControllers.count > 1,
              nav.transitionCoordinator == nil,
              !hasActiveModalPresentation(in: nav),
              !NavigationPopGuardRegistry.policy(for: nav.topViewController).disableEdge,
              AppOrientationDelegate.orientationMask == .portrait,
              !AppOrientationDelegate.isAnySceneLandscape else {
            return false
        }
        // Preserve iOS 26+ native full-content swipe-back (`interactiveContentPopGestureRecognizer`)
        // without forcing it to stall waiting for the edge recognizer to fail first.
        if #available(iOS 26.0, *) {
            let contentPop: UIGestureRecognizer? = nav.interactiveContentPopGestureRecognizer
            if let contentPop, otherGestureRecognizer === contentPop {
                return false
            }
        }
        // Only require failure of UIScrollView pan gestures so map/canvas drags never stall.
        return (otherGestureRecognizer is UIPanGestureRecognizer) && (otherGestureRecognizer.view is UIScrollView)
    }
}

private struct NavigationTransitionBackground: UIViewRepresentable {
    var lightStatusBar: Bool = true

    func makeUIView(context: Context) -> Probe {
        let p = Probe()
        p.lightStatusBar = lightStatusBar
        return p
    }
    func updateUIView(_ view: Probe, context: Context) {
        view.lightStatusBar = lightStatusBar
        view.attachIfNeeded()
    }

    static func dismantleUIView(_ uiView: Probe, coordinator: ()) {
        uiView.cleanupStatusBarHostIfNeeded()
    }

    final class Probe: UIView {
        var lightStatusBar = true
        private weak var attachedNavigation: UINavigationController?
        private weak var attachedRootHost: UIViewController?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attachIfNeeded()
        }

        func cleanupStatusBarHostIfNeeded() {
            if let rootHost = attachedRootHost {
                StatusBarAppearanceBridge.apply(lightStatusBar: nil, on: rootHost)
                attachedRootHost = nil
            }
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
            attachedNavigation = navigation
            if navigation.view.backgroundColor != C.bgUIColor {
                navigation.view.backgroundColor = C.bgUIColor
            }
            if #unavailable(iOS 16.0), lightStatusBar {
                navigation.navigationBar.prefersLargeTitles = false
                if !navigation.isNavigationBarHidden {
                    DispatchQueue.main.async { [weak navigation] in
                        guard let navigation, !navigation.isNavigationBarHidden, navigation.transitionCoordinator == nil else { return }
                        navigation.setNavigationBarHidden(true, animated: false)
                    }
                }
            }
            let targetStyle: UIBarStyle = lightStatusBar ? .black : .default
            if navigation.navigationBar.barStyle != targetStyle {
                navigation.navigationBar.barStyle = targetStyle
            }
            StatusBarAppearanceBridge.apply(lightStatusBar: lightStatusBar, on: navigation)
            if let rootHost = navigation.parent, rootHost.parent == nil {
                attachedRootHost = rootHost
                StatusBarAppearanceBridge.apply(lightStatusBar: lightStatusBar, on: rootHost)
            }
            if let edgePop = navigation.interactivePopGestureRecognizer {
                let delegate: PersistentEdgePopDelegate
                if let existing = objc_getAssociatedObject(navigation, &pcEdgePopDelegateAssocKey) as? PersistentEdgePopDelegate {
                    delegate = existing
                } else {
                    let created = PersistentEdgePopDelegate(navigation: navigation)
                    objc_setAssociatedObject(navigation, &pcEdgePopDelegateAssocKey, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                    delegate = created
                }
                if edgePop.delegate !== delegate {
                    edgePop.delegate = delegate
                }
            }
            NavigationPopGuardRegistry.reconcile(navigation)
        }
    }
}

@MainActor
enum Haptics {
    private static let selectionGenerator = UISelectionFeedbackGenerator()
    private static let lightGenerator = UIImpactFeedbackGenerator(style: .light)
    private static let mediumGenerator = UIImpactFeedbackGenerator(style: .medium)
    private static let notificationGenerator = UINotificationFeedbackGenerator()

    static func selection() {
        selectionGenerator.selectionChanged()
    }

    static func light() {
        lightGenerator.impactOccurred()
    }

    static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        switch style {
        case .light:
            lightGenerator.impactOccurred()
        case .medium:
            mediumGenerator.impactOccurred()
        default:
            UIImpactFeedbackGenerator(style: style).impactOccurred()
        }
    }

    static func success() {
        notificationGenerator.notificationOccurred(.success)
    }

    static func warning() {
        notificationGenerator.notificationOccurred(.warning)
    }

    static func error() {
        notificationGenerator.notificationOccurred(.error)
    }
}

struct StackNavigation<Content: View>: View {
    var lightStatusBar: Bool = true
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 16.0, *) {
            NavigationStack {
                content()
                    .background(NavigationTransitionBackground(lightStatusBar: lightStatusBar).allowsHitTesting(false))
            }
        } else {
            NavigationView {
                content()
                    .background(NavigationTransitionBackground(lightStatusBar: lightStatusBar).allowsHitTesting(false))
            }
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
                RetainedBoolNavigationLink(isPresented: isPresented, destination: destination)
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

private final class RetainedItemBox<Item> {
    var value: Item?
}

@available(iOS 16.0, *)
private struct NavigationDestinationItemModifier<Item, Destination: View>: ViewModifier {
    @Binding var item: Item?
    let destination: (Item) -> Destination
    @State private var retained = false
    @State private var itemBox = RetainedItemBox<Item>()
    @State private var clearWork: DispatchWorkItem?

    private var isPresented: Binding<Bool> {
        Binding(
            get: { item != nil },
            set: { active in
                if !active, let selected = item {
                    itemBox.value = selected
                    retained = true
                    item = nil
                }
            }
        )
    }

    func body(content: Content) -> some View {
        if let current = item {
            itemBox.value = current
        }
        return content
            .navigationDestination(isPresented: isPresented) {
                ZStack {
                    if let selected = item ?? (retained ? itemBox.value : nil) {
                        destination(selected)
                            .hideTabBar()
                            .hideSystemNavBar()
                            .onDisappear {
                                if item == nil {
                                    retained = false
                                    itemBox.value = nil
                                }
                            }
                    }
                }
                .hideTabBar()
                .hideSystemNavBar()
            }
            .onAppear {
                if let current = item {
                    itemBox.value = current
                    retained = true
                }
            }
            .onDisappear {
                clearWork?.cancel()
                clearWork = nil
            }
            .onChange(of: item != nil) { active in
                clearWork?.cancel()
                clearWork = nil
                if active {
                    if let current = item { itemBox.value = current }
                    retained = true
                } else {
                    let work = DispatchWorkItem { @MainActor in
                        if item == nil {
                            retained = false
                            itemBox.value = nil
                        }
                    }
                    clearWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
                }
            }
    }
}

private struct RetainedNavigationLink<Item, Destination: View>: View {
    @Binding var item: Item?
    let destination: (Item) -> Destination
    @State private var retained = false
    @State private var itemBox = RetainedItemBox<Item>()
    @State private var pushToken = UUID()
    @State private var clearWork: DispatchWorkItem?

    private var isActive: Bool { item != nil }

    var body: some View {
        if let current = item {
            itemBox.value = current
        }
        return NavigationLink(isActive: Binding(get: { isActive }, set: { active in
            // Never mutate @State synchronously inside NavigationLink's writeback transaction on iOS 15;
            // retention and cleanup are driven solely via `onChange(of: isActive)`.
            if !active, item != nil { item = nil }
        })) {
            ZStack {
                if let selected = item ?? (retained ? itemBox.value : nil) {
                    destination(selected)
                        .id(pushToken)
                        .hideTabBar()
                        .hideSystemNavBar()
                        .onDisappear {
                            if item == nil {
                                retained = false
                                itemBox.value = nil
                                pushToken = UUID()
                            }
                        }
                }
            }
            .hideTabBar()
            .hideSystemNavBar()
        } label: { EmptyView() }
        .isDetailLink(false)
        .accessibilityHidden(true)
        .onAppear {
            if let current = item {
                itemBox.value = current
                retained = true
            }
        }
        .onDisappear {
            clearWork?.cancel()
            clearWork = nil
        }
        .onChange(of: isActive) { active in
            clearWork?.cancel()
            clearWork = nil
            if active {
                if let current = item { itemBox.value = current }
                retained = true
            } else {
                let work = DispatchWorkItem { @MainActor in
                    if item == nil {
                        retained = false
                        itemBox.value = nil
                        pushToken = UUID()
                    }
                }
                clearWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.65, execute: work)
            }
        }
    }
}

private struct RetainedBoolNavigationLink<Destination: View>: View {
    @Binding var isPresented: Bool
    let destination: () -> Destination
    @State private var retained = false
    @State private var pushToken = UUID()
    @State private var clearWork: DispatchWorkItem?

    var body: some View {
        NavigationLink(isActive: $isPresented) {
            ZStack {
                if isPresented || retained {
                    destination()
                        .id(pushToken)
                        .hideTabBar()
                        .hideSystemNavBar()
                        .onDisappear {
                            if !isPresented {
                                retained = false
                                pushToken = UUID()
                            }
                        }
                }
            }
            .hideTabBar()
            .hideSystemNavBar()
        } label: { EmptyView() }
        .isDetailLink(false)
        .accessibilityHidden(true)
        .onAppear {
            if isPresented { retained = true }
        }
        .onDisappear {
            clearWork?.cancel()
            clearWork = nil
        }
        .onChange(of: isPresented) { active in
            clearWork?.cancel()
            clearWork = nil
            if active {
                retained = true
            } else {
                let work = DispatchWorkItem { @MainActor in
                    if !isPresented {
                        retained = false
                        pushToken = UUID()
                    }
                }
                clearWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.65, execute: work)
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
    var topFadeEnd: CGFloat = 0.42
    var bottomFadeStart: CGFloat? = nil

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
                        .mask(LinearGradient(stops: maskStops, startPoint: .top, endPoint: .bottom))
                }
            }
            .clipShape(RoundCorners(corners: [.bottomLeft, .bottomRight], radius: colorScheme == .dark ? 0 : bottomCornerRadius))
        }
        .accessibilityHidden(true)
    }

    private var maskStops: [Gradient.Stop] {
        var stops: [Gradient.Stop] = [
            .init(color: .clear, location: 0),
            .init(color: .black, location: max(0.05, min(0.65, topFadeEnd)))
        ]
        if let bottomFadeStart, bottomFadeStart > topFadeEnd && bottomFadeStart < 1 {
            stops.append(.init(color: .black, location: bottomFadeStart))
            stops.append(.init(color: .clear, location: 1))
        }
        return stops
    }
}

private struct HeaderLeadingWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct HeaderTrailingWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct HeaderTitleWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

@available(iOS 16.0, *)
private struct BlueHeaderLayout: Layout {
    let minHeight: CGFloat
    let trailingMargin: CGFloat = 10

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? 390
        guard subviews.count == 3 else {
            return CGSize(width: w, height: minHeight)
        }
        let leadSize = subviews[0].sizeThatFits(ProposedViewSize(width: nil, height: proposal.height))
        let trailSize = subviews[2].sizeThatFits(ProposedViewSize(width: nil, height: proposal.height))
        let leftBound = leadSize.width > 0.5 ? (leadSize.width + 8) : 12
        let rightBound = trailSize.width > 0.5 ? (w - trailSize.width - trailingMargin - 8) : (w - 12)
        let avail = max(44, rightBound - leftBound)
        let titleSize = subviews[1].sizeThatFits(ProposedViewSize(width: avail, height: proposal.height))
        let h = max(minHeight, leadSize.height, trailSize.height, titleSize.height)
        return CGSize(width: w, height: h)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let leadSize = subviews[0].sizeThatFits(ProposedViewSize(width: nil, height: bounds.height))
        let trailSize = subviews[2].sizeThatFits(ProposedViewSize(width: nil, height: bounds.height))
        let titleIdeal = subviews[1].sizeThatFits(.unspecified)

        subviews[0].place(
            at: CGPoint(x: bounds.minX, y: bounds.midY),
            anchor: .leading,
            proposal: ProposedViewSize(width: leadSize.width, height: bounds.height)
        )
        subviews[2].place(
            at: CGPoint(x: bounds.maxX - trailingMargin, y: bounds.midY),
            anchor: .trailing,
            proposal: ProposedViewSize(width: trailSize.width, height: bounds.height)
        )

        let leftBound = leadSize.width > 0.5 ? (leadSize.width + 8) : 12
        let rightBound = trailSize.width > 0.5 ? (bounds.width - trailSize.width - trailingMargin - 8) : (bounds.width - 12)
        let avail = max(44, rightBound - leftBound)
        let titleW = min(ceil(titleIdeal.width) + 1, avail)
        let minCenter = leftBound + titleW * 0.5
        let maxCenter = rightBound - titleW * 0.5
        let centerX: CGFloat
        if minCenter <= maxCenter {
            centerX = min(max(bounds.width * 0.5, minCenter), maxCenter)
        } else {
            centerX = (leftBound + rightBound) * 0.5
        }
        subviews[1].place(
            at: CGPoint(x: bounds.minX + centerX, y: bounds.midY),
            anchor: .center,
            proposal: ProposedViewSize(width: titleW, height: bounds.height)
        )
    }
}

struct BlueHeader: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var leadingW: CGFloat = 0
    @State private var trailingW: CGFloat = 0
    @State private var titleIdealW: CGFloat = 0
    let title: String
    var subtitle: String? = nil
    var leading: AnyView? = nil
    var trailing: AnyView? = nil
    var back: (() -> Void)? = nil

    static var standardHeight: CGFloat {
        if AppDesignSystem.usesLiquidGlass { return 46 }
        return 44
    }

    var body: some View {
        let hasLeading = back != nil || leading != nil
        let hasTrailing = trailing != nil

        Group {
            if #available(iOS 16.0, *) {
                BlueHeaderLayout(minHeight: Self.standardHeight) {
                    Group {
                        if hasLeading {
                            leadingView
                        } else {
                            Color.clear.frame(width: 0, height: 0)
                        }
                    }
                    titleBlock
                    Group {
                        if hasTrailing {
                            trailingView
                        } else {
                            Color.clear.frame(width: 0, height: 0)
                        }
                    }
                }
            } else {
                // iOS 15 同步精确几何居中钳制：短标题居中不漂移，宽按钮自动以最小偏移避让且绝不截断
                HStack(spacing: 0) {
                    leadingView
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                        .background(GeometryReader { g in
                            Color.clear.preference(key: HeaderLeadingWidthKey.self, value: g.size.width)
                        })
                    Spacer(minLength: 4)
                    trailingView
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                        .background(GeometryReader { g in
                            Color.clear.preference(key: HeaderTrailingWidthKey.self, value: g.size.width)
                        })
                }
                .padding(.trailing, 10)
                .frame(minHeight: Self.standardHeight)
                .background(
                    titleBlock
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                        .background(GeometryReader { g in
                            Color.clear.preference(key: HeaderTitleWidthKey.self, value: g.size.width)
                        })
                )
                .overlay {
                    GeometryReader { geo in
                        let w = max(1, geo.size.width)
                        let effL = hasLeading ? leadingW : 0
                        let effT = (hasTrailing && trailingW > 0) ? (trailingW + 10) : 0
                        let leftBound: CGFloat = effL > 0.5 ? (effL + 8) : 12
                        let rightBound: CGFloat = effT > 0.5 ? (w - effT - 8) : (w - 12)
                        let avail = max(44, rightBound - leftBound)
                        let idealW = titleIdealW > 0.5 ? (ceil(titleIdealW) + 1) : avail
                        let titleW = min(idealW, avail)
                        let minCenter = leftBound + titleW * 0.5
                        let maxCenter = rightBound - titleW * 0.5
                        let centerX: CGFloat = minCenter <= maxCenter
                            ? min(max(w * 0.5, minCenter), maxCenter)
                            : (leftBound + rightBound) * 0.5
                        titleBlock
                            .frame(width: titleW, alignment: .center)
                            .position(x: centerX, y: geo.size.height * 0.5)
                    }
                    .allowsHitTesting(false)
                }
                .onPreferenceChange(HeaderLeadingWidthKey.self) { newWidth in
                    if abs(leadingW - newWidth) > 0.5 { leadingW = newWidth }
                }
                .onPreferenceChange(HeaderTrailingWidthKey.self) { newWidth in
                    if abs(trailingW - newWidth) > 0.5 { trailingW = newWidth }
                }
                .onPreferenceChange(HeaderTitleWidthKey.self) { newWidth in
                    if abs(titleIdealW - newWidth) > 0.5 { titleIdealW = newWidth }
                }
                .onChange(of: hasLeading) { present in
                    if !present { leadingW = 0 }
                }
                .onChange(of: hasTrailing) { present in
                    if !present { trailingW = 0 }
                }
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .frame(minHeight: Self.standardHeight)
        .background(
            C.headerGradient,
            ignoresSafeAreaEdges: [.top, .horizontal]
        )
        .overlay(alignment: .bottom) {
            if colorScheme == .dark {
                Rectangle()
                    .fill(Color.white.opacity(0.08))
                    .frame(height: 0.5)
                    .ignoresSafeArea(edges: .horizontal)
            }
        }
    }

    @ViewBuilder private var leadingView: some View {
        if let back {
            HeaderGlassCircleButton(systemName: "chevron.left", accessibilityLabel: "返回", fontSize: 16, action: back)
                .padding(.leading, 6)
        } else if let leading {
            leading.padding(.leading, 10)
        }
    }

    @ViewBuilder private var trailingView: some View {
        if let trailing { trailing }
    }

    private var titleBlock: some View {
        VStack(spacing: 1) {
            Text(title)
                .font(.system(size: 17.5, weight: .semibold)).foregroundColor(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.76)
                .accessibilityAddTraits(.isHeader)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white.opacity(0.84))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .padding(.vertical, 2)
    }
}

/// Unified header search bar for screens with live top search (AlarmScreen, EquipmentSearchScreen).
/// Non-interactive glass container around the search TextField (`interactive: false`) paired with
/// an interactive search button inside one shared `AdaptiveGlassContainer`.
struct SearchBlueHeader: View {
    @Environment(\.colorScheme) private var colorScheme
    let placeholder: String
    @Binding var text: String
    var onBack: () -> Void
    var onSubmit: () -> Void
    var onClear: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 8) {
            HeaderGlassCircleButton(systemName: "chevron.left", accessibilityLabel: "返回", fontSize: 16) {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                onBack()
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.85))
                    .accessibilityHidden(true)
                TextField(
                    placeholder,
                    text: $text,
                    prompt: Text(placeholder).foregroundColor(.white.opacity(0.82))
                )
                    .font(.system(size: 15))
                    .foregroundColor(.white)
                    .tint(.white)
                    .disableAutocorrection(true)
                    .autocapitalization(.none)
                    .submitLabel(.search)
                    .onSubmit {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        onSubmit()
                    }
                if !text.isEmpty {
                    Button {
                        text = ""
                        onClear?()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 38, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空搜索")
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, text.isEmpty ? 12 : 4)
            .frame(minHeight: 36)
            .liquidGlassVividHeader(in: Capsule(), interactive: false, fillOpacity: 0.16, applyDarkSchemeToContent: true)

            Button {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                onSubmit()
            } label: {
                HeaderGlassPill(subtlePillOnLegacy: true) {
                    Text("搜索")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
        }
        .padding(.leading, 6)
        .padding(.trailing, 10)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .frame(minHeight: BlueHeader.standardHeight + 4)
        .background(C.headerGradient, ignoresSafeAreaEdges: [.top, .horizontal])
        .overlay(alignment: .bottom) {
            if colorScheme == .dark {
                Rectangle()
                    .fill(Color.white.opacity(0.08))
                    .frame(height: 0.5)
                    .ignoresSafeArea(edges: .horizontal)
            }
        }
    }
}

struct StatusPill: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    let text: String
    let color: Color
    var body: some View {
        let isDark = colorScheme == .dark
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundColor(color)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 9)
            .padding(.vertical, 3.5)
            .frame(minHeight: 22)
            .background(color.opacity(isDark ? 0.16 : 0.12), in: Capsule())
            .overlay(
                Capsule().strokeBorder(
                    color.opacity(differentiateWithoutColor ? 0.58 : (isDark ? 0.28 : 0.18)),
                    lineWidth: differentiateWithoutColor ? 1.0 : 0.55
                )
            )
    }
}

struct EmptyHint: View {
    @Environment(\.colorScheme) private var colorScheme
    let text: String
    var subtitle: String? = nil
    var systemImage: String? = nil
    var isError: Bool = false
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 10) {
            if let symbol = resolvedSymbol {
                AdaptiveIconBadge(
                    content: .symbol(symbol),
                    accent: isError ? C.dangerRed : C.sub,
                    size: 54,
                    cornerRatio: 0.30
                )
            } else {
                Image("blankpage_ico_default")
                    .resizable().scaledToFit()
                    .frame(width: 64, height: 64)
                    .opacity(0.86)
                    .accessibilityHidden(true)
            }
            Text(text)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(isError ? C.text : .secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 24)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 28)
            }
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .font(.footnote.weight(.medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .buttonStyle(.bordered)
                    .tint(C.barAccent)
                    .frame(minHeight: 44)
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity).padding(.vertical, 36)
    }

    private var resolvedSymbol: String? {
        if let systemImage { return systemImage }
        if isError { return "exclamationmark.triangle" }
        if colorScheme == .dark { return "tray" }
        return nil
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
        .background(C.bg.ignoresSafeArea(edges: .bottom))
    }
}
