import Foundation
import Photos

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
        enum MediaKind: String {
            case image = "照片"
            case video = "视频"
            case livePhoto = "实况照片"
            case unknown = "其他"

            var symbolName: String {
                switch self {
                case .image: return "photo"
                case .video: return "video"
                case .livePhoto: return "livephoto"
                case .unknown: return "square.on.circle"
                }
            }
        }

        let id: String
        let filename: String
        let byteSize: Int64
        let kind: MediaKind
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
    @Published var descending = true

    private var allItems: [AssetItem] = []
    private var isObserving = false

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

            // 主资源取最大的一份，避免「原图 + 编辑图」重复计数；Live Photo 再叠加配对视频/音频。
            let primaryTypes: [PHAssetResourceType] = [.photo, .video, .fullSizePhoto, .fullSizeVideo]
            let primarySize = resources.filter { primaryTypes.contains($0.type) }
                .map(Self.resourceByteSize)
                .max() ?? 0
            let pairedSize = resources.filter { $0.type == .pairedVideo || $0.type == .audio }
                .reduce(Int64(0)) { $0 + Self.resourceByteSize($1) }
            let size = primarySize + pairedSize

            let kind: AssetItem.MediaKind
            switch asset.mediaType {
            case .image:
                kind = asset.mediaSubtypes.contains(.photoLive) ? .livePhoto : .image
            case .video:
                kind = .video
            default:
                kind = .unknown
            }

            items.append(
                AssetItem(
                    id: asset.localIdentifier,
                    filename: resources.first?.originalFilename ?? "未命名",
                    byteSize: size,
                    kind: kind,
                    creationDate: asset.creationDate,
                    asset: asset
                )
            )
        }

        allItems = items
        sortItems(limited: isLimited)
    }

    func resort() {
        sortItems(limited: PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited)
    }

    private func sortItems(limited: Bool) {
        let sorted = allItems.sorted {
            descending ? $0.byteSize > $1.byteSize : $0.byteSize < $1.byteSize
        }
        state = .loaded(items: sorted, limited: limited)
    }

    // dataSize 是 iOS 27 SDK 才公开的属性；当前 CI 用 Xcode 16.4，改用 KVC 读取旧键。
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
