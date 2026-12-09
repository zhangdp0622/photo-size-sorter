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

    struct AssetItem: Identifiable, Equatable {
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

    private var allItems: [AssetItem] = []
    private var isObserving = false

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

    /// 冷启动：先恢复缓存实现秒开，随后后台静默刷新。
    /// - Parameters:
    ///   - limited: 是否有限访问
    ///   - useCache: 是否先用缓存填充界面
    func load(limited: Bool? = nil, useCache: Bool = true) async {
        let isLimited = limited ?? (PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited)
        let restored = useCache && restoreFromCache(limited: isLimited)
        if !restored {
            state = .loading
        }
        await performFullScan(limited: isLimited)
    }

    /// 用户点「同步」时调用：强制重新扫描（仍会先用缓存保持界面不空）。
    func syncNow() async {
        await load(limited: nil, useCache: true)
    }

    /// 真正遍历相册的耗时操作。
    private func performFullScan(limited: Bool) async {
        isRefreshing = true
        defer { isRefreshing = false }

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
                .map(Self.resourceByteSize)
                .max() ?? 0
            let pairedSize = resources.filter { $0.type == .pairedVideo || $0.type == .audio }
                .reduce(Int64(0)) { $0 + Self.resourceByteSize($1) }
            let size = primarySize + pairedSize

            // locallyAvailable 是非公开 KVC，运行时用 value(forKey:) 读取；取不到时按本机可用处理。
            let needsDownload = primaryResources.contains { resource in
                guard let flag = resource.value(forKey: "locallyAvailable") as? NSNumber else { return false }
                return !flag.boolValue
            }

            let category = Self.categorize(asset: asset, resources: resources)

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

        allItems = items
        lastSyncDate = Date()
        saveCache(items)
        sortItems(limited: limited)
    }

    // MARK: - 缓存读写

    private static var cacheFileURL: URL? {
        guard let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        return dir.appendingPathComponent("photosorter-metadata-v1.json")
    }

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
        guard let url = Self.cacheFileURL,
              let data = try? Data(contentsOf: url),
              let cache = try? JSONDecoder().decode(AssetCache.self, from: data),
              cache.version == Self.cacheVersion
        else { return nil }
        return cache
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
        sortItems(limited: limited)
        return true
    }

    // MARK: - 分类与排序

    /// 相册里的 GIF 存成 image 类型，靠资源 UTI / 文件名后缀识别。
    /// 实况动图同样是 image + .photoLive，需要放在 GIF 之前判断。
    private static func categorize(asset: PHAsset, resources: [PHAssetResource]) -> MediaCategory {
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

    func delete(items: [AssetItem]) async throws {
        let assets = items.map { $0.asset } as NSArray
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(assets)
        }
    }

    // dataSize 是 iOS 27 SDK 才公开的属性；CI 用 Xcode 16.4，改用 KVC 读取旧键。
    private static func resourceByteSize(_ resource: PHAssetResource) -> Int64 {
        (resource.value(forKey: "fileSize") as? NSNumber)?.int64Value ?? 0
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.load()
        }
    }
}
