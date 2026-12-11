import MobileVLCKit
import Photos
import SwiftUI
import UIKit

@MainActor
private final class CameraLiveURLPrefetcher {
    static let shared = CameraLiveURLPrefetcher()
    private var inFlight: [String: Task<URL?, Never>] = [:]
    private var cached: [String: (url: URL, at: Date)] = [:]

    func prefetch(camera: GenericRow) {
        let cameraID = Net.str(camera.raw, "cameraIndexCode")
        guard !cameraID.isEmpty else { return }
        if let hit = cached[cameraID], Date().timeIntervalSince(hit.at) < 20 { return }
        if inFlight[cameraID] != nil { return }
        let liveFallback = CameraStreamAddress.parse(Net.str(camera.raw, "url"))
        inFlight[cameraID] = Task { [weak self] in
            defer { self?.inFlight.removeValue(forKey: cameraID) }
            do {
                let response = try await Net.shared.queryJSON(
                    "SIPAIIS_Visual/work/camera/getCameraPreview.do",
                    ["indexCode": cameraID, "type": "hikvision", "previewType": "rtsp"]
                )
                let address = try CameraStreamAddress.fromResponse(response, liveFallback: liveFallback)
                guard CameraStreamAddress.isRTSP(address) else { return nil }
                self?.cached[cameraID] = (address, Date())
                return address
            } catch {
                return nil
            }
        }
    }

    func consume(cameraID: String) async -> URL? {
        guard !cameraID.isEmpty else { return nil }
        if let hit = cached.removeValue(forKey: cameraID), Date().timeIntervalSince(hit.at) < 25 {
            return hit.url
        }
        if let task = inFlight[cameraID], let url = await task.value {
            cached.removeValue(forKey: cameraID)
            return url
        }
        return nil
    }
}

@MainActor
private enum CameraUserPreferences {
    private static let mutedKey = "com.patrol.checkin.camera.isMuted"
    private static let hwDecodeKey = "com.patrol.checkin.camera.preferHardwareDecode"
    private static let fillFullscreenKey = "com.patrol.checkin.camera.fillFullscreen"

    static var isMuted: Bool {
        get { UserDefaults.standard.bool(forKey: mutedKey) }
        set { UserDefaults.standard.set(newValue, forKey: mutedKey) }
    }

    static var preferHardwareDecode: Bool {
        get { UserDefaults.standard.bool(forKey: hwDecodeKey) }
        set { UserDefaults.standard.set(newValue, forKey: hwDecodeKey) }
    }

    static var fillFullscreen: Bool {
        get {
            if UserDefaults.standard.object(forKey: fillFullscreenKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: fillFullscreenKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: fillFullscreenKey) }
    }

    static var favoriteStorageKey: String {
        "com.patrol.checkin.favoriteCameras.\(Net.server).\(Net.shared.userid)"
    }

    static var recentStorageKey: String {
        "com.patrol.checkin.recentCameras.\(Net.server).\(Net.shared.userid)"
    }

    static func cameraKey(_ camera: GenericRow) -> String {
        let code = Net.str(camera.raw, "cameraIndexCode")
        return code.isEmpty ? camera.id : code
    }

    static func favoriteKeys() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: favoriteStorageKey) ?? [])
    }

    static func isFavorite(_ camera: GenericRow) -> Bool {
        favoriteKeys().contains(cameraKey(camera))
    }

    @discardableResult
    static func toggleFavorite(_ camera: GenericRow) -> Bool {
        let key = cameraKey(camera)
        var set = favoriteKeys()
        let nowFavorite: Bool
        if set.contains(key) {
            set.remove(key)
            nowFavorite = false
        } else {
            set.insert(key)
            nowFavorite = true
        }
        UserDefaults.standard.set(Array(set), forKey: favoriteStorageKey)
        return nowFavorite
    }

    static func recentKeys() -> [String] {
        UserDefaults.standard.stringArray(forKey: recentStorageKey) ?? []
    }

    static func recordRecent(_ camera: GenericRow) {
        let key = cameraKey(camera)
        guard !key.isEmpty else { return }
        var list = recentKeys().filter { $0 != key }
        list.insert(key, at: 0)
        if list.count > 6 { list = Array(list.prefix(6)) }
        UserDefaults.standard.set(list, forKey: recentStorageKey)
    }

    static func quadWallKeys(unit: String) -> [String] {
        let key = "com.patrol.checkin.quadWall.\(Net.server).\(Net.shared.userid).\(unit)"
        return UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    static func saveQuadWallKeys(_ keys: [String], unit: String) {
        let key = "com.patrol.checkin.quadWall.\(Net.server).\(Net.shared.userid).\(unit)"
        UserDefaults.standard.set(Array(keys.prefix(4)), forKey: key)
    }
}

@MainActor
private final class CameraThumbnailCache: ObservableObject {
    static let shared = CameraThumbnailCache()
    @Published private(set) var revision = 0

    private let memory = NSCache<NSString, UIImage>()
    private var loadingKeys: Set<String> = []
    private let diskDirectory: URL?

    private init() {
        memory.countLimit = 80
        memory.totalCostLimit = 12 * 1024 * 1024
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let dir = caches.appendingPathComponent("PatrolCameraThumbs", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            diskDirectory = dir
        } else {
            diskDirectory = nil
        }
    }

    private static func safeFileName(for key: String) -> String {
        var hash: UInt64 = 14695981039346656037
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        let cleaned = key.unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-" }
            .prefix(24)
        let prefix = String(String.UnicodeScalarView(cleaned))
        return "\(prefix)_\(String(hash, radix: 16)).jpg"
    }

    private func fileURL(for key: String) -> URL? {
        guard !key.isEmpty, let dir = diskDirectory else { return nil }
        return dir.appendingPathComponent(Self.safeFileName(for: key))
    }

    func cachedImage(for camera: GenericRow) -> UIImage? {
        let key = CameraUserPreferences.cameraKey(camera)
        guard !key.isEmpty else { return nil }
        return memory.object(forKey: key as NSString)
    }

    func preload(cameras: [GenericRow]) {
        guard diskDirectory != nil else { return }
        var pairs: [(String, URL)] = []
        for camera in cameras {
            let key = CameraUserPreferences.cameraKey(camera)
            guard !key.isEmpty,
                  memory.object(forKey: key as NSString) == nil,
                  !loadingKeys.contains(key),
                  let url = fileURL(for: key) else { continue }
            loadingKeys.insert(key)
            pairs.append((key, url))
            if pairs.count >= 40 { break }
        }
        guard !pairs.isEmpty else { return }
        Task.detached(priority: .utility) { [weak self] in
            var loaded: [(String, UIImage)] = []
            for (key, url) in pairs {
                if let data = try? Data(contentsOf: url), let img = UIImage(data: data) {
                    loaded.append((key, img))
                }
            }
            let finishedKeys = pairs.map(\.0)
            await MainActor.run {
                guard let self else { return }
                for key in finishedKeys { self.loadingKeys.remove(key) }
                guard !loaded.isEmpty else { return }
                for (key, img) in loaded {
                    let cost = Int(img.size.width * img.size.height * img.scale * img.scale * 4)
                    self.memory.setObject(img, forKey: key as NSString, cost: max(1, cost))
                }
                self.revision &+= 1
            }
        }
    }

    func store(_ image: UIImage, for camera: GenericRow) {
        let key = CameraUserPreferences.cameraKey(camera)
        guard !key.isEmpty else { return }
        let targetURL = fileURL(for: key)
        Task.detached(priority: .utility) { [weak self] in
            let maxWidth: CGFloat = 320
            let scaleRatio = image.size.width > maxWidth ? (maxWidth / max(1, image.size.width)) : 1.0
            let targetSize = CGSize(
                width: max(1, round(image.size.width * scaleRatio)),
                height: max(1, round(image.size.height * scaleRatio))
            )
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1.0
            format.opaque = true
            let resized = UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: targetSize))
            }
            if let targetURL, let jpeg = resized.jpegData(compressionQuality: 0.72) {
                try? jpeg.write(to: targetURL, options: .atomic)
            }
            await MainActor.run {
                guard let self else { return }
                let cost = Int(targetSize.width * targetSize.height * 4)
                self.memory.setObject(resized, forKey: key as NSString, cost: max(1, cost))
                self.revision &+= 1
            }
        }
    }

    func clear() {
        memory.removeAllObjects()
        loadingKeys.removeAll()
        revision &+= 1
        let dir = diskDirectory
        Task.detached(priority: .utility) {
            guard let dir else { return }
            let fm = FileManager.default
            if let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for url in entries { try? fm.removeItem(at: url) }
            }
        }
    }
}

