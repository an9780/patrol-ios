import CryptoKit
import Foundation
import UIKit

/// 统一 L1 内存 + L2 文件级磁盘 SWR（Stale-While-Revalidate）缓存引擎。
/// 彻底取代将大 JSON 塞入 `UserDefaults.standard` 的方式，避免冷启动主线程 plist 反序列化阻塞；
/// 按 `(server, userid)` 命名空间隔离落盘于 `Library/Caches/PatrolSWRCache/`，支持 0ms L1 同步直出与后台异步落盘/裁剪。
final class DiskSWRCache: @unchecked Sendable {
    static let shared = DiskSWRCache()

    struct EntryResult<T> {
        let value: T
        let savedAt: Date
        let isFresh: Bool
    }

    private struct DiskEnvelope<T: Codable>: Codable {
        let savedAt: Date
        let payload: T
    }

    private struct MemoryBox {
        let value: Any
        let savedAt: Date
        var lastTouched: TimeInterval
    }

    private let rootDirectory: URL
    private let maxMemoryEntries: Int
    private let maxDiskBytes: Int64
    private let maxDiskFiles: Int

    private let lock = NSLock()
    private var memory: [String: MemoryBox] = [:]
    /// Disk mutation epoch (incremented only by remove/clearAllDisk/clearNamespace).
    private var mutationEpoch: UInt64 = 0
    /// RAM-only eviction epoch (incremented on memory warnings so L2 disk reads/writes are never aborted by RAM pressure).
    private var memoryEpoch: UInt64 = 0
    private var keyWriteSeq: [String: UInt64] = [:]
    nonisolated(unsafe) private var memoryWarningObserver: NSObjectProtocol?
    /// 并发 I/O 队列：读操作以 `.userInitiated` 并发执行，原子写与目录删改互不队头阻塞；
    /// `remove` / `clearAllDisk` / `clearNamespace` 使用 `.barrier` 保证强一致。
    private let ioQueue = DispatchQueue(label: "com.patrol.checkin.diskSWRCache.io", qos: .userInitiated, attributes: .concurrent)
    /// 独立低优先级后台目录裁剪队列，绝不阻塞前台模块首开的磁盘缓存读取。
    private let pruneQueue = DispatchQueue(label: "com.patrol.checkin.diskSWRCache.prune", qos: .background)
    private let writeGroup = DispatchGroup()
    private var pendingPrune = false
    private var lastPruneUptime: TimeInterval = 0

