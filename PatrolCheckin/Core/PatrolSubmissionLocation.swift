import CoreLocation
import Foundation

struct PatrolLocationFix {
    let coordinate: CLLocationCoordinate2D
    let timestamp: Date

    private static let payloadFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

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
        guard CLLocationCoordinate2DIsValid(coordinate) else { return coordinate }
        let bdFactor = Double.pi * 3000.0 / 180.0
        let x = coordinate.longitude
        let y = coordinate.latitude
        let z = hypot(x, y) + 0.00002 * sin(y * bdFactor)
        let theta = atan2(y, x) + 0.000003 * cos(x * bdFactor)
        return CLLocationCoordinate2D(latitude: z * sin(theta) + 0.006,
                                      longitude: z * cos(theta) + 0.0065)
    }

    nonisolated static func bd09ToGcj02(_ coordinate: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        guard CLLocationCoordinate2DIsValid(coordinate) else { return coordinate }
        let bdFactor = Double.pi * 3000.0 / 180.0
        let x = coordinate.longitude - 0.0065
        let y = coordinate.latitude - 0.006
        let z = hypot(x, y) - 0.00002 * sin(y * bdFactor)
        let theta = atan2(y, x) - 0.000003 * cos(x * bdFactor)
        return CLLocationCoordinate2D(latitude: z * sin(theta),
                                      longitude: z * cos(theta))
    }

    nonisolated static func baiduCoordinate(from coordinate: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        gcj02ToBd09(wgs84ToGcj02(coordinate))
    }
}

@MainActor
final class PatrolSubmissionLocation: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var result: CheckedContinuation<PatrolLocationFix, Error>?
    private var timeout: Task<Void, Never>?

    init(desiredAccuracy: CLLocationAccuracy = kCLLocationAccuracyNearestTenMeters) {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = desiredAccuracy
    }

    func read() async throws -> PatrolLocationFix {
        guard result == nil else { throw APIError.message("正在获取现场定位") }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                result = continuation
                if manager.authorizationStatus == .notDetermined {
                    manager.requestWhenInUseAuthorization()
                } else {
                    startIfAuthorized()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(.failure(CancellationError())) }
        }
    }

    private func startIfAuthorized() {
        guard result != nil else { return }
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            if let cached = manager.location,
               CLLocationCoordinate2DIsValid(cached.coordinate),
               cached.horizontalAccuracy >= 0, cached.horizontalAccuracy <= 100,
               abs(cached.timestamp.timeIntervalSinceNow) <= 20,
               (73.66...135.05).contains(cached.coordinate.longitude),
               (3.86...53.55).contains(cached.coordinate.latitude) {
                finish(.success(PatrolLocationFix(coordinate: cached.coordinate, timestamp: cached.timestamp)))
                return
            }
            guard timeout == nil else { return }
            manager.requestLocation()
            timeout = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 15_000_000_000) }
                catch { return }
                self?.finish(.failure(APIError.message("现场定位超时，请到信号较好的位置重试")))
            }
        case .denied, .restricted:
            finish(.failure(APIError.message("请在 iPhone 设置中允许运营管理使用定位后重试")))
        case .notDetermined:
            break
        @unknown default:
            finish(.failure(APIError.message("无法确认定位权限")))
        }
    }

    private func finish(_ value: Result<PatrolLocationFix, Error>) {
        guard let result else { return }
        self.result = nil
        timeout?.cancel()
        timeout = nil
        manager.stopUpdatingLocation()
        result.resume(with: value)
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in self?.startIfAuthorized() }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor [weak self] in
            guard let fix = locations.last(where: {
                CLLocationCoordinate2DIsValid($0.coordinate) && $0.horizontalAccuracy >= 0
                    && abs($0.timestamp.timeIntervalSinceNow) <= 30
            }) else {
                self?.finish(.failure(APIError.message("未获取到新的现场定位，请重试")))
                return
            }
            let coordinate = fix.coordinate
            guard (73.66...135.05).contains(coordinate.longitude), (3.86...53.55).contains(coordinate.latitude) else {
                self?.finish(.failure(APIError.message("当前位置超出巡检定位范围")))
                return
            }
            self?.finish(.success(PatrolLocationFix(coordinate: coordinate, timestamp: fix.timestamp)))
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let isDenied = (error as? CLError)?.code == .denied
        Task { @MainActor [weak self] in
            let msg = isDenied
                ? "定位权限未开启，请在系统设置中允许定位后重试"
                : "未获取到现场定位，请到信号较好的位置重试"
            self?.finish(.failure(APIError.message(msg)))
        }
    }
}
