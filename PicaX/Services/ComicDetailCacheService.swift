import CryptoKit
import Foundation
#if os(iOS)
import UIKit
#endif

nonisolated private final class MemoryComicDetail: NSObject, @unchecked Sendable {
    let detail: ComicDetailInfo
    let cachedAt = Date()

    init(_ detail: ComicDetailInfo) { self.detail = detail }
}

nonisolated private final class ComicDetailMemoryCache: @unchecked Sendable {
    static let shared = ComicDetailMemoryCache()
    let values: NSCache<NSString, MemoryComicDetail> = {
        let cache = NSCache<NSString, MemoryComicDetail>()
        cache.countLimit = 24
        cache.totalCostLimit = 8 * 1_024 * 1_024
        return cache
    }()

    private init() {
        NotificationCenter.default.addObserver(forName: .picaxImageMemoryCacheShouldClear, object: nil, queue: nil) { [weak self] _ in
            self?.values.removeAllObjects()
        }
        NotificationCenter.default.addObserver(forName: .picaxBackupDidImport, object: nil, queue: nil) { [weak self] _ in
            self?.values.removeAllObjects()
        }
        #if os(iOS)
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { [weak self] _ in
            self?.values.removeAllObjects()
        }
        #endif
    }
}

struct ComicDetailCacheUsage: Equatable, Sendable {
    let diskBytes: Int
}

enum ComicDetailCacheService {
    nonisolated static let defaultMaxDiskSizeMB = 50
    private nonisolated static let minimumDiskSizeMB = 5
    private nonisolated static let cacheFormatVersion = 1
    nonisolated private static let lock = NSLock()
    nonisolated private static let stateLock = NSLock()
    nonisolated(unsafe) private static var diskCapacityBytes = defaultMaxDiskSizeMB * 1024 * 1024
    nonisolated(unsafe) private static var isStoreTrimScheduled = false
    private static var activeTrimTask: Task<Void, Never>?

    @MainActor
    @discardableResult
    static func configure(defaults: UserDefaults = .standard) -> Task<Void, Never> {
        if defaults.object(forKey: DetailCacheSettingsKey.isEnabled) == nil {
            defaults.set(true, forKey: DetailCacheSettingsKey.isEnabled)
        }
        if defaults.object(forKey: DetailCacheSettingsKey.maxDiskSizeMB) == nil {
            defaults.set(defaultMaxDiskSizeMB, forKey: DetailCacheSettingsKey.maxDiskSizeMB)
        }

        let storedSize = defaults.integer(forKey: DetailCacheSettingsKey.maxDiskSizeMB)
        let diskCapacity = max(storedSize, minimumDiskSizeMB) * 1024 * 1024
        withStateLock {
            diskCapacityBytes = diskCapacity
        }
        activeTrimTask?.cancel()
        let trimTask = Task.detached(priority: .utility) {
            guard !Task.isCancelled else { return }
            withDiskCacheLock {
                prepareDiskCacheDirectoryLocked()
                trimDiskCacheIfNeededLocked()
            }
        }
        activeTrimTask = trimTask
        return trimTask
    }

    @MainActor
    static func clear() async {
        ComicDetailMemoryCache.shared.values.removeAllObjects()
        activeTrimTask?.cancel()
        await Task.detached(priority: .utility) {
            withDiskCacheLock {
                let directoryURL = cacheDirectoryURL
                try? FileManager.default.removeItem(at: directoryURL)
                prepareDiskCacheDirectoryLocked()
            }
        }.value
    }

    nonisolated static func usage() async -> ComicDetailCacheUsage {
        await Task.detached(priority: .utility) {
            withDiskCacheLock {
                ComicDetailCacheUsage(diskBytes: Int(min(diskUsageBytesLocked(), Int64(Int.max))))
            }
        }.value
    }

