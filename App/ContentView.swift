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
    @State private var showingFilters = false
    @State private var detailIndex: Int?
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
            .searchable(text: $library.searchText, prompt: "搜索文件名")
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
                        HStack(spacing: 14) {
                            // 需求 4：手动同步最新相册
                            Button {
                                Task { await library.syncNow() }
                            } label: {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .rotationEffect(.degrees(library.isRefreshing ? 360 : 0))
                                    .animation(
                                        library.isRefreshing
                                            ? .linear(duration: 1).repeatForever(autoreverses: false)
                                            : .default,
                                        value: library.isRefreshing
                                    )
                            }
                            .disabled(library.isRefreshing)
                            .accessibilityLabel("同步最新相册")

                            Button {
                                showingFilters = true
                            } label: {
                                Image(systemName: library.hasFilterPanelActive ? "line.horizontal.3.decrease.circle.fill" : "line.horizontal.3.decrease.circle")
                            }
                            .accessibilityLabel("筛选：大小区间与 iCloud 内容")

                            Menu {
                                Picker("排序依据", selection: $library.sortOption) {
                                    ForEach(SortOption.allCases) { option in
                                        Label(option.rawValue, systemImage: option.symbolName).tag(option)
                                    }
                                }
                                Divider()
                                Button {
                                    library.descending.toggle()
                                } label: {
                                    Label(
                                        library.descending ? "降序" : "升序",
                                        systemImage: library.descending ? "arrow.down" : "arrow.up"
                                    )
                                }
                            } label: {
                                Image(systemName: "arrow.up.arrow.down")
                            }
                            .accessibilityLabel("排序方式：\(library.sortOption.rawValue)，\(library.descending ? "降序" : "升序")")
                        }
                        .disabled(!isLoaded)
                    }
                }
            }
            .sheet(isPresented: Binding(
                get: { detailIndex != nil },
                set: { if !$0 { detailIndex = nil } }
            )) {
                AssetDetailView(
                    items: items,
                    initialIndex: detailIndex ?? 0,
                    library: library
                )
            }
            .sheet(isPresented: $showingFilters) {
                FilterView(library: library)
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
            .overlay {
                if library.isDeleting {
                    ZStack {
                        Color.black.opacity(0.35).ignoresSafeArea()
                        VStack(spacing: 12) {
                            ProgressView()
                            if let progress = library.deletionProgress {
                                Text("正在删除 \(progress.done) / \(progress.total) 项…")
                                    .font(.subheadline)
                            }
                        }
                        .padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("正在删除，请稍候")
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
                                detailIndex = items.firstIndex(where: { $0.id == item.id })
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("共 \(items.count) 项")
                        Spacer()
                        Text(sortSummary)
                            .font(.caption)
                    }
                } footer: {
                    let total = items.reduce(Int64(0)) { $0 + $1.byteSize }
                    let hiddenCloud = library.hiddenCloudCount(for: category)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("合计 \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))")
                        if hiddenCloud > 0 {
                            Text("已隐藏 \(hiddenCloud) 项 iCloud 内容（未下载），可在筛选中开启显示")
                                .font(.caption2)
                                .foregroundStyle(Color.orange)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .overlay {
                if items.isEmpty {
                    if library.hasActiveFilters {
                        StatusView(
                            systemImage: "magnifyingglass",
                            title: "没有符合条件的结果",
                            message: "试试放宽文件名或大小区间条件。",
                            actionTitle: "清除筛选",
                            action: { library.clearFilters() }
                        )
                    } else {
                        StatusView(
                            systemImage: category.symbolName,
                            title: "没有\(category.rawValue)",
                            message: library.hiddenCloudCount(for: category) > 0
                                ? "该分类的内容都在 iCloud 上。打开筛选，勾选「显示 iCloud 上的图片/视频」即可查看。"
                                : "允许访问相册后，这里会按体积列出\(category.rawValue)。"
                        )
                    }
                }
            }
        }
    }

    private var isLoaded: Bool {
        if case .loaded = library.state { return true }
        return false
    }

    private var sortSummary: String {
        let direction = library.descending ? "降序" : "升序"
        switch library.sortOption {
        case .size: return "按大小 · \(direction)"
        case .date: return "按日期 · \(direction)"
        case .filename: return "按文件名 · \(direction)"
        }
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
        // 无论成功失败都退出选择模式，避免删除失败后卡在批量选择状态。
        defer {
            selectedIDs.removeAll()
            isSelecting = false
        }
        do {
            try await library.delete(items: targets)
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
                    // 需求 3：原件只在 iCloud，本机是占位图
                    if item.needsDownload {
                        Image(systemName: "icloud.and.arrow.down")
                            .foregroundStyle(Color.orange)
                            .accessibilityLabel("需下载")
                    }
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

private struct FilterView: View {
    @ObservedObject var library: PhotoLibraryManager
    @Environment(\.dismiss) private var dismiss

    private struct Preset: Identifiable {
        let title: String
        let min: String
        let max: String
        var id: String { title }
    }

    private let presets: [Preset] = [
        Preset(title: "不限", min: "", max: ""),
        Preset(title: "小于 10 MB", min: "", max: "10"),
        Preset(title: "10 ~ 100 MB", min: "10", max: "100"),
        Preset(title: "100 ~ 500 MB", min: "100", max: "500"),
        Preset(title: "大于 500 MB", min: "500", max: "")
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 12) {
                        TextField("最小", text: $library.minSizeMB)
                            .keyboardType(.decimalPad)
                            .textFieldStyle(.roundedBorder)
                        Text("~")
                            .foregroundStyle(.secondary)
                        TextField("最大", text: $library.maxSizeMB)
                            .keyboardType(.decimalPad)
                            .textFieldStyle(.roundedBorder)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("大小区间，单位 MB")
                    Text("单位 MB，留空表示不设限。1 MB = 1024 × 1024 字节，与列表显示一致。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("自定义区间")
                }

                Section {
                    ForEach(presets) { preset in
                        Button {
                            library.minSizeMB = preset.min
                            library.maxSizeMB = preset.max
                        } label: {
                            HStack {
                                Text(preset.title)
                                Spacer()
                                if library.minSizeMB == preset.min && library.maxSizeMB == preset.max {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.tint)
                                }
                            }
                        }
                        .foregroundStyle(.primary)
                        .accessibilityLabel("大小区间预设：\(preset.title)")
                    }
                } header: {
                    Text("快捷区间")
                }

                Section {
                    Toggle(isOn: $library.includeCloudItems) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("显示 iCloud 上的图片/视频")
                            Text("默认关闭：原件只在 iCloud、本机未下载的项目不会出现在列表中。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityLabel("显示 iCloud 上的图片和视频")
                } header: {
                    Text("iCloud 内容")
                }

                if library.hasSizeFilter {
                    Section {
                        Button(role: .destructive) {
                            library.minSizeMB = ""
                            library.maxSizeMB = ""
                        } label: {
                            Text("清除大小筛选")
                        }
                        .accessibilityLabel("清除大小筛选")
                    }
                }
            }
            .navigationTitle("筛选")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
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
