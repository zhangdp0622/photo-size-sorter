import SwiftUI
import Photos
import PhotosUI
import AVKit
import AVFoundation
import UIKit

/// 全局唯一的视频播放器。
/// 崩溃根因：TabView(.page) 会回收离开的页面并重建，若每个视频页各自持有 AVPlayer，
/// 左滑回去时旧 AVPlayer 还在播放/观察 AVPlayerItem，新页面又对同一资源新建播放器，
/// 违反「一个 AVPlayerItem 只能归属一个 AVPlayer」的铁律，并伴随 representable 拆除时
/// KVO 未移除就释放 → 必崩。改为单一播放器后，页面回收只影响占位视图，不影响播放器生命周期。
@MainActor
final class VideoPlaybackStore: ObservableObject {
    enum PlaybackPhase: Equatable {
        case idle
        case loading
        case downloading
        case ready
        case failed(String)

        var message: String {
            switch self {
            case .idle: return "准备播放…"
            case .loading: return "正在载入视频…"
            case .downloading: return "正在从 iCloud 下载，请在 Wi-Fi 下稍候…"
            case .ready: return ""
            case .failed(let text): return text
            }
        }
    }

    @Published private(set) var player: AVPlayer?
    @Published private(set) var phase: PlaybackPhase = .idle

    private var requestID: PHImageRequestID?
    private var generation = 0
    private var currentAssetID: String?

    /// 播放指定资源；若是当前正在播放的同一个资源，直接续播不重建。
    func play(asset: PHAsset, assetID: String) {
        if currentAssetID == assetID {
            if phase == .ready { player?.play() }
            return
        }

        currentAssetID = assetID
        generation += 1
        let token = generation

        if let requestID {
            PHImageManager.default().cancelImageRequest(requestID)
            self.requestID = nil
        }

        phase = .loading
        // 只暂停旧播放器，不立即置 nil：等新 player 就绪后一次性替换，
        // 让 SwiftUI 在新的 VideoPlayer 挂载后才释放旧的，避免 KVO 未移除就 dealloc。
        player?.pause()

        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .automatic
        options.progressHandler = { [weak self] _, _, _, _ in
            guard let self else { return }
            DispatchQueue.main.async {
                if token == self.generation { self.phase = .downloading }
            }
        }

        requestID = PHImageManager.default().requestAVAsset(
            forVideo: asset,
            options: options
        ) { [weak self] avAsset, _, _ in
            guard let self else { return }
            DispatchQueue.main.async {
                guard token == self.generation else { return }
                guard let avAsset else {
                    self.phase = .failed("无法载入视频，请检查网络或稍后重试。")
                    return
                }
                let newPlayer = AVPlayer(playerItem: AVPlayerItem(asset: avAsset))
                self.player = newPlayer
                self.phase = .ready
                newPlayer.play()
            }
        }
    }

    func pause() {
        player?.pause()
    }

    func stop() {
        generation += 1
        if let requestID {
            PHImageManager.default().cancelImageRequest(requestID)
            self.requestID = nil
        }
        player?.pause()
        player = nil
        currentAssetID = nil
        phase = .idle
    }
}

/// 详情页：接收当前分类排序后的完整列表，支持左右滑动切换。
/// 注意：这里不再使用 TabView(.page)。原因有两处：
/// 1. 它自带的页码圆点会与 AVPlayer 底部进度条重叠；
/// 2. 它的翻页手势会跟进度条拖动冲突，一拖进度条就翻到下一个视频。
/// 改为自绘偏移 + DragGesture，并把「起点在底部进度条区域」的滑动排除掉。
struct AssetDetailView: View {
    let items: [PhotoLibraryManager.AssetItem]
    let initialIndex: Int
    let library: PhotoLibraryManager

    @Environment(\.dismiss) private var dismiss
    @State private var currentIndex: Int
    /// 手指拖动时的横向偏移，松手后归零。
    @State private var dragOffset: CGFloat = 0
    @StateObject private var videoStore = VideoPlaybackStore()
    @State private var showingDeleteConfirm = false
    @State private var deleteErrorMessage: String?

    /// 底部进度条禁滑区高度（pt）。AVPlayer 的时间条 + 控制按钮大约占底部 90pt，
    /// 留 110pt 余量，确保在这段区域内滑动只操作进度条，不触发翻页。
    private let bottomControlInset: CGFloat = 110

    /// 退出详情时恢复竖屏用。默认单 window 场景取第一个即可。
    private static var interfaceIsLandscape: Bool {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first?
            .windows
            .first else { return false }
        return window.bounds.width > window.bounds.height
    }

    init(items: [PhotoLibraryManager.AssetItem], initialIndex: Int, library: PhotoLibraryManager) {
        self.items = items
        self.initialIndex = min(max(initialIndex, 0), max(items.count - 1, 0))
        self.library = library
        _currentIndex = State(initialValue: self.initialIndex)
    }

