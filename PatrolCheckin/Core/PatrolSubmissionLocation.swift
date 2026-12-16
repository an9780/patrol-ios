import CoreLocation
import Foundation

/// Thread-safe `DateFormatter` wrapper for cross-actor / background parsing & formatting.
final class LockedDateFormatter: @unchecked Sendable {
    private let lock = NSLock()
    private let formatter: DateFormatter

    init(_ configure: (DateFormatter) -> Void) {
        let f = DateFormatter()
        configure(f)
        self.formatter = f
    }

    func string(from date: Date) -> String {
        lock.lock(); defer { lock.unlock() }
        return formatter.string(from: date)
    }

    func date(from text: String) -> Date? {
        lock.lock(); defer { lock.unlock() }
        return formatter.date(from: text)
    }
}

struct PatrolLocationFix: Sendable {
    let coordinate: CLLocationCoordinate2D
    let timestamp: Date

    private static let payloadFormatter = LockedDateFormatter { formatter in
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    }

    func payload(for recordID: String, workerID: String) -> [String: String] {
        let position = Self.baiduCoordinate(from: coordinate)
        return [
            "latitude": String(position.latitude),
            "longitude": String(position.longitude),
            "insdt": Self.payloadFormatter.string(from: timestamp),
            "insuser": workerID,
            "time": String(Int64(timestamp.timeIntervalSince1970 * 1000)),
            "patrolRecordId": recordID
        ]
    }

    // WGS-84 <-> GCJ-02 <-> BD-09 coordinate transforms. Formula reference: wandergis/coordtransform (MIT).
    nonisolated static func isInMainlandChina(_ coordinate: CLLocationCoordinate2D) -> Bool {
        coordinate.longitude >= 72.004 && coordinate.longitude <= 137.8347
            && coordinate.latitude >= 0.8293 && coordinate.latitude <= 55.8271
    }

    nonisolated static func wgs84ToGcj02(_ coordinate: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        guard CLLocationCoordinate2DIsValid(coordinate), isInMainlandChina(coordinate) else {
            return coordinate
        }
        let latitude = coordinate.latitude
        let longitude = coordinate.longitude
        let x = longitude - 105
        let y = latitude - 35
        let pi = Double.pi
        let wave = (20 * sin(6 * x * pi) + 20 * sin(2 * x * pi)) * (2.0 / 3.0)

        var latOffset = -100 + 2 * x + 3 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x)) + wave
        latOffset += (20 * sin(y * pi) + 40 * sin(y * pi / 3)) * (2.0 / 3.0)
        latOffset += (160 * sin(y * pi / 12) + 320 * sin(y * pi / 30)) * (2.0 / 3.0)

        var lonOffset = 300 + x + 2 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x)) + wave
        lonOffset += (20 * sin(x * pi) + 40 * sin(x * pi / 3)) * (2.0 / 3.0)
        lonOffset += (150 * sin(x * pi / 12) + 300 * sin(x * pi / 30)) * (2.0 / 3.0)

        let eccentricity = 0.006693421622965943
        let radius = 6_378_245.0
        let radLat = latitude * pi / 180
        let latitudeFactor = 1 - eccentricity * pow(sin(radLat), 2)
        let root = sqrt(latitudeFactor)
        let gcjLat = latitude + latOffset * (180 / pi) * latitudeFactor * root / (radius * (1 - eccentricity))
        let gcjLon = longitude + lonOffset * (180 / pi) * root / (radius * cos(radLat))
        return CLLocationCoordinate2D(latitude: gcjLat, longitude: gcjLon)
    }

    nonisolated static func gcj02ToWgs84(_ coordinate: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        guard CLLocationCoordinate2DIsValid(coordinate), isInMainlandChina(coordinate) else {
            return coordinate
        }
        var estimate = coordinate
        for _ in 0..<2 {
            let shifted = wgs84ToGcj02(estimate)
            estimate = CLLocationCoordinate2D(
                latitude: estimate.latitude - (shifted.latitude - coordinate.latitude),
                longitude: estimate.longitude - (shifted.longitude - coordinate.longitude)
            )
        }
        return estimate
    }

    nonisolated static func gcj02ToBd09(_ coordinate: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        guard CLLocationCoordinate2DIsValid(coordinate),
              !(coordinate.latitude == 0 && coordinate.longitude == 0) else { return coordinate }
        let bdFactor = Double.pi * 3000.0 / 180.0
        let x = coordinate.longitude
        let y = coordinate.latitude
        let z = hypot(x, y) + 0.00002 * sin(y * bdFactor)
        let theta = atan2(y, x) + 0.000003 * cos(x * bdFactor)
        return CLLocationCoordinate2D(latitude: z * sin(theta) + 0.006,
                                      longitude: z * cos(theta) + 0.0065)
    }

    nonisolated static func bd09ToGcj02(_ coordinate: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        guard CLLocationCoordinate2DIsValid(coordinate),
              !(coordinate.latitude == 0 && coordinate.longitude == 0) else { return coordinate }
        let bdFactor = Double.pi * 3000.0 / 180.0
        let x = coordinate.longitude - 0.0065
        let y = coordinate.latitude - 0.006
        let z = hypot(x, y) - 0.00002 * sin(y * bdFactor)
        let theta = atan2(y, x) - 0.000003 * cos(x * bdFactor)
        var estimate = CLLocationCoordinate2D(latitude: z * sin(theta), longitude: z * cos(theta))
        for _ in 0..<2 {
            let shifted = gcj02ToBd09(estimate)
            estimate = CLLocationCoordinate2D(
                latitude: estimate.latitude - (shifted.latitude - coordinate.latitude),
                longitude: estimate.longitude - (shifted.longitude - coordinate.longitude)
            )
        }
        return estimate
    }

    nonisolated static func baiduCoordinate(from coordinate: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        gcj02ToBd09(wgs84ToGcj02(coordinate))
    }
}

