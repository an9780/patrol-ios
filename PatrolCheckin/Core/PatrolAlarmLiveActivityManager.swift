import Foundation
import UIKit
#if canImport(ActivityKit)
import ActivityKit
#endif

/// 系统灵动岛 & 锁屏实时活动联动控制器（iOS 16.2+ 生效；iOS 15 安全空实现）
@MainActor
final class PatrolAlarmLiveActivityManager: NSObject {
    static let shared = PatrolAlarmLiveActivityManager()

    private var demoDismissTask: Task<Void, Never>?
    private var recoveryDismissTask: Task<Void, Never>?
    private var demoBgTaskToken: BgTaskToken?
    private var recoveryBgTaskToken: BgTaskToken?
    private var isDemoRunning = false
    private var operationTask: Task<Void, Never>?
    private var syncGeneration: UInt64 = 0
    private var recoveringUntil: Date?
    private var activeRecoveryStateBox: Any?
    private var activeDemoFallbackStateBox: Any?
    private var lastDetailUpdateAt: Date = .distantPast

    private override init() {
        super.init()
        let nc = NotificationCenter.default
        nc.addObserver(
            self,
            selector: #selector(handleDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
    }

    @objc nonisolated private func handleDidEnterBackground() {
        Task { @MainActor [weak self] in
            self?.finalizeTransientActivitiesForBackground()
        }
    }

    @objc nonisolated private func handleWillEnterForeground() {
        Task { @MainActor [weak self] in
            self?.reconcileForegroundActivities()
        }
    }

    /// 退入后台时把「已恢复」倒计时直接交接给系统 ActivityKit `.after(dismissAt)` 退场，避免 App 挂起后残留锁屏；
    /// 若演示模式无法获得足够后台保活时间，同样安全收敛，确保绝不触发 0x8badf00d 且绝不残留演示胶囊。
    private func finalizeTransientActivitiesForBackground() {
        #if canImport(ActivityKit)
        guard #available(iOS 16.2, *) else { return }
        if let until = recoveringUntil,
           let state = activeRecoveryStateBox as? PatrolAlarmActivityAttributes.ContentState {
            let gen = syncGeneration
            recoveryDismissTask?.cancel()
            recoveryDismissTask = nil
            recoveringUntil = nil
            activeRecoveryStateBox = nil
            let dismissAt = max(Date(), until)
            enqueueOperation { [weak self] in
                guard let self else { return }
                defer { self.endRecoveryBackgroundTask() }
                guard self.syncGeneration == gen else { return }
                let content = ActivityContent(state: state, staleDate: dismissAt)
                let acts = Activity<PatrolAlarmActivityAttributes>.activities.filter { $0.activityState != .dismissed }
                for act in acts {
                    await act.end(content, dismissalPolicy: .after(dismissAt))
                }
            }
        }
        if isDemoRunning,
           let fallback = activeDemoFallbackStateBox as? PatrolAlarmActivityAttributes.ContentState {
            let bgRemain = UIApplication.shared.backgroundTimeRemaining
            let hasEnoughBgBudget = (demoBgTaskToken?.isActive == true) && (!bgRemain.isFinite || bgRemain >= 18)
            if !hasEnoughBgBudget {
                let gen = syncGeneration
                demoDismissTask?.cancel()
                demoDismissTask = nil
                isDemoRunning = false
                activeDemoFallbackStateBox = nil
                enqueueOperation { [weak self] in
                    guard let self else { return }
                    defer { self.endDemoBackgroundTask() }
                    guard self.syncGeneration == gen else { return }
                    await self.finishDemoAndRestoreRealAlarmsIfNeeded(fallbackState: fallback)
                }
            }
        }
        #endif
    }

    private func reconcileForegroundActivities() {
        #if canImport(ActivityKit)
        guard #available(iOS 16.2, *) else { return }
        if let until = recoveringUntil, Date() >= until {
            recoveringUntil = nil
            activeRecoveryStateBox = nil
            recoveryDismissTask?.cancel()
            recoveryDismissTask = nil
            endRecoveryBackgroundTask()
        }
        guard !isDemoRunning, recoveringUntil == nil else { return }
        let gen = syncGeneration
        enqueueOperation { [weak self] in
            guard let self, self.syncGeneration == gen else { return }
            let ended = Activity<PatrolAlarmActivityAttributes>.activities.filter { $0.activityState == .ended }
            for act in ended {
                await act.end(nil, dismissalPolicy: .immediate)
            }
        }
        #endif
    }

    /// 当前设备与系统设置是否支持并开启了实时活动（灵动岛 / 锁屏实时活动）
    static var isSupportedOnDevice: Bool {
        #if canImport(ActivityKit)
        if #available(iOS 16.2, *) {
            return ActivityAuthorizationInfo().areActivitiesEnabled
        }
        #endif
        return false
    }

