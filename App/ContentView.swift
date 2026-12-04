import SwiftUI
import Photos
import UIKit

struct ContentView: View {
    @StateObject private var library = PhotoLibraryManager()

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("相册体积排行")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button {
                            library.descending.toggle()
                            library.resort()
                        } label: {
                            Label(
                                library.descending ? "从大到小" : "从小到大",
                                systemImage: library.descending ? "arrow.down.circle" : "arrow.up.circle"
                            )
                        }
                        .accessibilityLabel("切换排序方向，当前\(library.descending ? "从大到小" : "从小到大")")
                        .disabled(!isLoaded)
                    }
                }
                .task {
                    library.startObserving()
                    await library.requestAccessIfNeeded()
                }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch library.state {
        case .idle, .requesting, .loading:
            placeholder

        case .denied:
            StatusView(
                systemImage: "photo.badge.exclamationmark",
                title: "无法读取相册",
                message: "请在「设置 → 隐私与安全性 → 照片」中允许访问，才能按文件大小排序。",
                actionTitle: "前往设置",
                action: openSettings
            )

        case .failed(let message):
            StatusView(
                systemImage: "exclamationmark.triangle",
                title: "读取失败",
                message: message,
                actionTitle: "重试",
                action: { Task { await library.requestAccessIfNeeded() } }
            )

        case .loaded(let items, let limited):
            List {
                if limited {
                    Section {
                        Button("管理可见照片", action: presentLimitedPicker)
                            .accessibilityLabel("管理有限访问中可见的照片")
                    } footer: {
                        Text("当前为「有限访问」，仅统计你已允许查看的照片。")
                    }
                }

                Section {
                    ForEach(items) { item in
                        HStack(spacing: 12) {
                            Image(systemName: item.kind.symbolName)
                                .font(.title3)
                                .foregroundStyle(.tint)
                                .frame(width: 36, alignment: .center)
                                .accessibilityHidden(true)

                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.filename)
                                    .font(.body)
                                    .lineLimit(1)
                                Text(item.kind.rawValue)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            Spacer(minLength: 8)

                            Text(item.formattedSize)
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.primary)
                        }
                        .padding(.vertical, 6)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(item.filename)，\(item.kind.rawValue)，\(item.formattedSize)")
                    }
                } header: {
                    Text("共 \(items.count) 项")
                } footer: {
                    let total = items.reduce(Int64(0)) { $0 + $1.byteSize }
                    Text("合计 \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))")
                }
            }
            .listStyle(.insetGrouped)
            .overlay {
                if items.isEmpty {
                    StatusView(
                        systemImage: "photo",
                        title: "没有可统计的照片",
                        message: "允许访问相册后，这里会按体积从大到小列出照片和视频。"
                    )
                }
            }
        }
    }

    private var isLoaded: Bool {
        if case .loaded = library.state { return true }
        return false
    }

    private var placeholder: some View {
        List(0..<8) { _ in
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(.quaternary)
                    .frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 6) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(.quaternary)
                        .frame(width: 180, height: 12)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(.quaternary)
                        .frame(width: 70, height: 10)
                }
                Spacer()
                RoundedRectangle(cornerRadius: 4)
                    .fill(.quaternary)
                    .frame(width: 60, height: 12)
            }
            .padding(.vertical, 6)
        }
        .redacted(reason: .placeholder)
        .allowsHitTesting(false)
    }

    private func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    private func presentLimitedPicker() {
        guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
              let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController
        else { return }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: root)
    }
}

private struct StatusView: View {
    let systemImage: String
    let title: String
    let message: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel(actionTitle)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