    private var currentItem: PhotoLibraryManager.AssetItem? {
        guard items.indices.contains(currentIndex) else { return nil }
        return items[currentIndex]
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ZStack {
                    Color.black.ignoresSafeArea()

                    if items.isEmpty {
                        Text("没有可查看的内容")
                            .foregroundStyle(Color.white)
                    } else if let item = currentItem {
                        DetailPage(
                            item: item,
                            isCurrent: true,
                            videoStore: videoStore
                        )
                        .offset(x: dragOffset)
                    }

                    // 文件名浮层：navigationTitle 在黑色导航栏 + 视频内容下几乎不可见，
                    // 这里单独画一个半透明胶囊，图片/视频/动图/实况统一可见。
                    if let item = currentItem {
                        VStack(spacing: 0) {
                            HStack(spacing: 10) {
                                // 文件名 + 位置计数，替代被移除的 TabView 页码圆点。
                                HStack(spacing: 6) {
                                    Text(item.filename)
                                        .font(.footnote)
                                        .foregroundStyle(Color.white)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    if items.count > 1 {
                                        Text("\(currentIndex + 1)/\(items.count)")
                                            .font(.caption2)
                                            .foregroundStyle(Color.white.opacity(0.65))
                                            .fixedSize()
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Color.black.opacity(0.62), in: Capsule())
                                .accessibilityLabel("文件名 \(item.filename)，第 \(currentIndex + 1) 项，共 \(items.count) 项")

                                Spacer(minLength: 8)

                                // 横屏切换：plist 已声明支持三个方向，这里主动请求旋转。
                                Button {
                                    let toLandscape = geo.size.width <= geo.size.height
                                    toggleOrientation(toLandscape: toLandscape)
                                } label: {
                                    Image(systemName: geo.size.width > geo.size.height ? "rectangle.portrait" : "rectangle")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(Color.white)
                                        .frame(width: 34, height: 34)
                                        .background(Color.black.opacity(0.62), in: Circle())
                                }
                                .accessibilityLabel(geo.size.width > geo.size.height ? "切换竖屏" : "切换横屏")
                            }
                            .padding(.horizontal, 16)
                            .padding(.top, 8)

                            Spacer()
                        }
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 40)
                        .onChanged { value in
                            guard items.count > 1 else { return }
                            // 关键：起点落在底部控制区时完全不接管手势，交给 AVPlayer 进度条。
                            guard value.startLocation.y < geo.size.height - bottomControlInset else { return }
                            dragOffset = value.translation.width
                        }
                        .onEnded { value in
                            defer {
                                withAnimation(.easeOut(duration: 0.18)) { dragOffset = 0 }
                            }
                            guard value.startLocation.y < geo.size.height - bottomControlInset else { return }
                            guard items.count > 1 else { return }

                            let threshold = min(CGFloat(80), geo.size.width * 0.18)
                            if value.translation.width < -threshold, currentIndex < items.count - 1 {
                                currentIndex += 1
                            } else if value.translation.width > threshold, currentIndex > 0 {
                                currentIndex -= 1
                            }
                        }
                )
            }
            // 首次打开时 onChange 不触发，主动同步一次当前页视频。
            .onAppear {
                syncVideoForCurrentPage()
            }
            .onChange(of: currentIndex) { _, _ in
                syncVideoForCurrentPage()
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    if currentItem != nil {
                        Button(role: .destructive) {
                            showingDeleteConfirm = true
                        } label: {
                            Image(systemName: "trash")
                        }
                        .accessibilityLabel("删除")
                    }
                }
            }
            .alert("确认删除这 1 项？", isPresented: $showingDeleteConfirm) {
                Button("删除", role: .destructive) {
                    Task { await deleteCurrent() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("删除后会进入「最近删除」，30 天后才彻底清除。")
            }
            .alert("删除失败", isPresented: Binding(
                get: { deleteErrorMessage != nil },
                set: { if !$0 { deleteErrorMessage = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(deleteErrorMessage ?? "未知错误")
            }
            // 整个详情页关闭时一次性释放播放器，并恢复竖屏。
            .onDisappear {
                videoStore.stop()
                if Self.interfaceIsLandscape {
                    setOrientation(.portrait)
                }
            }
        }
    }

    /// 把共享播放器的播放源同步到当前页；非视频页只暂停不释放。
    private func syncVideoForCurrentPage() {
        guard let item = currentItem else {
            videoStore.stop()
            return
        }
        if item.category == .video {
            videoStore.play(asset: item.asset, assetID: item.id)
        } else {
            videoStore.pause()
        }
    }

    /// 主动请求界面旋转。iOS 16+ 用 requestGeometryUpdate；
    /// UIDevice.setValue 作为兼容兜底，保证方向锁开启时也能强制切换。
    private func setOrientation(_ orientation: UIInterfaceOrientation) {
        let mask: UIInterfaceOrientationMask = orientation.isLandscape ? .landscapeRight : .portrait
        if #available(iOS 16.0, *) {
            Task { @MainActor in
                if let scene = UIApplication.shared.connectedScenes
                    .compactMap({ $0 as? UIWindowScene })
                    .first {
                    let preferences = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: mask)
                    await scene.requestGeometryUpdate(preferences)
                }
            }
        }
        UIDevice.current.setValue(orientation.rawValue, forKey: "orientation")
        UIViewController.attemptRotationToDeviceOrientation()
    }

    private func toggleOrientation(toLandscape: Bool) {
        setOrientation(toLandscape ? .landscapeRight : .portrait)
    }

    private func deleteCurrent() async {
        guard let item = currentItem else { return }
        do {
            try await library.delete(items: [item])
            dismiss()
        } catch {
            deleteErrorMessage = error.localizedDescription
        }
    }
}

// MARK: - 单页内容

private struct DetailPage: View {
    let item: PhotoLibraryManager.AssetItem
    let isCurrent: Bool
    @ObservedObject var videoStore: VideoPlaybackStore

