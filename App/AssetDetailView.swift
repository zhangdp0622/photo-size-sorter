import SwiftUI
import Photos
import PhotosUI
import AVKit
import UIKit

/// 详情页：接收当前分类排序后的完整列表，支持左右滑动切换。
struct AssetDetailView: View {
    let items: [PhotoLibraryManager.AssetItem]
    let initialIndex: Int
    let library: PhotoLibraryManager

    @Environment(\.dismiss) private var dismiss
    @State private var currentIndex: Int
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
                            DetailPage(item: item)
                                .tag(index)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .automatic))
                    .indexViewStyle(.page(backgroundDisplayMode: .always))
                }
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

    @StateObject private var loader = AssetMediaLoader()
    @Environment(\.dismiss) private var dismiss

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
                if let playerItem = loader.playerItem {
                    VideoPlayerView(item: playerItem)
                } else {
                    loadingLayer
                }
            }

            // 云端原件提示：只要有标记就常驻显示，直到下载完成
            if item.needsDownload && loader.phase != .loaded {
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
            loader.cancelAll()
        }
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
            loader.loadVideo(asset: item.asset)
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

private struct VideoPlayerView: View {
    let item: AVPlayerItem
    @State private var player: AVPlayer?

    var body: some View {
        ZStack {
            if let player {
                VideoPlayer(player: player)
            }
        }
        .onAppear {
            if player == nil {
                player = AVPlayer(playerItem: item)
            }
            player?.play()
        }
        .onDisappear {
            player?.pause()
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