    static var isOSCapable: Bool {
        #if canImport(ActivityKit)
        if #available(iOS 16.2, *) {
            return true
        }
        #endif
        return false
    }

    private func enqueueOperation(_ work: @escaping @MainActor () async -> Void) {
        let previous = operationTask
        operationTask = Task { @MainActor in
            await previous?.value
            await work()
        }
    }

    private func endDemoBackgroundTask() {
        demoBgTaskToken?.claimAndEnd()
        demoBgTaskToken = nil
    }

    private func endRecoveryBackgroundTask() {
        recoveryBgTaskToken?.claimAndEnd()
        recoveryBgTaskToken = nil
    }

    /// 将当前未恢复的超标/同值异常同步到灵动岛；全部恢复后先在灵动岛与锁屏共同展示绿色「已恢复」18 秒再自动收起
    func sync(
        ongoingAlarms: [DataAnomalyRecord],
        latestRecovered: DataAnomalyRecord? = nil,
        enabled: Bool
    ) {
        #if canImport(ActivityKit)
        guard #available(iOS 16.2, *) else { return }

        if !enabled {
            endAllImmediately()
            return
        }

        let now = Date()

        if ongoingAlarms.isEmpty {
            if isDemoRunning { return }
            if let rec = latestRecovered {
                syncGeneration &+= 1
                let gen = syncGeneration
                recoveryDismissTask?.cancel()
                recoveryDismissTask = nil
                endRecoveryBackgroundTask()

                let state = PatrolAlarmActivityAttributes.ContentState(
                    kind: "recovered",
                    plantName: rec.plantName.isEmpty ? "运营管理" : rec.plantName,
                    pointName: rec.pointName,
                    compactTag: "已恢复",
                    detailText: rec.recoveredValue.isEmpty ? "已恢复正常" : "恢复正常 · \(rec.recoveredValue)",
                    recoveredValue: rec.recoveredValue,
                    startedAt: min(rec.startedAt, now),
                    ongoingCount: 0,
                    isRecovered: true
                )
                let dismissAt = now.addingTimeInterval(18)
                recoveringUntil = dismissAt
                activeRecoveryStateBox = state

                // 申请短时后台保活；到期回调必须在返回前同步 endBackgroundTask，杜绝 0x8badf00d 看门狗闪退与重复 end
                let bgToken = BgTaskToken()
                bgToken.set(UIApplication.shared.beginBackgroundTask(withName: "PatrolAlarmLiveActivityRecovery") { [weak self, bgToken] in
                    bgToken.claimAndEnd()
                    Task { @MainActor [weak self, bgToken] in
                        guard let self else { return }
                        if self.recoveryBgTaskToken === bgToken { self.recoveryBgTaskToken = nil }
                        guard self.syncGeneration == gen else { return }
                        self.recoveryDismissTask?.cancel()
                        self.recoveryDismissTask = nil
                        self.recoveringUntil = nil
                        self.activeRecoveryStateBox = nil
                        self.enqueueOperation { [weak self] in
                            guard let self, self.syncGeneration == gen else { return }
                            let content = ActivityContent(state: state, staleDate: dismissAt)
                            let acts = Activity<PatrolAlarmActivityAttributes>.activities.filter { $0.activityState != .dismissed }
                            for act in acts {
                                guard self.syncGeneration == gen else { return }
                                await act.end(content, dismissalPolicy: .after(dismissAt))
                            }
                        }
                    }
                })
                recoveryBgTaskToken = bgToken

                // 先 update 保持灵动岛与锁屏同时显示绿色「已恢复」，18 秒后再 immediate 退场
                enqueueOperation { [weak self] in
                    guard let self, self.syncGeneration == gen else { return }
                    let all = Activity<PatrolAlarmActivityAttributes>.activities
                    let live = all.filter { $0.activityState == .active || $0.activityState == .stale }
                    let ended = all.filter { $0.activityState == .ended }
                    for old in ended {
                        await old.end(nil, dismissalPolicy: .immediate)
                        guard self.syncGeneration == gen else { return }
                    }
                    guard !live.isEmpty else {
                        self.recoveryDismissTask?.cancel()
                        self.recoveryDismissTask = nil
                        self.recoveringUntil = nil
                        self.activeRecoveryStateBox = nil
                        self.endRecoveryBackgroundTask()
                        return
                    }
                    let content = ActivityContent(state: state, staleDate: dismissAt)
                    if let first = live.first {
                        await first.update(content)
                        guard self.syncGeneration == gen else { return }
                        for extra in live.dropFirst() {
                            await extra.end(nil, dismissalPolicy: .immediate)
                            guard self.syncGeneration == gen else { return }
                        }
                    }
                }

                recoveryDismissTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 18_000_000_000)
                    guard !Task.isCancelled, let self, self.syncGeneration == gen else { return }
                    let content = ActivityContent(state: state, staleDate: Date())
                    self.enqueueOperation { [weak self] in
                        guard let self, self.syncGeneration == gen else { return }
                        let acts = Activity<PatrolAlarmActivityAttributes>.activities.filter { $0.activityState != .dismissed }
                        for act in acts {
                            await act.end(content, dismissalPolicy: .immediate)
                            guard self.syncGeneration == gen else { return }
                        }
                        self.recoveringUntil = nil
                        self.activeRecoveryStateBox = nil
                        self.recoveryDismissTask = nil
                        self.endRecoveryBackgroundTask()
                    }
                }
            } else if let until = recoveringUntil, now < until {
                // 保留刚刚展示的 18 秒绿色「已恢复」横幅，不被后续静默 sync 提前抹掉
                return
            } else {
                endAllImmediately()
            }
            return
        }

        // 有真实报警时立即接管演示态或恢复倒计时
        syncGeneration &+= 1
        let gen = syncGeneration
        recoveringUntil = nil
        activeRecoveryStateBox = nil
        recoveryDismissTask?.cancel()
        recoveryDismissTask = nil
        endRecoveryBackgroundTask()
        if isDemoRunning {
            demoDismissTask?.cancel()
            demoDismissTask = nil
            isDemoRunning = false
            activeDemoFallbackStateBox = nil
            endDemoBackgroundTask()
        }

        let primary = ongoingAlarms.first(where: { $0.kind == .exceedance }) ?? ongoingAlarms[0]
        let state = Self.makeContentState(primary: primary, totalCount: ongoingAlarms.count, now: now)

        enqueueOperation { [weak self] in
            guard let self, self.syncGeneration == gen else { return }
            let all = Activity<PatrolAlarmActivityAttributes>.activities
            for ended in all where ended.activityState == .ended {
                await ended.end(nil, dismissalPolicy: .immediate)
                guard self.syncGeneration == gen else { return }
            }
            let liveActivities = all.filter { $0.activityState == .active || $0.activityState == .stale }
            let opNow = Date()

            if let first = liveActivities.first {
                for extra in liveActivities.dropFirst() {
                    await extra.end(nil, dismissalPolicy: .immediate)
                    guard self.syncGeneration == gen else { return }
                }
                let current = first.content.state
                let isIdentical = (current == state)
                let isStale = (first.activityState == .stale)
                let isStructuralChange = current.kind != state.kind
                    || current.plantName != state.plantName
                    || current.pointName != state.pointName
                    || current.ongoingCount != state.ongoingCount
                    || current.isRecovered != state.isRecovered

                guard !isIdentical || isStale else { return }
                if !isStructuralChange && !isStale && opNow.timeIntervalSince(self.lastDetailUpdateAt) < 30 {
                    return
                }
                self.lastDetailUpdateAt = opNow
                await first.update(ActivityContent(state: state, staleDate: opNow.addingTimeInterval(3600)))
            } else {
                guard self.syncGeneration == gen,
                      ActivityAuthorizationInfo().areActivitiesEnabled,
                      UIApplication.shared.applicationState == .active else { return }
                let attrs = PatrolAlarmActivityAttributes(title: "运营管理数据报警")
                let content = ActivityContent(state: state, staleDate: opNow.addingTimeInterval(3600))
                if (try? Activity<PatrolAlarmActivityAttributes>.request(
                    attributes: attrs,
                    content: content,
                    pushType: nil
                )) != nil {
                    self.lastDetailUpdateAt = opNow
                }
            }
        }
        #endif
    }

    /// 在设置页一键预览灵动岛报警→恢复全流程（10 秒后灵动岛与锁屏同步切为绿色「已恢复」，16 秒后自动收起或无缝恢复真实报警）
    @discardableResult
    func startDemoPreview(plantName: String) -> Bool {
        #if canImport(ActivityKit)
        guard #available(iOS 16.2, *) else { return false }
        guard ActivityAuthorizationInfo().areActivitiesEnabled,
              UIApplication.shared.applicationState == .active else { return false }

        syncGeneration &+= 1
        let gen = syncGeneration
        demoDismissTask?.cancel()
        demoDismissTask = nil
        recoveryDismissTask?.cancel()
        recoveryDismissTask = nil
        recoveringUntil = nil
        activeRecoveryStateBox = nil
        endRecoveryBackgroundTask()
        endDemoBackgroundTask()
        isDemoRunning = true

        let cleanPlant = plantName.isEmpty || plantName == "正在加载…" ? "示例厂区" : plantName
        let alarmState = PatrolAlarmActivityAttributes.ContentState(
            kind: "exceedance",
            plantName: cleanPlant,
            pointName: "出水总氮（演示）",
            compactTag: "总氮超标",
            detailText: "峰值 17.2 mg/L · 一级A ≤15",
            recoveredValue: "",
            startedAt: Date().addingTimeInterval(-12 * 60),
            ongoingCount: 1,
            isRecovered: false
        )

        let recState = PatrolAlarmActivityAttributes.ContentState(
            kind: "recovered",
            plantName: cleanPlant,
            pointName: "出水总氮（演示）",
            compactTag: "已恢复",
            detailText: "恢复正常 · 13.8 mg/L",
            recoveredValue: "13.8 mg/L",
            startedAt: alarmState.startedAt,
            ongoingCount: 0,
            isRecovered: true
        )

        activeDemoFallbackStateBox = recState

        // 申请后台任务保活；到期回调必须在返回前同步 endBackgroundTask，杜绝 0x8badf00d 看门狗闪退
        let bgToken = BgTaskToken()
        bgToken.set(UIApplication.shared.beginBackgroundTask(withName: "PatrolAlarmLiveActivityDemo") { [weak self, bgToken] in
            bgToken.claimAndEnd()
            Task { @MainActor [weak self, bgToken] in
                guard let self else { return }
                if self.demoBgTaskToken === bgToken { self.demoBgTaskToken = nil }
                guard self.syncGeneration == gen, self.isDemoRunning else { return }
                self.demoDismissTask?.cancel()
                self.demoDismissTask = nil
                self.isDemoRunning = false
                self.activeDemoFallbackStateBox = nil
                self.enqueueOperation { [weak self] in
                    guard let self, self.syncGeneration == gen else { return }
                    await self.finishDemoAndRestoreRealAlarmsIfNeeded(fallbackState: recState)
                }
            }
        })
        demoBgTaskToken = bgToken

        enqueueOperation { [weak self] in
            guard let self, self.syncGeneration == gen, self.isDemoRunning else { return }
            let all = Activity<PatrolAlarmActivityAttributes>.activities
            for ended in all where ended.activityState == .ended {
                await ended.end(nil, dismissalPolicy: .immediate)
                guard self.syncGeneration == gen, self.isDemoRunning else { return }
            }
            let live = all.filter { $0.activityState == .active || $0.activityState == .stale }
            let stale = Date().addingTimeInterval(60)
            if let first = live.first {
                await first.update(ActivityContent(state: alarmState, staleDate: stale))
                guard self.syncGeneration == gen, self.isDemoRunning else { return }
                for extra in live.dropFirst() {
                    await extra.end(nil, dismissalPolicy: .immediate)
                    guard self.syncGeneration == gen, self.isDemoRunning else { return }
                }
            } else {
                guard self.syncGeneration == gen, self.isDemoRunning else { return }
                let attrs = PatrolAlarmActivityAttributes(title: "运营管理数据报警")
                if (try? Activity<PatrolAlarmActivityAttributes>.request(
                    attributes: attrs,
                    content: ActivityContent(state: alarmState, staleDate: stale),
                    pushType: nil
                )) == nil {
                    self.isDemoRunning = false
                    self.activeDemoFallbackStateBox = nil
                    self.demoDismissTask?.cancel()
                    self.demoDismissTask = nil
                    self.endDemoBackgroundTask()
                }
            }
        }

        demoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled, let self, self.syncGeneration == gen, self.isDemoRunning else { return }
            let dismissAt = Date().addingTimeInterval(6)
            // 先 update 保持灵动岛与锁屏同步展示绿色「已恢复」6 秒
            self.enqueueOperation { [weak self] in
                guard let self, self.syncGeneration == gen, self.isDemoRunning else { return }
                let live = Activity<PatrolAlarmActivityAttributes>.activities.filter {
                    $0.activityState == .active || $0.activityState == .stale
                }
                let content = ActivityContent(state: recState, staleDate: dismissAt)
                for act in live {
                    await act.update(content)
                    guard self.syncGeneration == gen, self.isDemoRunning else { return }
                }
            }
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled, self.syncGeneration == gen, self.isDemoRunning else { return }
            self.isDemoRunning = false
            self.activeDemoFallbackStateBox = nil
            self.demoDismissTask = nil
            self.enqueueOperation { [weak self] in
                guard let self, self.syncGeneration == gen else { return }
                await self.finishDemoAndRestoreRealAlarmsIfNeeded(fallbackState: recState)
                guard self.syncGeneration == gen else { return }
                self.endDemoBackgroundTask()
            }
        }
        return true
        #else
        return false
        #endif
    }

    #if canImport(ActivityKit)
    @available(iOS 16.2, *)
    private func finishDemoAndRestoreRealAlarmsIfNeeded(
        fallbackState: PatrolAlarmActivityAttributes.ContentState
    ) async {
        let store = DataAnomalyStore.shared
        let enabled = store.config.alarmAlertEnabled && store.config.liveActivityEnabled
        let ongoing = enabled ? store.activeOngoingAlarms() : []
        let all = Activity<PatrolAlarmActivityAttributes>.activities.filter { $0.activityState != .dismissed }
        if !ongoing.isEmpty,
           let first = all.first(where: { $0.activityState == .active || $0.activityState == .stale }) {
            let primary = ongoing.first(where: { $0.kind == .exceedance }) ?? ongoing[0]
            let realState = Self.makeContentState(primary: primary, totalCount: ongoing.count, now: Date())
            await first.update(ActivityContent(state: realState, staleDate: Date().addingTimeInterval(3600)))
            for other in all where other.id != first.id {
                await other.end(nil, dismissalPolicy: .immediate)
            }
        } else {
            let finalContent = ActivityContent(state: fallbackState, staleDate: Date())
            for act in all {
                await act.end(finalContent, dismissalPolicy: .immediate)
            }
        }
    }
    #endif

    private final class BgTaskToken: @unchecked Sendable {
        private let lock = NSLock()
        private var id: UIBackgroundTaskIdentifier = .invalid

        var isActive: Bool {
            lock.lock()
            defer { lock.unlock() }
            return id != .invalid
        }

        func set(_ newID: UIBackgroundTaskIdentifier) {
            lock.lock()
            id = newID
            lock.unlock()
        }

        /// Thread-safe one-shot endBackgroundTask — safe to invoke synchronously inside expiration handlers
        /// without risking 0x8badf00d watchdog kills or double-end mismatches.
        func claimAndEnd() {
            lock.lock()
            let current = id
            id = .invalid
            lock.unlock()
            guard current != .invalid else { return }
            if Thread.isMainThread {
                UIApplication.shared.endBackgroundTask(current)
            } else {
                DispatchQueue.main.async {
                    UIApplication.shared.endBackgroundTask(current)
                }
            }
        }
    }

    func endAllImmediately() {
        syncGeneration &+= 1
        let gen = syncGeneration
        demoDismissTask?.cancel()
        demoDismissTask = nil
        recoveryDismissTask?.cancel()
        recoveryDismissTask = nil
        isDemoRunning = false
        recoveringUntil = nil
        activeRecoveryStateBox = nil
        activeDemoFallbackStateBox = nil
        endDemoBackgroundTask()
        endRecoveryBackgroundTask()
        #if canImport(ActivityKit)
        guard #available(iOS 16.2, *) else { return }
        enqueueOperation { [weak self] in
            guard let self, self.syncGeneration == gen else { return }
            let acts = Activity<PatrolAlarmActivityAttributes>.activities.filter {
                $0.activityState != .dismissed
            }
            for act in acts {
                await act.end(nil, dismissalPolicy: .immediate)
            }
        }
        #endif
    }

    #if canImport(ActivityKit)
    @available(iOS 16.2, *)
    private static func makeContentState(
        primary: DataAnomalyRecord,
        totalCount: Int,
        now: Date = Date()
    ) -> PatrolAlarmActivityAttributes.ContentState {
        let isFlat = primary.kind == .flatline
        let detail: String = {
            if isFlat {
                let val = primary.observedValue.isEmpty ? "数值无变化" : "恒定 \(primary.observedValue)"
                return "连续同值 · \(val)"
            }
            if !primary.observedValue.isEmpty && !primary.thresholdText.isEmpty {
                return "\(primary.observedValue) · \(primary.thresholdText)"
            }
            if !primary.observedValue.isEmpty { return primary.observedValue }
            return primary.thresholdText.isEmpty ? "监测指标超标未恢复" : primary.thresholdText
        }()
        return PatrolAlarmActivityAttributes.ContentState(
            kind: isFlat ? "flatline" : "exceedance",
            plantName: primary.plantName.isEmpty ? "运营管理" : primary.plantName,
            pointName: primary.pointName,
            compactTag: compactTag(for: primary),
            detailText: detail,
            recoveredValue: "",
            startedAt: min(primary.startedAt, now),
            ongoingCount: max(1, totalCount),
            isRecovered: false
        )
    }
    #endif

    /// 生成适合灵动岛紧凑右侧胶囊的极简 4~5 字短标签（永不截断）
    nonisolated static func compactTag(for record: DataAnomalyRecord) -> String {
        let suffix = record.kind == .flatline ? "同值" : "超标"
        let name = record.pointName.replacingOccurrences(of: "入水", with: "进水")
        let lower = name.lowercased()
        let shortMetric: String
        if lower.contains("cod") || name.contains("化学需氧量") {
            shortMetric = "COD"
        } else if name.contains("总氮") || SCADALimitPresets.containsASCIIWord("tn", in: lower) {
            shortMetric = "总氮"
        } else if name.contains("氨氮") || lower.contains("nh3") || lower.contains("nh4") {
            shortMetric = "氨氮"
        } else if name.contains("总磷") || SCADALimitPresets.containsASCIIWord("tp", in: lower) {
            shortMetric = "总磷"
        } else if SCADALimitPresets.isPHName(name) {
            shortMetric = "pH"
        } else if name.contains("流量") || name.contains("水量") {
            shortMetric = "流量"
        } else if !name.contains("通道")
            && (name.contains("溶解氧") || name.contains("溶氧") || SCADALimitPresets.containsASCIIWord("do", in: lower)) {
            shortMetric = "溶氧"
        } else {
            let trimmed = name
                .replacingOccurrences(of: "出水", with: "")
                .replacingOccurrences(of: "进水", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            shortMetric = String((trimmed.isEmpty ? name : trimmed).prefix(2))
        }
        return "\(shortMetric)\(suffix)"
    }
}
