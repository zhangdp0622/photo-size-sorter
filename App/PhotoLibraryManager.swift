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

        var formattedSize: String {
            ByteCountFormatter.string(fromByteCount: byteSize, countStyle: .file)
        }

        static func == (lhs: AssetItem, rhs: AssetItem) -> Bool {
            lhs.id == rhs.id && lhs.byteSize == rhs.byteSize
        }
    }

    @Published private(set) var state: LoadState = .idle
    @Published var sortOption: SortOption = .size
    @Published var descending = true
    @Published var searchText = ""
    @Published var minSizeMB = ""
    @Published var maxSizeMB = ""

    private var allItems: [AssetItem] = []
    private var isObserving = false

    /// 1 MB = 1024 × 1024 字节，与 ByteCountFormatter(.file) 的显示口径一致。
    private static let bytesPerMB = 1_048_576.0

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

    func load(limited: Bool? = nil) async {
        let isLimited = limited ?? (PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited)
        state = .loading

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
            let primarySize = resources.filter { primaryTypes.contains($0.type) }
                .map(Self.resourceByteSize)
                .max() ?? 0
            let pairedSize = resources.filter { $0.type == .pairedVideo || $0.type == .audio }
                .reduce(Int64(0)) { $0 + Self.resourceByteSize($1) }
            let size = primarySize + pairedSize

            let category = Self.categorize(asset: asset, resources: resources)

            items.append(
                AssetItem(
                    id: asset.localIdentifier,
                    filename: resources.first?.originalFilename ?? "未命名",
                    byteSize: size,
                    category: category,
                    creationDate: asset.creationDate,
                    asset: asset
                )
            )
        }

        allItems = items
        sortItems(limited: isLimited)
    }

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

    func clearFilters() {
        searchText = ""
        minSizeMB = ""
        maxSizeMB = ""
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
