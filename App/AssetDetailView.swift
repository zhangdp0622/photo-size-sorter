import SwiftUI
import Photos
import PhotosUI
import AVKit
import UIKit

struct AssetDetailView: View {
    let item: PhotoLibraryManager.AssetItem
    let library: PhotoLibraryManager
    @Environment(\.dismiss) private var dismiss

    @StateObject private var loader = AssetMediaLoader()
    @State private var showingDeleteConfirm = false
    @State private var deleteErrorMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                switch item.category {
                case .video:
                    videoContent
                case .gif:
                    gifContent
                case .livePhoto:
                    liveContent
                case .image:
                    imageContent
                }
            }
            .navigationTitle(item.filename)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(role: .destructive) {
                        showingDeleteConfirm = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel("删除")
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
        .task {
            await loadContent()
        }
        .onDisappear {
            loader.cancelAll()
        }
    }

    @ViewBuilder
    private var imageContent: some View {
        if let image = loader.fullImage {
            ZoomableImageView(image: image)
                .background(Color.black)
        } else {
            ProgressView("正在载入原图…")
        }
    }

    @ViewBuilder
    private var gifContent: some View {
        if let image = loader.gifImage {
            AnimatedImageView(image: image)
                .background(Color.black)
        } else {
            ProgressView("正在载入动图…")
        }
    }

    @ViewBuilder
    private var liveContent: some View {
        if let photo = loader.livePhoto {
            LivePhotoView(photo: photo)
                .background(Color.black)
        } else {
            ProgressView("正在载入实况动图…")
        }
    }

    @ViewBuilder
    private var videoContent: some View {
        if let playerItem = loader.playerItem {
            VideoPlayerView(item: playerItem)
                .background(Color.black)
        } else {
            ProgressView("正在载入视频…")
        }
    }

    private func loadContent() async {
        switch item.category {
        case .image:
            await loader.loadFullImage(asset: item.asset)
        case .gif:
            await loader.loadGIF(asset: item.asset)
        case .livePhoto:
            await loader.loadLivePhoto(asset: item.asset, targetSize: PHImageManagerMaximumSize)
        case .video:
            await loader.loadVideo(asset: item.asset)
        }
    }

    private func deleteCurrent() async {
        do {
            try await library.delete(items: [item])
            dismiss()
        } catch {
            deleteErrorMessage = error.localizedDescription
        }
    }
}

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
        uiView.image = image
    }
}

private struct LivePhotoView: UIViewRepresentable {
    let photo: PHLivePhoto

    func makeUIView(context: Context) -> PHLivePhotoView {
        let view = PHLivePhotoView()
        view.contentMode = .scaleAspectFit
        view.livePhoto = photo
        return view
    }

    func updateUIView(_ uiView: PHLivePhotoView, context: Context) {
        if uiView.livePhoto == nil {
            uiView.livePhoto = photo
        }
    }
}