struct VideoCatalogScreen: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var thumbCache = CameraThumbnailCache.shared
    @State private var query = ""
    @State private var selectedUnitID: String?
    @State private var rows: [GenericRow] = []
    @State private var totalCount: Int?
    @State private var selectedCamera: GenericRow?
    @State private var page = 0
    @State private var hasMore = true
    @State private var busy = false
    @State private var error: String?
    @State private var loadedQuery = ""
    @State private var loadedUnit = ""
    @State private var loadID = UUID()
    @State private var favoriteKeys: Set<String> = []
    @State private var recentKeys: [String] = []
    @State private var showFavoritesOnly = false
    @State private var catalogCache: [String: [GenericRow]] = [:]
    @State private var totalCache: [String: Int] = [:]
    @State private var lastViewedCameraID: String?
    @State private var lastSessionUsedFullscreen = false
    @State private var showQuadWall = false

    private var activeUnitID: String {
        selectedUnitID ?? app.unit
    }

    private var activeOrgUnit: OrgUnit? {
        app.orgUnits.first { $0.id == activeUnitID }
    }

    private func cameraKey(_ camera: GenericRow) -> String {
        CameraUserPreferences.cameraKey(camera)
    }

    private func isFavorite(_ camera: GenericRow) -> Bool {
        favoriteKeys.contains(cameraKey(camera))
    }

    private var displayedRows: [GenericRow] {
        let base = showFavoritesOnly ? rows.filter { isFavorite($0) } : rows
        let onlineFavs = base.filter { isFavorite($0) && cameraOnlineState($0) != false }
        let onlineRest = base.filter { !isFavorite($0) && cameraOnlineState($0) != false }
        let offlineFavs = base.filter { isFavorite($0) && cameraOnlineState($0) == false }
        let offlineRest = base.filter { !isFavorite($0) && cameraOnlineState($0) == false }
        return onlineFavs + onlineRest + offlineFavs + offlineRest
    }

    private var recentCameras: [GenericRow] {
        guard query.isEmpty && !showFavoritesOnly else { return [] }
        let lookup = Dictionary(rows.map { (cameraKey($0), $0) }, uniquingKeysWith: { first, _ in first })
        return recentKeys.compactMap { lookup[$0] }
    }

    private var loadedFavoriteCount: Int {
        rows.reduce(0) { $0 + (isFavorite($1) ? 1 : 0) }
    }

    private func loadLocalPrefs() {
        let nextFavs = CameraUserPreferences.favoriteKeys()
        let nextRecent = CameraUserPreferences.recentKeys()
        if favoriteKeys != nextFavs { favoriteKeys = nextFavs }
        if recentKeys != nextRecent { recentKeys = nextRecent }
    }

    static func prewarmPlayer() {
        CameraStreamPlayer.prewarm()
    }

    @MainActor
    static func clearThumbnailCache() {
        CameraThumbnailCache.shared.clear()
    }

    private func toggleFavorite(_ camera: GenericRow) {
        Haptics.selection()
        CameraUserPreferences.toggleFavorite(camera)
        favoriteKeys = CameraUserPreferences.favoriteKeys()
    }

    private func openCamera(_ camera: GenericRow) {
        CameraLiveURLPrefetcher.shared.prefetch(camera: camera)
        CameraUserPreferences.recordRecent(camera)
        lastViewedCameraID = camera.id
        lastSessionUsedFullscreen = false
        selectedCamera = camera
    }

    private func cameraOnlineState(_ camera: GenericRow) -> Bool? {
        Self.resolveOnlineState(camera)
    }

    nonisolated static func resolveOnlineState(_ camera: GenericRow) -> Bool? {
        for key in ["online", "isOnline", "cameraStatus", "status", "onlineStatus", "state", "is_online", "statusName"] {
            let val = Net.str(camera.raw, key).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if val.isEmpty { continue }
            if ["1", "true", "online", "在线", "正常"].contains(val) { return true }
            if ["0", "false", "offline", "离线", "断开", "不在线"].contains(val) { return false }
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(
                title: "视频监控",
                trailing: displayedRows.count >= 2 ? AnyView(
                    Button {
                        Haptics.selection()
                        showQuadWall = true
                    } label: {
                        HeaderGlassPill {
                            HStack(spacing: 4) {
                                Image(systemName: "square.grid.2x2")
                                    .font(.caption.weight(.semibold))
                                Text("四分屏")
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                        }
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                    .accessibilityLabel("四路监控同屏墙")
                ) : nil,
                back: { dismiss() }
            )
            searchBar
            if app.orgUnits.count > 1 {
                unitFilterBar
            }
            if !recentCameras.isEmpty {
                recentCamerasBar
            }
            ScrollViewReader { scrollProxy in
            List {
                Section {
                    ForEach(displayedRows) { camera in
                        let fav = isFavorite(camera)
                        let onlineState = cameraOnlineState(camera)
                        HStack(spacing: 10) {
                            Button {
                                openCamera(camera)
                            } label: {
                                HStack(spacing: 12) {
                                    let thumb = thumbCache.cachedImage(for: camera)
                                    ZStack(alignment: .bottomTrailing) {
                                        if let thumb {
                                            Image(uiImage: thumb)
                                                .resizable()
                                                .scaledToFill()
                                                .frame(width: 56, height: 38)
                                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                                                )
                                                .overlay(alignment: .topLeading) {
                                                    if fav {
                                                        Image(systemName: "star.fill")
                                                            .font(.system(size: 8.5, weight: .bold))
                                                            .foregroundStyle(.white)
                                                            .padding(3)
                                                            .background(Color.orange, in: Circle())
                                                            .padding(3)
                                                    }
                                                }
                                        } else {
                                            Image(systemName: fav ? "star.circle.fill" : "video.fill")
                                                .font(.subheadline)
                                                .foregroundStyle(fav ? Color.orange : Color.accentColor)
                                                .frame(width: 56, height: 38)
                                                .background(
                                                    (fav ? Color.orange : Color.accentColor).opacity(0.10),
                                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                )
                                        }
                                        if let onlineState {
                                            Circle()
                                                .fill(onlineState ? Color.green : Color.gray)
                                                .frame(width: 9, height: 9)
                                                .overlay(Circle().stroke(C.surface, lineWidth: 1.5))
                                                .offset(x: 2, y: 2)
                                        }
                                    }
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(camera.title)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(onlineState == false ? .secondary : .primary)
                                            .multilineTextAlignment(.leading)
                                        HStack(spacing: 6) {
                                            if let plantLabel = cameraPlantName(camera), activeOrgUnit?.isAggregate == true {
                                                Text(plantLabel)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                            if let onlineState {
                                                Text(onlineState ? "在线" : "离线")
                                                    .font(.caption2.weight(.semibold))
                                                    .foregroundStyle(onlineState ? C.okGreen : C.sub)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 1.5)
                                                    .background((onlineState ? C.okGreen : C.sub).opacity(0.12), in: Capsule())
                                            }
                                        }
                                    }
                                    Spacer(minLength: 4)
                                }
                                .opacity(onlineState == false ? 0.65 : 1.0)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                toggleFavorite(camera)
                            } label: {
                                Image(systemName: fav ? "star.fill" : "star")
                                    .font(.subheadline)
                                    .foregroundStyle(fav ? Color.orange : Color.secondary.opacity(0.65))
                                    .frame(width: 34, height: 34)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(fav ? "取消收藏" : "收藏置顶")

                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .id(camera.id)
                        .onAppear {
                            if !showFavoritesOnly && hasMore && !busy && camera.id == displayedRows.last?.id {
                                Task { await load(first: false) }
                            }
                        }
                    }
                    if busy {
                        ProgressView().frame(maxWidth: .infinity).accessibilityLabel("正在加载摄像头")
                    } else if let error {
                        VStack(alignment: .leading, spacing: 10) {
                            Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                            Button("重试") { Task { await load(first: true) } }
                        }
                    } else if displayedRows.isEmpty {
                        Label(
                            showFavoritesOnly ? "暂无收藏的摄像头，点击列表右侧星标即可置顶"
                                : (query.isEmpty ? "暂无摄像头" : "未找到匹配的摄像头"),
                            systemImage: showFavoritesOnly ? "star.slash" : "video.slash"
                        )
                        .foregroundStyle(.secondary)
                    }
                    if hasMore && !rows.isEmpty && !showFavoritesOnly && !busy {
                        Button("加载更多") { Task { await load(first: false) } }
                    }
                } header: {
                    if !displayedRows.isEmpty {
                        HStack {
                            Text(showFavoritesOnly ? "已收藏监控" : "监控点位")
                            Spacer()
                            if showFavoritesOnly {
                                Text("\(displayedRows.count) 路").monospacedDigit()
                            } else if let totalCount, totalCount > rows.count {
                                Text("已加载 \(rows.count) / 共 \(totalCount) 路").monospacedDigit()
                            } else {
                                Text("共 \(displayedRows.count) 路").monospacedDigit()
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .hideScrollBackground()
            .background(C.bg)
            .softScrollEdges(.vertical)
            .refreshable { await load(first: true) }
            .dismissKeyboardOnDrag()
            .onChange(of: selectedCamera == nil) { isClosed in
                guard isClosed, lastSessionUsedFullscreen, let targetID = lastViewedCameraID else { return }
                lastSessionUsedFullscreen = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    scrollProxy.scrollTo(targetID, anchor: .center)
                }
            }
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .hideSystemNavBar()
        .keyboardDoneToolbar()
        .push(item: $selectedCamera) { camera in
            CameraDetail(
                row: camera,
                cameras: displayedRows,
                plantName: app.unitName,
                unitId: activeUnitID,
                onClose: {
                    loadLocalPrefs()
                    selectedCamera = nil
                },
                onStateChanged: {
                    loadLocalPrefs()
                },
                onCameraContextChanged: { activeID, usedFullscreen in
                    lastViewedCameraID = activeID
                    if usedFullscreen { lastSessionUsedFullscreen = true }
                }
            )
        }
        .task(id: Search(unit: activeUnitID, query: query)) {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            // Returning from CameraDetail re-triggers `.task(id:)`; preserve loaded pages & scroll position!
            if !rows.isEmpty && loadedUnit == activeUnitID && loadedQuery == trimmed {
                return
            }
            if !trimmed.isEmpty {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
            }
            await load(first: true)
        }
        .onAppear {
            loadLocalPrefs()
            thumbCache.preload(cameras: rows)
            CameraStreamPlayer.prewarm()
        }
        .fullScreenCover(isPresented: $showQuadWall) {
            QuadCameraWallScreen(
                unitID: activeUnitID,
                cameras: displayedRows,
                onOpenDetail: { camera in
                    showQuadWall = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) {
                        openCamera(camera)
                    }
                },
                onClose: {
                    showQuadWall = false
                }
            )
        }
    }

    private var recentCamerasBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Text("最近")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(recentCameras) { camera in
                    let onlineState = cameraOnlineState(camera)
                    Button {
                        Haptics.selection()
                        openCamera(camera)
                    } label: {
                        HStack(spacing: 5) {
                            if let onlineState {
                                Circle()
                                    .fill(onlineState ? Color.green : Color.gray)
                                    .frame(width: 6, height: 6)
                            } else {
                                Image(systemName: "clock.arrow.circlepath")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(C.bar)
                            }
                            Text(camera.title)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(onlineState == false ? .secondary : .primary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .liquidGlassChip(selected: false)
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
        }
        .background(C.bg)
    }

    private var unitFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(app.orgUnits) { node in
                    let isSelected = activeUnitID == node.id
                    Button {
                        guard activeUnitID != node.id else { return }
                        Haptics.selection()
                        selectedUnitID = node.id
                    } label: {
                        HStack(spacing: 4) {
                            if node.isAggregate {
                                Text("全部·")
                                    .font(.caption.weight(.semibold))
                            }
                            Text(node.name)
                                .font(.caption.weight(isSelected ? .semibold : .regular))
                        }
                        .foregroundStyle(isSelected ? .white : .primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .liquidGlassChip(selected: isSelected)
                    }
                    .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
        .padding(.bottom, 2)
        .background(C.bg)
    }

    private func cameraPlantName(_ camera: GenericRow) -> String? {
        let direct = Net.str(camera.raw, "unitName")
        if !direct.isEmpty { return direct }
        let company = Net.str(camera.raw, "companyName")
        if !company.isEmpty { return company }
        let unitId = Net.str(camera.raw, "unitId")
        if !unitId.isEmpty, let matched = app.orgUnits.first(where: { $0.id == unitId }) {
            return matched.name
        }
        return nil
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索摄像头", text: $query)
                    .submitLabel(.search)
                    .disableAutocorrection(true)
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .adaptiveSearchField()

            Button {
                Haptics.selection()
                showFavoritesOnly.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: showFavoritesOnly ? "star.fill" : "star")
                        .font(.subheadline)
                    Text(loadedFavoriteCount > 0 ? "收藏 \(loadedFavoriteCount)" : "收藏")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                }
                .foregroundStyle(showFavoritesOnly ? .white : .orange)
                .padding(.horizontal, 13)
                .padding(.vertical, 9)
                .liquidGlassChip(selected: showFavoritesOnly, tint: .orange)
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
            .accessibilityLabel(showFavoritesOnly ? "显示全部摄像头" : "只看收藏摄像头")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(C.bg)
    }

    private struct Search: Equatable {
        let unit: String
        let query: String
    }

    private func load(first: Bool) async {
        guard first || !busy else { return }
        let id = UUID()
        loadID = id
        defer { if loadID == id { busy = false } }
        error = nil
        let next = first ? 1 : page + 1
        let unit = activeUnitID
        let search = first ? query.trimmingCharacters(in: .whitespacesAndNewlines) : loadedQuery
        let cacheKey = "\(unit)|\(search)"
        if first && (unit != loadedUnit || search != loadedQuery) {
            if let cached = catalogCache[cacheKey], !cached.isEmpty {
                rows = cached
                totalCount = totalCache[cacheKey]
            } else {
                rows = []
                totalCount = nil
            }
            hasMore = false
        }
        let hasInstantCache = first && !rows.isEmpty
        if !hasInstantCache { busy = true }
        do {
            let raw = try await Net.shared.query("SIPAIIS_Visual/work/camera/getStatusList.do",
                ["unitId": unit, "page": String(next), "rows": "30",
                 "sort": "unit_id", "order": "asc", "search_name": search])
            try Task.checkCancellation()
            guard loadID == id else { return }
            let response = Net.dict(raw)
            guard response["rows"] != nil else { throw APIError.message("服务未返回摄像头列表") }
            let data = Net.array(response, key: "rows")
            var results = first ? [] : rows
            var seen = Set(results.map(\.id))
            for (index, item) in data.enumerated() {
                let base = GenericRow.from(item, index: (next - 1) * 30 + index)
                let code = Net.str(item, "cameraIndexCode")
                let row = (base.id.hasPrefix("row-") && !code.isEmpty)
                    ? GenericRow(id: code, title: base.title, subtitle: base.subtitle, status: base.status, raw: base.raw)
                    : base
                if seen.insert(row.id).inserted { results.append(row) }
            }
            rows = results
            thumbCache.preload(cameras: results)
            loadedUnit = unit
            loadedQuery = search
            page = next
            let total = response["total"] != nil ? Net.int(response, "total") : nil
            totalCount = total
            if first {
                catalogCache[cacheKey] = results
                if let total { totalCache[cacheKey] = total }
            }
            hasMore = total == nil ? data.count == 30 : next * 30 < (total ?? 0)
        } catch {
            if !Task.isCancelled, loadID == id, !hasInstantCache || rows.isEmpty { self.error = error.localizedDescription }
        }
    }
}

private enum StreamProfile: Equatable {
    case rtspTCPSoftware
    case rtspTCPHardware

    var label: String {
        switch self {
        case .rtspTCPSoftware: return "RTSP TCP · 软件解码"
        case .rtspTCPHardware: return "RTSP TCP · 自动解码"
        }
    }
}

private struct StreamSession: Equatable {
    let url: URL
    let profile: StreamProfile
    let isLive: Bool
    let revision: UUID
}

private final class CameraVLCLogStore: NSObject, VLCLibraryLogReceiverProtocol {
    static let shared = CameraVLCLogStore()
    private let lock = NSLock()
    private var installed = false
    private var capturing = true
    private var lines: [String] = []

    func installIfNeeded() {
        lock.lock()
        let shouldInstall = !installed
        installed = true
        lock.unlock()
        guard shouldInstall else { return }
        let library = VLCLibrary.shared()
        library.debugLogging = true
        library.debugLoggingLevel = 2
        library.debugLoggingTarget = self
    }

    func setCapturing(_ enabled: Bool) {
        lock.lock()
        capturing = enabled
        lock.unlock()
    }

    func reset() {
        lock.lock()
        capturing = true
        lines.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    func recentSummary(maxLines: Int = 10) -> String {
        lock.lock()
        let snapshot = lines
        lock.unlock()
        let interesting = snapshot.filter { line in
            let low = line.lowercased()
            return low.contains("live555") || low.contains("rtsp") || low.contains("avcodec")
                || low.contains("videotoolbox") || low.contains("vout") || low.contains("error")
                || low.contains("fail") || low.contains("cannot") || low.contains("unable")
                || low.contains("demux") || low.contains("tcp") || low.contains("udp")
        }
        let chosen = (interesting.isEmpty ? snapshot : interesting).suffix(maxLines)
        return chosen.joined(separator: "\n")
    }

    func handleMessage(_ message: String, debugLevel level: Int32) {
        lock.lock()
        let shouldCapture = capturing || level >= 3
        lock.unlock()
        guard shouldCapture else { return }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.lock()
        lines.append("[\(level)] \(trimmed)")
        if lines.count > 120 { lines.removeFirst(lines.count - 120) }
        lock.unlock()
    }
}

/// High-frequency stream telemetry isolated from `CameraPlaybackController` so 2Hz replay ticks,
/// live bitrate refreshes, and 1Hz auto-tour countdowns NEVER rebuild `CameraDetail` or flicker menus/HUDs.
@MainActor
private final class CameraStreamTelemetry: ObservableObject {
    @Published var replayElapsedSeconds: Double = 0
    @Published var videoResolutionText = ""
    @Published var bitrateText = ""
    @Published var tourCountdown: Int = 0

    var metricsText: String {
        let parts = [videoResolutionText, bitrateText].filter { !$0.isEmpty }
        return parts.joined(separator: " · ")
    }

    func reset() {
        if replayElapsedSeconds != 0 { replayElapsedSeconds = 0 }
        if !videoResolutionText.isEmpty { videoResolutionText = "" }
        if !bitrateText.isEmpty { bitrateText = "" }
    }
}

@MainActor
private final class CameraPlaybackController: ObservableObject {
    @Published var isPaused = false
    @Published var isMuted = false
    @Published var rate: Float = 1.0
    @Published var zoomScale: CGFloat = 1.0
    @Published var surfaceMountCount = 0

    let telemetry = CameraStreamTelemetry()
    weak var coordinator: CameraStreamPlayer.Coordinator?

    func stopPlaybackImmediately() {
        coordinator?.stopActivePlayback()
    }

    func resetForNewStream() {
        isPaused = false
        rate = 1.0
        zoomScale = 1.0
        telemetry.reset()
        coordinator?.setZoomScale(1.0, animated: false)
    }

    func setZoomScale(_ scale: CGFloat, animated: Bool = true) {
        coordinator?.setZoomScale(scale, animated: animated)
    }

    func togglePause() {
        let next = !isPaused
        isPaused = next
        coordinator?.setPaused(next)
    }

    func toggleMute() {
        let next = !isMuted
        isMuted = next
        coordinator?.setMuted(next)
    }

    func setRate(_ newRate: Float) {
        rate = newRate
        coordinator?.setRate(newRate)
    }

    func captureSnapshot(completion: @escaping (Result<UIImage, Error>) -> Void) {
        guard let coordinator else {
            completion(.failure(APIError.message("当前未在播放画面")))
            return
        }
        coordinator.captureSnapshot(completion: completion)
    }

    func captureLightweightThumbnail(completion: @escaping (UIImage?) -> Void) {
        coordinator?.captureLightweightThumbnail(completion: completion)
    }
}

private struct CameraMetricsBadge: View {
    enum Style {
        case portraitGlass
        case fullscreenInline
        case portraitSecondary
    }
    @ObservedObject var telemetry: CameraStreamTelemetry
    let style: Style

    var body: some View {
        let text = telemetry.metricsText
        if !text.isEmpty {
            switch style {
            case .portraitGlass:
                Text(text)
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .liquidGlassMedia(
                        in: Capsule(),
                        tint: Color.black.opacity(0.26),
                        interactive: false,
                        fallbackFill: Color.black.opacity(0.50)
                    )
            case .fullscreenInline:
                Text(text)
                    .font(.caption2.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.84))
                    .lineLimit(1)
            case .portraitSecondary:
                Text(text)
                    .font(.caption2.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

private struct CameraTourCountdownLabel: View {
    @ObservedObject var telemetry: CameraStreamTelemetry
    let prefix: String
    let suffix: String

    var body: some View {
        Text("\(prefix)\(telemetry.tourCountdown)\(suffix)")
    }
}

private struct CameraReplayTimelineBar: View {
    @ObservedObject var telemetry: CameraStreamTelemetry
    let start: Date
    let end: Date
    let replayAnchor: Date
    let pendingJumpTarget: Date?
    let darkBackground: Bool
    @Binding var isScrubbing: Bool
    @Binding var scrubFraction: Double
    let onBeginScrub: () -> Void
    let onCommitSeek: (Double) -> Void
    let onCancelScrub: () -> Void

    @GestureState private var isDraggingScrubber = false

    private static let clockFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = DateRangeBar.zone
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private var replaySpan: TimeInterval { max(1, end.timeIntervalSince(start)) }

    private var currentDate: Date {
        if isScrubbing {
            return start.addingTimeInterval(replaySpan * scrubFraction)
        }
        if let pendingJumpTarget {
            return pendingJumpTarget
        }
        return min(end, max(start, replayAnchor.addingTimeInterval(telemetry.replayElapsedSeconds)))
    }

    private var fraction: Double {
        if isScrubbing { return min(max(scrubFraction, 0), 1) }
        return min(1, max(0, currentDate.timeIntervalSince(start) / replaySpan))
    }

    var body: some View {
        let frac = fraction
        let trackHeight: CGFloat = isScrubbing ? 6 : 4
        let thumbSize: CGFloat = isScrubbing ? 15 : 12

        HStack(spacing: 10) {
            Text(Self.clockFormat.string(from: currentDate))
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(darkBackground ? .white : C.text)
                .shadow(color: darkBackground ? .black.opacity(0.75) : .clear, radius: 2, y: 1)

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let filledWidth = width * CGFloat(frac)
                let thumbX = min(max(filledWidth, thumbSize * 0.5), width - thumbSize * 0.5)

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(darkBackground ? Color.white.opacity(0.28) : Color(uiColor: .systemGray4))
                        .frame(height: trackHeight)

                    Capsule()
                        .fill(darkBackground ? Color.white : C.bar)
                        .frame(width: max(trackHeight, filledWidth), height: trackHeight)

                    Circle()
                        .fill(darkBackground ? Color.white : C.bar)
                        .frame(width: thumbSize, height: thumbSize)
                        .shadow(color: Color.black.opacity(darkBackground ? 0.45 : 0.18), radius: 3, y: 1)
                        .position(x: thumbX, y: geo.size.height * 0.5)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0)
                        .updating($isDraggingScrubber) { _, state, _ in
                            state = true
                        }
                        .onChanged { value in
                            if !isScrubbing {
                                isScrubbing = true
                                onBeginScrub()
                            }
                            scrubFraction = min(max(Double(value.location.x / width), 0), 1)
                        }
                        .onEnded { value in
                            let next = min(max(Double(value.location.x / width), 0), 1)
                            scrubFraction = next
                            isScrubbing = false
                            onCommitSeek(next)
                        }
                )
            }
            .frame(height: 28)
            .animation(.easeOut(duration: 0.14), value: isScrubbing)

            Text(Self.clockFormat.string(from: end))
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(darkBackground ? .white.opacity(0.80) : C.sub)
                .shadow(color: darkBackground ? .black.opacity(0.75) : .clear, radius: 2, y: 1)
        }
        .overlay(alignment: .top) {
            if isScrubbing {
                Text("松手跳转至 " + Self.clockFormat.string(from: currentDate))
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.72), in: Capsule())
                    .offset(y: -30)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.14), value: isScrubbing)
        .onChange(of: isDraggingScrubber) { dragging in
            if !dragging && isScrubbing {
                DispatchQueue.main.async {
                    if !isDraggingScrubber && isScrubbing {
                        isScrubbing = false
                        onCancelScrub()
                    }
                }
            }
        }
    }
}

/// Rock-solid fullscreen camera switcher drawer (zero flicker, never auto-closes on HUD timer).
private struct FullscreenCameraDrawer: View {
    let cameras: [GenericRow]
    let activeCameraID: String
    let onSelect: (GenericRow) -> Void
    let onClose: () -> Void

    private var sortedCameras: [GenericRow] {
        let online = cameras.filter { VideoCatalogScreen.resolveOnlineState($0) != false }
        let offline = cameras.filter { VideoCatalogScreen.resolveOnlineState($0) == false }
        return online + offline
    }

    var body: some View {
        ZStack(alignment: .leading) {
            Color.black.opacity(0.42)
                .ignoresSafeArea()
                .onTapGesture { onClose() }

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "video.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color(hex: 0x60A5FA))
                    Text("切换摄像头（\(cameras.count)）")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Spacer()
                    Button {
                        Haptics.selection()
                        onClose()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 28, height: 28)
                            .background(Color.white.opacity(0.14), in: Circle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Color.white.opacity(0.10)).frame(height: 0.6)
                }

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(sortedCameras) { cam in
                                let isCurrent = cam.id == activeCameraID
                                let onlineState = VideoCatalogScreen.resolveOnlineState(cam)
                                let isFav = CameraUserPreferences.isFavorite(cam)
                                Button {
                                    Haptics.selection()
                                    onSelect(cam)
                                } label: {
                                    HStack(spacing: 8) {
                                        Circle()
                                            .fill(onlineState == false ? Color.gray : Color.green)
                                            .frame(width: 7, height: 7)
                                        Text(cam.title)
                                            .font(.system(size: 13.5, weight: isCurrent ? .semibold : .regular))
                                            .foregroundStyle(onlineState == false ? .white.opacity(0.55) : .white)
                                            .lineLimit(1)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        if isFav {
                                            Image(systemName: "star.fill")
                                                .font(.system(size: 10))
                                                .foregroundStyle(.orange)
                                        }
                                        if onlineState == false {
                                            Text("离线")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(.white.opacity(0.6))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 2)
                                                .background(Color.white.opacity(0.10), in: Capsule())
                                        }
                                        if isCurrent {
                                            Image(systemName: "checkmark")
                                                .font(.caption.weight(.bold))
                                                .foregroundStyle(Color(hex: 0x60A5FA))
                                        }
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 10)
                                    .background(
                                        isCurrent ? C.bar.opacity(0.32) : Color.white.opacity(0.05),
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(isCurrent ? Color(hex: 0x60A5FA).opacity(0.65) : Color.clear, lineWidth: 0.9)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(cam.id)
                            }
                        }
                        .padding(10)
                    }
                    .onAppear {
                        proxy.scrollTo(activeCameraID, anchor: .center)
                    }
                }
            }
            .frame(width: 280)
            .frame(maxHeight: .infinity)
            .background(.ultraThinMaterial)
            .background(Color(hex: 0x0D1117).opacity(0.76))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8)
            )
            .padding(.leading, 14)
            .padding(.vertical, 12)
        }
        .environment(\.colorScheme, .dark)
    }
}

private struct CapturedSnapshot: Identifiable {
    let id = UUID()
    let image: UIImage
    let cameraTitle: String
    let capturedAt: Date

    var defaultDescription: String {
        let timeText = Self.descFormatter.string(from: capturedAt)
        return "[视频监控] \(cameraTitle) \(timeText) 现场抓拍异常："
    }

    private static let descFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = DateRangeBar.zone
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()
}

private struct CameraDetail: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    let row: GenericRow
    var cameras: [GenericRow] = []
    var plantName: String = ""
    var unitId: String = ""
    var onClose: (() -> Void)? = nil
    var onStateChanged: (() -> Void)? = nil
    var onCameraContextChanged: ((String, Bool) -> Void)? = nil

    @StateObject private var controller = CameraPlaybackController()
    @State private var currentRow: GenericRow?
    @State private var preferredProfile: StreamProfile = .rtspTCPSoftware
    @State private var mode: Mode = .live
    @State private var start = Date().addingTimeInterval(-3600)
    @State private var end = Date()
    @State private var replayAnchor = Date().addingTimeInterval(-3600)
    @State private var request: Request?
    @State private var session: StreamSession?
    @State private var lastStreamURL: URL?
    @State private var prefetchedLiveURL: URL?
    @State private var prefetchedLiveAt: Date?
    @State private var playing = false
    @State private var isSeekingReplay = false
    @State private var error: String?
    @State private var diagnostic: String?
    @State private var vlcLogs = ""
    @State private var copiedLogs = false

    @State private var isFullscreen = false
    @State private var isFullscreenLocked = false
    @State private var showLockHint = false
    @State private var fillFullscreen = true
    @State private var portraitWidth: CGFloat = CameraDetail.initialPortraitWidth()
    @State private var showHUD = true
    @State private var hudHideTask: Task<Void, Never>?
    @State private var lockHintTask: Task<Void, Never>?
    @State private var bannerTask: Task<Void, Never>?
    @State private var snapshotHideTask: Task<Void, Never>?
    @State private var adjacentPrefetchTask: Task<Void, Never>?
    @State private var pendingJumpTask: Task<Void, Never>?
    @State private var thumbnailCaptureTask: Task<Void, Never>?
    @State private var brightnessHideTask: Task<Void, Never>?
    @State private var tourTask: Task<Void, Never>?
    @State private var isScrubbing = false
    @State private var scrubFraction: Double = 0
    @State private var pendingJumpTarget: Date?
    @State private var pendingJumpAccumulated: Int = 0
    @State private var transitionPoster: UIImage?
    @State private var brightnessHUDValue: CGFloat?
    @State private var isLongPressBoosting = false
    @State private var rateBeforeLongPress: Float?
    @State private var tourIntervalSeconds: Int? = nil
    @State private var tourConsecutiveFailures: Int = 0
    @State private var showCameraDrawer = false
    @State private var statusBanner: String?
    @State private var expectedPresetStart: Date?
    @State private var expectedPresetEnd: Date?
    @State private var selectedReplayChipID: String? = "recent-1h"
    @State private var userEditedReplayRange = false
    @State private var prefsInitialized = false
    @State private var isCurrentFavorite = false
    @State private var autoReconnectCount = 0
    @State private var resumeLiveOnForeground = false
    @State private var resumeReplayAnchor: Date?
    @State private var resumeLiveOnAppear = false
    @State private var pendingReplayRate: Float?
    @State private var recentSnapshot: CapturedSnapshot?
    @State private var shareSnapshot: CapturedSnapshot?
    @State private var reportSnapshot: CapturedSnapshot?
    private struct AIFaultDraft: Identifiable {
        let id = UUID()
        let text: String
        let image: UIImage
    }
    @State private var aiScanImage: UIImage? = nil
    @State private var aiFaultReportDraft: AIFaultDraft? = nil

    private var activeRow: GenericRow { currentRow ?? row }

    private var currentCameraIndex: Int? {
        cameras.firstIndex { $0.id == activeRow.id }
    }

    private var canSwitchCameras: Bool { cameras.count > 1 && currentCameraIndex != nil }

    private static let speeds: [Float] = [0.5, 1.0, 1.5, 2.0, 4.0]
    private static var isCameraUITest: Bool {
        ProcessInfo.processInfo.arguments.contains("--camera-playback-test")
    }

    private enum Mode: String, Hashable {
        case live = "实时预览"
        case replay = "录像回放"
    }

    private struct Request: Equatable {
        let mode: Mode
        let start: Date
        let end: Date
        let profile: StreamProfile
        let allowFallback: Bool
        let revision = UUID()
    }

    private var replaySpan: TimeInterval {
        max(1, end.timeIntervalSince(start))
    }

    private var replayMaxSeekDate: Date {
        replaySpan > 6 ? end.addingTimeInterval(-3) : start
    }

    private func clampedReplayDate(_ date: Date) -> Date {
        min(replayMaxSeekDate, max(start, date))
    }

    private var currentReplayDate: Date {
        if isScrubbing {
            return start.addingTimeInterval(replaySpan * scrubFraction)
        }
        if let pendingJumpTarget {
            return pendingJumpTarget
        }
        return min(end, max(start, replayAnchor.addingTimeInterval(controller.telemetry.replayElapsedSeconds)))
    }

    private var replayResumeAnchor: Date? {
        guard mode == .replay else { return nil }
        let current = currentReplayDate
        if end.timeIntervalSince(current) <= 5 { return start }
        return current
    }

    private static func initialPortraitWidth() -> CGFloat {
        for scene in UIApplication.shared.connectedScenes {
            if let windowScene = scene as? UIWindowScene {
                let size = windowScene.screen.bounds.size
                let shortSide = min(size.width, size.height)
                if shortSide > 100 { return shortSide }
            }
        }
        return 393
    }

    private var portraitVideoHeight: CGFloat {
        let stageWidth = min(max(1, portraitWidth - 32), 640)
        return stageWidth * 9 / 16
    }

    private func updatePortraitWidth(_ size: CGSize) {
        guard !isFullscreen, size.width > 100, size.height >= size.width,
              abs(portraitWidth - size.width) > 0.5 else { return }
        portraitWidth = size.width
    }

    var body: some View {
        ZStack {
            (isFullscreen ? Color.black : C.bg)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                if !isFullscreen {
                    BlueHeader(
                        title: activeRow.title,
                        trailing: Self.isCameraUITest ? nil : AnyView(
                            HeaderGlassCircleButton(
                                systemName: isCurrentFavorite ? "star.fill" : "star",
                                accessibilityLabel: isCurrentFavorite ? "取消收藏" : "收藏此摄像头",
                                fontSize: 15
                            ) {
                                toggleCurrentFavorite()
                            }
                        ),
                        back: { exitAndDismiss() }
                    )
                    Picker("播放方式", selection: $mode) {
                        Text(Mode.live.rawValue).tag(Mode.live)
                        Text(Mode.replay.rawValue).tag(Mode.replay)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 10)
                    .frame(maxWidth: 640)
                }

                // Single stably-mounted player view across portrait & fullscreen (zero structural branch = zero reconnect / zero teardown).
                videoStage
                    .frame(height: isFullscreen ? nil : portraitVideoHeight)
                    .frame(maxWidth: isFullscreen ? .infinity : 640, maxHeight: isFullscreen ? .infinity : nil)
                    .padding(.horizontal, isFullscreen ? 0 : 16)

                if !isFullscreen {
                    ScrollView {
                        portraitControls
                            .padding(.horizontal, 16)
                            .padding(.top, 12)
                            .padding(.bottom, 20)
                            .frame(maxWidth: 640)
                            .frame(maxWidth: .infinity)
                    }
                    .softScrollEdges(.bottom)
                }
            }
            .ignoresSafeArea(isFullscreen ? .all : [])

            if isFullscreen {
                // Safe-area-respecting overlay so exit/controls are never under Dynamic Island or hidden forever.
                Group {
                    if isFullscreenLocked {
                        fullscreenLockedOverlay
                    } else if (playing || isSeekingReplay) && showHUD {
                        fullscreenHUD
                    } else {
                        fullscreenMinimalOverlay
                    }
                }
                .environment(\.colorScheme, .dark)

                if showCameraDrawer {
                    FullscreenCameraDrawer(
                        cameras: cameras,
                        activeCameraID: activeRow.id,
                        onSelect: { cam in
                            withAnimation(.easeOut(duration: 0.18)) {
                                showCameraDrawer = false
                            }
                            switchCamera(to: cam)
                        },
                        onClose: {
                            withAnimation(.easeOut(duration: 0.18)) {
                                showCameraDrawer = false
                            }
                            scheduleHUDHide()
                        }
                    )
                    .transition(.opacity)
                    .zIndex(20)
                }
            }

            if let snapshot = recentSnapshot, !isFullscreenLocked {
                snapshotPreviewCard(snapshot)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }

            if isLongPressBoosting || brightnessHUDValue != nil {
                VStack {
                    if let brightness = brightnessHUDValue {
                        HStack(spacing: 8) {
                            Image(systemName: brightness < 0.35 ? "sun.min.fill" : "sun.max.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                            GeometryReader { g in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.white.opacity(0.28))
                                    Capsule().fill(Color.white)
                                        .frame(width: max(4, g.size.width * min(1, max(0, brightness))))
                                }
                            }
                            .frame(width: 96, height: 4)
                            Text("\(Int(round(brightness * 100)))%")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.92))
                                .frame(width: 32, alignment: .trailing)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.32),
                            interactive: false,
                            fallbackFill: Color.black.opacity(0.72)
                        )
                        .transition(.opacity)
                    } else if isLongPressBoosting {
                        HStack(spacing: 6) {
                            Image(systemName: "forward.fill")
                                .font(.caption2.weight(.bold))
                            Text("\(Self.speedLabel(controller.rate)) 快进中")
                                .font(.caption.weight(.semibold).monospacedDigit())
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.32),
                            interactive: false,
                            fallbackFill: Color.black.opacity(0.72)
                        )
                        .transition(.opacity)
                    }
                    Spacer()
                }
                .padding(.top, isFullscreen ? 58 : 74)
                .allowsHitTesting(false)
                .environment(\.colorScheme, .dark)
            }

            if let statusBanner {
                VStack {
                    Spacer()
                    Text(statusBanner)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.32),
                            interactive: false,
                            fallbackFill: Color.black.opacity(0.72)
                        )
                        .padding(.bottom, isFullscreen ? 82 : 28)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { updatePortraitWidth(geo.size) }
                    .onChange(of: geo.size) { updatePortraitWidth($0) }
            }
        )
        .hideTabBar()
        .hideSystemNavBar()
        .statusBar(hidden: isFullscreen)
        .onChange(of: playing) { isPlaying in
            UIApplication.shared.isIdleTimerDisabled = isPlaying
        }
        .onChange(of: mode) { newMode in
            stopAutoTour(silent: true)
            exitFullscreenIfNeeded()
            reset()
            if newMode == .live && !Self.isCameraUITest {
                startPlayback(poster: CameraThumbnailCache.shared.cachedImage(for: activeRow))
            } else if newMode == .replay && !userEditedReplayRange {
                let now = Date()
                let freshStart = now.addingTimeInterval(-3600)
                expectedPresetStart = (freshStart != start) ? freshStart : nil
                expectedPresetEnd = (now != end) ? now : nil
                start = freshStart
                end = now
                replayAnchor = freshStart
            }
        }
        .onChange(of: start) { newStart in
            if let expected = expectedPresetStart, abs(expected.timeIntervalSince(newStart)) < 0.01 {
                expectedPresetStart = nil
                return
            }
            userEditedReplayRange = true
            selectedReplayChipID = nil
            if mode == .replay { reset() }
        }
        .onChange(of: end) { newEnd in
            if let expected = expectedPresetEnd, abs(expected.timeIntervalSince(newEnd)) < 0.01 {
                expectedPresetEnd = nil
                return
            }
            userEditedReplayRange = true
            selectedReplayChipID = nil
            if mode == .replay { reset() }
        }
        .task(id: request) {
            if let request { await load(request) }
        }
        .task(id: activeRow.id) {
            if !prefsInitialized {
                prefsInitialized = true
                if !Self.isCameraUITest {
                    controller.isMuted = CameraUserPreferences.isMuted
                    preferredProfile = CameraUserPreferences.preferHardwareDecode ? .rtspTCPHardware : .rtspTCPSoftware
                    fillFullscreen = CameraUserPreferences.fillFullscreen
                }
            }
            isCurrentFavorite = CameraUserPreferences.isFavorite(activeRow)
            if !Self.isCameraUITest {
                CameraUserPreferences.recordRecent(activeRow)
                onStateChanged?()
            }
            CameraStreamPlayer.prewarm()
            if Self.isCameraUITest {
                await prefetchLiveURL()
            } else if mode == .live && request == nil {
                startPlayback(poster: CameraThumbnailCache.shared.cachedImage(for: activeRow))
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background && (session != nil || playing || isSeekingReplay) {
                stopAutoTour(silent: true)
                resumeLiveOnForeground = (mode == .live && !Self.isCameraUITest && !controller.isPaused)
                resumeReplayAnchor = (mode == .replay && !Self.isCameraUITest && !controller.isPaused) ? currentReplayDate : nil
                UIApplication.shared.isIdleTimerDisabled = false
                exitFullscreenIfNeeded()
                reset()
            } else if phase == .active {
                if resumeLiveOnForeground {
                    resumeLiveOnForeground = false
                    if mode == .live && !Self.isCameraUITest && request == nil {
                        showBanner("正在恢复实时画面…")
                        startPlayback()
                    }
                } else if let savedAnchor = resumeReplayAnchor {
                    resumeReplayAnchor = nil
                    if mode == .replay && !Self.isCameraUITest && request == nil && start < end {
                        showBanner("正在恢复录像回放…")
                        startPlayback(anchor: savedAnchor)
                    }
                }
            }
        }
        .onAppear {
            if !Self.isCameraUITest {
                FloatingCameraPIPManager.shared.dismiss()
            }
            if resumeLiveOnAppear && mode == .live && !Self.isCameraUITest && request == nil {
                resumeLiveOnAppear = false
                startPlayback()
            }
        }
        .onDisappear {
            hudHideTask?.cancel()
            lockHintTask?.cancel()
            bannerTask?.cancel()
            snapshotHideTask?.cancel()
            adjacentPrefetchTask?.cancel()
            pendingJumpTask?.cancel()
            thumbnailCaptureTask?.cancel()
            brightnessHideTask?.cancel()
            stopAutoTour(silent: true)
            resumeLiveOnForeground = false
            resumeReplayAnchor = nil
            UIApplication.shared.isIdleTimerDisabled = false
            exitFullscreenIfNeeded()
            reset()
        }
        .sheet(item: $shareSnapshot) { snap in
            CameraShareSheet(image: snap.image)
        }
        .push(item: $reportSnapshot) { snap in
            FaultReportScreen(
                initialDescription: snap.defaultDescription,
                initialPhotos: [snap.image],
                unitOverride: unitId,
                unitNameOverride: plantName
            )
        }
        .push(item: $aiFaultReportDraft) { draft in
            FaultReportScreen(
                initialDescription: draft.text,
                initialPhotos: [draft.image],
                unitOverride: unitId,
                unitNameOverride: plantName
            )
        }
        .fullScreenCover(isPresented: Binding(get: { aiScanImage != nil }, set: { if !$0 { aiScanImage = nil } })) {
            if let img = aiScanImage {
                IronManHUDScanView(
                    image: img,
                    unitId: unitId,
                    plantName: plantName.isEmpty ? "厂区监控" : plantName,
                    sourceTitle: activeRow.title,
                    contextHint: mode == .live ? "实时视频监控抓拍巡查" : "历史监控录像回放抓拍巡查",
                    onApplyFaultReport: { text, snap in
                        aiFaultReportDraft = AIFaultDraft(text: text, image: snap)
                    }
                )
            }
        }
    }

    private func triggerAIScanSnapshot() {
        guard playing else { return }
        Haptics.light()
        showBanner("正在抓拍画面启动 AI 极光扫描…")
        let wasFullscreen = isFullscreen
        controller.captureSnapshot { result in
            switch result {
            case .success(let img):
                resumeLiveOnAppear = (mode == .live && !Self.isCameraUITest && !controller.isPaused)
                exitFullscreenIfNeeded()
                if wasFullscreen {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                        aiScanImage = img
                    }
                } else {
                    aiScanImage = img
                }
            case .failure(let err):
                showBanner(err.localizedDescription)
            }
        }
    }

    private func minimizeToFloatingPIP() {
        guard mode == .live, let url = lastStreamURL else {
            showBanner("仅实时监控支持开启悬浮小窗")
            return
        }
        Haptics.light()
        let camID = Net.str(activeRow.raw, "cameraIndexCode")
        FloatingCameraPIPManager.shared.present(
            cameraID: camID.isEmpty ? activeRow.id : camID,
            cameraName: activeRow.title,
            plantName: plantName.isEmpty ? "厂区监控" : plantName,
            unitId: unitId,
            url: url
        )
        reset()
        onClose?()
        dismiss()
    }

    private var videoStage: some View {
        ZStack {
            Color.black

            // Native UIKit UIScrollView zoom/pan & gestures inside CameraStreamPlayer: 120Hz hardware-accelerated, zero SwiftUI re-renders.
            CameraStreamPlayer(
                session: session,
                controller: controller,
                fillScreen: isFullscreen && fillFullscreen,
                isFullscreen: isFullscreen,
                isLocked: isFullscreen && isFullscreenLocked,
                canSwipeCamera: canSwitchCameras && !Self.isCameraUITest,
                canBoostReplay: mode == .replay && playing && !controller.isPaused && !Self.isCameraUITest,
                onSingleTap: {
                    if isFullscreen && isFullscreenLocked {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showLockHint.toggle()
                        }
                        if showLockHint { scheduleLockHintHide() } else { lockHintTask?.cancel() }
                    } else if playing || isSeekingReplay {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showHUD.toggle()
                        }
                        if showHUD {
                            scheduleHUDHide()
                        } else {
                            hudHideTask?.cancel()
                        }
                    }
                },
                onDoubleTap: {
                    if (playing || isSeekingReplay) && !(isFullscreen && isFullscreenLocked) {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showHUD = true
                        }
                        scheduleHUDHide()
                    }
                },
                onSwipeCamera: { delta in
                    stepCamera(by: delta)
                },
                onBrightnessChange: { value, active in
                    handleBrightnessChange(value, active: active)
                },
                onReplayBoostChange: { active in
                    handleReplayBoostChange(active)
                },
                onLiveStall: { revision in
                    handleLiveStall(revision: revision)
                }
            ) { revision, failure, detail, logs in
                guard let current = request, current.revision == revision else { return }
                if let failure {
                    if current.allowFallback,
                       let host = lastStreamURL?.host,
                       host != "127.0.0.1", host != "localhost" {
                        let fallbackProfile: StreamProfile = current.profile == .rtspTCPSoftware
                            ? .rtspTCPHardware : .rtspTCPSoftware
                        session = nil
                        playing = false
                        error = nil
                        diagnostic = nil
                        preferredProfile = fallbackProfile
                        if !Self.isCameraUITest {
                            CameraUserPreferences.preferHardwareDecode = (fallbackProfile == .rtspTCPHardware)
                        }
                        request = Request(mode: current.mode, start: current.start, end: current.end,
                                          profile: fallbackProfile, allowFallback: false)
                        return
                    }
                    session = nil
                    playing = false
                    isSeekingReplay = false
                    transitionPoster = nil
                    error = failure
                    diagnostic = detail
                    vlcLogs = logs
                    copiedLogs = false
                    handleTourCameraFailure()
                } else {
                    playing = true
                    isSeekingReplay = false
                    autoReconnectCount = 0
                    tourConsecutiveFailures = 0
                    error = nil
                    diagnostic = nil
                    vlcLogs = ""
                    if transitionPoster != nil {
                        withAnimation(.easeOut(duration: 0.22)) {
                            transitionPoster = nil
                        }
                    }
                    controller.coordinator?.setMuted(controller.isMuted)
                    if let savedRate = pendingReplayRate {
                        pendingReplayRate = nil
                        if current.mode == .replay && abs(savedRate - 1.0) > 0.01 {
                            controller.setRate(savedRate)
                        }
                    }
                    scheduleHUDHide()
                    scheduleAdjacentPrefetch()
                    scheduleThumbnailCapture(for: activeRow)
                }
            }

            if !playing && error == nil && request != nil && !Self.isCameraUITest, let poster = transitionPoster {
                Image(uiImage: poster)
                    .resizable()
                    .aspectRatio(contentMode: (isFullscreen && fillFullscreen) ? .fill : .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .blur(radius: 3)
                    .overlay(Color.black.opacity(0.45))
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }

            if let error {
                Button {
                    startPlayback(anchor: replayResumeAnchor)
                } label: {
                    videoStatus(error, detail: diagnostic, icon: "arrow.clockwise.circle")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("camera-start")
            } else if request == nil {
                Button { startPlayback() } label: {
                    VStack(spacing: 10) {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(.white.opacity(0.92))
                        Text(mode == .live ? "点击画面播放监控" : "选好时段后点此播放录像")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("camera-start")
                .disabled(mode == .replay && start >= end)
            } else if !playing {
                let hint: String = {
                    if isSeekingReplay {
                        return "正在跳转至 \(Self.clockFormat.string(from: replayAnchor))…"
                    }
                    if session == nil { return "正在获取视频…" }
                    return request?.allowFallback == false ? "正在优化视频连接…" : "正在连接视频…"
                }()
                ProgressView(hint)
                    .tint(.white).foregroundStyle(.white)
            }

            if !isFullscreen && playing {
                if showHUD {
                    portraitHUD
                } else if controller.zoomScale > 1.05 {
                    VStack {
                        HStack {
                            Button {
                                resetZoom()
                            } label: {
                                Text(String(format: "%.1f× 还原", controller.zoomScale))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .liquidGlassMedia(
                                        in: Capsule(),
                                        tint: Color.black.opacity(0.28),
                                        interactive: true,
                                        fallbackFill: Color.black.opacity(0.55)
                                    )
                            }
                            .buttonStyle(AdaptivePressButtonStyle())
                            Spacer()
                        }
                        .padding(10)
                        Spacer()
                    }
                }
            }
        }
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: isFullscreen ? 0 : 16, style: .continuous))
    }

    private func snapshotPreviewCard(_ snapshot: CapturedSnapshot) -> some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                HStack(spacing: 10) {
                    Image(uiImage: snapshot.image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 62, height: 46)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.25), lineWidth: 0.6)
                        )

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(.green)
                            Text("已存相册")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                            Spacer(minLength: 4)
                            Button {
                                dismissSnapshotCard()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.white.opacity(0.75))
                                    .frame(width: 22, height: 22)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("关闭截图提示")
                        }
                        HStack(spacing: 6) {
                            Button {
                                Haptics.selection()
                                dismissSnapshotCard()
                                shareSnapshot = snapshot
                            } label: {
                                Label("分享", systemImage: "square.and.arrow.up")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(Color.white.opacity(0.22), in: Capsule())
                            }
                            .buttonStyle(TactilePressButtonStyle())

                            if !Self.isCameraUITest {
                                Button {
                                    Haptics.selection()
                                    dismissSnapshotCard()
                                    resumeLiveOnAppear = (mode == .live && !Self.isCameraUITest && (playing || session != nil) && !controller.isPaused)
                                    exitFullscreenIfNeeded()
                                    reportSnapshot = snapshot
                                } label: {
                                    Label("报异常", systemImage: "exclamationmark.triangle.fill")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 5)
                                        .background(C.bar.opacity(0.92), in: Capsule())
                                }
                                .buttonStyle(TactilePressButtonStyle())
                            }
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: 254)
                .liquidGlassMedia(
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                    tint: Color.black.opacity(0.36),
                    interactive: false,
                    fallbackFill: Color.black.opacity(0.78)
                )
                .environment(\.colorScheme, .dark)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, isFullscreen ? 84 : 26)
        }
    }

    private var fullscreenLockedOverlay: some View {
        VStack {
            HStack {
                if showLockHint {
                    Button {
                        toggleFullscreenLock()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "lock.fill")
                                .font(.caption.weight(.semibold))
                            Text("已锁定 · 点击解锁")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.32),
                            interactive: true,
                            fallbackFill: Color.black.opacity(0.62)
                        )
                    }
                    .buttonStyle(AdaptivePressButtonStyle())
                    .accessibilityLabel("解除全屏防误触锁定")
                    .transition(.opacity)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            Spacer()
        }
    }

    private var portraitHUD: some View {
        VStack {
            AdaptiveGlassContainer(spacing: 8) {
                HStack {
                    if controller.zoomScale > 1.05 {
                        Button {
                            resetZoom()
                        } label: {
                            Text(String(format: "%.1f× 还原", controller.zoomScale))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .liquidGlassMedia(
                                    in: Capsule(),
                                    tint: Color.black.opacity(0.28),
                                    interactive: true,
                                    fallbackFill: Color.black.opacity(0.55)
                                )
                        }
                        .buttonStyle(AdaptivePressButtonStyle())
                    }
                    Spacer()
                    if controller.isPaused {
                        Text("已暂停")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: Color.black.opacity(0.28),
                                interactive: false,
                                fallbackFill: Color.black.opacity(0.55)
                            )
                    } else {
                        CameraMetricsBadge(telemetry: controller.telemetry, style: .portraitGlass)
                    }
                }
            }
            .padding(10)
            Spacer()
            AdaptiveGlassContainer(spacing: 10) {
                HStack(spacing: 10) {
                    HStack(spacing: 2) {
                        hudButton(controller.isPaused ? "play.fill" : "pause.fill", label: controller.isPaused ? "继续播放" : "暂停") {
                            togglePlayPause()
                            scheduleHUDHide()
                        }
                        hudButton(controller.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", label: controller.isMuted ? "取消静音" : "静音") {
                            toggleMute()
                            scheduleHUDHide()
                        }
                        hudButton("camera.fill", label: "截图") {
                            takeSnapshot()
                            scheduleHUDHide()
                        }
                        if !Self.isCameraUITest {
                            hudButton("sparkles", label: "AI极光巡查") {
                                triggerAIScanSnapshot()
                            }
                            if mode == .live && lastStreamURL != nil {
                                hudButton("pip.enter", label: "悬浮小窗") {
                                    minimizeToFloatingPIP()
                                }
                            }
                        }
                        hudButton(controller.zoomScale > 1.05 ? "minus.magnifyingglass" : "plus.magnifyingglass", label: "缩放") {
                            cycleZoom()
                            scheduleHUDHide()
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 40)
                    .liquidGlassMedia(
                        in: Capsule(),
                        tint: Color.black.opacity(0.24),
                        interactive: true,
                        fallbackFill: Color.black.opacity(0.46)
                    )

                    Spacer()

                    Button {
                        enterFullscreen()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .liquidGlassMedia(
                                in: Circle(),
                                tint: Color.black.opacity(0.24),
                                interactive: true,
                                fallbackFill: Color.black.opacity(0.46)
                            )
                    }
                    .buttonStyle(AdaptivePressButtonStyle())
                    .accessibilityLabel("全屏播放")
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
        }
        .environment(\.colorScheme, .dark)
    }

    private var fullscreenMinimalOverlay: some View {
        VStack {
            AdaptiveGlassContainer(spacing: 10) {
                HStack(spacing: 10) {
                    Button { exitFullscreen() } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.subheadline.weight(.semibold))
                            Text("退出全屏")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.26),
                            interactive: true,
                            fallbackFill: Color.black.opacity(0.48)
                        )
                    }
                    .buttonStyle(AdaptivePressButtonStyle())
                    .accessibilityLabel("退出全屏")

                    if controller.zoomScale > 1.05 {
                        Button {
                            resetZoom()
                        } label: {
                            Text(String(format: "%.1f× 还原", controller.zoomScale))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .liquidGlassMedia(
                                    in: Capsule(),
                                    tint: Color.black.opacity(0.26),
                                    interactive: true,
                                    fallbackFill: Color.black.opacity(0.48)
                                )
                        }
                        .buttonStyle(AdaptivePressButtonStyle())
                    }

                    if !playing {
                        Text(activeRow.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.94))
                            .lineLimit(1)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: Color.black.opacity(0.24),
                                interactive: false,
                                fallbackFill: Color.black.opacity(0.42)
                            )
                    }

                    Spacer()

                    if let interval = tourIntervalSeconds, mode == .live, !Self.isCameraUITest {
                        Button {
                            stopAutoTour(silent: false)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "play.rectangle.on.rectangle.fill")
                                    .font(.caption2.weight(.semibold))
                                CameraTourCountdownLabel(telemetry: controller.telemetry, prefix: "轮巡 ", suffix: "s · 停止")
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .liquidGlassMedia(
                                in: Capsule(),
                                tint: C.bar.opacity(0.45),
                                interactive: true,
                                fallbackFill: C.bar.opacity(0.72)
                            )
                        }
                        .buttonStyle(AdaptivePressButtonStyle())
                        .accessibilityLabel("停止自动轮巡，间隔\(interval)秒")
                    }

                    if !playing && canSwitchCameras {
                        HStack(spacing: 8) {
                            Button { stepCamera(by: -1) } label: {
                                Image(systemName: "backward.end.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 34, height: 34)
                                    .liquidGlassMedia(
                                        in: Circle(),
                                        tint: Color.black.opacity(0.26),
                                        interactive: true,
                                        fallbackFill: Color.black.opacity(0.48)
                                    )
                            }
                            .buttonStyle(AdaptivePressButtonStyle())
                            .accessibilityLabel("上一个摄像头")

                            Button { stepCamera(by: 1) } label: {
                                Image(systemName: "forward.end.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 34, height: 34)
                                    .liquidGlassMedia(
                                        in: Circle(),
                                        tint: Color.black.opacity(0.26),
                                        interactive: true,
                                        fallbackFill: Color.black.opacity(0.48)
                                    )
                            }
                            .buttonStyle(AdaptivePressButtonStyle())
                            .accessibilityLabel("下一个摄像头")
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            Spacer()
        }
    }

    private var fullscreenHUD: some View {
        VStack(spacing: 0) {
            AdaptiveGlassContainer(spacing: 10) {
                HStack(spacing: 10) {
                    Button { exitFullscreen() } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.subheadline.weight(.semibold))
                            Text("退出")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.24),
                            interactive: true,
                            fallbackFill: Color.black.opacity(0.46)
                        )
                    }
                    .buttonStyle(AdaptivePressButtonStyle())
                    .accessibilityLabel("退出全屏")

                    HStack(spacing: 8) {
                        if canSwitchCameras {
                            Button {
                                Haptics.selection()
                                hudHideTask?.cancel()
                                withAnimation(.easeOut(duration: 0.2)) {
                                    showCameraDrawer = true
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Text(activeRow.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                    Image(systemName: "chevron.down")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.white.opacity(0.85))
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("切换摄像头")
                        } else {
                            Text(activeRow.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }

                        Text(mode == .live ? "实时" : "回放")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(mode == .live ? Color.green.opacity(0.82) : Color.blue.opacity(0.84), in: Capsule())

                        CameraMetricsBadge(telemetry: controller.telemetry, style: .fullscreenInline)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .liquidGlassMedia(
                        in: Capsule(),
                        tint: Color.black.opacity(0.24),
                        interactive: canSwitchCameras,
                        fallbackFill: Color.black.opacity(0.46)
                    )

                    Spacer()

                    HStack(spacing: 4) {
                        if canSwitchCameras {
                            Button { stepCamera(by: -1) } label: {
                                Image(systemName: "backward.end.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 34, height: 34)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.88))
                            .accessibilityLabel("上一个摄像头")

                            Button { stepCamera(by: 1) } label: {
                                Image(systemName: "forward.end.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 34, height: 34)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.88))
                            .accessibilityLabel("下一个摄像头")

                            if mode == .live && !Self.isCameraUITest {
                                fullscreenTourCycleButton
                            }

                            Rectangle()
                                .fill(Color.white.opacity(0.22))
                                .frame(width: 0.75, height: 16)
                                .padding(.horizontal, 2)
                        }

                        Button {
                            toggleFullscreenLock()
                        } label: {
                            Image(systemName: "lock.open.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 34, height: 34)
                                .contentShape(Circle())
                        }
                        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.88))
                        .accessibilityLabel("锁定全屏防误触")
                    }
                    .padding(.horizontal, 5)
                    .frame(height: 34)
                    .liquidGlassMedia(
                        in: Capsule(),
                        tint: Color.black.opacity(0.24),
                        interactive: true,
                        fallbackFill: Color.black.opacity(0.46)
                    )

                    if controller.zoomScale > 1.05 {
                        Button {
                            resetZoom()
                        } label: {
                            Text(String(format: "%.1f× 还原", controller.zoomScale))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 11)
                                .frame(height: 34)
                                .liquidGlassMedia(
                                    in: Capsule(),
                                    tint: Color.black.opacity(0.24),
                                    interactive: true,
                                    fallbackFill: Color.black.opacity(0.46)
                                )
                        }
                        .buttonStyle(AdaptivePressButtonStyle())
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 10)
            .background(
                LinearGradient(colors: [.black.opacity(0.42), .clear], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea(edges: [.top, .horizontal])
            )

            Spacer()

            VStack(spacing: 8) {
                if mode == .replay {
                    replayTimelineBar(darkBackground: true)
                        .padding(.horizontal, 6)
                }

                // Compact split Apple AVPlayer-style glass capsules — zero empty stretched glass void!
                AdaptiveGlassContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        HStack(spacing: mode == .replay ? 2 : 4) {
                            hudButton(controller.isPaused ? "play.fill" : "pause.fill", label: controller.isPaused ? "继续播放" : "暂停") {
                                togglePlayPause()
                                scheduleHUDHide()
                            }
                            if mode == .replay {
                                hudButton("gobackward.15", label: "快退15秒") {
                                    jumpReplay(by: -15)
                                    scheduleHUDHide()
                                }
                                hudButton("goforward.15", label: "快进15秒") {
                                    jumpReplay(by: 15)
                                    scheduleHUDHide()
                                }
                                fullscreenSpeedCycleButton
                            }
                            hudButton(controller.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", label: controller.isMuted ? "取消静音" : "静音") {
                                toggleMute()
                                scheduleHUDHide()
                            }
                            hudButton("camera.fill", label: "截图") {
                                takeSnapshot()
                                scheduleHUDHide()
                            }
                            if !Self.isCameraUITest {
                                hudButton("sparkles", label: "AI极光巡查") {
                                    triggerAIScanSnapshot()
                                }
                            }
                            hudButton(controller.zoomScale > 1.05 ? "minus.magnifyingglass" : "plus.magnifyingglass", label: "缩放") {
                                cycleZoom()
                                scheduleHUDHide()
                            }
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 40)
                        .liquidGlassMedia(
                            in: Capsule(),
                            tint: Color.black.opacity(0.24),
                            interactive: true,
                            fallbackFill: Color.black.opacity(0.46)
                        )

                        Spacer(minLength: 8)

                        Button {
                            toggleFullscreenStretch()
                        } label: {
                            Text(fillFullscreen ? "铺满" : "原比例")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 13)
                                .frame(height: 40)
                                .liquidGlassMedia(
                                    in: Capsule(),
                                    tint: Color.black.opacity(0.24),
                                    interactive: true,
                                    fallbackFill: Color.black.opacity(0.46)
                                )
                        }
                        .buttonStyle(AdaptivePressButtonStyle())
                        .accessibilityLabel(fillFullscreen ? "切换为原始比例" : "切换为拉伸全屏")

                        Button {
                            exitFullscreen()
                        } label: {
                            Image(systemName: "arrow.down.right.and.arrow.up.left")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 40, height: 40)
                                .liquidGlassMedia(
                                    in: Circle(),
                                    tint: Color.black.opacity(0.24),
                                    interactive: true,
                                    fallbackFill: Color.black.opacity(0.46)
                                )
                        }
                        .buttonStyle(AdaptivePressButtonStyle())
                        .accessibilityLabel("退出全屏")
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 18)
            .padding(.bottom, 10)
            .background(
                LinearGradient(
                    colors: [.clear, .black.opacity(0.24), .black.opacity(0.56)],
                    startPoint: .top, endPoint: .bottom
                )
                .ignoresSafeArea(edges: [.bottom, .horizontal])
            )
        }
    }

    private func hudButton(_ systemName: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(minWidth: 34, minHeight: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.88))
        .accessibilityLabel(label)
    }

    private func speedMenu(lightText: Bool) -> some View {
        Menu {
            ForEach(Self.speeds, id: \.self) { speed in
                Button {
                    controller.setRate(speed)
                    showBanner("播放速度 \(Self.speedLabel(speed))")
                    if isFullscreen { scheduleHUDHide() }
                } label: {
                    if abs(controller.rate - speed) < 0.01 {
                        Label(Self.speedLabel(speed), systemImage: "checkmark")
                    } else {
                        Text(Self.speedLabel(speed))
                    }
                }
            }
        } label: {
            Text(Self.speedLabel(controller.rate))
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(lightText ? .white : Color.accentColor)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(lightText ? Color.white.opacity(0.20) : Color.accentColor.opacity(0.12), in: Capsule())
        }
    }

    private static func speedLabel(_ rate: Float) -> String {
        rate == floor(rate) ? "\(Int(rate))×" : String(format: "%.1f×", rate)
    }

    private var fullscreenSpeedCycleButton: some View {
        Button {
            Haptics.selection()
            let cur = controller.rate
            let idx = Self.speeds.firstIndex(where: { abs($0 - cur) < 0.05 }) ?? 1
            let next = Self.speeds[(idx + 1) % Self.speeds.count]
            controller.setRate(next)
            showBanner("播放速度 \(Self.speedLabel(next))")
            scheduleHUDHide()
        } label: {
            Text(Self.speedLabel(controller.rate))
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.22), in: Capsule())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.90))
        .accessibilityLabel("切换回放倍速")
    }

    private var fullscreenTourCycleButton: some View {
        Button {
            let options: [Int?] = [nil, 15, 30, 60]
            let idx = options.firstIndex(of: tourIntervalSeconds) ?? 0
            let next = options[(idx + 1) % options.count]
            if let sec = next {
                startAutoTour(interval: sec)
            } else {
                stopAutoTour(silent: false)
                scheduleHUDHide()
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: tourIntervalSeconds != nil ? "play.rectangle.on.rectangle.fill" : "play.rectangle.on.rectangle")
                    .font(.caption.weight(.semibold))
                if tourIntervalSeconds != nil {
                    CameraTourCountdownLabel(telemetry: controller.telemetry, prefix: "", suffix: "s")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                }
            }
            .foregroundStyle(tourIntervalSeconds != nil ? Color.cyan : .white)
            .padding(.horizontal, tourIntervalSeconds != nil ? 7 : 0)
            .frame(minWidth: 34, minHeight: 34)
            .contentShape(Capsule())
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.90))
        .accessibilityLabel(tourIntervalSeconds != nil ? "切换或关闭自动轮巡" : "开启自动轮巡")
    }

    private func replayTimelineBar(darkBackground: Bool) -> some View {
        CameraReplayTimelineBar(
            telemetry: controller.telemetry,
            start: start,
            end: end,
            replayAnchor: replayAnchor,
            pendingJumpTarget: pendingJumpTarget,
            darkBackground: darkBackground,
            isScrubbing: $isScrubbing,
            scrubFraction: $scrubFraction,
            onBeginScrub: {
                hudHideTask?.cancel()
                pendingJumpTask?.cancel()
                pendingJumpTask = nil
                pendingJumpTarget = nil
                pendingJumpAccumulated = 0
            },
            onCommitSeek: { fraction in
                commitReplaySeek(fraction: fraction)
                if isFullscreen { scheduleHUDHide() }
            },
            onCancelScrub: {
                if isFullscreen { scheduleHUDHide() }
            }
        )
    }

    private var portraitControls: some View {
        VStack(spacing: 12) {
            if canSwitchCameras, let idx = currentCameraIndex {
                HStack(spacing: 8) {
                    Button { stepCamera(by: -1) } label: {
                        Label("上一路", systemImage: "chevron.left")
                            .font(.footnote.weight(.medium))
                            .frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .adaptiveGlassButton(prominent: false, tint: C.bar)

                    if mode == .live && !Self.isCameraUITest {
                        tourMenu(compactDark: false, indexText: "\(idx + 1)/\(cameras.count)")
                    } else {
                        Text("\(idx + 1) / \(cameras.count)")
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 46)
                    }

                    Button { stepCamera(by: 1) } label: {
                        HStack(spacing: 4) {
                            Text("下一路")
                            Image(systemName: "chevron.right")
                        }
                        .font(.footnote.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .adaptiveGlassButton(prominent: false, tint: C.bar)
                }
            }

            if playing || isSeekingReplay {
                HStack(spacing: 12) {
                    HStack(spacing: 6) {
                        Circle().fill((isSeekingReplay && !playing) ? C.bar : (controller.isPaused ? .orange : .green)).frame(width: 7, height: 7)
                        Text((isSeekingReplay && !playing) ? "正在跳转…" : (controller.isPaused ? "已暂停" : "正在播放"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier(playing ? "camera-playing" : "camera-seeking")
                    .accessibilityValue("mounts=\(controller.surfaceMountCount)")
                    if !controller.isPaused && playing {
                        CameraMetricsBadge(telemetry: controller.telemetry, style: .portraitSecondary)
                    }
                    Spacer()
                    Button("重连") {
                        startPlayback(anchor: replayResumeAnchor)
                    }
                        .font(.footnote)
                        .accessibilityIdentifier("camera-start")
                    Button("停止播放") {
                        stopAutoTour(silent: true)
                        reset()
                    }
                        .font(.footnote)
                        .foregroundStyle(.red)
                }

                if mode == .replay {
                    VStack(spacing: 10) {
                        replayTimelineBar(darkBackground: false)
                        HStack(spacing: 8) {
                            Button { jumpReplay(by: -15) } label: {
                                Label("-15秒", systemImage: "gobackward.15").font(.footnote)
                            }
                            .adaptiveGlassButton(prominent: false, tint: C.bar)
                            Button { togglePlayPause() } label: {
                                Label(controller.isPaused ? "继续" : "暂停",
                                      systemImage: controller.isPaused ? "play.fill" : "pause.fill")
                                    .font(.footnote)
                            }
                            .adaptiveGlassButton(prominent: false, tint: C.bar)
                            Button { jumpReplay(by: 15) } label: {
                                Label("+15秒", systemImage: "goforward.15").font(.footnote)
                            }
                            .adaptiveGlassButton(prominent: false, tint: C.bar)
                            Spacer()
                            speedMenu(lightText: false)
                        }
                    }
                    .padding(12)
                    .elevatedCard(cornerRadius: 14)
                }
            } else if request != nil && error == nil {
                HStack {
                    Spacer()
                    Button("停止播放") { reset() }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            if mode == .replay {
                replayQuickPresets
                DateRangeBar(start: $start, end: $end, includesTime: true)
                if start >= end {
                    Text("结束时间需晚于开始时间")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                }
                Button { startPlayback() } label: {
                    Text("查询录像")
                        .frame(maxWidth: .infinity, minHeight: 30)
                }
                .adaptiveGlassButton(prominent: true, tint: C.bar)
                .controlSize(.large)
                .disabled(start >= end)
            }

            if error != nil {
                HStack(spacing: 16) {
                    Button("重新连接") {
                        startPlayback(anchor: replayResumeAnchor)
                    }
                        .adaptiveGlassButton(prominent: true, tint: C.bar)
                    if let url = lastStreamURL, let vlcURL = externalVLCURL(for: url) {
                        Button("用外部 VLC 打开") { openURL(vlcURL) }
                            .adaptiveGlassButton(prominent: false)
                    }
                }
            }

            if error != nil, let diagnostic, diagnostic.contains("收包 0 B") {
                Text("提示：外网看厂区监控时，若开启了「系统设置 → 运营管理 → 本地网络」可能导致收不到数据，请关闭「本地网络」权限（弹窗选「不允许」）后重试。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
            }

            if error != nil, !vlcLogs.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("播放器内核日志")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(copiedLogs ? "已复制" : "复制日志") {
                            UIPasteboard.general.string = "\(diagnostic ?? "")\n\(vlcLogs)"
                            copiedLogs = true
                        }
                        .font(.caption)
                    }
                    Text(vlcLogs)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .padding(12)
                .elevatedCard(cornerRadius: 14)
            }
        }
    }

    private var replaySelectedDayStart: Date {
        DateRangeBar.calendar.startOfDay(for: start)
    }

    private var replayTodayStart: Date {
        DateRangeBar.calendar.startOfDay(for: Date())
    }

    private var canStepReplayDayForward: Bool {
        replaySelectedDayStart < replayTodayStart
    }

    private var canStepReplayDayBackward: Bool {
        guard let minDay = DateRangeBar.calendar.date(byAdding: .day, value: -30, to: replayTodayStart) else { return false }
        return replaySelectedDayStart > minDay
    }

    private var replayDayTitle: String {
        let day = replaySelectedDayStart
        let today = replayTodayStart
        if day == today {
            return "今天 · \(Self.monthDayFormat.string(from: day))"
        }
        if let yesterday = DateRangeBar.calendar.date(byAdding: .day, value: -1, to: today), day == yesterday {
            return "昨天 · \(Self.monthDayFormat.string(from: day))"
        }
        return Self.monthDayWeekdayFormat.string(from: day)
    }

    private var replayQuickPresets: some View {
        VStack(spacing: 8) {
            // Day stepper (< 前一天 | 今天 · 12月11日 | 后一天 >)
            HStack(spacing: 8) {
                Button {
                    stepReplayDay(by: -1)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left")
                            .font(.caption2.weight(.semibold))
                        Text("前一天")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(canStepReplayDayBackward ? C.bar : C.sub.opacity(0.45))
                    .padding(.horizontal, 10)
                    .frame(minHeight: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                .disabled(!canStepReplayDayBackward)

                Spacer(minLength: 4)

                Text(replayDayTitle)
                    .font(.subheadline.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(C.text)

                Spacer(minLength: 4)

                Button {
                    stepReplayDay(by: 1)
                } label: {
                    HStack(spacing: 3) {
                        Text("后一天")
                            .font(.caption.weight(.medium))
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(canStepReplayDayForward ? C.bar : C.sub.opacity(0.45))
                    .padding(.horizontal, 10)
                    .frame(minHeight: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
                .disabled(!canStepReplayDayForward)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .elevatedCard(cornerRadius: 12)

            // Quick recent presets + time-of-day slices for the selected day
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    presetChip("最近15分", selected: selectedReplayChipID == "recent-15m") {
                        let now = Date()
                        applyReplayPreset(start: now.addingTimeInterval(-15 * 60), end: now, chipID: "recent-15m")
                    }
                    presetChip("最近1小时", selected: selectedReplayChipID == "recent-1h") {
                        let now = Date()
                        applyReplayPreset(start: now.addingTimeInterval(-60 * 60), end: now, chipID: "recent-1h")
                    }
                    presetChip("最近6小时", selected: selectedReplayChipID == "recent-6h") {
                        let now = Date()
                        applyReplayPreset(start: now.addingTimeInterval(-6 * 3600), end: now, chipID: "recent-6h")
                    }
                    sliceChip("全天", startHour: 0, endHour: 24)
                    sliceChip("凌晨", startHour: 0, endHour: 6)
                    sliceChip("上午", startHour: 6, endHour: 12)
                    sliceChip("下午", startHour: 12, endHour: 18)
                    sliceChip("晚间", startHour: 18, endHour: 24)
                }
                .padding(.horizontal, 2)
                .padding(.vertical, 4)
            }
        }
    }

    private func sliceChip(_ title: String, startHour: Int, endHour: Int) -> some View {
        let now = Date()
        let chipID = "slice-\(startHour)-\(endHour)"
        let sliceStart = replaySelectedDayStart.addingTimeInterval(TimeInterval(startHour * 3600))
        let isFuture = sliceStart >= now
        let isSelected = selectedReplayChipID == chipID
        return Button {
            applyReplayDaySlice(startHour: startHour, endHour: endHour, chipID: chipID)
        } label: {
            Text(title)
                .font(.caption.weight(isSelected ? .semibold : .medium))
                .foregroundStyle(isFuture ? C.sub.opacity(0.45) : (isSelected ? .white : C.bar))
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .liquidGlassChip(selected: isSelected)
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
        .disabled(isFuture)
    }

    private func stepReplayDay(by days: Int) {
        let cal = DateRangeBar.calendar
        let now = Date()
        let today = replayTodayStart
        guard let targetDay = cal.date(byAdding: .day, value: days, to: replaySelectedDayStart) else { return }
        let clampedDay = min(today, targetDay)
        let currentStartOffset = max(0, start.timeIntervalSince(replaySelectedDayStart))
        let currentEndOffset = max(currentStartOffset + 60, min(24 * 3600 - 1, end.timeIntervalSince(replaySelectedDayStart)))
        let isSingleDayWindow = cal.isDate(start, inSameDayAs: end)
        let preservedChip = (selectedReplayChipID?.hasPrefix("slice-") == true) ? selectedReplayChipID : nil

        var newStart = isSingleDayWindow ? clampedDay.addingTimeInterval(currentStartOffset) : clampedDay
        var newEnd = isSingleDayWindow ? clampedDay.addingTimeInterval(currentEndOffset) : clampedDay.addingTimeInterval(24 * 3600 - 1)
        var nextChip = preservedChip
        if clampedDay == today {
            if newStart >= now.addingTimeInterval(-60) {
                newStart = max(today, now.addingTimeInterval(-3600))
                newEnd = now
                nextChip = "recent-1h"
            } else {
                newEnd = min(newEnd, now)
            }
        }
        if newStart >= newEnd {
            newStart = clampedDay
            newEnd = clampedDay == today ? now : clampedDay.addingTimeInterval(24 * 3600 - 1)
            nextChip = "slice-0-24"
        }
        applyReplayPreset(start: newStart, end: newEnd, chipID: nextChip)
    }

    private func applyReplayDaySlice(startHour: Int, endHour: Int, chipID: String) {
        let now = Date()
        let dayStart = replaySelectedDayStart
        let sliceStart = dayStart.addingTimeInterval(TimeInterval(startHour * 3600))
        guard sliceStart < now else { return }
        let rawEnd = endHour >= 24
            ? dayStart.addingTimeInterval(24 * 3600 - 1)
            : dayStart.addingTimeInterval(TimeInterval(endHour * 3600))
        let sliceEnd = min(rawEnd, now)
        guard sliceStart < sliceEnd else { return }
        applyReplayPreset(start: sliceStart, end: sliceEnd, chipID: chipID)
    }

    private func presetChip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(selected ? .semibold : .medium))
                .foregroundStyle(selected ? .white : C.bar)
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .liquidGlassChip(selected: selected)
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.96))
    }

    private func applyReplayPreset(start newStart: Date, end newEnd: Date, chipID: String? = nil) {
        Haptics.selection()
        userEditedReplayRange = true
        selectedReplayChipID = chipID
        expectedPresetStart = (newStart != start) ? newStart : nil
        expectedPresetEnd = (newEnd != end) ? newEnd : nil
        start = newStart
        end = newEnd
        startPlayback()
    }

    private func togglePlayPause() {
        if isSeekingReplay && !playing { return }
        if mode == .live && controller.isPaused {
            showBanner("已恢复实时画面")
            startPlayback()
        } else {
            controller.togglePause()
        }
    }

    private func videoStatus(_ message: String, detail: String?, icon: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.title2).accessibilityHidden(true)
            Text(message).font(.footnote).multilineTextAlignment(.center)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.65))
                    .multilineTextAlignment(.center)
            }
        }
        .foregroundStyle(.white.opacity(0.85))
        .padding(16)
    }

    private func toggleCurrentFavorite() {
        Haptics.selection()
        isCurrentFavorite = CameraUserPreferences.toggleFavorite(activeRow)
        onStateChanged?()
        showBanner(isCurrentFavorite ? "已收藏此摄像头" : "已取消收藏")
    }

    private func toggleMute() {
        Haptics.selection()
        controller.toggleMute()
        if !Self.isCameraUITest {
            CameraUserPreferences.isMuted = controller.isMuted
        }
        showBanner(controller.isMuted ? "已静音" : "已开启声音")
    }

    private func toggleFullscreenLock() {
        Haptics.selection()
        isFullscreenLocked.toggle()
        if isFullscreenLocked {
            handleReplayBoostChange(false)
            hudHideTask?.cancel()
            withAnimation(.easeInOut(duration: 0.18)) {
                showHUD = false
                showLockHint = true
            }
            scheduleLockHintHide()
        } else {
            lockHintTask?.cancel()
            withAnimation(.easeInOut(duration: 0.18)) {
                showLockHint = false
                showHUD = true
            }
            scheduleHUDHide()
        }
    }

    private func scheduleLockHintHide() {
        lockHintTask?.cancel()
        guard isFullscreen && isFullscreenLocked else { return }
        lockHintTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
            guard isFullscreen && isFullscreenLocked else { return }
            withAnimation(.easeInOut(duration: 0.22)) {
                showLockHint = false
            }
        }
    }

    private func scheduleHUDHide() {
        hudHideTask?.cancel()
        guard playing, !controller.isPaused, !isScrubbing, !showCameraDrawer else { return }
        if !isFullscreen && Self.isCameraUITest { return }
        let delaySeconds: UInt64 = isFullscreen ? 5 : 6
        hudHideTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000) } catch { return }
            guard playing, !controller.isPaused, !isScrubbing, !showCameraDrawer else { return }
            withAnimation(.easeInOut(duration: 0.22)) {
                showHUD = false
            }
        }
    }

    private func scheduleAdjacentPrefetch() {
        adjacentPrefetchTask?.cancel()
        guard mode == .live, !Self.isCameraUITest, canSwitchCameras, let idx = currentCameraIndex else { return }
        let nextCamera = cameras[(idx + 1) % cameras.count]
        let prevCamera = cameras[(idx - 1 + cameras.count) % cameras.count]
        adjacentPrefetchTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 1_200_000_000) } catch { return }
            guard playing && mode == .live else { return }
            if nextCamera.id != activeRow.id {
                CameraLiveURLPrefetcher.shared.prefetch(camera: nextCamera)
            }
            if prevCamera.id != activeRow.id && prevCamera.id != nextCamera.id {
                CameraLiveURLPrefetcher.shared.prefetch(camera: prevCamera)
            }
        }
    }

    private func scheduleThumbnailCapture(for camera: GenericRow) {
        thumbnailCaptureTask?.cancel()
        guard !Self.isCameraUITest else { return }
        let needsLiveRefresh = (mode == .live) || (CameraThumbnailCache.shared.cachedImage(for: camera) == nil)
        guard needsLiveRefresh else { return }
        thumbnailCaptureTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 1_200_000_000) } catch { return }
            guard playing && !controller.isPaused && activeRow.id == camera.id else { return }
            controller.captureLightweightThumbnail { img in
                guard let img else { return }
                CameraThumbnailCache.shared.store(img, for: camera)
            }
        }
    }

    private func handleBrightnessChange(_ value: CGFloat, active: Bool) {
        brightnessHideTask?.cancel()
        brightnessHUDValue = value
        if !active {
            brightnessHideTask = Task { @MainActor in
                do { try await Task.sleep(nanoseconds: 650_000_000) } catch { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    brightnessHUDValue = nil
                }
            }
        }
    }

    private func handleReplayBoostChange(_ active: Bool) {
        if active {
            guard mode == .replay, playing, !controller.isPaused else { return }
            let base = rateBeforeLongPress ?? controller.rate
            rateBeforeLongPress = base
            let boost: Float = base < 1.95 ? 2.0 : 4.0
            Haptics.light()
            controller.setRate(boost)
            withAnimation(.easeOut(duration: 0.14)) {
                isLongPressBoosting = true
            }
        } else {
            if let prev = rateBeforeLongPress {
                rateBeforeLongPress = nil
                controller.setRate(prev)
            }
            if isLongPressBoosting {
                withAnimation(.easeOut(duration: 0.14)) {
                    isLongPressBoosting = false
                }
            }
        }
    }

    private func tourMenu(compactDark: Bool, indexText: String? = nil) -> some View {
        Menu {
            ForEach([15, 30, 60], id: \.self) { sec in
                Button {
                    startAutoTour(interval: sec)
                } label: {
                    if tourIntervalSeconds == sec {
                        Label("每 \(sec) 秒自动切换", systemImage: "checkmark")
                    } else {
                        Text("每 \(sec) 秒自动切换")
                    }
                }
            }
            if tourIntervalSeconds != nil {
                Divider()
                Button(role: .destructive) {
                    stopAutoTour(silent: false)
                } label: {
                    Label("停止自动轮巡", systemImage: "stop.circle")
                }
            }
        } label: {
            if compactDark {
                HStack(spacing: 3) {
                    Image(systemName: tourIntervalSeconds != nil ? "play.rectangle.on.rectangle.fill" : "play.rectangle.on.rectangle")
                        .font(.caption.weight(.semibold))
                    if tourIntervalSeconds != nil {
                        CameraTourCountdownLabel(telemetry: controller.telemetry, prefix: "", suffix: "s")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                    }
                }
                .foregroundStyle(tourIntervalSeconds != nil ? Color.cyan : .white)
                .padding(.horizontal, tourIntervalSeconds != nil ? 7 : 0)
                .frame(minWidth: 34, minHeight: 34)
                .contentShape(Capsule())
            } else {
                HStack(spacing: 4) {
                    Image(systemName: tourIntervalSeconds != nil ? "play.rectangle.on.rectangle.fill" : "play.rectangle.on.rectangle")
                        .font(.caption2.weight(.semibold))
                    if tourIntervalSeconds != nil {
                        CameraTourCountdownLabel(telemetry: controller.telemetry, prefix: "轮巡 ", suffix: "s")
                            .font(.caption.weight(.semibold).monospacedDigit())
                    } else {
                        Text(indexText ?? "轮巡")
                            .font(.caption.weight(.semibold).monospacedDigit())
                    }
                }
                .foregroundStyle(tourIntervalSeconds != nil ? .white : C.bar)
                .padding(.horizontal, 10)
                .frame(minHeight: 34)
                .liquidGlassChip(selected: tourIntervalSeconds != nil)
            }
        }
        .accessibilityLabel(tourIntervalSeconds != nil ? "自动轮巡运行中" : "自动轮巡设置")
    }

    private func startAutoTour(interval: Int) {
        guard canSwitchCameras, mode == .live else { return }
        Haptics.selection()
        tourIntervalSeconds = interval
        controller.telemetry.tourCountdown = interval
        tourConsecutiveFailures = 0
        showBanner("已开启自动轮巡（每 \(interval) 秒切下一路）")
        if isFullscreen { scheduleHUDHide() }
        restartTourLoop()
    }

    private func stopAutoTour(silent: Bool) {
        let wasActive = tourIntervalSeconds != nil
        tourTask?.cancel()
        tourTask = nil
        tourIntervalSeconds = nil
        controller.telemetry.tourCountdown = 0
        tourConsecutiveFailures = 0
        if wasActive && !silent {
            Haptics.light()
            showBanner("已停止自动轮巡")
        }
    }

    private func restartTourLoop() {
        tourTask?.cancel()
        guard tourIntervalSeconds != nil else { return }
        tourTask = Task { @MainActor in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                guard let activeInterval = tourIntervalSeconds, mode == .live, canSwitchCameras else { return }
                if (playing && !controller.isPaused) || error != nil {
                    if controller.telemetry.tourCountdown > 1 {
                        controller.telemetry.tourCountdown -= 1
                    } else {
                        controller.telemetry.tourCountdown = activeInterval
                        stepCamera(by: 1, isAutoTour: true)
                    }
                }
            }
        }
    }

    private func handleTourCameraFailure() {
        guard tourIntervalSeconds != nil, mode == .live, canSwitchCameras else { return }
        tourConsecutiveFailures += 1
        if tourConsecutiveFailures >= cameras.count {
            stopAutoTour(silent: true)
            showBanner("点位连续离线，已暂停自动轮巡")
            return
        }
        controller.telemetry.tourCountdown = 3
        showBanner("点位暂不可达，3秒后切至下一路")
    }

    private func handleLiveStall(revision: UUID) {
        guard let current = request, current.revision == revision,
              current.mode == .live, !Self.isCameraUITest,
              !controller.isPaused else { return }
        if let host = lastStreamURL?.host, host == "127.0.0.1" || host == "localhost" { return }
        if autoReconnectCount < 2 {
            autoReconnectCount += 1
            if autoReconnectCount == 2 {
                // Silently switch decoder profile on 2nd auto-reconnect in case the active decoder stalled.
                preferredProfile = (preferredProfile == .rtspTCPSoftware) ? .rtspTCPHardware : .rtspTCPSoftware
                CameraUserPreferences.preferHardwareDecode = (preferredProfile == .rtspTCPHardware)
            }
            showBanner("画面中断，正在自动重连 (\(autoReconnectCount)/2)…")
            startPlayback(preserveReconnectCount: true, poster: CameraThumbnailCache.shared.cachedImage(for: activeRow))
        } else {
            session = nil
            playing = false
            transitionPoster = nil
            error = "视频流长时间中断，请点击画面重新连接。"
            diagnostic = "连续 8 秒无新画面"
            handleTourCameraFailure()
        }
    }

    private func toggleFullscreenStretch() {
        Haptics.selection()
        fillFullscreen.toggle()
        if !Self.isCameraUITest {
            CameraUserPreferences.fillFullscreen = fillFullscreen
        }
        showBanner(fillFullscreen ? "已切换为拉伸全屏" : "已切换为原始比例")
        scheduleHUDHide()
    }

    private func enterFullscreen() {
        Haptics.light()
        isFullscreenLocked = false
        showLockHint = false
        showHUD = true
        onCameraContextChanged?(activeRow.id, true)
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            isFullscreen = true
        }
        AppOrientationDelegate.setOrientation(.landscape, rotateTo: .landscapeRight)
        scheduleHUDHide()
    }

    private func exitFullscreen() {
        Haptics.light()
        hudHideTask?.cancel()
        lockHintTask?.cancel()
        isFullscreenLocked = false
        showLockHint = false
        showCameraDrawer = false
        controller.setZoomScale(1.0, animated: false)
        AppOrientationDelegate.setOrientation(.portrait, rotateTo: .portrait)
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            isFullscreen = false
            showHUD = true
        }
        scheduleHUDHide()
    }

    private func exitFullscreenIfNeeded() {
        hudHideTask?.cancel()
        lockHintTask?.cancel()
        isFullscreenLocked = false
        showLockHint = false
        showCameraDrawer = false
        guard isFullscreen else { return }
        controller.setZoomScale(1.0, animated: false)
        AppOrientationDelegate.setOrientation(.portrait, rotateTo: .portrait)
        isFullscreen = false
    }

    private func exitAndDismiss() {
        exitFullscreenIfNeeded()
        reset()
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    private func resetZoom() {
        Haptics.light()
        controller.setZoomScale(1.0, animated: true)
    }

    private func cycleZoom() {
        Haptics.light()
        let current = controller.zoomScale
        if current < 1.8 {
            controller.setZoomScale(2.0, animated: true)
        } else if current < 2.8 {
            controller.setZoomScale(3.0, animated: true)
        } else if current < 3.8 {
            controller.setZoomScale(4.0, animated: true)
        } else {
            controller.setZoomScale(1.0, animated: true)
        }
    }

    private func commitReplaySeek(fraction: Double) {
        pendingJumpTask?.cancel()
        pendingJumpTask = nil
        pendingJumpTarget = nil
        pendingJumpAccumulated = 0
        let clamped = min(1, max(0, fraction))
        let targetDate = clampedReplayDate(start.addingTimeInterval(replaySpan * clamped))
        // Always seek Hikvision RTSP playback by requesting a fresh server stream from targetDate.
        // Client-side RTSP Range seeks are ignored/reverted by the gateway and snap the scrubber back.
        seekReplayByReload(to: targetDate)
    }

    private func jumpReplay(by seconds: Int32) {
        guard mode == .replay, start < end else { return }
        Haptics.selection()
        let baseDate = pendingJumpTarget ?? currentReplayDate
        let targetDate = clampedReplayDate(baseDate.addingTimeInterval(TimeInterval(seconds)))
        pendingJumpTarget = targetDate
        pendingJumpAccumulated += Int(seconds)
        let label = pendingJumpAccumulated >= 0
            ? "快进 \(pendingJumpAccumulated) 秒 · \(Self.clockFormat.string(from: targetDate))"
            : "快退 \(-pendingJumpAccumulated) 秒 · \(Self.clockFormat.string(from: targetDate))"
        showBanner(label)
        pendingJumpTask?.cancel()
        pendingJumpTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
            guard let finalTarget = pendingJumpTarget else { return }
            pendingJumpTarget = nil
            pendingJumpAccumulated = 0
            pendingJumpTask = nil
            seekReplayByReload(to: finalTarget)
        }
    }

    private func seekReplayByReload(to targetDate: Date) {
        guard mode == .replay, start < end else { return }
        let safeTarget = clampedReplayDate(targetDate)
        let profile = request?.profile ?? preferredProfile
        let savedRate = pendingReplayRate ?? rateBeforeLongPress ?? controller.rate
        rateBeforeLongPress = nil
        isLongPressBoosting = false
        pendingReplayRate = savedRate
        replayAnchor = safeTarget
        isSeekingReplay = true
        if !Self.isCameraUITest {
            transitionPoster = CameraThumbnailCache.shared.cachedImage(for: activeRow)
        }
        // Stop old VLC stream synchronously so no in-flight 500ms stats poll can overwrite the reset clock.
        controller.stopPlaybackImmediately()
        session = nil
        playing = false
        error = nil
        diagnostic = nil
        controller.resetForNewStream()
        showBanner("正在跳转至 " + Self.clockFormat.string(from: safeTarget))
        request = Request(mode: .replay, start: safeTarget, end: end, profile: profile, allowFallback: true)
    }

    private func takeSnapshot() {
        controller.captureSnapshot { result in
            switch result {
            case .success(let image):
                let snap = CapturedSnapshot(image: image, cameraTitle: activeRow.title, capturedAt: Date())
                saveImageToPhotoLibrary(snap)
            case .failure(let err):
                showBanner(err.localizedDescription)
            }
        }
    }

    private func saveImageToPhotoLibrary(_ snapshot: CapturedSnapshot) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                Task { @MainActor in
                    presentSnapshotCard(snapshot)
                    showBanner("无相册权限，仍可直接分享或报异常")
                }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAsset(from: snapshot.image)
            }) { success, err in
                Task { @MainActor in
                    if success {
                        Haptics.success()
                        presentSnapshotCard(snapshot)
                    } else {
                        presentSnapshotCard(snapshot)
                        showBanner(err?.localizedDescription ?? "相册保存失败，可直接分享")
                    }
                }
            }
        }
    }

    private func presentSnapshotCard(_ snapshot: CapturedSnapshot) {
        snapshotHideTask?.cancel()
        withAnimation(.spring(response: 0.30, dampingFraction: 0.85)) {
            recentSnapshot = snapshot
        }
        snapshotHideTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            dismissSnapshotCard()
        }
    }

    private func dismissSnapshotCard() {
        snapshotHideTask?.cancel()
        withAnimation(.easeInOut(duration: 0.20)) {
            recentSnapshot = nil
        }
    }

    private func showBanner(_ text: String) {
        bannerTask?.cancel()
        withAnimation(.easeInOut(duration: 0.18)) { statusBanner = text }
        bannerTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
            if statusBanner == text {
                withAnimation(.easeInOut(duration: 0.18)) { statusBanner = nil }
            }
        }
    }

    private func reset(keepPoster: Bool = false) {
        adjacentPrefetchTask?.cancel()
        hudHideTask?.cancel()
        thumbnailCaptureTask?.cancel()
        pendingJumpTask?.cancel()
        pendingJumpTask = nil
        pendingJumpTarget = nil
        pendingJumpAccumulated = 0
        rateBeforeLongPress = nil
        isLongPressBoosting = false
        if !keepPoster {
            transitionPoster = nil
        }
        UIApplication.shared.isIdleTimerDisabled = false
        controller.stopPlaybackImmediately()
        request = nil
        session = nil
        playing = false
        isSeekingReplay = false
        error = nil
        diagnostic = nil
        vlcLogs = ""
        copiedLogs = false
        isScrubbing = false
        pendingReplayRate = nil
        controller.resetForNewStream()
    }

    private func startPlayback(preserveReconnectCount: Bool = false, anchor: Date? = nil, poster: UIImage? = nil) {
        let savedRate = (mode == .replay && anchor != nil) ? (pendingReplayRate ?? controller.rate) : nil
        reset(keepPoster: poster != nil)
        if let poster, !Self.isCameraUITest {
            transitionPoster = poster
        }
        if !preserveReconnectCount { autoReconnectCount = 0 }
        if mode == .replay {
            let effectiveStart = anchor.map { clampedReplayDate($0) } ?? start
            replayAnchor = effectiveStart
            if let savedRate, abs(savedRate - 1.0) > 0.01 {
                pendingReplayRate = savedRate
            }
            CameraVLCLogStore.shared.reset()
            request = Request(mode: .replay, start: effectiveStart, end: end, profile: preferredProfile, allowFallback: true)
        } else {
            replayAnchor = start
            CameraVLCLogStore.shared.reset()
            request = Request(mode: .live, start: start, end: end, profile: preferredProfile, allowFallback: true)
        }
    }

    private func switchCamera(to target: GenericRow, isAutoTour: Bool = false) {
        guard target.id != activeRow.id else { return }
        if !isAutoTour {
            Haptics.selection()
            tourConsecutiveFailures = 0
            if let interval = tourIntervalSeconds {
                controller.telemetry.tourCountdown = interval
            }
        }
        CameraLiveURLPrefetcher.shared.prefetch(camera: target)
        let targetPoster = Self.isCameraUITest ? nil : CameraThumbnailCache.shared.cachedImage(for: target)
        reset(keepPoster: targetPoster != nil)
        transitionPoster = targetPoster
        prefetchedLiveURL = nil
        prefetchedLiveAt = nil
        lastStreamURL = nil
        currentRow = target
        onCameraContextChanged?(target.id, isFullscreen)
        isCurrentFavorite = CameraUserPreferences.isFavorite(target)
        showBanner(isAutoTour ? "轮巡切换：\(target.title)" : "切换至 \(target.title)")
        if isFullscreen { scheduleHUDHide() }
        if (mode == .live || (mode == .replay && start < end)) && !Self.isCameraUITest {
            startPlayback(poster: targetPoster)
        }
    }

    private func stepCamera(by delta: Int, isAutoTour: Bool = false) {
        guard canSwitchCameras, let idx = currentCameraIndex else { return }
        let nextIndex = (idx + delta + cameras.count) % cameras.count
        switchCamera(to: cameras[nextIndex], isAutoTour: isAutoTour)
    }

    private func externalVLCURL(for streamURL: URL) -> URL? {
        var components = URLComponents(string: "vlc-x-callback://x-callback-url/stream")
        components?.queryItems = [URLQueryItem(name: "url", value: streamURL.absoluteString)]
        return components?.url
    }

    private func prefetchLiveURL() async {
        let cameraID = Net.str(activeRow.raw, "cameraIndexCode")
        guard !cameraID.isEmpty else { return }
        let liveFallback = CameraStreamAddress.parse(Net.str(activeRow.raw, "url"))
        do {
            let response = try await Net.shared.queryJSON(
                "SIPAIIS_Visual/work/camera/getCameraPreview.do",
                ["indexCode": cameraID, "type": "hikvision", "previewType": "rtsp"]
            )
            try Task.checkCancellation()
            let address = try CameraStreamAddress.fromResponse(response, liveFallback: liveFallback)
            if CameraStreamAddress.isRTSP(address) {
                prefetchedLiveURL = address
                prefetchedLiveAt = Date()
            }
        } catch {
            // Silent prefetch; explicit play will fetch and display any real error.
        }
    }

    private func load(_ request: Request) async {
        let targetRow = activeRow
        let cameraID = Net.str(targetRow.raw, "cameraIndexCode")
        let liveFallback = request.mode == .live ? CameraStreamAddress.parse(Net.str(targetRow.raw, "url")) : nil
        do {
            let address: URL
            if request.mode == .live,
               let cached = prefetchedLiveURL,
               let cachedAt = prefetchedLiveAt,
               Date().timeIntervalSince(cachedAt) < 25 {
                prefetchedLiveURL = nil
                prefetchedLiveAt = nil
                address = cached
            } else if request.mode == .live,
                      let prefetched = await CameraLiveURLPrefetcher.shared.consume(cameraID: cameraID) {
                address = prefetched
            } else if cameraID.isEmpty {
                guard let liveFallback else { throw APIError.message("此摄像头缺少预览编号") }
                address = liveFallback
            } else {
                var fields = ["indexCode": cameraID, "type": "hikvision", "previewType": "rtsp"]
                let endpoint = request.mode == .live ? "getCameraPreview" : "getCameraBack"
                if request.mode == .replay {
                    fields["beginTime"] = Self.timestamp.string(from: request.start)
                    fields["endTime"] = Self.timestamp.string(from: request.end)
                    fields["recordLocation"] = "1"
                }
                let response = try await Net.shared.queryJSON("SIPAIIS_Visual/work/camera/\(endpoint).do", fields)
                address = try CameraStreamAddress.fromResponse(response, liveFallback: liveFallback)
            }
            try Task.checkCancellation()
            guard self.request == request else { return }
            guard CameraStreamAddress.isRTSP(address) else {
                throw APIError.message(CameraStreamAddress.incompatibleMessage(for: address))
            }
            lastStreamURL = address
            session = StreamSession(url: address, profile: request.profile, isLive: request.mode == .live, revision: request.revision)
        } catch {
            if !Task.isCancelled, self.request == request {
                self.isSeekingReplay = false
                self.transitionPoster = nil
                self.error = error.localizedDescription
                self.handleTourCameraFailure()
            }
        }
    }

    private static let timestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = DateRangeBar.zone
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    private static let clockFormat: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = DateRangeBar.zone
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private static let monthDayFormat: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = DateRangeBar.zone
        formatter.dateFormat = "M月d日"
        return formatter
    }()

    private static let monthDayWeekdayFormat: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = DateRangeBar.zone
        formatter.dateFormat = "M月d日 EEE"
        return formatter
    }()
}