    @StateObject private var loader = AssetMediaLoader()
    @Environment(\.dismiss) private var dismiss

    /// 视频页：只有当前页才挂载播放器视图，相邻页仅显示黑底占位。
    /// 这样页面回收/重建时，播放器不受影响——它属于上层共享 store。
    @ViewBuilder
    private var videoContent: some View {
        if !isCurrent {
            Color.black
        } else if videoStore.phase == .ready, let player = videoStore.player {
            VideoPlayer(player: player)
        } else {
            VStack(spacing: 16) {
                if videoStore.phase == .downloading || videoStore.phase == .loading {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(Color.white)
                }
                Text(videoStore.phase.message)
                    .font(.subheadline)
                    .foregroundStyle(Color.white.opacity(0.85))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
        }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            switch item.category {
            case .image:
                if let image = loader.fullImage {
                    ZoomableImageView(image: image)
                } else {
                    loadingLayer
                }
            case .gif:
                if let image = loader.gifImage {
                    AnimatedImageView(image: image)
                } else {
                    loadingLayer
                }
            case .livePhoto:
                if let photo = loader.livePhoto {
                    LivePhotoView(photo: photo)
                } else {
                    loadingLayer
                }
            case .video:
                videoContent
            }

            // 云端原件提示：图片/动图看 loader，视频看共享播放器状态。
            if item.needsDownload && !isCloudReady {
                VStack {
                    Label("原件在 iCloud · 打开时将下载", systemImage: "icloud.and.arrow.down")
                        .font(.caption)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.65), in: Capsule())
                        .foregroundStyle(Color.white)
                    Spacer()
                }
                .padding(.top, 44)
                .allowsHitTesting(false)
            }
        }
        .onAppear {
            startLoad()
        }
        .onDisappear {
            // 视频交给共享 store 管理，这里只取消图片/动图/实况的载入。
            if item.category != .video {
                loader.cancelAll()
            }
        }
    }

    private var isCloudReady: Bool {
        if item.category == .video {
            return !isCurrent || videoStore.phase == .ready
        }
        return loader.phase == .loaded
    }

    private var loadingLayer: some View {
        VStack(spacing: 16) {
            if loader.phase == .downloading {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(Color.white)
            }
            Text(loader.phase.message)
                .font(.subheadline)
                .foregroundStyle(Color.white.opacity(0.85))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            // 载入过程可随时取消关闭
            Button {
                loader.cancelAll()
                dismiss()
            } label: {
                Text("取消并关闭")
                    .font(.subheadline)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.bordered)
            .tint(Color.white)
            .accessibilityLabel("取消加载并关闭详情")
        }
    }

    private func startLoad() {
        switch item.category {
        case .image:
            loader.loadFullImage(asset: item.asset)
        case .gif:
            loader.loadGIF(asset: item.asset)
        case .livePhoto:
            loader.loadLivePhoto(asset: item.asset)
        case .video:
            // 视频由共享 VideoPlaybackStore 统一加载，这里不再创建 AVPlayerItem，
            // 避免每个页面各自持有一个播放器导致滑动切换时崩溃。
            break
        }
    }
}

// MARK: - 子视图

private struct ZoomableImageView: View {
    let image: UIImage
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1

    var body: some View {
        GeometryReader { geo in
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: geo.size.width, height: geo.size.height)
                .scaleEffect(scale)
                .gesture(
                    MagnificationGesture()
                        .onChanged { value in
                            scale = min(max(lastScale * value, 1), 6)
                        }
                        .onEnded { _ in
                            lastScale = scale
                        }
                )
                .onTapGesture(count: 2) {
                    withAnimation { scale = 1; lastScale = 1 }
                }
        }
    }
}

private struct AnimatedImageView: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView(image: image)
        view.contentMode = .scaleAspectFit
        view.clipsToBounds = true
        return view
    }

    func updateUIView(_ uiView: UIImageView, context: Context) {
        if uiView.image !== image {
            uiView.image = image
            uiView.startAnimating()
        }
    }
}

private struct LivePhotoView: UIViewRepresentable {
    let photo: PHLivePhoto

    func makeUIView(context: Context) -> PHLivePhotoView {
        let view = PHLivePhotoView()
        view.contentMode = .scaleAspectFit
        view.livePhoto = photo
        view.startPlayback(with: .full)
        return view
    }

    func updateUIView(_ uiView: PHLivePhotoView, context: Context) {
        if uiView.livePhoto == nil {
            uiView.livePhoto = photo
            uiView.startPlayback(with: .full)
        }
    }
}
