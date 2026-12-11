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
struct AssetDetailView: View {
    let items: [PhotoLibraryManager.AssetItem]
    let initialIndex: Int
    let library: PhotoLibraryManager

    @Environment(\.dismiss) private var dismiss
    @State private var currentIndex: Int
    @StateObject private var videoStore = VideoPlaybackStore()
    @State private var showingDeleteConfirm = false
    @State private var deleteErrorMessage: String?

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
            ZStack {
                Color.black.ignoresSafeArea()

                if items.isEmpty {
                    Text("没有可查看的内容")
                        .foregroundStyle(Color.white)
                } else {
                    TabView(selection: $currentIndex) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            DetailPage(
                                item: item,
                                isCurrent: index == currentIndex,
                                videoStore: videoStore
                            )
                            .tag(index)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .automatic))
                    .indexViewStyle(.page(backgroundDisplayMode: .always))
                    // 页码变化即切换播放源：新视频加载、非视频暂停。
                    .onChange(of: currentIndex) { _, _ in
                        syncVideoForCurrentPage()
                    }
                }
            }
            // 首次打开时 onChange 不触发，主动同步一次当前页视频。
            .onAppear {
                syncVideoForCurrentPage()
            }
            .navigationTitle(currentItem?.filename ?? "详情")
            .navigationBarTitleDisplayMode(.inline)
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
            // 整个详情页关闭时一次性释放播放器，覆盖下滑关闭、删除后 dismiss 等所有路径。
            .onDisappear {
                videoStore.stop()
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
    /// 这样 TabView 预加载/回收页面时，播放器不受影响——它属于上层共享 store。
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
                .padding(.top, 12)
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

            // 需求 5：载入过程可随时取消关闭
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
            // 避免每个 TabView 页各自持有一个播放器导致滑动切换时崩溃。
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