@MainActor
final class PatrolSubmissionLocation: NSObject, CLLocationManagerDelegate {
    private struct LocationSample: Sendable {
        let coordinate: CLLocationCoordinate2D
        let horizontalAccuracy: CLLocationAccuracy
        let timestamp: Date
    }

    nonisolated(unsafe) private let manager = CLLocationManager()
    private let requirePreciseAccuracy: Bool
    private var result: CheckedContinuation<PatrolLocationFix, Error>?
    nonisolated(unsafe) private var timeout: Task<Void, Never>?
    nonisolated(unsafe) private var fallbackSettleTask: Task<Void, Never>?
    private var bestCandidateFix: LocationSample?
    private var sawOutOfChinaFix = false

    /// 跨次打卡复用 25 秒内的高精度定位，连打多点或打卡后立即提交班次实现 0ms 秒签
    private static var lastFreshFix: (fix: PatrolLocationFix, accuracy: CLLocationAccuracy)?

    /// 供管网地图等已有定位追踪器同步最新有效坐标，免去切回打卡/提交时冷等 GPS 锁星
    static func recordExternalFix(_ location: CLLocation) {
        guard CLLocationCoordinate2DIsValid(location.coordinate),
              location.horizontalAccuracy >= 0,
              !(location.coordinate.latitude == 0 && location.coordinate.longitude == 0),
              (73.66...135.05).contains(location.coordinate.longitude),
              (3.86...53.55).contains(location.coordinate.latitude),
              abs(location.timestamp.timeIntervalSinceNow) <= 30 else { return }
        if let existing = lastFreshFix,
           abs(existing.fix.timestamp.timeIntervalSinceNow) <= 15,
           existing.accuracy < location.horizontalAccuracy,
           location.timestamp.timeIntervalSince(existing.fix.timestamp) < 5 {
            return
        }
        lastFreshFix = (PatrolLocationFix(coordinate: location.coordinate, timestamp: location.timestamp), location.horizontalAccuracy)
    }

    @MainActor
    private final class WarmUpTracker: NSObject, CLLocationManagerDelegate {
        nonisolated(unsafe) private let manager = CLLocationManager()
        nonisolated(unsafe) private var stopTask: Task<Void, Never>?
        private var running = false

        override init() {
            super.init()
            manager.delegate = self
            manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        }

        deinit {
            stopTask?.cancel()
            manager.stopUpdatingLocation()
            manager.delegate = nil
        }