    init(
        directory: URL? = nil,
        maxMemoryEntries: Int = 160,
        maxDiskBytes: Int64 = 32 * 1024 * 1024,
        maxDiskFiles: Int = 400
    ) {
        if let directory {
            self.rootDirectory = directory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.rootDirectory = caches.appendingPathComponent("PatrolSWRCache", isDirectory: true)
        }
        self.maxMemoryEntries = maxMemoryEntries
        self.maxDiskBytes = maxDiskBytes
        self.maxDiskFiles = maxDiskFiles

        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.clearMemory()
        }
    }

    deinit {
        if let observer = memoryWarningObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    @MainActor
    static func currentNamespace() -> String {
        let uid = Net.shared.userid
        return "\(Net.server)|\(uid.isEmpty ? "anon" : uid)"
    }

    static var cacheDirectoryURL: URL {
        shared.rootDirectory
    }

    private static func sha256Prefix(_ raw: String, length: Int = 32) -> String {
        let digest = SHA256.hash(data: Data(raw.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(length))
    }

    private func compositeMemoryKey(namespace: String, key: String) -> String {
        "\(namespace)#\(key)"
    }

    private func fileURL(namespace: String, key: String, ext: String = "json") -> URL {
        let nsDir = Self.sha256Prefix(namespace, length: 20)
        let name = Self.sha256Prefix(key, length: 32)
        return rootDirectory
            .appendingPathComponent(nsDir, isDirectory: true)
            .appendingPathComponent("\(name).\(ext)")
    }

    @discardableResult
    private func setMemory(
        _ value: Any,
        savedAt: Date,
        compositeKey: String,
        expectedEpoch: UInt64? = nil,
        expectedMemoryEpoch: UInt64? = nil,
        expectedKeySeq: UInt64? = nil
    ) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        var snapshotForEviction: [(String, TimeInterval)]? = nil
        var overflow = 0
        lock.lock()
        if let expectedEpoch, mutationEpoch != expectedEpoch {
            lock.unlock()
            return false
        }
        if let expectedMemoryEpoch, memoryEpoch != expectedMemoryEpoch {
            lock.unlock()
            return false
        }
        if let expectedKeySeq, (keyWriteSeq[compositeKey] ?? 0) != expectedKeySeq {
            lock.unlock()
            return false
        }
        if expectedEpoch != nil, let existing = memory[compositeKey], existing.savedAt >= savedAt {
            lock.unlock()
            return false
        }
        memory[compositeKey] = MemoryBox(value: value, savedAt: savedAt, lastTouched: now)
        if memory.count > maxMemoryEntries {
            overflow = memory.count - maxMemoryEntries
            snapshotForEviction = memory.map { ($0.key, $0.value.lastTouched) }
        }
        lock.unlock()

        if let snapshot = snapshotForEviction, overflow > 0 {
            let victims = snapshot.sorted { $0.1 < $1.1 }.prefix(overflow).map(\.0)
            lock.lock()
            for key in victims where memory.count > maxMemoryEntries {
                memory.removeValue(forKey: key)
            }
            lock.unlock()
        }
        return true
    }

    private func bumpKeyWriteSeq(for compositeKey: String) -> (epoch: UInt64, seq: UInt64) {
        lock.lock()
        let nextSeq = (keyWriteSeq[compositeKey] ?? 0) &+ 1
        keyWriteSeq[compositeKey] = nextSeq
        let epoch = mutationEpoch
        lock.unlock()
        return (epoch, nextSeq)
    }

    private func currentVersion(for compositeKey: String) -> (epoch: UInt64, seq: UInt64) {
        lock.lock()
        let epoch = mutationEpoch
        let seq = keyWriteSeq[compositeKey] ?? 0
        lock.unlock()
        return (epoch, seq)
    }

    /// 0ms 同步读取 L1 内存缓存（适合 View 切换厂区/初始化瞬显，绝不触发主线程磁盘 I/O）
    func peekMemory<T>(
        _ type: T.Type,
        namespace: String,
        key: String,
        freshTTL: TimeInterval,
        maxStaleTTL: TimeInterval = 7 * 86400
    ) -> EntryResult<T>? {
        let ck = compositeMemoryKey(namespace: namespace, key: key)
        let nowWall = Date()
        let nowUp = ProcessInfo.processInfo.systemUptime
        lock.lock()
        guard var box = memory[ck], let typed = box.value as? T else {
            lock.unlock()
            return nil
        }
        let age = nowWall.timeIntervalSince(box.savedAt)
        if age > maxStaleTTL {
            memory.removeValue(forKey: ck)
            lock.unlock()
            return nil
        }
        box.lastTouched = nowUp
        memory[ck] = box
        lock.unlock()
        return EntryResult(value: typed, savedAt: box.savedAt, isFresh: age <= freshTTL)
    }

    private func currentMutationEpoch() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return mutationEpoch
    }

    private func currentMemoryEpoch() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return memoryEpoch
    }

    /// L1 优先、未命中则后台线程读取 L2 磁盘文件并回填 L1
    func load<T: Codable>(
        _ type: T.Type,
        namespace: String,
        key: String,
        freshTTL: TimeInterval,
        maxStaleTTL: TimeInterval = 7 * 86400
    ) async -> EntryResult<T>? {
        if let hit = peekMemory(type, namespace: namespace, key: key, freshTTL: freshTTL, maxStaleTTL: maxStaleTTL) {
            return hit
        }
        let url = fileURL(namespace: namespace, key: key, ext: "json")
        let ck = compositeMemoryKey(namespace: namespace, key: key)
        let ver = currentVersion(for: ck)
        let memEpoch = currentMemoryEpoch()
        return await withCheckedContinuation { continuation in
            ioQueue.async(qos: .userInitiated) { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                guard self.currentVersion(for: ck) == ver else {
                    continuation.resume(returning: nil)
                    return
                }
                guard let data = try? Data(contentsOf: url),
                      let env = try? JSONDecoder().decode(DiskEnvelope<T>.self, from: data) else {
                    continuation.resume(returning: nil)
                    return
                }
                let age = Date().timeIntervalSince(env.savedAt)
                if age > maxStaleTTL {
                    self.ioQueue.async(qos: .utility, flags: .barrier) { [weak self] in
                        guard let self, self.currentVersion(for: ck) == ver else { return }
                        try? FileManager.default.removeItem(at: url)
                    }
                    continuation.resume(returning: nil)
                    return
                }
                guard self.currentVersion(for: ck) == ver else {
                    continuation.resume(returning: nil)
                    return
                }
                _ = self.setMemory(
                    env.payload,
                    savedAt: env.savedAt,
                    compositeKey: ck,
                    expectedEpoch: ver.epoch,
                    expectedMemoryEpoch: memEpoch,
                    expectedKeySeq: ver.seq
                )
                continuation.resume(returning: EntryResult(
                    value: env.payload,
                    savedAt: env.savedAt,
                    isFresh: age <= freshTTL
                ))
            }
        }
    }

    /// 立即更新 L1 内存并异步写入 L2 磁盘（零主线程 I/O；使用 barrier 保证同 key 顺序一致）
    func save<T: Codable>(_ value: T, namespace: String, key: String, savedAt: Date = Date()) {
        let ck = compositeMemoryKey(namespace: namespace, key: key)
        let ver = bumpKeyWriteSeq(for: ck)
        setMemory(value, savedAt: savedAt, compositeKey: ck)
        let url = fileURL(namespace: namespace, key: key, ext: "json")
        let env = DiskEnvelope(savedAt: savedAt, payload: value)
        let group = writeGroup
        group.enter()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self, self.currentVersion(for: ck) == ver,
                  let data = try? JSONEncoder().encode(env) else {
                group.leave()
                return
            }
            self.ioQueue.async(qos: .utility, flags: .barrier) { [weak self] in
                defer { group.leave() }
                guard let self, self.currentVersion(for: ck) == ver else { return }
                let fm = FileManager.default
                let dir = url.deletingLastPathComponent()
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                try? data.write(to: url, options: .atomic)
                self.schedulePrune()
            }
        }
    }

    /// 大体积原始二进制数据缓存（如管网 GeoJSON 图层），仅 L2 磁盘异步读写避免常驻内存
    func loadRawData(
        namespace: String,
        key: String,
        maxStaleTTL: TimeInterval = 7 * 86400
    ) async -> (data: Data, savedAt: Date)? {
        let url = fileURL(namespace: namespace, key: key, ext: "bin")
        let ck = compositeMemoryKey(namespace: namespace, key: key) + "#bin"
        let ver = currentVersion(for: ck)
        return await withCheckedContinuation { continuation in
            ioQueue.async(qos: .userInitiated) { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                guard self.currentVersion(for: ck) == ver else {
                    continuation.resume(returning: nil)
                    return
                }
                guard let attrs = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
                      let modDate = attrs.contentModificationDate else {
                    continuation.resume(returning: nil)
                    return
                }
                if Date().timeIntervalSince(modDate) > maxStaleTTL {
                    self.ioQueue.async(qos: .utility, flags: .barrier) { [weak self] in
                        guard let self, self.currentVersion(for: ck) == ver else { return }
                        try? FileManager.default.removeItem(at: url)
                    }
                    continuation.resume(returning: nil)
                    return
                }
                guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                    continuation.resume(returning: nil)
                    return
                }
                guard self.currentVersion(for: ck) == ver else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: (data, modDate))
            }
        }
    }

    /// 带 freshTTL 判定的原始二进制 SWR 读取重载，返回统一 `EntryResult<Data>`
    func loadRawData(
        namespace: String,
        key: String,
        freshTTL: TimeInterval,
        maxStaleTTL: TimeInterval = 7 * 86400
    ) async -> EntryResult<Data>? {
        guard let hit = await loadRawData(namespace: namespace, key: key, maxStaleTTL: maxStaleTTL) else {
            return nil
        }
        let age = Date().timeIntervalSince(hit.savedAt)
        return EntryResult(value: hit.data, savedAt: hit.savedAt, isFresh: age <= freshTTL)
    }

    func saveRawData(_ data: Data, namespace: String, key: String) {
        guard !data.isEmpty else { return }
        let ck = compositeMemoryKey(namespace: namespace, key: key) + "#bin"
        let ver = bumpKeyWriteSeq(for: ck)
        let url = fileURL(namespace: namespace, key: key, ext: "bin")
        let group = writeGroup
        group.enter()
        ioQueue.async(qos: .utility, flags: .barrier) { [weak self] in
            defer { group.leave() }
            guard let self, self.currentVersion(for: ck) == ver else { return }
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
            self.schedulePrune()
        }
    }

    /// 等待所有在途异步编码与磁盘 barrier 写入完成（供测试与关键切换点确定性同步）
    func flushPendingWrites() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writeGroup.notify(queue: ioQueue) {
                continuation.resume()
            }
        }
    }

    func remove(namespace: String, key: String) {
        let ck = compositeMemoryKey(namespace: namespace, key: key)
        lock.lock()
        mutationEpoch &+= 1
        memory.removeValue(forKey: ck)
        lock.unlock()
        let jsonURL = fileURL(namespace: namespace, key: key, ext: "json")
        let binURL = fileURL(namespace: namespace, key: key, ext: "bin")
        ioQueue.async(qos: .utility, flags: .barrier) {
            try? FileManager.default.removeItem(at: jsonURL)
            try? FileManager.default.removeItem(at: binURL)
        }
    }

    func clearMemory() {
        lock.lock()
        memoryEpoch &+= 1
        memory.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    func clearAllDisk() {
        lock.lock()
        mutationEpoch &+= 1
        memoryEpoch &+= 1
        memory.removeAll(keepingCapacity: false)
        lock.unlock()
        let root = rootDirectory
        ioQueue.async(qos: .utility, flags: .barrier) {
            try? FileManager.default.removeItem(at: root)
        }
    }

    func clearAllDiskAndWait() async {
        lock.lock()
        mutationEpoch &+= 1
        memoryEpoch &+= 1
        memory.removeAll(keepingCapacity: false)
        lock.unlock()
        let root = rootDirectory
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ioQueue.async(qos: .userInitiated, flags: .barrier) {
                try? FileManager.default.removeItem(at: root)
                continuation.resume()
            }
        }
    }

    func clearNamespace(_ namespace: String) {
        let prefix = "\(namespace)#"
        lock.lock()
        mutationEpoch &+= 1
        let toRemove = memory.keys.filter { $0.hasPrefix(prefix) }
        for key in toRemove {
            memory.removeValue(forKey: key)
        }
        lock.unlock()
        let dir = rootDirectory.appendingPathComponent(Self.sha256Prefix(namespace, length: 20), isDirectory: true)
        ioQueue.async(qos: .utility, flags: .barrier) {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    func diskUsageBytes() -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: rootDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true else { continue }
            total += Int64(vals.fileSize ?? 0)
        }
        return total
    }

    private func schedulePrune() {
        pruneQueue.async { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard !self.pendingPrune, now - self.lastPruneUptime > 30 else { return }
            self.pendingPrune = true
            self.pruneQueue.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard let self else { return }
                self.pendingPrune = false
                self.lastPruneUptime = ProcessInfo.processInfo.systemUptime
                self.pruneDiskOnPruneQueue()
            }
        }
    }

    private func pruneDiskOnPruneQueue() {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: rootDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        var entries: [(url: URL, size: Int64, date: Date)] = []
        var totalBytes: Int64 = 0
        for case let url as URL in enumerator {
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  vals.isRegularFile == true else { continue }
            let sz = Int64(vals.fileSize ?? 0)
            let dt = vals.contentModificationDate ?? .distantPast
            entries.append((url, sz, dt))
            totalBytes += sz
        }
        guard totalBytes > maxDiskBytes || entries.count > maxDiskFiles else { return }
        entries.sort { $0.date < $1.date }
        var remainingCount = entries.count
        for item in entries {
            if totalBytes <= maxDiskBytes && remainingCount <= maxDiskFiles { break }
            try? fm.removeItem(at: item.url)
            totalBytes -= item.size
            remainingCount -= 1
        }
    }
}