enum CameraStreamAddress {
    static func isRTSP(_ url: URL) -> Bool {
        ["rtsp", "rtsps"].contains(url.scheme?.lowercased() ?? "")
    }

    static func incompatibleMessage(for url: URL) -> String {
        switch url.scheme?.lowercased() {
        case "hik", "hikvision", "priv", "private":
            return "后台返回厂商专用视频流，需要海康 iOS 播放 SDK，或由后台提供标准流。"
        case let scheme? where ["http", "https", "rtsp", "rtsps", "rtmp", "rtmps", "ws", "wss"].contains(scheme):
            return "后台返回 \(scheme.uppercased())，当前方案无法使用。"
        default:
            return "后台返回未知视频协议，当前方案无法使用。"
        }
    }

    static func parse(_ value: String) -> URL? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: value), let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    static func fromResponse(_ response: Any, liveFallback: URL?) throws -> URL {
        let envelope = Net.dict(response)
        let payloads: [Any?] = [envelope["result"], envelope["data"], response]
        for payload in payloads {
            if let jsonText = payload as? String {
                if let address = parse(jsonText) { return address }
                if let decoded = try? JSONSerialization.jsonObject(with: Data(jsonText.utf8)),
                   let address = parse(Net.str(Net.dict(decoded), "url")) { return address }
            }
            if let address = parse(Net.str(Net.dict(payload), "url")) { return address }
        }
        let code = Net.str(envelope, "code")
        if (code.isEmpty || code == "1"), let liveFallback,
           isRTSP(liveFallback) {
            return liveFallback
        }
        throw APIError.message(Net.message(response, fallback: "后台未返回可播放地址"))
    }
}

