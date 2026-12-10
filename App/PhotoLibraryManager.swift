import Foundation
import Photos

enum MediaCategory: String, CaseIterable, Identifiable {
    case video = "视频"
    case image = "图片"
    case gif = "GIF"
    case livePhoto = "实况动图"

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .video: return "video"
        case .image: return "photo"
        case .gif: return "photo"
        case .livePhoto: return "livephoto"
        }
    }
}

enum SortOption: String, CaseIterable, Identifiable {
    case size = "大小"
    case date = "日期"
    case filename = "文件名"

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .size: return "arrow.up.arrow.down"
        case .date: return "calendar"
        case .filename: return "textformat"
        }
    }
}

/// 批量删除的部分失败结果：系统对单批里的无效/只读资源会整批回滚（PHPhotosErrorDomain 3301），
/// 因此改为分批 + 逐个兜底，把真正删不掉的项目列出来告诉用户。
enum PhotoDeleteError: LocalizedError {
    case partialFailed([String])

    var errorDescription: String? {
        switch self {
        case .partialFailed(let names):
            let sample = names.prefix(3).joined(separator: "、")
            let more = names.count > 3 ? " 等 \(names.count) 项" : ""
            return "有 \(names.count) 项未能删除（\(sample)\(more)）。这些项目可能位于 iCloud 共享相册或被系统锁定，其余项目已删除。"
        }
    }
}

// MARK: - 缓存模型（只存元数据，PHAsset 无法序列化，按 id 重新获取）

private struct AssetCacheEntry: Codable {
    let id: String
    let filename: String
    let byteSize: Int64
    let category: String
    let creationDate: Date?
    let needsDownload: Bool
}

private struct AssetCache: Codable {
    let version: Int
    let savedAt: Date
    let entries: [AssetCacheEntry]
}

@MainActor
final class PhotoLibraryManager: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {

    enum LoadState: Equatable {
        case idle
        case requesting
        case denied
        case loading
        case loaded(items: [AssetItem], limited: Bool)
        case failed(String)
    }

    /// 后台线程扫描出的临时数据会在线程间传递；字段全是值类型或不可变 PHAsset。
    struct AssetItem: Identifiable, Equatable, @unchecked Sendable {
        let id: String
        let filename: String
        let byteSize: Int64
        let category: MediaCategory
        let creationDate: Date?
        let asset: PHAsset
        /// true = 原件只在 iCloud，本机是占位图，打开时需要下载
        let needsDownload: Bool

        var formattedSize: String {
            ByteCountFormatter.string(fromByteCount: byteSize, countStyle: .file)
        }

        static func == (lhs: AssetItem, rhs: AssetItem) -> Bool {
            lhs.id == rhs.id && lhs.byteSize == rhs.byteSize
                && lhs.needsDownload == rhs.needsDownload
        }
    }

    @Published private(set) var state: LoadState = .idle
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastSyncDate: Date?
    @Published var sortOption: SortOption = .size
    @Published var descending = true
    @Published var searchText = ""
    @Published var minSizeMB = ""
    @Published var maxSizeMB = ""
    /// 是否显示「原件只在 iCloud、本机未下载」的图片/视频。
    /// 默认关闭：不勾选时这些内容不会出现在任何分类列表中。
    @Published var includeCloudItems = false
    /// 删除过程状态：批量删除时逐批推进，界面显示进度而不是假死。
    @Published private(set) var isDeleting = false
    @Published private(set) var deletionProgress: (done: Int, total: Int)?

    private var allItems: [AssetItem] = []
    private var isObserving = false
    /// 删除期间系统仍会发来大量变更通知，先挂起刷新，删完统一扫描一次。
    private var isMutating = false
    private var changeDebounceTask: Task<Void, Never>?
    private var cacheIsFresh = false

    /// 1 MB = 1024 × 1024 字节，与 ByteCountFormatter(.file) 的显示口径一致。
    private static let bytesPerMB = 1_048_576.0
    private static let cacheVersion = 1

    // MARK: - 生命周期

    func startObserving() {
        guard !isObserving else { return }
        PHPhotoLibrary.shared().register(self)
        isObserving = true
    }