    nonisolated static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: DetailCacheSettingsKey.isEnabled) == nil
            ? true
            : defaults.bool(forKey: DetailCacheSettingsKey.isEnabled)
    }

    nonisolated static func detail(for item: ComicListItem, account: PlatformAccount?) async -> ComicDetailInfo? {
        guard isEnabled() else { return nil }
        let key = cacheKey(for: item, account: account) as NSString
        if let cached = ComicDetailMemoryCache.shared.values.object(forKey: key),
           Date().timeIntervalSince(cached.cachedAt) < 60 {
            return cached.detail
        }
        return await Task.detached(priority: .userInitiated) {
            diskCachedDetail(for: item, account: account)
        }.value
    }

    nonisolated static func store(_ detail: ComicDetailInfo, account: PlatformAccount?) async {
        guard isEnabled() else { return }
        storeInMemory(detail, account: account)
        await Task.detached(priority: .utility) {
            storeDetailOnDisk(cacheableDetail(detail), account: account)
        }.value
    }

    nonisolated static func removeCachedDetail(for item: ComicListItem, account: PlatformAccount?) {
        ComicDetailMemoryCache.shared.values.removeObject(forKey: cacheKey(for: item, account: account) as NSString)
        withDiskCacheLock {
            try? FileManager.default.removeItem(at: cacheFileURL(for: item, account: account))
        }
    }

    private nonisolated static func storeInMemory(_ detail: ComicDetailInfo, account: PlatformAccount?) {
        let textCost = (detail.item.title.utf16.count + detail.item.subtitle.utf16.count + detail.description.utf16.count) * 2
        let cost = textCost + detail.chapters.count * 512 + detail.related.count * 1_024 + detail.tagGroups.count * 1_024
        ComicDetailMemoryCache.shared.values.setObject(
            MemoryComicDetail(detail),
            forKey: cacheKey(for: detail.item, account: account) as NSString,
            cost: cost
        )
    }

    private nonisolated static func diskCachedDetail(for item: ComicListItem, account: PlatformAccount?) -> ComicDetailInfo? {
        let fileURL = cacheFileURL(for: item, account: account)
        let data = withDiskCacheLock { () -> Data? in
            guard let data = try? Data(contentsOf: fileURL) else { return nil }
            touchCacheFileLocked(fileURL)
            return data
        }
        guard let data,
              let payload = try? JSONDecoder().decode(CachedComicDetail.self, from: data),
              payload.version == cacheFormatVersion else {
            return nil
        }
        return payload.detail
    }

    private nonisolated static func storeDetailOnDisk(_ detail: ComicDetailInfo, account: PlatformAccount?) {
        guard let data = try? JSONEncoder().encode(CachedComicDetail(version: cacheFormatVersion, cachedAt: Date(), detail: detail)) else {
            return
        }
        let fileURL = cacheFileURL(for: detail.item, account: account)
        let shouldScheduleTrim = withDiskCacheLock {
            prepareDiskCacheDirectoryLocked()
            do {
                try data.write(to: fileURL, options: [.atomic])
            } catch { return false }
            touchCacheFileLocked(fileURL)
            guard !isStoreTrimScheduled else { return false }
            isStoreTrimScheduled = true
            return true
        }
        guard shouldScheduleTrim else { return }
        scheduleStoreTrim()
    }

    private nonisolated static func cacheableDetail(_ detail: ComicDetailInfo) -> ComicDetailInfo {
        ComicDetailInfo(
            item: detail.item,
            description: detail.description,
            tagGroups: detail.tagGroups,
            chapters: [],
            related: [],
            updatedText: detail.updatedText,
            isLiked: detail.isLiked,
            uploader: detail.item.platform == .picacg ? nil : detail.uploader
        )
    }

    private nonisolated static func withDiskCacheLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private nonisolated static func withStateLock<T>(_ body: () throws -> T) rethrows -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try body()
    }

    private nonisolated static func scheduleStoreTrim() {
        Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 250_000_000)
            withDiskCacheLock {
                defer { isStoreTrimScheduled = false }
                trimDiskCacheIfNeededLocked()
            }
        }
    }

    private nonisolated static var cacheDirectoryURL: URL {
        let baseURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return baseURL.appendingPathComponent("ComicDetailCache", isDirectory: true)
    }

    private nonisolated static func cacheFileURL(for item: ComicListItem, account: PlatformAccount?) -> URL {
        let digest = SHA256.hash(data: Data(cacheKey(for: item, account: account).utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return cacheDirectoryURL.appendingPathComponent("\(digest).json", isDirectory: false)
    }

    private nonisolated static func cacheKey(for item: ComicListItem, account: PlatformAccount?) -> String {
        let accountKey: String
        if let account {
            accountKey = [
                account.platform.rawValue,
                account.username,
                account.credential.profile?.username ?? "",
                account.credential.baseURL ?? ""
            ].joined(separator: "|")
        } else {
            accountKey = "anonymous"
        }
        return "\(item.platform.rawValue)|\(item.id)|\(accountKey)"
    }

    private nonisolated static func prepareDiskCacheDirectoryLocked() {
        try? FileManager.default.createDirectory(at: cacheDirectoryURL, withIntermediateDirectories: true)
    }

    private nonisolated static func touchCacheFileLocked(_ fileURL: URL) {
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: fileURL.path
        )
    }

    private nonisolated static func trimDiskCacheIfNeededLocked() {
        guard !Task.isCancelled else { return }
        let files = cacheFilesLocked()
        var totalBytes = files.reduce(Int64(0)) { $0 + $1.byteCount }
        let capacity = Int64(withStateLock { diskCapacityBytes })
        guard totalBytes > capacity else { return }

        for file in files.sorted(by: { $0.modificationDate < $1.modificationDate }) {
            guard !Task.isCancelled else { return }
            try? FileManager.default.removeItem(at: file.url)
            totalBytes -= file.byteCount
            if totalBytes <= capacity {
                break
            }
        }
    }

    private nonisolated static func diskUsageBytesLocked() -> Int64 {
        cacheFilesLocked().reduce(Int64(0)) { $0 + $1.byteCount }
    }

    private nonisolated static func cacheFilesLocked() -> [DiskCacheFile] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: cacheDirectoryURL,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        )) ?? []

        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else {
                return nil
            }
            return DiskCacheFile(
                url: url,
                byteCount: Int64(values.fileSize ?? 0),
                modificationDate: values.contentModificationDate ?? .distantPast
            )
        }
    }

    private nonisolated struct CachedComicDetail: Codable {
        let version: Int
        let cachedAt: Date
        let detail: ComicDetailInfo
    }

    private nonisolated struct DiskCacheFile {
        let url: URL
        let byteCount: Int64
        let modificationDate: Date
    }
}
