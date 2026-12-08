import Foundation
import Photos
import UIKit
import AVFoundation

/// 单个资源的内容加载器：缩略图 / 原图 / GIF 动图 / 实况动图 / 视频。
@MainActor
final class AssetMediaLoader: ObservableObject {
    @Published private(set) var thumbnail: UIImage?
    @Published private(set) var fullImage: UIImage?
    @Published private(set) var gifImage: UIImage?
    @Published private(set) var livePhoto: PHLivePhoto?
    @Published private(set) var playerItem: AVPlayerItem?

    private var requests: [PHImageRequestID] = []

    func cancelAll() {
        requests.forEach { PHImageManager.default().cancelImageRequest($0) }
        requests.removeAll()
    }

    func loadThumbnail(asset: PHAsset, size: CGSize) async {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        thumbnail = await requestImage(asset: asset, size: size, options: options)
    }

    func loadFullImage(asset: PHAsset) async {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .none
        options.isNetworkAccessAllowed = true
        fullImage = await requestImage(asset: asset, size: PHImageManagerMaximumSize, options: options)
    }

    func loadGIF(asset: PHAsset) async {
        let data = await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            let id = PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                continuation.resume(returning: data)
            }
            requests.append(id)
        }
        if let data {
            gifImage = UIImage(data: data)
        }
    }

    func loadLivePhoto(asset: PHAsset, targetSize: CGSize) async {
        let options = PHLivePhotoRequestOptions()
        options.deliveryMode = .opportunistic
        options.isNetworkAccessAllowed = true
        livePhoto = await withCheckedContinuation { continuation in
            let id = PHImageManager.default().requestLivePhoto(
                for: asset,
                targetSize: targetSize,
                contentMode: .aspectFit,
                options: options
            ) { photo, _ in
                continuation.resume(returning: photo)
            }
            requests.append(id)
        }
    }

    func loadVideo(asset: PHAsset) async {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .automatic
        let item = await withCheckedContinuation { continuation in
            let id = PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { avAsset, _, _ in
                continuation.resume(returning: avAsset)
            }
            requests.append(id)
        }
        if let avAsset = item {
            playerItem = AVPlayerItem(asset: avAsset)
        }
    }

    /// requestImage 在非 opportunistic 下仍可能先回调降级图再回调高质量图，
    /// 这里只接受第一次有内容的回调，避免 continuation 重复 resume 崩溃。
    private func requestImage(asset: PHAsset, size: CGSize, options: PHImageRequestOptions) async -> UIImage? {
        await withCheckedContinuation { continuation in
            var resumed = false
            let id = PHImageManager.default().requestImage(
                for: asset,
                targetSize: size,
                contentMode: .aspectFit,
                options: options
            ) { image, info in
                guard !resumed else { return }
                if let image {
                    resumed = true
                    continuation.resume(returning: image)
                } else if info?[PHImageCancelledKey] as? Bool == true || info?[PHImageErrorKey] != nil {
                    resumed = true
                    continuation.resume(returning: nil)
                }
            }
            requests.append(id)
        }
    }
}