    func requestAccessIfNeeded() async {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .notDetermined:
            state = .requesting
            let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            await apply(status: status)
        case .authorized, .limited, .denied, .restricted:
            await apply(status: PHPhotoLibrary.authorizationStatus(for: .readWrite))
        @unknown default:
            state = .failed("系统返回了未知的相册权限状态")
        }
    }

    private func apply(status: PHAuthorizationStatus) async {
        switch status {
        case .authorized:
            await load(limited: false)
        case .limited:
            await load(limited: true)
        case .denied, .restricted:
            state = .denied
        case .notDetermined:
            state = .idle
        @unknown default:
            state = .failed("系统返回了未知的相册权限状态")
        }
    }

    /// 冷启动：先恢复缓存实现秒开，缓存够新时不再扫描；否则后台静默刷新。
    /// - Parameters:
    ///   - limited: 是否有限访问
    ///   - useCache: 是否先用缓存填充界面
    ///   - force: 忽略缓存新鲜度，强制执行一次全量扫描
    func load(limited: Bool? = nil, useCache: Bool = true, force: Bool = false) async {
        let isLimited = limited ?? (PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited)
        let restored = useCache && restoreFromCache(limited: isLimited)
        if !restored {
            state = .loading
        } else if !force && cacheIsFresh {
            // 缓存足够新，直接显示，省掉每次启动的全量遍历。
            return
        }
        await performFullScan(limited: isLimited)
    }

    /// 用户点「同步」时调用：强制重新扫描（仍会先用缓存保持界面不空）。
    func syncNow() async {
        await load(limited: nil, useCache: true, force: true)
    }

    /// 真正遍历相册的耗时操作。PhotoKit 的 assetResources 对每张图都要读库，
    /// 放在 MainActor 上会把整个界面卡死（删掉一批后尤其明显），所以移到后台线程。
    private func performFullScan(limited: Bool) async {
        isRefreshing = true
        defer { isRefreshing = false }

        let items = await Task.detached(priority: .utility) {
            Self.scanAssets()
        }.value

        allItems = items
        lastSyncDate = Date()
        cacheIsFresh = true
        saveCache(items)
        sortItems(limited: limited)
    }

    /// 纯 PhotoKit 遍历，可在后台线程执行。
    nonisolated private static func scanAssets() -> [AssetItem] {
        let options = PHFetchOptions()
        options.includeAssetSourceTypes = [.typeUserLibrary, .typeCloudShared]
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let result = PHAsset.fetchAssets(with: options)

        var items: [AssetItem] = []
        items.reserveCapacity(result.count)

        result.enumerateObjects { asset, _, _ in
            let resources = PHAssetResource.assetResources(for: asset)

            // 主资源取最大的一份；Live Photo 叠加配对视频/音频，避免重复计数。
            let primaryTypes: [PHAssetResourceType] = [.photo, .video, .fullSizePhoto, .fullSizeVideo]
            let primaryResources = resources.filter { primaryTypes.contains($0.type) }
            let primarySize = primaryResources
                .map(resourceByteSize)
                .max() ?? 0
            let pairedSize = resources.filter { $0.type == .pairedVideo || $0.type == .audio }
                .reduce(Int64(0)) { $0 + resourceByteSize($1) }
            let size = primarySize + pairedSize

            // locallyAvailable 是非公开 KVC，运行时用 value(forKey:) 读取；取不到时按本机可用处理。
            let needsDownload = primaryResources.contains { resource in
                guard let flag = resource.value(forKey: "locallyAvailable") as? NSNumber else { return false }
                return !flag.boolValue
            }

            let category = categorize(asset: asset, resources: resources)

            items.append(
                AssetItem(
                    id: asset.localIdentifier,
                    filename: resources.first?.originalFilename ?? "未命名",
                    byteSize: size,
                    category: category,
                    creationDate: asset.creationDate,
                    asset: asset,
                    needsDownload: needsDownload
                )
            )
        }
        return items
    }

    // MARK: - 缓存读写

    /// 缓存放到 Application Support：Caches 目录会被系统随时清理，是「每次打开都要重新加载」的主因之一。
    private static var cacheFileURL: URL? {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let folder = dir.appendingPathComponent("PhotoSizeSorter", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("photosorter-metadata-v2.json")
    }

    /// 旧版在 Caches 的缓存，读一次用于平滑迁移。
    private static var legacyCacheFileURL: URL? {
        guard let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        return dir.appendingPathComponent("photosorter-metadata-v1.json")
    }

    /// 6 小时内的缓存视为新鲜，冷启动可跳过全量扫描。
    private static let cacheMaxAge: TimeInterval = 6 * 3600

    private func saveCache(_ items: [AssetItem]) {
        guard let url = Self.cacheFileURL else { return }
        let entries = items.map {
            AssetCacheEntry(
                id: $0.id,
                filename: $0.filename,
                byteSize: $0.byteSize,
                category: $0.category.rawValue,
                creationDate: $0.creationDate,
                needsDownload: $0.needsDownload
            )
        }
        let cache = AssetCache(version: Self.cacheVersion, savedAt: Date(), entries: entries)
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func loadCache() -> AssetCache? {
        let candidates = [Self.cacheFileURL, Self.legacyCacheFileURL].compactMap { $0 }
        for url in candidates {
            guard let data = try? Data(contentsOf: url),
                  let cache = try? JSONDecoder().decode(AssetCache.self, from: data),
                  cache.version == Self.cacheVersion
            else { continue }
            return cache
        }
        return nil
    }

    /// 用缓存的 id 批量取回 PHAsset（这一步很快），元数据直接用缓存值。
    private func restoreFromCache(limited: Bool) -> Bool {
        guard let cache = loadCache(), !cache.entries.isEmpty else { return false }

        let identifiers = cache.entries.map { $0.id }
        let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        var assetMap: [String: PHAsset] = [:]
        fetchResult.enumerateObjects { asset, _, _ in
            assetMap[asset.localIdentifier] = asset
        }

        let items = cache.entries.compactMap { entry -> AssetItem? in
            guard let asset = assetMap[entry.id],
                  let category = MediaCategory(rawValue: entry.category)
            else { return nil }
            return AssetItem(
                id: entry.id,
                filename: entry.filename,
                byteSize: entry.byteSize,
                category: category,
                creationDate: entry.creationDate,
                asset: asset,
                needsDownload: entry.needsDownload
            )
        }

        guard !items.isEmpty else { return false }
        allItems = items
        lastSyncDate = cache.savedAt
        cacheIsFresh = Date().timeIntervalSince(cache.savedAt) < Self.cacheMaxAge
        sortItems(limited: limited)
        return true
    }

    // MARK: - 分类与排序

    /// 相册里的 GIF 存成 image 类型，靠资源 UTI / 文件名后缀识别。
    /// 实况动图同样是 image + .photoLive，需要放在 GIF 之前判断。
    nonisolated private static func categorize(asset: PHAsset, resources: [PHAssetResource]) -> MediaCategory {
        switch asset.mediaType {
        case .video:
            return .video
        case .image:
            if asset.mediaSubtypes.contains(.photoLive) {
                return .livePhoto
            }
            let isGIF = resources.contains { resource in
                let uti = resource.uniformTypeIdentifier.lowercased()
                let name = resource.originalFilename.lowercased()
                return uti == "com.compuserve.gif" || name.hasSuffix(".gif")
            }
            return isGIF ? .gif : .image
        default:
            return .image
        }
    }

    private func sortItems(limited: Bool) {
        let sorted = allItems.sorted {
            descending ? $0.byteSize > $1.byteSize : $0.byteSize < $1.byteSize
        }
        state = .loaded(items: sorted, limited: limited)
    }

    /// 分类 → 文件名搜索 → 大小区间 → 排序，所有筛选统一在这里生效。
    func items(for category: MediaCategory) -> [AssetItem] {
        guard case .loaded(let items, _) = state else { return [] }

        var result = items.filter { $0.category == category }

        // iCloud 占位项默认不显示；只有勾选开关后才进入列表。
        if !includeCloudItems {
            result.removeAll { $0.needsDownload }
        }

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !query.isEmpty {
            result = result.filter { $0.filename.lowercased().contains(query) }
        }

        // 空串/非法输入经 Double() 得到 nil，表示该侧不设限。
        let minBytes = Double(minSizeMB).flatMap { $0 >= 0 ? $0 * Self.bytesPerMB : nil }
        let maxBytes = Double(maxSizeMB).flatMap { $0 >= 0 ? $0 * Self.bytesPerMB : nil }
        if let minBytes {
            result = result.filter { Double($0.byteSize) >= minBytes }
        }
        if let maxBytes {
            result = result.filter { Double($0.byteSize) <= maxBytes }
        }

        switch sortOption {
        case .size:
            result.sort { descending ? $0.byteSize > $1.byteSize : $0.byteSize < $1.byteSize }
        case .date:
            result.sort { a, b in
                switch (a.creationDate, b.creationDate) {
                case let (d1?, d2?):
                    return descending ? d1 > d2 : d1 < d2
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                default:
                    return false
                }
            }
        case .filename:
            result.sort { a, b in
                let order = a.filename.localizedCaseInsensitiveCompare(b.filename)
                return descending ? order == .orderedDescending : order == .orderedAscending
            }
        }

        return result
    }

    /// 投屏网页用的完整列表（不受分类/搜索/大小/iCloud 开关影响）。
    func castItems() -> [AssetItem] {
        guard case .loaded(let items, _) = state else { return [] }
        return items
    }

    var hasActiveFilters: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !minSizeMB.isEmpty
            || !maxSizeMB.isEmpty
    }

    var hasSizeFilter: Bool {
        !minSizeMB.isEmpty || !maxSizeMB.isEmpty
    }

    /// 筛选面板里是否有激活项，用于工具栏图标高亮。
    var hasFilterPanelActive: Bool {
        hasActiveFilters || includeCloudItems
    }

    /// 当前分类中因未开启 iCloud 开关而被隐藏的项数，用于列表页脚提示。
    func hiddenCloudCount(for category: MediaCategory) -> Int {
        guard case .loaded(let items, _) = state, !includeCloudItems else { return 0 }
        return items.filter { $0.category == category && $0.needsDownload }.count
    }

    func clearFilters() {
        searchText = ""
        minSizeMB = ""
        maxSizeMB = ""
        includeCloudItems = false
    }

    /// 分批删除：一次塞几十个 asset 给 performChanges，只要其中一个无效/只读，
    /// 系统就会整批回滚并抛 PHPhotosErrorDomain 3301。分批 + 逐个兜底可以保住能删的项目。
    func delete(items: [AssetItem]) async throws {
        guard !items.isEmpty else { return }

        isMutating = true
        isDeleting = true
        deletionProgress = (0, items.count)
        defer {
            isMutating = false
            isDeleting = false
            deletionProgress = nil
        }

        var failedNames: [String] = []
        let batchSize = 20
        var done = 0

        while done < items.count {
            let end = min(done + batchSize, items.count)
            let batch = Array(items[done..<end])

            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.deleteAssets(batch.map { $0.asset } as NSArray)
                }
            } catch {
                // 整批失败时逐个重试，把真正删不掉的挑出来，而不是全部回滚。
                for item in batch {
                    do {
                        try await PHPhotoLibrary.shared().performChanges {
                            PHAssetChangeRequest.deleteAssets([item.asset] as NSArray)
                        }
                    } catch {
                        failedNames.append(item.filename)
                    }
                }
            }

            done = end
            deletionProgress = (done, items.count)
        }

        // 删除完成后统一刷新一次，避免系统连续通知引发反复全量扫描。
        await performFullScan(limited: PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited)

        if !failedNames.isEmpty {
            throw PhotoDeleteError.partialFailed(failedNames)
        }
    }

    // dataSize 是 iOS 27 SDK 才公开的属性；CI 用 Xcode 16.4，改用 KVC 读取旧键。
    nonisolated private static func resourceByteSize(_ resource: PHAssetResource) -> Int64 {
        (resource.value(forKey: "fileSize") as? NSNumber)?.int64Value ?? 0
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in
            guard let self, !self.isMutating else { return }
            // 系统一次删除会发来多条通知，合并成一次延迟刷新。
            self.changeDebounceTask?.cancel()
            self.changeDebounceTask = Task { @MainActor [weak self] in
                guard let self else { return }
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard !Task.isCancelled else { return }
                await self.load(force: true)
            }
        }
    }
}
