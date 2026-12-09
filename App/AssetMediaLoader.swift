import Foundation
import Photos
import UIKit
import AVFoundation
import ImageIO

/// 单个资源的内容加载器：缩略图 / 原图 / GIF 动图 / 实况动图 / 视频。
///
/// 重要：全部采用「回调 + 代际守卫」而不是 withCheckedContinuation。
/// Photos 的很多请求会回调多次（先低清后高清），用 continuation 会重复 resume 直接闪退。
@MainActor
final class AssetMediaLoader: ObservableObject {

    enum LoadPhase: Equatable {
        case idle
        case loading
        case downloading
        case loaded
        case cancelled
        case failed(String)

        var message: String {
            switch self {
            case .idle: return "准备载入…"
            case .loading: return "正在载入…"
            case .downloading: return "正在从 iCloud 下载，请在 Wi-Fi 下稍候…"
            case .loaded: return "载入完成"
            case .cancelled: return "已取消"
            case .failed(let text): return text
            }
        }
    }

    @Published private(set) var phase: LoadPhase = .idle
    @Published private(set) var thumbnail: UIImage?
    @Published private(set) var fullImage: UIImage?
    @Published private(set) var gifImage: UIImage?
    @Published private(set) var livePhoto: PHLivePhoto?
    @Published private(set) var playerItem: AVPlayerItem?

    private var requests: [PHImageRequestID] = []
    /// 每次 cancel/重新加载都会递增，旧请求的回调因此被忽略。
    private var generation = 0

    func cancelAll() {
        generation += 1
        requests.forEach { PHImageManager.default().cancelImageRequest($0) }
        requests.removeAll()
        phase = .cancelled
    }

    func reset() {
        cancelAll()
        phase = .idle
        fullImage = nil
        gifImage = nil
        livePhoto = nil
        playerItem = nil
    }

    // MARK: - 缩略图

    /// 缩略图不允许联网下载，保证列表滚动流畅；云端项目显示占位图即可。
    func loadThumbnail(asset: PHAsset, size: CGSize) {
        let token = generation
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = false

        let id = PHImageManager.default().requestImage(
            for: asset,
            targetSize: size,
            contentMode: .aspectFill,
            options: options
        ) { [weak self] image, _ in
            guard let self, let image else { return }
            DispatchQueue.main.async {
                guard token == self.generation else { return }
                self.thumbnail = image
            }
        }
        requests.append(id)
    }

    // MARK: - 原图

    func loadFullImage(asset: PHAsset) {
        phase = .loading
        let token = generation
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .none
        options.isNetworkAccessAllowed = true
        installProgress(options) { [weak self] in
            guard let self else { return }
            DispatchQueue.main.async {
                if token == self.generation { self.phase = .downloading }
            }
        }

        let id = PHImageManager.default().requestImage(
            for: asset,
            targetSize: PHImageManagerMaximumSize,
            contentMode: .aspectFit,
            options: options
        ) { [weak self] image, info in
            guard let self else { return }
            DispatchQueue.main.async {
                guard token == self.generation else { return }
                if let image {
                    self.fullImage = image
                    self.phase = .loaded
                } else if Self.isInCloud(info) {
                    self.phase = .downloading
                } else if Self.isCancelled(info) {
                    self.phase = .cancelled
                } else {
                    self.phase = .failed("无法载入原图，请检查网络或稍后重试。")
                }
            }
        }
        requests.append(id)
    }

    // MARK: - GIF

    func loadGIF(asset: PHAsset) {
        phase = .loading
        let token = generation
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        installProgress(options) { [weak self] in
            guard let self else { return }
            DispatchQueue.main.async {
                if token == self.generation { self.phase = .downloading }
            }
        }

        let id = PHImageManager.default().requestImageDataAndOrientation(
            for: asset,
            options: options
        ) { [weak self] data, _, _, info in
            guard let self else { return }
            DispatchQueue.main.async {
                guard token == self.generation else { return }
                if let data, let animated = Self.animatedGIF(from: data) {
                    self.gifImage = animated
                    self.phase = .loaded
                } else if Self.isInCloud(info) {
                    self.phase = .downloading
                } else if Self.isCancelled(info) {
                    self.phase = .cancelled
                } else {
                    self.phase = .failed("无法载入动图。")
                }
            }
        }
        requests.append(id)
    }

    // MARK: - 实况动图