#if DEBUG
struct CameraPlaybackPreview: View {
    var body: some View {
        StackNavigation {
            List {
                NavigationLink("连接测试") {
                    CameraDetail(row: GenericRow.from(["name": "连接测试", "url": "rtsp://127.0.0.1:1/fixture"], index: 0))
                }
                NavigationLink("画面测试") {
                    CameraDetail(row: GenericRow.from(["name": "画面测试", "url": "rtsp://127.0.0.1:18554/patrol-fixture"], index: 1))
                }
            }
            .navigationTitle("测试摄像头")
        }
    }
}
#endif

private struct CameraStreamPlayer: UIViewRepresentable {
    let session: StreamSession?
    let controller: CameraPlaybackController
    let fillScreen: Bool
    let isFullscreen: Bool
    let isLocked: Bool
    let canSwipeCamera: Bool
    let canBoostReplay: Bool
    let onSingleTap: () -> Void
    let onDoubleTap: () -> Void
    let onSwipeCamera: (Int) -> Void
    let onBrightnessChange: (CGFloat, Bool) -> Void
    let onReplayBoostChange: (Bool) -> Void
    let onLiveStall: (UUID) -> Void
    let onPlayback: (UUID, String?, String?, String) -> Void

    @MainActor
    static func prewarm() {
        Coordinator.prewarmLibrary()
    }

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(controller: controller, onLiveStall: onLiveStall, onPlayback: onPlayback)
        controller.coordinator = coordinator
        return coordinator
    }

    func makeUIView(context: Context) -> PlaybackSurface {
        let surface = PlaybackSurface()
        surface.backgroundColor = .black
        surface.clipsToBounds = true
        surface.onReady = { [weak coordinator = context.coordinator] view in
            coordinator?.attachSurface(view)
        }
        surface.onSingleTap = onSingleTap
        surface.onDoubleTap = onDoubleTap
        surface.onSwipeCamera = onSwipeCamera
        surface.onBrightnessChange = onBrightnessChange
        surface.onReplayBoostChange = onReplayBoostChange
        surface.onZoomScaleChanged = { [weak controller] scale in
            Task { @MainActor in
                if let controller, abs(controller.zoomScale - scale) > 0.02 {
                    controller.zoomScale = scale
                }
            }
        }
        Task { @MainActor [weak controller] in
            controller?.surfaceMountCount += 1
        }
        return surface
    }

    func updateUIView(_ uiView: PlaybackSurface, context: Context) {
        controller.coordinator = context.coordinator
        uiView.onSingleTap = onSingleTap
        uiView.onDoubleTap = onDoubleTap
        uiView.onSwipeCamera = onSwipeCamera
        uiView.onBrightnessChange = onBrightnessChange
        uiView.onReplayBoostChange = onReplayBoostChange
        uiView.updateGestureState(
            isFullscreen: isFullscreen,
            isLocked: isLocked,
            canSwipeCamera: canSwipeCamera,
            canBoostReplay: canBoostReplay
        )
        context.coordinator.update(session: session, fillScreen: fillScreen, surface: uiView)
    }

    static func dismantleUIView(_ uiView: PlaybackSurface, coordinator: Coordinator) {
        uiView.onReady = nil
        uiView.onSingleTap = nil
        uiView.onDoubleTap = nil
        uiView.onSwipeCamera = nil
        uiView.onBrightnessChange = nil
        uiView.onReplayBoostChange = nil
        uiView.onZoomScaleChanged = nil
        coordinator.teardown()
    }

    final class PlaybackSurface: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        var onReady: ((PlaybackSurface) -> Void)?
        var onSingleTap: (() -> Void)?
        var onDoubleTap: (() -> Void)?
        var onSwipeCamera: ((Int) -> Void)?
        var onBrightnessChange: ((CGFloat, Bool) -> Void)?
        var onReplayBoostChange: ((Bool) -> Void)?
        var onZoomScaleChanged: ((CGFloat) -> Void)?

        let scrollView = UIScrollView()
        let zoomContainer = UIView()
        private var lastBoundsSize: CGSize = .zero
        private var singleTapRecognizer: UITapGestureRecognizer?
        private var doubleTapRecognizer: UITapGestureRecognizer?
        private var brightnessPanRecognizer: UIPanGestureRecognizer?
        private var swipeLeftRecognizer: UISwipeGestureRecognizer?
        private var swipeRightRecognizer: UISwipeGestureRecognizer?
        private var replayLongPressRecognizer: UILongPressGestureRecognizer?
        private var fillScreenEnabled = false
        private var isFullscreenMode = false
        private var isLocked = false
        private var canSwipeCamera = false
        private var canBoostReplay = false
        private var isBoostingReplay = false
        private var panStartBrightness: CGFloat = 0.5
        private var naturalVideoSize: CGSize = .zero

        private var activeScreen: UIScreen? {
            window?.windowScene?.screen
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            setupScrollView()
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            setupScrollView()
        }

        private func setupScrollView() {
            backgroundColor = .black
            clipsToBounds = true

            scrollView.delegate = self
            scrollView.minimumZoomScale = 1.0
            scrollView.maximumZoomScale = 4.0
            scrollView.bouncesZoom = true
            scrollView.showsHorizontalScrollIndicator = false
            scrollView.showsVerticalScrollIndicator = false
            scrollView.contentInsetAdjustmentBehavior = .never
            scrollView.backgroundColor = .black
            scrollView.isScrollEnabled = false
            addSubview(scrollView)

            // Keep visual container non-interactive so VLC's OpenGL view can never swallow taps/pinches.
            zoomContainer.backgroundColor = .black
            zoomContainer.clipsToBounds = true
            zoomContainer.isUserInteractionEnabled = false
            scrollView.addSubview(zoomContainer)

            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
            doubleTap.numberOfTapsRequired = 2
            doubleTap.cancelsTouchesInView = false
            doubleTap.delegate = self
            scrollView.addGestureRecognizer(doubleTap)
            doubleTapRecognizer = doubleTap

            let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
            singleTap.numberOfTapsRequired = 1
            singleTap.cancelsTouchesInView = false
            singleTap.require(toFail: doubleTap)
            singleTap.delegate = self
            scrollView.addGestureRecognizer(singleTap)
            singleTapRecognizer = singleTap

            let brightnessPan = UIPanGestureRecognizer(target: self, action: #selector(handleBrightnessPan(_:)))
            brightnessPan.maximumNumberOfTouches = 1
            brightnessPan.cancelsTouchesInView = false
            brightnessPan.delegate = self
            scrollView.addGestureRecognizer(brightnessPan)
            brightnessPanRecognizer = brightnessPan

            let swipeLeft = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipeLeft))
            swipeLeft.direction = .left
            swipeLeft.numberOfTouchesRequired = 1
            swipeLeft.cancelsTouchesInView = false
            swipeLeft.delegate = self
            scrollView.addGestureRecognizer(swipeLeft)
            swipeLeftRecognizer = swipeLeft

            let swipeRight = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipeRight))
            swipeRight.direction = .right
            swipeRight.numberOfTouchesRequired = 1
            swipeRight.cancelsTouchesInView = false
            swipeRight.delegate = self
            scrollView.addGestureRecognizer(swipeRight)
            swipeRightRecognizer = swipeRight

            let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleReplayLongPress(_:)))
            longPress.minimumPressDuration = 0.40
            longPress.allowableMovement = 18
            longPress.cancelsTouchesInView = false
            longPress.delegate = self
            scrollView.addGestureRecognizer(longPress)
            replayLongPressRecognizer = longPress
        }

        func updateGestureState(isFullscreen: Bool, isLocked: Bool, canSwipeCamera: Bool, canBoostReplay: Bool) {
            let needsBoostCancel = isBoostingReplay && (!canBoostReplay || isLocked)
            self.isFullscreenMode = isFullscreen
            self.canSwipeCamera = canSwipeCamera
            self.canBoostReplay = canBoostReplay
            self.isLocked = isLocked

            doubleTapRecognizer?.isEnabled = !isLocked
            brightnessPanRecognizer?.isEnabled = isFullscreen && !isLocked
            swipeLeftRecognizer?.isEnabled = isFullscreen && !isLocked && canSwipeCamera
            swipeRightRecognizer?.isEnabled = isFullscreen && !isLocked && canSwipeCamera
            replayLongPressRecognizer?.isEnabled = canBoostReplay && !isLocked
            scrollView.pinchGestureRecognizer?.isEnabled = !isLocked
            scrollView.isScrollEnabled = !isLocked && scrollView.zoomScale > 1.01

            if needsBoostCancel {
                isBoostingReplay = false
                DispatchQueue.main.async { [weak self] in
                    self?.onReplayBoostChange?(false)
                }
            }
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === brightnessPanRecognizer {
                guard isFullscreenMode && !isLocked && scrollView.zoomScale <= 1.02,
                      bounds.width > 120, bounds.height > 120 else { return false }
                let loc = gestureRecognizer.location(in: self)
                guard loc.x < bounds.width * 0.42,
                      loc.y > 48, loc.y < bounds.height - 96 else { return false }
                let vel = brightnessPanRecognizer?.velocity(in: self) ?? .zero
                return abs(vel.y) > abs(vel.x) * 1.35
            }
            if gestureRecognizer === swipeLeftRecognizer || gestureRecognizer === swipeRightRecognizer {
                guard isFullscreenMode && !isLocked && canSwipeCamera && scrollView.zoomScale <= 1.02,
                      bounds.width > 120, bounds.height > 100 else { return false }
                let loc = gestureRecognizer.location(in: self)
                return loc.x > 36 && loc.x < bounds.width - 36 && loc.y > 48 && loc.y < bounds.height - 96
            }
            if gestureRecognizer === replayLongPressRecognizer {
                guard canBoostReplay && !isLocked && scrollView.zoomScale <= 1.02,
                      bounds.height > 80 else { return false }
                let loc = gestureRecognizer.location(in: self)
                return loc.y > 38 && loc.y < bounds.height - 52
            }
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            false
        }

        @objc private func handleBrightnessPan(_ recognizer: UIPanGestureRecognizer) {
            guard let screen = activeScreen else { return }
            switch recognizer.state {
            case .began:
                panStartBrightness = screen.brightness
                onBrightnessChange?(panStartBrightness, true)
            case .changed:
                let dy = recognizer.translation(in: self).y
                let travel = max(160, bounds.height * 0.62)
                let next = min(1.0, max(0.05, panStartBrightness - dy / travel))
                screen.brightness = next
                onBrightnessChange?(next, true)
            case .ended, .cancelled, .failed:
                onBrightnessChange?(screen.brightness, false)
            default:
                break
            }
        }

        @objc private func handleSwipeLeft() {
            onSwipeCamera?(1)
        }

        @objc private func handleSwipeRight() {
            onSwipeCamera?(-1)
        }

        @objc private func handleReplayLongPress(_ recognizer: UILongPressGestureRecognizer) {
            switch recognizer.state {
            case .began:
                guard canBoostReplay, !isLocked else { return }
                isBoostingReplay = true
                onReplayBoostChange?(true)
            case .ended, .cancelled, .failed:
                if isBoostingReplay {
                    isBoostingReplay = false
                    onReplayBoostChange?(false)
                }
            default:
                break
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if bounds.size != lastBoundsSize && !bounds.isEmpty {
                lastBoundsSize = bounds.size
                scrollView.frame = bounds
                if scrollView.zoomScale != 1.0 {
                    scrollView.setZoomScale(1.0, animated: false)
                    onZoomScaleChanged?(1.0)
                }
                zoomContainer.transform = .identity
                zoomContainer.frame = bounds
                updateVideoStretchTransform()
                scrollView.contentSize = bounds.size
                scrollView.contentOffset = .zero
                scrollView.isScrollEnabled = false
            }
            guard window != nil, !bounds.isEmpty, let onReady else { return }
            self.onReady = nil
            onReady(self)
        }

        func resetNaturalVideoSize() {
            naturalVideoSize = .zero
        }

        func setFillScreen(_ enabled: Bool, videoSize: CGSize) {
            let sizeChanged = videoSize.width > 1 && videoSize.height > 1 && videoSize != naturalVideoSize
            if sizeChanged { naturalVideoSize = videoSize }
            let fillChanged = fillScreenEnabled != enabled
            fillScreenEnabled = enabled
            if fillChanged || sizeChanged {
                updateVideoStretchTransform()
            }
        }

        /// GPU-level stretch on renderView so entering/exiting fullscreen or toggling stretch is 0ms with zero VLC vout reset.
        func updateVideoStretchTransform() {
            let containerSize = zoomContainer.bounds.size
            guard containerSize.width > 1, containerSize.height > 1 else { return }
            let containerAspect = containerSize.width / containerSize.height
            let videoAspect: CGFloat = (naturalVideoSize.width > 1 && naturalVideoSize.height > 1)
                ? (naturalVideoSize.width / naturalVideoSize.height)
                : (16.0 / 9.0)
            let stretchTransform: CGAffineTransform
            if fillScreenEnabled {
                if containerAspect > videoAspect * 1.01 {
                    stretchTransform = CGAffineTransform(scaleX: min(2.0, containerAspect / videoAspect), y: 1.0)
                } else if videoAspect > containerAspect * 1.01 {
                    stretchTransform = CGAffineTransform(scaleX: 1.0, y: min(2.0, videoAspect / containerAspect))
                } else {
                    stretchTransform = .identity
                }
            } else {
                stretchTransform = .identity
            }
            let center = CGPoint(x: containerSize.width * 0.5, y: containerSize.height * 0.5)
            for subview in zoomContainer.subviews {
                subview.transform = .identity
                subview.bounds = CGRect(origin: .zero, size: containerSize)
                subview.center = center
                for glView in subview.subviews {
                    glView.frame = subview.bounds
                    glView.setNeedsLayout()
                }
                subview.layoutIfNeeded()
                subview.transform = stretchTransform
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { setNeedsLayout() }
        }

        func setZoom(_ scale: CGFloat, animated: Bool) {
            let clamped = min(scrollView.maximumZoomScale, max(scrollView.minimumZoomScale, scale))
            scrollView.setZoomScale(clamped, animated: animated)
            scrollView.isScrollEnabled = clamped > 1.01
            onZoomScaleChanged?(clamped)
        }

        @objc private func handleSingleTap() {
            onSingleTap?()
        }

        @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            if scrollView.zoomScale > 1.05 {
                setZoom(1.0, animated: true)
            } else {
                let targetScale: CGFloat = 2.5
                let point = recognizer.location(in: zoomContainer)
                let size = CGSize(
                    width: scrollView.bounds.width / targetScale,
                    height: scrollView.bounds.height / targetScale
                )
                let origin = CGPoint(x: point.x - size.width / 2, y: point.y - size.height / 2)
                scrollView.zoom(to: CGRect(origin: origin, size: size), animated: true)
                scrollView.isScrollEnabled = true
                onZoomScaleChanged?(targetScale)
            }
            onDoubleTap?()
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            zoomContainer
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            scrollView.isScrollEnabled = scrollView.zoomScale > 1.01
            let offsetX = max((scrollView.bounds.width - scrollView.contentSize.width) * 0.5, 0)
            let offsetY = max((scrollView.bounds.height - scrollView.contentSize.height) * 0.5, 0)
            zoomContainer.center = CGPoint(
                x: scrollView.contentSize.width * 0.5 + offsetX,
                y: scrollView.contentSize.height * 0.5 + offsetY
            )
        }

        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            scrollView.isScrollEnabled = scale > 1.01
            onZoomScaleChanged?(scale)
        }
    }

    /// Thread-safe stop flag so background polling never touches `VLCMediaPlayer` once stopping begins.
    private final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false

        var isStopped: Bool {
            lock.lock()
            defer { lock.unlock() }
            return stopped
        }

        func markStopped() {
            lock.lock()
            stopped = true
            lock.unlock()
        }
    }

    @MainActor
    final class Coordinator: NSObject, VLCMediaPlayerDelegate {
        private static let setupQueue = DispatchQueue(label: "com.patrol.checkin.camera-player.setup", qos: .userInitiated)
        private static let stopQueue = DispatchQueue(label: "com.patrol.checkin.camera-player.stop", qos: .userInitiated, attributes: .concurrent)

        private weak var controller: CameraPlaybackController?
        private let onLiveStall: (UUID) -> Void
        private let onPlayback: (UUID, String?, String?, String) -> Void
        private weak var containerSurface: PlaybackSurface?
        private var surfaceReady = false
        private var currentSession: StreamSession?

        private var activeRevision: UUID?
        private var activePlayer: VLCMediaPlayer?
        private var activeRenderView: UIView?
        private var activeStopFlag: StopFlag?
        private var activeQueue: DispatchQueue?
        private var timeoutTask: Task<Void, Never>?
        private var pictureConfirmed = false
        private var receivedBytes = 0
        private var decodedFrames = 0
        private var trackCount = 0
        private var lastState: VLCMediaPlayerState?
        private var fillScreen = false
        private var naturalVideoSize: CGSize = .zero
        private var lastMetricBytes = 0
        private var lastMetricDate: Date?
        private var lastWatchdogFrames = 0
        private var stallTicks = 0
        private var stallNotified = false
        private var replayLastTimeMs: Int32?
        private var replayLastTickDate: Date?
        private var replayAccumulatedSeconds: Double = 0
        private var replayLastDecodedFrames = 0
        private var replayStallTicks = 0

        init(controller: CameraPlaybackController,
             onLiveStall: @escaping (UUID) -> Void,
             onPlayback: @escaping (UUID, String?, String?, String) -> Void) {
            self.controller = controller
            self.onLiveStall = onLiveStall
            self.onPlayback = onPlayback
        }

        func attachSurface(_ view: PlaybackSurface) {
            containerSurface = view
            surfaceReady = true
            view.setFillScreen(fillScreen, videoSize: naturalVideoSize)
            if let session = currentSession, activeRevision != session.revision {
                start(session)
            }
        }

        func update(session: StreamSession?, fillScreen: Bool, surface: PlaybackSurface) {
            containerSurface = surface
            if surface.window != nil && !surface.bounds.isEmpty {
                surfaceReady = true
            }
            self.fillScreen = fillScreen
            surface.setFillScreen(fillScreen, videoSize: naturalVideoSize)
            if session != currentSession {
                currentSession = session
                stopActivePlayback()
                if let session, surfaceReady {
                    start(session)
                }
            }
        }

        func teardown() {
            currentSession = nil
            stopActivePlayback()
            containerSurface = nil
            surfaceReady = false
        }

        func setZoomScale(_ scale: CGFloat, animated: Bool) {
            containerSurface?.setZoom(scale, animated: animated)
        }

        func setPaused(_ paused: Bool) {
            guard let player = activePlayer, let queue = activeQueue, let stopFlag = activeStopFlag else { return }
            queue.async {
                guard !stopFlag.isStopped else { return }
                if paused { player.pause() } else { player.play() }
            }
        }

        func setMuted(_ muted: Bool) {
            guard let player = activePlayer, let queue = activeQueue, let stopFlag = activeStopFlag else { return }
            queue.async {
                guard !stopFlag.isStopped else { return }
                player.audio?.isMuted = muted
            }
        }

        func setRate(_ rate: Float) {
            guard let player = activePlayer, let queue = activeQueue, let stopFlag = activeStopFlag else { return }
            queue.async {
                guard !stopFlag.isStopped else { return }
                player.rate = rate
            }
        }

        func captureSnapshot(completion: @escaping (Result<UIImage, Error>) -> Void) {
            guard let player = activePlayer, let queue = activeQueue, let stopFlag = activeStopFlag else {
                completion(.failure(APIError.message("当前未在播放画面")))
                return
            }
            let renderView = activeRenderView
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("camera-snap-\(UUID().uuidString).png")
            queue.async {
                guard !stopFlag.isStopped else {
                    DispatchQueue.main.async { completion(.failure(APIError.message("播放已停止"))) }
                    return
                }
                player.saveVideoSnapshot(at: tempURL.path, withWidth: 0, andHeight: 0)
                queue.asyncAfter(deadline: .now() + .milliseconds(220)) {
                    let vlcImage = UIImage(contentsOfFile: tempURL.path)
                    try? FileManager.default.removeItem(at: tempURL)
                    DispatchQueue.main.async {
                        if let vlcImage {
                            completion(.success(vlcImage))
                            return
                        }
                        if let view = renderView, !view.bounds.isEmpty {
                            let renderer = UIGraphicsImageRenderer(bounds: view.bounds)
                            let fallback = renderer.image { _ in
                                view.drawHierarchy(in: view.bounds, afterScreenUpdates: false)
                            }
                            completion(.success(fallback))
                        } else {
                            completion(.failure(APIError.message("截图失败，请稍后重试")))
                        }
                    }
                }
            }
        }

        func captureLightweightThumbnail(completion: @escaping (UIImage?) -> Void) {
            guard pictureConfirmed, let player = activePlayer, let queue = activeQueue, let stopFlag = activeStopFlag else {
                completion(nil)
                return
            }
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("camera-thumb-\(UUID().uuidString).png")
            queue.async {
                guard !stopFlag.isStopped else {
                    DispatchQueue.main.async { completion(nil) }
                    return
                }
                player.saveVideoSnapshot(at: tempURL.path, withWidth: 320, andHeight: 180)
                queue.asyncAfter(deadline: .now() + .milliseconds(220)) {
                    let img = UIImage(contentsOfFile: tempURL.path)
                    try? FileManager.default.removeItem(at: tempURL)
                    DispatchQueue.main.async {
                        completion(img)
                    }
                }
            }
        }

        static func prewarmLibrary() {
            setupQueue.async {
                CameraVLCLogStore.shared.installIfNeeded()
                _ = VLCLibrary.shared()
            }
        }

        private func start(_ session: StreamSession) {
            guard let surface = containerSurface else { return }
            stopActivePlayback()

            let revision = session.revision
            activeRevision = revision
            pictureConfirmed = false
            receivedBytes = 0
            decodedFrames = 0
            trackCount = 0
            lastState = nil

            surface.setZoom(1.0, animated: false)
            let container = surface.zoomContainer
            let renderView = UIView(frame: container.bounds)
            renderView.backgroundColor = .black
            renderView.isUserInteractionEnabled = false
            renderView.autoresizingMask = []
            container.addSubview(renderView)
            activeRenderView = renderView
            naturalVideoSize = .zero
            lastMetricBytes = 0
            lastMetricDate = nil
            lastWatchdogFrames = 0
            stallTicks = 0
            stallNotified = false
            replayLastTimeMs = nil
            replayLastTickDate = nil
            replayAccumulatedSeconds = 0
            replayLastDecodedFrames = 0
            replayStallTicks = 0
            surface.resetNaturalVideoSize()
            surface.updateVideoStretchTransform()

            let stopFlag = StopFlag()
            activeStopFlag = stopFlag
            let playerQueue = DispatchQueue(label: "com.patrol.checkin.camera-player.run.\(revision.uuidString.prefix(8))", qos: .userInitiated)
            activeQueue = playerQueue

            Self.setupQueue.async {
                CameraVLCLogStore.shared.installIfNeeded()
                let player = VLCMediaPlayer()
                let media = VLCMedia(url: session.url)
                media.addOption(":rtsp-tcp")
                media.addOption(":no-rtsp-mcast")
                media.addOption(":network-caching=\(session.isLive ? 200 : 500)")
                media.addOption(":rtsp-frame-buffer-size=1000000")
                if session.isLive {
                    media.addOption(":live-caching=200")
                    media.addOption(":drop-late-frames")
                    media.addOption(":skip-frames")
                    media.addOption(":clock-jitter=0")
                    media.addOption(":clock-synchro=0")
                }
                if session.profile == .rtspTCPSoftware {
                    media.addOption(":avcodec-hw=none")
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.activeRevision == revision, !stopFlag.isStopped else {
                        NotificationCenter.default.removeObserver(player)
                        playerQueue.async { withExtendedLifetime(player) {} }
                        return
                    }
                    self.activePlayer = player
                    player.drawable = renderView
                    player.media = media
                    player.delegate = self
                    playerQueue.async {
                        guard !stopFlag.isStopped else { return }
                        player.play()
                    }
                    self.scheduleStatsPoll(player: player, media: media, queue: playerQueue, stopFlag: stopFlag, revision: revision)
                }
            }

            let timeoutSeconds: UInt64 = session.profile == .rtspTCPSoftware ? 18 : 15
            timeoutTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000) } catch { return }
                guard let self, self.activeRevision == revision else { return }
                self.failPlayback(revision: revision, message: self.playbackFailure)
            }
        }

        private static func formatResolution(_ size: CGSize) -> String {
            let h = Int(round(min(size.width, size.height)))
            let w = Int(round(max(size.width, size.height)))
            guard h > 100 && w > 100 else { return "" }
            if h >= 2100 { return "4K" }
            if h >= 1400 { return "2K" }
            if h >= 1000 { return "1080P" }
            if h >= 700 { return "720P" }
            if h >= 460 { return "480P" }
            return "\(w)×\(h)"
        }

        private static func formatBitrate(bytesPerSecond: Double) -> String {
            guard bytesPerSecond >= 512 else { return "" }
            let kb = bytesPerSecond / 1024.0
            if kb >= 1024 {
                return String(format: "%.1f MB/s", kb / 1024.0)
            }
            return "\(Int(round(kb))) KB/s"
        }

        private func scheduleStatsPoll(player: VLCMediaPlayer, media: VLCMedia, queue: DispatchQueue, stopFlag: StopFlag, revision: UUID) {
            let interval: DispatchTimeInterval
            if !pictureConfirmed {
                interval = .milliseconds(40)
            } else if currentSession?.isLive == true {
                interval = .seconds(2)
            } else {
                interval = .milliseconds(500)
            }
            queue.asyncAfter(deadline: .now() + interval) { [weak self] in
                guard !stopFlag.isStopped else { return }
                let stats = media.statistics
                let received = max(Int(stats.readBytes), Int(stats.demuxReadBytes))
                let decoded = Int(stats.decodedVideo)
                let displayed = stats.displayedPictures > 0
                let hasVideoOut = player.hasVideoOut
                let videoSize = hasVideoOut ? player.videoSize : .zero
                let tracks = media.tracksInformation.count
                let pictureReady = displayed || (hasVideoOut && videoSize.width > 0 && videoSize.height > 0)
                let timeMs = player.time.intValue
                let currentRate = player.rate
                let paused = player.state == .paused
                let now = Date()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.activeRevision == revision, !stopFlag.isStopped else { return }
                    self.receivedBytes = max(self.receivedBytes, received)
                    self.decodedFrames = max(self.decodedFrames, decoded)
                    self.trackCount = max(self.trackCount, tracks)
                    if videoSize.width > 1 && videoSize.height > 1 && self.naturalVideoSize != videoSize {
                        self.naturalVideoSize = videoSize
                        self.containerSurface?.setFillScreen(self.fillScreen, videoSize: videoSize)
                        let res = Self.formatResolution(videoSize)
                        if let ctrl = self.controller, ctrl.telemetry.videoResolutionText != res {
                            ctrl.telemetry.videoResolutionText = res
                        }
                    }
                    if pictureReady && !self.pictureConfirmed {
                        self.pictureConfirmed = true
                        self.timeoutTask?.cancel()
                        self.timeoutTask = nil
                        self.lastMetricBytes = self.receivedBytes
                        self.lastMetricDate = now
                        self.lastWatchdogFrames = self.decodedFrames
                        self.stallTicks = 0
                        self.replayLastTimeMs = timeMs > 0 ? timeMs : nil
                        self.replayLastTickDate = now
                        self.replayAccumulatedSeconds = 0
                        self.replayLastDecodedFrames = self.decodedFrames
                        self.replayStallTicks = 0
                        CameraVLCLogStore.shared.setCapturing(false)
                        self.containerSurface?.setFillScreen(self.fillScreen, videoSize: self.naturalVideoSize)
                        self.onPlayback(revision, nil, nil, "")
                    }
                    if self.pictureConfirmed, let ctrl = self.controller {
                        if ctrl.isPaused != paused { ctrl.isPaused = paused }
                        if self.currentSession?.isLive == false {
                            let prevTick = self.replayLastTickDate ?? now
                            let wallDt = max(0, min(2.0, now.timeIntervalSince(prevTick)))
                            self.replayLastTickDate = now

                            if paused {
                                self.replayStallTicks = 0
                                self.replayLastDecodedFrames = self.decodedFrames
                                if timeMs > 0 { self.replayLastTimeMs = timeMs }
                            } else {
                                let isBufferingStall: Bool
                                if self.decodedFrames > 0 {
                                    if self.decodedFrames > self.replayLastDecodedFrames {
                                        self.replayLastDecodedFrames = self.decodedFrames
                                        self.replayStallTicks = 0
                                    } else {
                                        self.replayStallTicks += 1
                                    }
                                    isBufferingStall = self.replayStallTicks >= 3
                                } else {
                                    self.replayStallTicks = 0
                                    isBufferingStall = false
                                }

                                if !isBufferingStall {
                                    let effectiveRate = Double(max(0.25, currentRate > 0 ? currentRate : ctrl.rate))
                                    let wallStep = wallDt * effectiveRate
                                    let step: Double
                                    if let prevMs = self.replayLastTimeMs, timeMs > prevMs {
                                        let ptsStep = Double(timeMs - prevMs) / 1000.0
                                        if ptsStep >= 0.05 && ptsStep <= max(2.5, wallStep * 2.2) {
                                            step = ptsStep
                                        } else {
                                            step = wallStep
                                        }
                                    } else {
                                        step = wallStep
                                    }
                                    self.replayAccumulatedSeconds += step
                                    if abs(ctrl.telemetry.replayElapsedSeconds - self.replayAccumulatedSeconds) >= 0.2 {
                                        ctrl.telemetry.replayElapsedSeconds = self.replayAccumulatedSeconds
                                    }
                                }
                                if timeMs > 0 { self.replayLastTimeMs = timeMs }
                            }
                        } else {
                            // Lightweight 2s live bitrate + silent-stall watchdog
                            if let prevDate = self.lastMetricDate {
                                let dt = now.timeIntervalSince(prevDate)
                                if dt >= 1.2 {
                                    let delta = max(0, self.receivedBytes - self.lastMetricBytes)
                                    let rateText = paused ? "" : Self.formatBitrate(bytesPerSecond: Double(delta) / dt)
                                    if ctrl.telemetry.bitrateText != rateText { ctrl.telemetry.bitrateText = rateText }
                                    self.lastMetricBytes = self.receivedBytes
                                    self.lastMetricDate = now
                                }
                            } else {
                                self.lastMetricBytes = self.receivedBytes
                                self.lastMetricDate = now
                            }
                            if !paused && self.decodedFrames > 0 {
                                if self.decodedFrames == self.lastWatchdogFrames {
                                    self.stallTicks += 1
                                    if self.stallTicks >= 4 && !self.stallNotified {
                                        self.stallNotified = true
                                        self.onLiveStall(revision)
                                        return
                                    }
                                } else {
                                    self.lastWatchdogFrames = self.decodedFrames
                                    self.stallTicks = 0
                                }
                            } else {
                                self.stallTicks = 0
                            }
                        }
                    }
                    self.scheduleStatsPoll(player: player, media: media, queue: queue, stopFlag: stopFlag, revision: revision)
                }
            }
        }

        private static func removeObserversRecursively(from view: UIView) {
            NotificationCenter.default.removeObserver(view)
            for subview in view.subviews {
                removeObserversRecursively(from: subview)
            }
        }

        func stopActivePlayback() {
            timeoutTask?.cancel()
            timeoutTask = nil
            activeRevision = nil
            pictureConfirmed = false
            replayLastTimeMs = nil
            replayLastTickDate = nil
            replayAccumulatedSeconds = 0
            replayLastDecodedFrames = 0
            replayStallTicks = 0
            activeStopFlag?.markStopped()
            activeStopFlag = nil

            let stoppingPlayer = activePlayer
            let renderView = activeRenderView
            let teardownQueue = activeQueue ?? Self.stopQueue
            activePlayer = nil
            activeRenderView = nil
            activeQueue = nil

            // Detach delegate, NotificationCenter observers (including VLCOpenGLES2VideoView subviews),
            // and superview BEFORE stopping on teardownQueue so UIKit layout/window/lifecycle callbacks
            // on the main thread can never AB-BA deadlock with libvlc's vout teardown.
            if let stoppingPlayer {
                stoppingPlayer.delegate = nil
                NotificationCenter.default.removeObserver(stoppingPlayer)
            }
            if let renderView {
                Self.removeObserversRecursively(from: renderView)
                renderView.isHidden = true
                renderView.removeFromSuperview()
            }

            if let stoppingPlayer {
                teardownQueue.async {
                    stoppingPlayer.stop()
                    withExtendedLifetime(stoppingPlayer) {}
                    if let renderView {
                        DispatchQueue.main.async {
                            withExtendedLifetime(renderView) {}
                        }
                    }
                }
            }
        }

        private func failPlayback(revision: UUID, message: String) {
            guard activeRevision == revision else { return }
            let detail = diagnosticSummary
            let logs = CameraVLCLogStore.shared.recentSummary()
            stopActivePlayback()
            onPlayback(revision, message, detail, logs)
        }

        private var playbackFailure: String {
            if decodedFrames > 0 { return "已解码 \(decodedFrames) 帧，但画面输出失败。" }
            if receivedBytes > 0 { return "已收到 \(receivedBytes) 字节，但未解码出画面。" }
            return "内置播放器未收到视频数据。"
        }

        private var diagnosticSummary: String {
            let profile = currentSession?.profile == .rtspTCPHardware ? "TCP自动" : "TCP软解"
            return "\(profile) · 状态：\(Self.stateLabel(lastState)) · 轨道 \(trackCount) · 收包 \(receivedBytes) B · 解码 \(decodedFrames) 帧"
        }

        private static func stateLabel(_ state: VLCMediaPlayerState?) -> String {
            guard let state else { return "idle" }
            switch state {
            case .stopped: return "stopped"
            case .opening: return "opening"
            case .buffering: return "buffering"
            case .ended: return "ended"
            case .error: return "error"
            case .playing: return "playing"
            case .paused: return "paused"
            case .esAdded: return "esAdded"
            @unknown default: return "unknown"
            }
        }

        nonisolated func mediaPlayerStateChanged(_ notification: Notification) {
            guard let changedPlayer = notification.object as? VLCMediaPlayer else { return }
            let state = changedPlayer.state
            let playerID = ObjectIdentifier(changedPlayer)
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      let revision = self.activeRevision,
                      let player = self.activePlayer,
                      ObjectIdentifier(player) == playerID else { return }
                self.lastState = state
                switch state {
                case .error:
                    self.failPlayback(revision: revision, message: self.playbackFailure)
                case .ended:
                    let endedMsg = (self.currentSession?.isLive == false)
                        ? "录像回放已结束，可拖动进度条或重新查询。"
                        : "视频流已结束，点击画面重新连接。"
                    self.failPlayback(revision: revision, message: endedMsg)
                case .stopped:
                    self.failPlayback(revision: revision, message: "播放已停止，请重新连接。")
                default:
                    break
                }
            }
        }
    }
}