        func warmUp() {
            guard !running else { return }
            let status = manager.authorizationStatus
            guard status == .authorizedWhenInUse || status == .authorizedAlways else { return }
            if let existing = PatrolSubmissionLocation.lastFreshFix,
               existing.accuracy <= 65,
               abs(existing.fix.timestamp.timeIntervalSinceNow) <= 12 {
                return
            }
            if let cached = manager.location {
                PatrolSubmissionLocation.recordExternalFix(cached)
                if let existing = PatrolSubmissionLocation.lastFreshFix,
                   existing.accuracy <= 65,
                   abs(existing.fix.timestamp.timeIntervalSinceNow) <= 12 {
                    return
                }
            }
            running = true
            manager.startUpdatingLocation()
            stopTask?.cancel()
            stopTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(nanoseconds: 6_000_000_000)
                } catch {
                    return
                }
                self?.stop()
            }
        }

        func stop() {
            stopTask?.cancel()
            stopTask = nil
            guard running else { return }
            running = false
            manager.stopUpdatingLocation()
        }

        nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
            guard let latest = locations.last else { return }
            Task { @MainActor [weak self] in
                PatrolSubmissionLocation.recordExternalFix(latest)
                if latest.horizontalAccuracy >= 0 && latest.horizontalAccuracy <= 50 {
                    self?.stop()
                }
            }
        }

        nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
            if let clError = error as? CLError, clError.code == .locationUnknown { return }
            Task { @MainActor [weak self] in self?.stop() }
        }
    }

    private static var warmUpTracker: WarmUpTracker?

    /// 仅在已授权时静默预热 GPS（最多 6 秒，拿到 <=50m 精度即停），不弹权限框
    static func warmUpIfAuthorized() {
        let tracker = warmUpTracker ?? {
            let t = WarmUpTracker()
            warmUpTracker = t
            return t
        }()
        tracker.warmUp()
    }

    private var maxHorizontalAccuracy: CLLocationAccuracy {
        requirePreciseAccuracy ? 35 : 100
    }

    private var timeoutFallbackMaxAccuracy: CLLocationAccuracy {
        requirePreciseAccuracy ? 60 : 250
    }

    init(desiredAccuracy: CLLocationAccuracy = kCLLocationAccuracyNearestTenMeters,
         requirePreciseAccuracy: Bool = false) {
        self.requirePreciseAccuracy = requirePreciseAccuracy
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = desiredAccuracy
    }

    deinit {
        timeout?.cancel()
        fallbackSettleTask?.cancel()
        manager.stopUpdatingLocation()
        manager.delegate = nil
    }

    private var isLocating = false
    private var activeTimeoutSeconds: TimeInterval = 15

    static var isAuthorizedForAutomaticSubmit: Bool {
        let status = CLLocationManager().authorizationStatus
        return status == .authorizedWhenInUse || status == .authorizedAlways
    }

    func read(timeoutSeconds: TimeInterval = 15) async throws -> PatrolLocationFix {
        guard result == nil else { throw APIError.message("正在获取现场定位") }
        bestCandidateFix = nil
        sawOutOfChinaFix = false
        hasRequestedTempFullAccuracy = false
        isLocating = false
        activeTimeoutSeconds = max(3, timeoutSeconds)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                result = continuation
                if manager.authorizationStatus == .notDetermined {
                    manager.requestWhenInUseAuthorization()
                    timeout = Task { [weak self] in
                        do { try await Task.sleep(nanoseconds: 45_000_000_000) }
                        catch { return }
                        self?.finish(.failure(APIError.message("定位权限等待超时，请重试")))
                    }
                } else {
                    startIfAuthorized()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(.failure(CancellationError())) }
        }
    }

    private func isValidChinaCoordinate(_ coordinate: CLLocationCoordinate2D) -> Bool {
        CLLocationCoordinate2DIsValid(coordinate)
            && (73.66...135.05).contains(coordinate.longitude)
            && (3.86...53.55).contains(coordinate.latitude)
    }

    private var hasRequestedTempFullAccuracy = false

    /// Invoked from a `nonisolated` static helper so Swift 6.2 never emits a `@MainActor`
    /// dynamic isolation check on CoreLocation's Objective-C completion callback (preventing SIGTRAP on iOS 15–17).
    nonisolated private static func requestTempFullAccuracy(
        manager: CLLocationManager,
        purposeKey: String,
        onComplete: @escaping @Sendable () -> Void
    ) {
        manager.requestTemporaryFullAccuracyAuthorization(withPurposeKey: purposeKey) { _ in
            onComplete()
        }
    }

    private func startIfAuthorized() {
        guard result != nil, !isLocating else { return }
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            if manager.accuracyAuthorization == .reducedAccuracy {
                if requirePreciseAccuracy {
                    if !hasRequestedTempFullAccuracy {
                        hasRequestedTempFullAccuracy = true
                        timeout?.cancel()
                        timeout = Task { [weak self] in
                            do { try await Task.sleep(nanoseconds: 45_000_000_000) }
                            catch { return }
                            self?.finish(.failure(APIError.message("精确定位权限等待超时，请重试")))
                        }
                        Self.requestTempFullAccuracy(manager: manager, purposeKey: "PatrolCheckIn") { [weak self] in
                            Task { @MainActor [weak self] in
                                guard let self, self.result != nil else { return }
                                self.timeout?.cancel()
                                self.timeout = nil
                                if self.manager.accuracyAuthorization == .fullAccuracy {
                                    self.startIfAuthorized()
                                } else {
                                    self.finish(.failure(APIError.message("当前仅开启了「大致位置」，请在系统设置 → 隐私与安全性 → 定位服务 → 运营管理 中开启「精确位置」后重试")))
                                }
                            }
                        }
                        return
                    }
                    finish(.failure(APIError.message("当前仅开启了「大致位置」，请在系统设置 → 隐私与安全性 → 定位服务 → 运营管理 中开启「精确位置」后重试")))
                    return
                }
                if let cached = manager.location,
                   isValidChinaCoordinate(cached.coordinate),
                   cached.horizontalAccuracy >= 0,
                   abs(cached.timestamp.timeIntervalSinceNow) <= 60 {
                    finish(.success(PatrolLocationFix(coordinate: cached.coordinate, timestamp: cached.timestamp)))
                    return
                }
            }
            if let recent = Self.lastFreshFix,
               isValidChinaCoordinate(recent.fix.coordinate),
               recent.accuracy >= 0,
               abs(recent.fix.timestamp.timeIntervalSinceNow) <= 25 {
                if recent.accuracy <= maxHorizontalAccuracy {
                    finish(.success(recent.fix))
                    return
                }
                if recent.accuracy <= timeoutFallbackMaxAccuracy {
                    bestCandidateFix = LocationSample(
                        coordinate: recent.fix.coordinate,
                        horizontalAccuracy: recent.accuracy,
                        timestamp: recent.fix.timestamp
                    )
                }
            }
            if let cached = manager.location,
               isValidChinaCoordinate(cached.coordinate),
               cached.horizontalAccuracy >= 0,
               abs(cached.timestamp.timeIntervalSinceNow) <= 25 {
                if cached.horizontalAccuracy <= maxHorizontalAccuracy {
                    let fix = PatrolLocationFix(coordinate: cached.coordinate, timestamp: cached.timestamp)
                    Self.lastFreshFix = (fix, cached.horizontalAccuracy)
                    finish(.success(fix))
                    return
                }
                if cached.horizontalAccuracy <= timeoutFallbackMaxAccuracy,
                   bestCandidateFix == nil || cached.horizontalAccuracy < (bestCandidateFix?.horizontalAccuracy ?? .greatestFiniteMagnitude) {
                    bestCandidateFix = LocationSample(
                        coordinate: cached.coordinate,
                        horizontalAccuracy: cached.horizontalAccuracy,
                        timestamp: cached.timestamp
                    )
                }
            }
            timeout?.cancel()
            fallbackSettleTask?.cancel()
            isLocating = true
            manager.startUpdatingLocation()
            if let seededBest = bestCandidateFix, seededBest.horizontalAccuracy <= timeoutFallbackMaxAccuracy {
                fallbackSettleTask = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: 3_000_000_000) }
                    catch { return }
                    guard let self, self.result != nil, let currentBest = self.bestCandidateFix,
                          self.isValidChinaCoordinate(currentBest.coordinate),
                          currentBest.horizontalAccuracy <= self.timeoutFallbackMaxAccuracy else { return }
                    let fix = PatrolLocationFix(coordinate: currentBest.coordinate, timestamp: currentBest.timestamp)
                    Self.lastFreshFix = (fix, currentBest.horizontalAccuracy)
                    self.finish(.success(fix))
                }
            }
            let waitNs = UInt64(max(3, activeTimeoutSeconds) * 1_000_000_000)
            timeout = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: waitNs) }
                catch { return }
                guard let self else { return }
                if let fallback = self.bestCandidateFix,
                   self.isValidChinaCoordinate(fallback.coordinate),
                   fallback.horizontalAccuracy >= 0,
                   (!self.requirePreciseAccuracy && self.manager.accuracyAuthorization == .reducedAccuracy)
                       || fallback.horizontalAccuracy <= self.timeoutFallbackMaxAccuracy,
                   abs(fallback.timestamp.timeIntervalSinceNow) <= 60 {
                    let fix = PatrolLocationFix(coordinate: fallback.coordinate, timestamp: fallback.timestamp)
                    Self.lastFreshFix = (fix, fallback.horizontalAccuracy)
                    self.finish(.success(fix))
                } else if self.bestCandidateFix != nil && self.requirePreciseAccuracy {
                    self.finish(.failure(APIError.message("现场 GPS 精度不足，请移步信号较好的空旷处重试")))
                } else if self.sawOutOfChinaFix {
                    self.finish(.failure(APIError.message("当前位置超出巡检定位范围")))
                } else {
                    self.finish(.failure(APIError.message("现场定位超时，请到信号较好的位置重试")))
                }
            }
        case .denied, .restricted:
            finish(.failure(APIError.message("请在系统设置中允许「运营管理」使用定位后重试")))
        case .notDetermined:
            break
        @unknown default:
            finish(.failure(APIError.message("无法确认定位权限")))
        }
    }

    private func finish(_ value: Result<PatrolLocationFix, Error>) {
        guard let result else { return }
        self.result = nil
        bestCandidateFix = nil
        sawOutOfChinaFix = false
        hasRequestedTempFullAccuracy = false
        isLocating = false
        timeout?.cancel()
        timeout = nil
        fallbackSettleTask?.cancel()
        fallbackSettleTask = nil
        manager.stopUpdatingLocation()
        result.resume(with: value)
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in self?.startIfAuthorized() }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let samples = locations.map {
            LocationSample(coordinate: $0.coordinate, horizontalAccuracy: $0.horizontalAccuracy, timestamp: $0.timestamp)
        }
        Task { @MainActor [weak self] in
            guard let self, self.result != nil else { return }
            let isReduced = self.manager.accuracyAuthorization == .reducedAccuracy
            if self.requirePreciseAccuracy && isReduced {
                self.finish(.failure(APIError.message("当前仅开启了「大致位置」，请在系统设置中为运营管理开启「精确位置」后重试")))
                return
            }
            let recentValid = samples.filter {
                CLLocationCoordinate2DIsValid($0.coordinate) && $0.horizontalAccuracy >= 0
                    && !($0.coordinate.latitude == 0 && $0.coordinate.longitude == 0)
                    && abs($0.timestamp.timeIntervalSinceNow) <= 30
            }
            guard !recentValid.isEmpty else { return }
            let chinaFixes = recentValid.filter { self.isValidChinaCoordinate($0.coordinate) }
            guard !chinaFixes.isEmpty else {
                // 不因首个 VPN/缓存漂移点立即失败，记录标记并继续等待真正 GPS 锁星
                self.sawOutOfChinaFix = true
                return
            }
            if !self.requirePreciseAccuracy && isReduced, let reduced = chinaFixes.last {
                self.finish(.success(PatrolLocationFix(coordinate: reduced.coordinate, timestamp: reduced.timestamp)))
                return
            }
            for candidate in chinaFixes {
                if let best = self.bestCandidateFix {
                    // 绝不用更差精度的新点覆盖已经拿到的高精度候选点
                    if candidate.horizontalAccuracy <= best.horizontalAccuracy
                        || (candidate.horizontalAccuracy <= self.timeoutFallbackMaxAccuracy
                            && best.horizontalAccuracy > self.timeoutFallbackMaxAccuracy
                            && candidate.timestamp.timeIntervalSince(best.timestamp) > 5) {
                        self.bestCandidateFix = candidate
                    }
                } else {
                    self.bestCandidateFix = candidate
                }
            }
            if let accurate = chinaFixes.last(where: { $0.horizontalAccuracy <= self.maxHorizontalAccuracy }) {
                let fix = PatrolLocationFix(coordinate: accurate.coordinate, timestamp: accurate.timestamp)
                Self.lastFreshFix = (fix, accurate.horizontalAccuracy)
                self.finish(.success(fix))
                return
            }
            // 室内厂房场景：若已拿到兜底允许精度（<= 250m / 精确模式 <= 60m），仅继续等待 3 秒看能否收敛，告别死卡 15 秒
            if self.fallbackSettleTask == nil,
               let best = self.bestCandidateFix,
               best.horizontalAccuracy <= self.timeoutFallbackMaxAccuracy {
                self.fallbackSettleTask = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: 3_000_000_000) }
                    catch { return }
                    guard let self, self.result != nil, let currentBest = self.bestCandidateFix,
                          self.isValidChinaCoordinate(currentBest.coordinate),
                          currentBest.horizontalAccuracy <= self.timeoutFallbackMaxAccuracy else { return }
                    let fix = PatrolLocationFix(coordinate: currentBest.coordinate, timestamp: currentBest.timestamp)
                    Self.lastFreshFix = (fix, currentBest.horizontalAccuracy)
                    self.finish(.success(fix))
                }
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if let clError = error as? CLError, clError.code == .locationUnknown {
            return
        }
        let isDenied = (error as? CLError)?.code == .denied
        Task { @MainActor [weak self] in
            let msg = isDenied
                ? "定位权限未开启，请在系统设置中允许定位后重试"
                : "未获取到现场定位，请到信号较好的位置重试"
            self?.finish(.failure(APIError.message(msg)))
        }
    }
}