    func loadLivePhoto(asset: PHAsset) {
        phase = .loading
        let token = generation
        let options = PHLivePhotoRequestOptions()
        // 必须用 highQualityFormat：opportunistic 会多次回调，旧代码用 continuation 会重复 resume 崩溃。
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        installProgress(options) { [weak self] in
            guard let self else { return }
            DispatchQueue.main.async {
                if token == self.generation { self.phase = .downloading }
            }
        }

        // 不使用 PHImageManagerMaximumSize：实况照片附带视频，超大 targetSize 极易内存溢出闪退。
        let target = Self.screenTargetSize
        let id = PHImageManager.default().requestLivePhoto(
            for: asset,
            targetSize: target,
            contentMode: .aspectFit,
            options: options
        ) { [weak self] photo, info in
            guard let self else { return }
            DispatchQueue.main.async {
                guard token == self.generation else { return }
                if let photo {
                    self.livePhoto = photo
                    self.phase = .loaded
                } else if Self.isInCloud(info) {
                    self.phase = .downloading
                } else if Self.isCancelled(info) {
                    self.phase = .cancelled
                } else {
                    self.phase = .failed("无法载入实况动图。")
                }
            }
        }
        requests.append(id)
    }

    // MARK: - 视频

    func loadVideo(asset: PHAsset) {
        phase = .loading
        let token = generation
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .automatic
        installProgress(options) { [weak self] in
            guard let self else { return }
            DispatchQueue.main.async {
                if token == self.generation { self.phase = .downloading }
            }
        }

        let id = PHImageManager.default().requestAVAsset(
            forVideo: asset,
            options: options
        ) { [weak self] avAsset, _, info in
            guard let self else { return }
            DispatchQueue.main.async {
                guard token == self.generation else { return }
                if let avAsset {
                    self.playerItem = AVPlayerItem(asset: avAsset)
                    self.phase = .loaded
                } else if Self.isInCloud(info) {
                    self.phase = .downloading
                } else if Self.isCancelled(info) {
                    self.phase = .cancelled
                } else {
                    self.phase = .failed("无法载入视频。")
                }
            }
        }
        requests.append(id)
    }

    // MARK: - 工具

    private static var screenTargetSize: CGSize {
        let bounds = UIScreen.main.bounds
        let scale = UIScreen.main.scale
        return CGSize(width: bounds.width * scale, height: bounds.height * scale)
    }

    private func installProgress(_ options: PHImageRequestOptions, _ handler: @escaping () -> Void) {
        options.progressHandler = { _, _, _, _ in handler() }
    }

    private func installProgress(_ options: PHLivePhotoRequestOptions, _ handler: @escaping () -> Void) {
        options.progressHandler = { _, _, _, _ in handler() }
    }

    private func installProgress(_ options: PHVideoRequestOptions, _ handler: @escaping () -> Void) {
        options.progressHandler = { _, _, _, _ in handler() }
    }

    private static func isInCloud(_ info: [AnyHashable: Any]?) -> Bool {
        guard let info else { return false }
        // 只用公开 API 判断，避免硬编码错误域/错误码带来的 SDK 差异风险。
        if let flag = info[PHImageResultIsInCloudKey] as? NSNumber, flag.boolValue { return true }
        if let error = info[PHImageErrorKey] as? NSError,
           let inCloud = error.userInfo[PHImageResultIsInCloudKey] as? NSNumber {
            return inCloud.boolValue
        }
        return false
    }

    private static func isCancelled(_ info: [AnyHashable: Any]?) -> Bool {
        guard let info else { return false }
        return (info[PHImageCancelledKey] as? NSNumber)?.boolValue == true
    }

    /// UIImage(data:) 对 GIF 只取第一帧，必须自己拆帧再合成 animatedUIImage 才会动。
    private static func animatedGIF(from data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return UIImage(data: data)
        }
        let frameCount = CGImageSourceGetCount(source)
        guard frameCount > 1 else { return UIImage(data: data) }

        var frames: [UIImage] = []
        var totalDuration: TimeInterval = 0
        for index in 0..<frameCount {
            guard let cgImage = CGImageSourceCreateImageAtIndex(source, index, nil) else { continue }
            frames.append(UIImage(cgImage: cgImage))
            totalDuration += frameDuration(source: source, index: index)
        }
        guard !frames.isEmpty else { return UIImage(data: data) }
        return UIImage.animatedImage(with: frames, duration: max(totalDuration, 0.1))
    }

    private static func frameDuration(source: CGImageSource, index: Int) -> TimeInterval {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? NSDictionary,
              let gif = properties[kCGImagePropertyGIFDictionary] as? NSDictionary
        else { return 0.1 }

        let raw: Double
        if let unclamped = gif[kCGImagePropertyGIFUnclampedDelayTime] as? NSNumber {
            raw = unclamped.doubleValue
        } else if let delay = gif[kCGImagePropertyGIFDelayTime] as? NSNumber {
            raw = delay.doubleValue
        } else {
            raw = 0.1
        }
        return min(max(raw, 0.02), 0.5)
    }
}