private struct CameraShareSheet: UIViewControllerRepresentable {
    let image: UIImage

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [image], applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.permittedArrowDirections = []
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - 掌上中控室：2×2 四路监控同屏墙

private enum QuadSlotStatus: Equatable {
    case empty
    case connecting
    case playing(resolution: String, bitrate: String)
    case failed(String)

    var isPlaying: Bool {
        if case .playing = self { return true }
        return false
    }
}

private struct QuadCameraWallScreen: View {
    let unitID: String
    let cameras: [GenericRow]
    let onOpenDetail: (GenericRow) -> Void
    let onClose: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var slots: [GenericRow?] = [nil, nil, nil, nil]
    @State private var statuses: [QuadSlotStatus] = [.empty, .empty, .empty, .empty]
    @State private var slotRevisions: [UUID] = [UUID(), UUID(), UUID(), UUID()]
    @State private var selectedSlot = 0
    @State private var expandedSlot: Int? = nil
    @State private var unmutedSlot: Int? = nil
    @State private var isLandscape = true
    @State private var fillStretch = true
    @State private var wallDismissing = false
    @State private var pickingSlot: Int? = nil
    @State private var pickerQuery = ""

    private var onlineCount: Int {
        statuses.filter(\.isPlaying).count
    }

    private var activeSlotCount: Int {
        slots.compactMap { $0 }.count
    }

