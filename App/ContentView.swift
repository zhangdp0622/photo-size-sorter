import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var library = PhotoLibraryManager()

    var body: some View {
        TabView {
            ForEach(MediaCategory.allCases) { category in
                NavigationStack {
                    CategoryListView(category: category, library: library)
                }
                .tabItem {
                    Label(category.rawValue, systemImage: category.symbolName)
                }
            }
        }
        .task {
            library.startObserving()
            await library.requestAccessIfNeeded()
        }
    }
}

struct CategoryListView: View {
    let category: MediaCategory
    @ObservedObject var library: PhotoLibraryManager

    @State private var isSelecting = false
    @State private var selectedIDs: Set<String> = []
    @State private var showingDeleteConfirm = false
    @State private var detailItem: PhotoLibraryManager.AssetItem?
    @State private var deleteErrorMessage: String?

    private var items: [PhotoLibraryManager.AssetItem] {
        library.items(for: category)
    }

    private var selectedItems: [PhotoLibraryManager.AssetItem] {
        items.filter { selectedIDs.contains($0.id) }
    }

    var body: some View {
        content
            .navigationTitle(category.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(isSelecting ? "取消" : "选择") {
                        isSelecting.toggle()
                        selectedIDs.removeAll()
                    }
                    .disabled(!isLoaded)
                }

                ToolbarItem(placement: .navigationBarTrailing) {
                    if isSelecting {
                        Button(role: .destructive) {
                            showingDeleteConfirm = true
                        } label: {
                            Image(systemName: "trash")
                        }
                        .disabled(selectedIDs.isEmpty)
                        .accessibilityLabel("删除已选")
                    } else {
                        Button {
                            library.descending.toggle()
                            library.resort()
                            selectedIDs.removeAll()
                        } label: {
                            Label(
                                library.descending ? "从大到小" : "从小到大",
                                systemImage: library.descending ? "arrow.down.circle" : "arrow.up.circle"
                            )
                        }
                        .disabled(!isLoaded)
                    }
                }
            }
            .sheet(item: $detailItem) { item in
                AssetDetailView(item: item, library: library)
            }
            .confirmationDialog(
                "删除 \(selectedItems.count) 项？",
                isPresented: $showingDeleteConfirm,
                titleVisibility: .visible
            ) {
                Button("删除 \(selectedItems.count) 项", role: .destructive) {
                    Task { await deleteSelected() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                let total = selectedItems.reduce(Int64(0)) { $0 + $1.byteSize }
                Text("合计 \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))。删除后进入「最近删除」，30 天后彻底清除。")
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

    @ViewBuilder
    private var content: some View {
        switch library.state {
        case .idle, .requesting, .loading:
            placeholder

        case .denied:
            StatusView(
                systemImage: "photo.badge.exclamationmark",
                title: "无法读取相册",
                message: "请在「设置 → 隐私与安全性 → 照片」中允许访问，并开启「开发者模式」后重启本 App。",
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

        case .loaded(_, let limited):
            List {
                if limited {
                    Section {
                        Text("当前为「有限访问」，仅统计你已允许查看的内容。可在系统设置中管理可见范围。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    ForEach(items) { item in
                        AssetRow(
                            item: item,
                            isSelecting: isSelecting,
                            isSelected: selectedIDs.contains(item.id)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if isSelecting {
                                toggle(item)
                            } else {
                                detailItem = item
                            }
                        }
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
                        systemImage: category.symbolName,
                        title: "没有\(category.rawValue)",
                        message: "允许访问相册后，这里会按体积列出\(category.rawValue)。"
                    )
                }
            }
        }
    }

    private var isLoaded: Bool {
        if case .loaded = library.state { return true }
        return false
    }

    private func toggle(_ item: PhotoLibraryManager.AssetItem) {
        if selectedIDs.contains(item.id) {
            selectedIDs.remove(item.id)
        } else {
            selectedIDs.insert(item.id)
        }
    }

    private func deleteSelected() async {
        let targets = selectedItems
        guard !targets.isEmpty else { return }
        do {
            try await library.delete(items: targets)
            selectedIDs.removeAll()
            isSelecting = false
        } catch {
            deleteErrorMessage = error.localizedDescription
        }
    }

    private func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    private var placeholder: some View {
        List(0..<8) { _ in
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(.quaternary)
                    .frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 6) {
                    RoundedRectangle(cornerRadius: 4).fill(.quaternary).frame(width: 180, height: 12)
                    RoundedRectangle(cornerRadius: 4).fill(.quaternary).frame(width: 70, height: 10)
                }
                Spacer()
            }
            .padding(.vertical, 6)
        }
        .redacted(reason: .placeholder)
        .allowsHitTesting(false)
    }
}

private struct AssetRow: View {
    let item: PhotoLibraryManager.AssetItem
    let isSelecting: Bool
    let isSelected: Bool

    @StateObject private var loader = AssetMediaLoader()

    var body: some View {
        HStack(spacing: 12) {
            if isSelecting {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .accessibilityHidden(true)
            }

            Group {
                if let image = loader.thumbnail {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    ZStack {
                        Color.secondary.opacity(0.12)
                        Image(systemName: item.category.symbolName)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(item.filename)
                    .font(.body)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    Text(item.category.rawValue)
                    Text(item.formattedSize)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            if !isSelecting {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(item.filename)，\(item.category.rawValue)，\(item.formattedSize)")
        .task {
            await loader.loadThumbnail(asset: item.asset, size: CGSize(width: 156, height: 156))
        }
        .onDisappear {
            loader.cancelAll()
        }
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