    private var filteredPickerCameras: [GenericRow] {
        let q = pickerQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = q.isEmpty ? cameras : cameras.filter { $0.title.localizedCaseInsensitiveContains(q) }
        let online = base.filter { VideoCatalogScreen.resolveOnlineState($0) != false }
        let offline = base.filter { VideoCatalogScreen.resolveOnlineState($0) == false }
        return online + offline
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            GeometryReader { geo in
                let wideLayout = geo.size.width > geo.size.height
                let headerH: CGFloat = wideLayout ? 42 : 48
                let gridW = max(1, geo.size.width)
                let gridH = max(1, geo.size.height - headerH)
                let gap: CGFloat = 2
                let cellW = max(1, floor((gridW - gap) / 2))
                let cellH = max(1, floor((gridH - gap) / 2))

                VStack(spacing: 0) {
                    wallHeader(wideLayout: wideLayout)
                        .frame(width: gridW, height: headerH)

                    if let expanded = expandedSlot, slots.indices.contains(expanded) {
                        slotTile(index: expanded, wideLayout: wideLayout, tileWidth: gridW, tileHeight: gridH)
                    } else {
                        VStack(spacing: gap) {
                            HStack(spacing: gap) {
                                slotTile(index: 0, wideLayout: wideLayout, tileWidth: cellW, tileHeight: cellH)
                                slotTile(index: 1, wideLayout: wideLayout, tileWidth: cellW, tileHeight: cellH)
                            }
                            HStack(spacing: gap) {
                                slotTile(index: 2, wideLayout: wideLayout, tileWidth: cellW, tileHeight: cellH)
                                slotTile(index: 3, wideLayout: wideLayout, tileWidth: cellW, tileHeight: cellH)
                            }
                        }
                        .frame(width: gridW, height: gridH)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            }
        }
        .environment(\.colorScheme, .dark)
        .statusBar(hidden: isLandscape)
        .onAppear {
            FloatingCameraPIPManager.shared.dismiss()
            CameraVLCLogStore.shared.setCapturing(false)
            if isLandscape {
                AppOrientationDelegate.setOrientation(.landscape, rotateTo: .landscapeRight)
            }
            initializeSlots()
        }
        .onDisappear {
            wallDismissing = true
            CameraVLCLogStore.shared.setCapturing(true)
            AppOrientationDelegate.setOrientation(.portrait, rotateTo: .portrait)
        }
        .sheet(isPresented: Binding(
            get: { pickingSlot != nil },
            set: { if !$0 { pickingSlot = nil; pickerQuery = "" } }
        )) {
            if let slotIndex = pickingSlot {
                cameraPickerSheet(for: slotIndex)
            }
        }
    }

    private func wallHeader(wideLayout: Bool) -> some View {
        AdaptiveGlassContainer(spacing: wideLayout ? 8 : 5) {
            HStack(spacing: wideLayout ? 8 : 5) {
                Button {
                    closeWall()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                        Text("退出")
                            .font(.caption.weight(.semibold))
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, wideLayout ? 11 : 9)
                    .padding(.vertical, 6)
                    .liquidGlassMedia(in: Capsule(), tint: Color.black.opacity(0.28), interactive: true)
                }
                .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))

                HStack(spacing: 5) {
                    Circle()
                        .fill(onlineCount > 0 ? Color.green : Color.orange)
                        .frame(width: 7, height: 7)
                    Text(wideLayout
                         ? "监控墙 · \(onlineCount)/\(max(1, activeSlotCount)) 在线"
                         : "\(onlineCount)/\(max(1, activeSlotCount))")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, wideLayout ? 10 : 8)
                .padding(.vertical, 6)
                .liquidGlassMedia(in: Capsule(), tint: Color.black.opacity(0.26), interactive: false)

                Spacer(minLength: 2)

                Button {
                    Haptics.selection()
                    fillStretch.toggle()
                } label: {
                    Text(fillStretch ? "铺满" : "原比例")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(.white)
                        .padding(.horizontal, wideLayout ? 9 : 8)
                        .padding(.vertical, 6)
                        .liquidGlassMedia(in: Capsule(), tint: fillStretch ? C.bar.opacity(0.45) : Color.black.opacity(0.28), interactive: true)
                }
                .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                .accessibilityLabel(fillStretch ? "切换为原比例" : "切换为拉伸铺满")

                Button {
                    Haptics.selection()
                    pickingSlot = selectedSlot
                } label: {
                    if wideLayout {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.caption2.weight(.semibold))
                            Text("换镜头")
                                .font(.caption.weight(.semibold))
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .liquidGlassMedia(in: Capsule(), tint: Color.black.opacity(0.28), interactive: true)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .liquidGlassMedia(in: Circle(), tint: Color.black.opacity(0.28), interactive: true)
                    }
                }
                .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                .accessibilityLabel("更换当前选中画面的镜头")

                Button {
                    Haptics.selection()
                    refreshAllSlots()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .liquidGlassMedia(in: Circle(), tint: Color.black.opacity(0.28), interactive: true)
                }
                .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.92))
                .accessibilityLabel("刷新全部镜头")

                Button {
                    Haptics.selection()
                    toggleOrientation()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: isLandscape ? "rectangle.portrait" : "rectangle.landscape")
                            .font(.caption.weight(.semibold))
                        Text(isLandscape ? "竖屏" : "横屏")
                            .font(.caption.weight(.semibold))
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, wideLayout ? 9 : 8)
                    .padding(.vertical, 6)
                    .liquidGlassMedia(in: Capsule(), tint: Color.black.opacity(0.28), interactive: true)
                }
                .buttonStyle(AdaptivePressButtonStyle(pressedScale: 0.94))
                .accessibilityLabel(isLandscape ? "切回竖屏" : "横屏大屏")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }

    private func slotTile(index: Int, wideLayout: Bool, tileWidth: CGFloat, tileHeight: CGFloat) -> some View {
        let camera = slots[index]
        let status = statuses[index]
        let isFocused = selectedSlot == index
        let isExpanded = expandedSlot == index
        let isUnmuted = unmutedSlot == index
        let shouldPlay = !wallDismissing
            && scenePhase == .active
            && camera != nil
            && (expandedSlot == nil || expandedSlot == index)

        return ZStack {
            Color(hex: 0x0B0D11)

            if let camera {
                if !status.isPlaying, let thumb = CameraThumbnailCache.shared.cachedImage(for: camera) {
                    Color.clear
                        .overlay {
                            Image(uiImage: thumb)
                                .resizable()
                                .scaledToFill()
                                .blur(radius: 3)
                                .opacity(0.42)
                        }
                        .clipped()
                }

                QuadSlotPlayerContainer(
                    camera: camera,
                    slotIndex: index,
                    revision: slotRevisions[index],
                    shouldPlay: shouldPlay,
                    muted: !isUnmuted,
                    fillStretch: fillStretch,
                    onStatusChanged: { nextStatus in
                        if statuses.indices.contains(index) {
                            statuses[index] = nextStatus
                        }
                    }
                )
            } else {
                Button {
                    selectedSlot = index
                    pickingSlot = index
                } label: {
                    VStack(spacing: 6) {
                        Image(systemName: "plus.circle")
                            .font(.title3)
                            .foregroundStyle(.white.opacity(0.5))
                        Text("添加画面 \(index + 1)")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .buttonStyle(.plain)
            }

            // Center state overlay (connecting / failed)
            if let camera {
                switch status {
                case .connecting:
                    VStack(spacing: 5) {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(isExpanded ? 1.0 : 0.8)
                        Text("连接中…")
                            .font(.system(size: isExpanded ? 12 : 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.82))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.52), in: Capsule())
                    .allowsHitTesting(false)
                case .failed(let msg):
                    VStack(spacing: 6) {
                        Text(msg)
                            .font(.system(size: isExpanded ? 12.5 : 10.5))
                            .foregroundStyle(.white.opacity(0.88))
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 8)
                        HStack(spacing: 6) {
                            Button("重试") {
                                Haptics.selection()
                                slotRevisions[index] = UUID()
                            }
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(C.bar, in: Capsule())

                            Button("换镜头") {
                                selectedSlot = index
                                pickingSlot = index
                            }
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.22), in: Capsule())
                        }
                    }
                    .padding(8)
                    .background(Color.black.opacity(0.66), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding(6)
                case .playing, .empty:
                    EmptyView()
                }

                // Top & bottom micro HUD
                VStack(spacing: 0) {
                    HStack(alignment: .top, spacing: 4) {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(statusDotColor(status))
                                .frame(width: 6, height: 6)
                            Text(camera.title)
                                .font(.system(size: isExpanded ? 13 : 10.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.55), in: Capsule())

                        Spacer(minLength: 2)

                        HStack(spacing: 4) {
                            tileIconButton(
                                systemName: isUnmuted ? "speaker.wave.2.fill" : "speaker.slash",
                                active: isUnmuted,
                                label: isUnmuted ? "静音" : "开启声音"
                            ) {
                                Haptics.selection()
                                unmutedSlot = isUnmuted ? nil : index
                            }
                            tileIconButton(
                                systemName: "arrow.triangle.2.circlepath",
                                active: false,
                                label: "更换镜头"
                            ) {
                                Haptics.selection()
                                selectedSlot = index
                                pickingSlot = index
                            }
                            tileIconButton(
                                systemName: isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                active: isExpanded,
                                label: isExpanded ? "还原四分屏" : "全屏单看"
                            ) {
                                Haptics.selection()
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                    expandedSlot = isExpanded ? nil : index
                                }
                            }
                        }
                    }
                    .padding(5)

                    Spacer(minLength: 0)

                    HStack(spacing: 6) {
                        if case let .playing(res, rate) = status {
                            let info = [res, rate].filter { !$0.isEmpty }.joined(separator: " · ")
                            if !info.isEmpty {
                                Text(info)
                                    .font(.system(size: isExpanded ? 11 : 9.5, weight: .medium).monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.88))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2.5)
                                    .background(Color.black.opacity(0.52), in: Capsule())
                            }
                        }
                        Spacer()
                        if isExpanded {
                            Button {
                                Haptics.selection()
                                wallDismissing = true
                                AppOrientationDelegate.setOrientation(.portrait, rotateTo: .portrait)
                                onOpenDetail(camera)
                            } label: {
                                Label("回放 / 详情", systemImage: "clock.arrow.circlepath")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .liquidGlassMedia(in: Capsule(), tint: C.bar.opacity(0.45), interactive: true)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(5)
                }
            }
        }
        .frame(width: tileWidth, height: tileHeight)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(
                    isFocused && !isExpanded ? C.bar.opacity(0.95) : Color.white.opacity(0.14),
                    lineWidth: isFocused && !isExpanded ? 1.8 : 0.6
                )
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            guard camera != nil else { return }
            Haptics.selection()
            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                expandedSlot = isExpanded ? nil : index
            }
        }
        .onTapGesture {
            if selectedSlot != index {
                Haptics.selection()
                selectedSlot = index
            }
        }
    }

    private func tileIconButton(systemName: String, active: Bool, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(active ? C.bar.opacity(0.88) : Color.black.opacity(0.55), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func statusDotColor(_ status: QuadSlotStatus) -> Color {
        switch status {
        case .playing: return .green
        case .connecting: return .orange
        case .failed: return .red
        case .empty: return .gray
        }
    }

    private func cameraPickerSheet(for slotIndex: Int) -> some View {
        StackNavigation {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索摄像头", text: $pickerQuery)
                        .font(.subheadline)
                    if !pickerQuery.isEmpty {
                        Button { pickerQuery = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 36)
                .adaptiveSearchField()
                .padding(12)

                List(filteredPickerCameras) { cam in
                    let onlineState = VideoCatalogScreen.resolveOnlineState(cam)
                    Button {
                        assign(camera: cam, to: slotIndex)
                        pickingSlot = nil
                        pickerQuery = ""
                    } label: {
                        HStack(spacing: 8) {
                            if let onlineState {
                                Circle()
                                    .fill(onlineState ? Color.green : Color.gray)
                                    .frame(width: 8, height: 8)
                            }
                            Text(cam.title)
                                .foregroundStyle(onlineState == false ? .secondary : .primary)
                            Spacer()
                            if let onlineState {
                                Text(onlineState ? "在线" : "离线")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(onlineState ? C.okGreen : C.sub)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background((onlineState ? C.okGreen : C.sub).opacity(0.12), in: Capsule())
                            }
                            if slots[slotIndex]?.id == cam.id {
                                Image(systemName: "checkmark").foregroundStyle(C.bar)
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .hideScrollBackground()
                .background(C.bg)
            }
            .background(C.bg)
            .navigationTitle("选择画面 \(slotIndex + 1) 镜头")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { pickingSlot = nil; pickerQuery = "" }
                }
            }
        }
    }

    private func initializeSlots() {
        let onlineFirst = cameras.filter { VideoCatalogScreen.resolveOnlineState($0) != false }
            + cameras.filter { VideoCatalogScreen.resolveOnlineState($0) == false }
        let savedKeys = CameraUserPreferences.quadWallKeys(unit: unitID)
        let byKey = Dictionary(onlineFirst.map { (CameraUserPreferences.cameraKey($0), $0) }, uniquingKeysWith: { first, _ in first })
        var initial: [GenericRow] = []
        var usedIDs: Set<String> = []
        // Restore saved online slots first; skip offline saved cameras if online ones are available
        let hasEnoughOnline = onlineFirst.filter { VideoCatalogScreen.resolveOnlineState($0) != false }.count >= 4
        for k in savedKeys {
            if let hit = byKey[k],
               (!hasEnoughOnline || VideoCatalogScreen.resolveOnlineState(hit) != false),
               usedIDs.insert(hit.id).inserted {
                initial.append(hit)
            }
            if initial.count == 4 { break }
        }
        for cam in onlineFirst where initial.count < 4 {
            if usedIDs.insert(cam.id).inserted {
                initial.append(cam)
            }
        }
        var padded: [GenericRow?] = [nil, nil, nil, nil]
        for (i, cam) in initial.prefix(4).enumerated() {
            padded[i] = cam
        }
        slots = padded
        statuses = padded.map { $0 == nil ? .empty : .connecting }
    }

    private func assign(camera: GenericRow, to slotIndex: Int) {
        guard slots.indices.contains(slotIndex) else { return }
        Haptics.selection()
        if let existingIdx = slots.firstIndex(where: { $0?.id == camera.id }), existingIdx != slotIndex {
            // Swap positions cleanly when camera is already on the wall
            let previous = slots[slotIndex]
            slots[slotIndex] = camera
            slots[existingIdx] = previous
            slotRevisions[slotIndex] = UUID()
            slotRevisions[existingIdx] = UUID()
        } else {
            slots[slotIndex] = camera
            slotRevisions[slotIndex] = UUID()
        }
        persistSlots()
    }

    private func persistSlots() {
        let keys = slots.compactMap { $0.map { CameraUserPreferences.cameraKey($0) } }
        CameraUserPreferences.saveQuadWallKeys(keys, unit: unitID)
    }

    private func refreshAllSlots() {
        for i in 0..<4 where slots[i] != nil {
            slotRevisions[i] = UUID()
        }
    }

    private func toggleOrientation() {
        isLandscape.toggle()
        if isLandscape {
            AppOrientationDelegate.setOrientation(.landscape, rotateTo: .landscapeRight)
        } else {
            AppOrientationDelegate.setOrientation(.portrait, rotateTo: .portrait)
        }
    }

    private func closeWall() {
        wallDismissing = true
        AppOrientationDelegate.setOrientation(.portrait, rotateTo: .portrait)
        onClose()
    }
}

/// Manages URL fetching + hardware/software auto-fallback for a single slot in the 2×2 wall.
private struct QuadSlotPlayerContainer: View {
    let camera: GenericRow
    let slotIndex: Int
    let revision: UUID
    let shouldPlay: Bool
    let muted: Bool
    let fillStretch: Bool
    let onStatusChanged: (QuadSlotStatus) -> Void

    @State private var streamURL: URL?
    @State private var useSoftwareFallback = false
    @State private var playRevision = UUID()
    @State private var initialRevision: UUID? = nil

    private struct FetchKey: Equatable {
        let cameraID: String
        let revision: UUID
        let shouldPlay: Bool
    }

    var body: some View {
        QuadSlotVLCView(
            url: shouldPlay ? streamURL : nil,
            revision: playRevision,
            softwareDecode: useSoftwareFallback,
            muted: muted,
            fillStretch: fillStretch,
            captureThumbIfMissing: CameraThumbnailCache.shared.cachedImage(for: camera) == nil,
            onPictureConfirmed: { res, rate, snapshot in
                if let snapshot {
                    CameraThumbnailCache.shared.store(snapshot, for: camera)
                }
                onStatusChanged(.playing(resolution: res, bitrate: rate))
            },
            onMetricsUpdated: { res, rate in
                onStatusChanged(.playing(resolution: res, bitrate: rate))
            },
            onFailure: { message in
                if !useSoftwareFallback {
                    useSoftwareFallback = true
                    playRevision = UUID()
                    onStatusChanged(.connecting)
                } else {
                    onStatusChanged(.failed(message))
                }
            }
        )
        .task(id: FetchKey(cameraID: camera.id, revision: revision, shouldPlay: shouldPlay)) {
            guard shouldPlay else {
                streamURL = nil
                return
            }
            let isManualRetry = (initialRevision != nil && initialRevision != revision)
            if initialRevision == nil { initialRevision = revision }
            // Skip hammering NVR for known-offline cameras on initial load (user can still tap "重试" to force-probe)
            if !isManualRetry && VideoCatalogScreen.resolveOnlineState(camera) == false {
                streamURL = nil
                onStatusChanged(.failed("该点位当前离线"))
                return
            }
            useSoftwareFallback = false
            streamURL = nil
            onStatusChanged(.connecting)
            // Stagger NVR RTSP handshakes cleanly so 4 streams never starve each other or freeze UI
            if slotIndex > 0 {
                try? await Task.sleep(nanoseconds: UInt64(slotIndex) * 580_000_000)
                guard !Task.isCancelled else { return }
            }
            await fetchStreamURL()
        }
    }

    private func fetchStreamURL() async {
        let code = Net.str(camera.raw, "cameraIndexCode")
        let fallback = CameraStreamAddress.parse(Net.str(camera.raw, "url"))
        do {
            let url: URL
            if let prefetched = await CameraLiveURLPrefetcher.shared.consume(cameraID: code) {
                url = prefetched
            } else if code.isEmpty {
                guard let fallback else { throw APIError.message("缺少预览编号") }
                url = fallback
            } else {
                let response = try await Net.shared.queryJSON(
                    "SIPAIIS_Visual/work/camera/getCameraPreview.do",
                    ["indexCode": code, "type": "hikvision", "previewType": "rtsp"]
                )
                url = try CameraStreamAddress.fromResponse(response, liveFallback: fallback)
            }
            try Task.checkCancellation()
            guard CameraStreamAddress.isRTSP(url) else {
                throw APIError.message("流地址不兼容")
            }
            streamURL = url
            playRevision = UUID()
        } catch {
            if !Task.isCancelled {
                onStatusChanged(.failed(error.localizedDescription))
            }
        }
    }
}

/// Ultra-lightweight, zero-deadlock `VLCMediaPlayer` surface dedicated to 2×2 quad-wall tiles.
private struct QuadSlotVLCView: UIViewRepresentable {
    let url: URL?
    let revision: UUID
    let softwareDecode: Bool
    let muted: Bool
    let fillStretch: Bool
    let captureThumbIfMissing: Bool
    let onPictureConfirmed: (String, String, UIImage?) -> Void
    let onMetricsUpdated: (String, String) -> Void
    let onFailure: (String) -> Void

    fileprivate final class QuadVideoHostView: UIView {
        weak var renderView: UIView?
        var fillStretch: Bool = true {
            didSet { if oldValue != fillStretch { setNeedsLayout() } }
        }
        var videoSize: CGSize = CGSize(width: 16, height: 9) {
            didSet { if oldValue != videoSize { setNeedsLayout() } }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let rv = renderView, bounds.width > 1, bounds.height > 1 else { return }
            let center = CGPoint(x: bounds.width * 0.5, y: bounds.height * 0.5)
            rv.transform = .identity
            rv.bounds = CGRect(origin: .zero, size: bounds.size)
            rv.center = center
            // Keep VLC's internal OpenGL subview locked to full tile bounds across rotation & expand
            for glView in rv.subviews {
                glView.frame = rv.bounds
                glView.setNeedsLayout()
            }
            rv.layoutIfNeeded()
            guard fillStretch else { return }
            let vw = videoSize.width > 0 ? videoSize.width : 16
            let vh = videoSize.height > 0 ? videoSize.height : 9
            let boxAspect = bounds.width / bounds.height
            let vidAspect = vw / vh
            // True edge-to-edge GPU stretch fill (eliminates black bars in both landscape & portrait quadrants)
            let sx = boxAspect > vidAspect ? min(2.4, boxAspect / vidAspect) : 1.0
            let sy = vidAspect > boxAspect ? min(2.4, vidAspect / boxAspect) : 1.0
            rv.transform = CGAffineTransform(scaleX: sx, y: sy)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let host = QuadVideoHostView()
        host.backgroundColor = .clear
        host.clipsToBounds = true
        host.isUserInteractionEnabled = false
        host.fillStretch = fillStretch
        context.coordinator.attachHost(host)
        return host
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        let c = context.coordinator
        if let host = uiView as? QuadVideoHostView {
            host.fillStretch = fillStretch
            c.attachHost(host)
        }
        c.captureThumbIfMissing = captureThumbIfMissing
        c.onPictureConfirmed = onPictureConfirmed
        c.onMetricsUpdated = onMetricsUpdated
        c.onFailure = onFailure
        c.update(url: url, revision: revision, softwareDecode: softwareDecode, muted: muted)
        uiView.setNeedsLayout()
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.stopActive()
        coordinator.detachHost()
    }

    private final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
        func markStopped() { lock.lock(); stopped = true; lock.unlock() }
    }

    @MainActor
    final class Coordinator: NSObject, VLCMediaPlayerDelegate {
        private static let setupQueue = DispatchQueue(label: "com.patrol.checkin.quad-wall.setup", qos: .userInitiated)
        private static let stopQueue = DispatchQueue(label: "com.patrol.checkin.quad-wall.stop", qos: .userInitiated, attributes: .concurrent)

        private weak var hostView: QuadVideoHostView?
        var captureThumbIfMissing = false
        var onPictureConfirmed: ((String, String, UIImage?) -> Void)?
        var onMetricsUpdated: ((String, String) -> Void)?
        var onFailure: ((String) -> Void)?

        fileprivate func attachHost(_ host: QuadVideoHostView) { hostView = host }
        fileprivate func detachHost() { hostView = nil }

        private var activeURL: URL?
        private var activeRevision: UUID?
        private var activeSoftware = false
        private var activePlayer: VLCMediaPlayer?
        private var activeRenderView: UIView?
        private var activeStopFlag: StopFlag?
        private var activeQueue: DispatchQueue?
        private var timeoutTask: Task<Void, Never>?
        private var pictureConfirmed = false
        private var currentMuted = true
        private var lastBytes = 0
        private var lastDate: Date?

        func update(url: URL?, revision: UUID, softwareDecode: Bool, muted: Bool) {
            if url != activeURL || revision != activeRevision || softwareDecode != activeSoftware {
                activeURL = url
                activeRevision = revision
                activeSoftware = softwareDecode
                currentMuted = muted
                stopActive()
                if let url {
                    start(url: url, revision: revision, softwareDecode: softwareDecode, muted: muted)
                }
            } else if currentMuted != muted {
                currentMuted = muted
                setMuted(muted)
            }
        }

        private func setMuted(_ muted: Bool) {
            guard let player = activePlayer, let queue = activeQueue, let flag = activeStopFlag else { return }
            queue.async {
                guard !flag.isStopped else { return }
                player.audio?.isMuted = muted
            }
        }

        private func start(url: URL, revision: UUID, softwareDecode: Bool, muted: Bool) {
            guard let host = hostView else { return }
            pictureConfirmed = false
            lastBytes = 0
            lastDate = nil

            let renderView = UIView(frame: host.bounds)
            renderView.backgroundColor = .black
            renderView.isUserInteractionEnabled = false
            host.addSubview(renderView)
            host.renderView = renderView
            host.setNeedsLayout()
            activeRenderView = renderView

            let flag = StopFlag()
            activeStopFlag = flag
            let queue = DispatchQueue(label: "com.patrol.checkin.quad-wall.run.\(revision.uuidString.prefix(8))", qos: .userInitiated)
            activeQueue = queue

            Self.setupQueue.async { [weak self] in
                let player = VLCMediaPlayer()
                let media = VLCMedia(url: url)
                media.addOption(":rtsp-tcp")
                media.addOption(":no-rtsp-mcast")
                media.addOption(":network-caching=480")
                media.addOption(":live-caching=480")
                media.addOption(":rtsp-frame-buffer-size=380000")
                media.addOption(":avcodec-fast")
                media.addOption(":avcodec-threads=2")
                media.addOption(":avcodec-skip-loop-filter=4")
                media.addOption(":avcodec-skip-frame=1")
                media.addOption(":drop-late-frames")
                media.addOption(":skip-frames")
                media.addOption(":clock-jitter=0")
                media.addOption(":clock-synchro=0")
                if softwareDecode {
                    media.addOption(":avcodec-hw=none")
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.activeRevision == revision, !flag.isStopped else {
                        NotificationCenter.default.removeObserver(player)
                        queue.async { withExtendedLifetime(player) {} }
                        return
                    }
                    self.activePlayer = player
                    player.drawable = renderView
                    player.media = media
                    player.delegate = self
                    queue.async {
                        guard !flag.isStopped else { return }
                        player.play()
                        player.audio?.isMuted = muted
                    }
                    self.schedulePoll(player: player, media: media, queue: queue, flag: flag, revision: revision)
                }
            }

            timeoutTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: 10_000_000_000) } catch { return }
                guard let self, self.activeRevision == revision, !self.pictureConfirmed else { return }
                self.stopActive()
                self.onFailure?("连接超时")
            }
        }

        private func schedulePoll(player: VLCMediaPlayer, media: VLCMedia, queue: DispatchQueue, flag: StopFlag, revision: UUID) {
            let interval: DispatchTimeInterval = pictureConfirmed ? .milliseconds(3500) : .milliseconds(150)
            queue.asyncAfter(deadline: .now() + interval) { [weak self] in
                guard !flag.isStopped else { return }
                let stats = media.statistics
                let bytes = max(Int(stats.readBytes), Int(stats.demuxReadBytes))
                let displayed = stats.displayedPictures > 0
                let hasVideoOut = player.hasVideoOut
                let videoSize = hasVideoOut ? player.videoSize : .zero
                let ready = displayed || (hasVideoOut && videoSize.width > 0 && videoSize.height > 0)
                let now = Date()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.activeRevision == revision, !flag.isStopped else { return }
                    if videoSize.width > 0 && videoSize.height > 0 {
                        self.hostView?.videoSize = videoSize
                    }
                    let res = Self.formatRes(videoSize)
                    var rate = ""
                    if let prev = self.lastDate {
                        let dt = now.timeIntervalSince(prev)
                        if dt >= 1.0 {
                            let bps = Double(max(0, bytes - self.lastBytes)) / dt
                            rate = Self.formatRate(bps)
                            self.lastBytes = bytes
                            self.lastDate = now
                        }
                    } else {
                        self.lastBytes = bytes
                        self.lastDate = now
                    }
                    if !self.pictureConfirmed && ready {
                        self.pictureConfirmed = true
                        self.timeoutTask?.cancel()
                        self.timeoutTask = nil
                        self.setMuted(self.currentMuted)
                        self.onPictureConfirmed?(res, rate, nil)
                        if self.captureThumbIfMissing {
                            self.captureThumb(player: player, queue: queue, flag: flag, res: res, rate: rate)
                        }
                    } else if self.pictureConfirmed && (!res.isEmpty || !rate.isEmpty) {
                        self.onMetricsUpdated?(res, rate)
                    }
                    self.schedulePoll(player: player, media: media, queue: queue, flag: flag, revision: revision)
                }
            }
        }

        private func captureThumb(player: VLCMediaPlayer, queue: DispatchQueue, flag: StopFlag, res: String, rate: String) {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("quad-thumb-\(UUID().uuidString).png")
            queue.asyncAfter(deadline: .now() + .milliseconds(600)) { [weak self] in
                guard !flag.isStopped else { return }
                player.saveVideoSnapshot(at: tempURL.path, withWidth: 320, andHeight: 180)
                queue.asyncAfter(deadline: .now() + .milliseconds(250)) {
                    let img = UIImage(contentsOfFile: tempURL.path)
                    try? FileManager.default.removeItem(at: tempURL)
                    guard let img else { return }
                    DispatchQueue.main.async {
                        self?.onPictureConfirmed?(res, rate, img)
                    }
                }
            }
        }

        private static func formatRes(_ size: CGSize) -> String {
            let h = Int(round(min(size.width, size.height)))
            guard h > 100 else { return "" }
            if h >= 2100 { return "4K" }
            if h >= 1400 { return "2K" }
            if h >= 1000 { return "1080P" }
            if h >= 700 { return "720P" }
            return "480P"
        }

        private static func formatRate(_ bps: Double) -> String {
            guard bps >= 512 else { return "" }
            let kb = bps / 1024.0
            if kb >= 1024 { return String(format: "%.1f MB/s", kb / 1024.0) }
            return "\(Int(round(kb))) KB/s"
        }

        private static func removeObserversRecursively(from view: UIView) {
            NotificationCenter.default.removeObserver(view)
            for sub in view.subviews { removeObserversRecursively(from: sub) }
        }

        func stopActive() {
            timeoutTask?.cancel()
            timeoutTask = nil
            pictureConfirmed = false
            activeStopFlag?.markStopped()
            activeStopFlag = nil

            let stopping = activePlayer
            let renderView = activeRenderView
            let queue = activeQueue ?? Self.stopQueue
            activePlayer = nil
            activeRenderView = nil
            activeQueue = nil

            if let stopping {
                stopping.delegate = nil
                NotificationCenter.default.removeObserver(stopping)
            }
            if let renderView {
                Self.removeObserversRecursively(from: renderView)
                renderView.isHidden = true
                renderView.removeFromSuperview()
            }
            if let stopping {
                queue.async {
                    stopping.stop()
                    withExtendedLifetime(stopping) {}
                    if let renderView {
                        DispatchQueue.main.async { withExtendedLifetime(renderView) {} }
                    }
                }
            }
        }

        nonisolated func mediaPlayerStateChanged(_ notification: Notification) {
            guard let changed = notification.object as? VLCMediaPlayer else { return }
            let state = changed.state
            let pid = ObjectIdentifier(changed)
            DispatchQueue.main.async { [weak self] in
                guard let self, let player = self.activePlayer, ObjectIdentifier(player) == pid else { return }
                if state == .error || state == .ended {
                    self.stopActive()
                    self.onFailure?(state == .ended ? "流已断开" : "连接失败")
                }
            }
        }
    }
}
