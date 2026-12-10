import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var library = PhotoLibraryManager()
    @StateObject private var castServer = MediaCastServer()
    @StateObject private var dlna = DLNAController()

    var body: some View {
        TabView {
            ForEach(MediaCategory.allCases) { category in
                NavigationStack {
                    CategoryListView(
                        category: category,
                        library: library,
                        castServer: castServer,
                        dlna: dlna
                    )
                }
                .tabItem {
                    Label(category.rawValue, systemImage: category.symbolName)
                }
            }
        }
        .task {
            // 投屏网页展示完整列表，不受某个分类页的筛选影响。
            castServer.configure { [weak library] in
                library?.castItems() ?? []
            }
            library.startObserving()
            await library.requestAccessIfNeeded()
        }
    }
}

struct CategoryListView: View {
    let category: MediaCategory
    @ObservedObject var library: PhotoLibraryManager
    @ObservedObject var castServer: MediaCastServer
    @ObservedObject var dlna: DLNAController

    @State private var isSelecting = false
    @State private var selectedIDs: Set<String> = []
    @State private var showingDeleteConfirm = false
    @State private var showingFilters = false
    @State private var showingCast = false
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

                            // 局域网投屏：车机浏览器打开手机地址即可浏览/播放。
                            Button {
                                showingCast = true
                            } label: {
                                Image(systemName: castServer.isRunning ? "airplayvideo" : "airplayvideo")
                                    .foregroundStyle(castServer.isRunning ? Color.accentColor : Color.primary)
                            }
                            .accessibilityLabel(castServer.isRunning ? "投屏服务运行中，点此管理" : "投屏到车机")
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
            .sheet(isPresented: $showingCast) {
                CastView(
                    server: castServer,
                    dlna: dlna,
                    library: library
                )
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
            loader.loadThumbnail(asset: item.asset, size: CGSize(width: 156, height: 156))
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

private struct CastView: View {
    @ObservedObject var server: MediaCastServer
    @ObservedObject var dlna: DLNAController
    @ObservedObject var library: PhotoLibraryManager
    @Environment(\.dismiss) private var dismiss
    @State private var showingCopied = false
    @State private var showingContentPicker = false
    @State private var selectedDevice: DLNADevice?

    private var castableItems: [PhotoLibraryManager.AssetItem] {
        library.castItems()
    }

    var body: some View {
        NavigationStack {
            Form {
                // MARK: 方式一：DLNA 推送（车机原生播放器）
                Section {
                    if dlna.isSearching {
                        HStack {
                            ProgressView()
                            Text("正在搜索车机…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else if dlna.devices.isEmpty {
                        Button {
                            dlna.discover()
                        } label: {
                            Label("搜索 DLNA 车机", systemImage: "wave.3.right")
                        }
                        .accessibilityLabel("搜索 DLNA 车机")
                    } else {
                        ForEach(dlna.devices) { device in
                            Button {
                                // 推送依赖本地 HTTP 服务提供媒体地址，未开则自动开启。
                                if !server.isRunning { server.start() }
                                selectedDevice = device
                                showingContentPicker = true
                            } label: {
                                HStack {
                                    Image(systemName: "tv")
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(device.name)
                                        Text("点击选择要播放的内容")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .foregroundStyle(.primary)
                            .accessibilityLabel("投屏到 \(device.name)")
                        }
                        Button {
                            dlna.discover()
                        } label: {
                            Label("重新搜索", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .accessibilityLabel("重新搜索 DLNA 车机")
                    }

                    if let status = dlna.statusMessage {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                    if let error = dlna.errorMessage {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                } header: {
                    Text("DLNA 推送（车机原生播放，推荐）")
                } footer: {
                    Text("首次使用请在弹出的「本地网络」授权中点「允许」（可到 设置-隐私与安全性-本地网络 检查本 App 开关），然后点一次搜索。手机与车机需连同一个 WiFi，车机投屏/DLNA 接收需开启。推送前会自动开启本机服务。")
                }

                // MARK: 方式二：浏览器访问
                Section {
                    Toggle(isOn: Binding(
                        get: { server.isRunning },
                        set: { on in
                            if on {
                                server.start()
                            } else {
                                server.stop()
                            }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("开启投屏服务")
                            Text("开启后车机可通过浏览器访问本机，仅在同一 WiFi / 热点下可用。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityLabel("开启或关闭投屏服务")
                } header: {
                    Text("服务")
                }

                if server.isRunning {
                    Section {
                        if let address = server.address {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("在车机浏览器输入以下地址")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(address)
                                    .font(.body.weight(.semibold))
                                    .textSelection(.enabled)
                                Button {
                                    UIPasteboard.general.string = address
                                    showingCopied = true
                                } label: {
                                    Label("复制地址", systemImage: "doc.on.doc")
                                }
                                .accessibilityLabel("复制投屏地址")
                            }
                        }
                        if let error = server.errorMessage {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    } header: {
                        Text("访问地址")
                    }
                }

                Section {
                    Text("1. 手机开启个人热点，或让手机与车机连同一个 WiFi。")
                    Text("2. 打开车机自带浏览器，输入上面的地址。")
                    Text("3. 网页里点图片看大图，点视频可播放并拖动进度。")
                    Text("投屏期间请保持本 App 在前台；切到后台系统可能暂停服务，视频格式以原片为准，个别车机浏览器可能不支持 HEVC。")
                        .foregroundStyle(.secondary)
                } header: {
                    Text("使用方法")
                }
            }
            .navigationTitle("投屏到车机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .alert("已复制", isPresented: $showingCopied) {
                Button("好", role: .cancel) {}
            } message: {
                Text("地址已复制到剪贴板，可在车机浏览器中粘贴。")
            }
            .sheet(isPresented: $showingContentPicker) {
                if let device = selectedDevice {
                    DLNAContentPicker(
                        device: device,
                        items: castableItems,
                        baseAddress: server.address,
                        dlna: dlna
                    )
                }
            }
        }
    }
}

/// 选择要推送到车机的图片/视频。点选即推送，用本地 HTTP 地址作为媒体源。
private struct DLNAContentPicker: View {
    let device: DLNADevice
    let items: [PhotoLibraryManager.AssetItem]
    let baseAddress: String?
    @ObservedObject var dlna: DLNAController

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""

    private var filtered: [PhotoLibraryManager.AssetItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let source = query.isEmpty ? items : items.filter { $0.filename.lowercased().contains(query) }
        // 只保留有本地 HTTP 服务支撑的图片/视频；iCloud 未下载的推过去车机也拉不到。
        return source.filter { !$0.needsDownload && ($0.category == .video || $0.category == .image || $0.category == .gif) }
    }

    private func cast(_ item: PhotoLibraryManager.AssetItem) {
        guard let base = baseAddress,
              let encoded = item.id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let mediaURL = URL(string: "\(base)/media?id=\(encoded)")
        else {
            dlna.reportError("无法生成媒体地址，请先开启本机投屏服务。")
            return
        }
        // DIDL 的 mime/class 必须与 /media 实际返回对齐，否则严格 DMR 会拒绝播放。
        let mime: String
        let itemClass: String
        switch item.category {
        case .video:
            mime = "video/mp4"
            itemClass = "object.item.videoItem"
        case .gif:
            mime = "image/gif"
            itemClass = "object.item.imageItem"
        case .image, .livePhoto:
            mime = "image/jpeg"
            itemClass = "object.item.imageItem"
        }
        Task {
            await dlna.cast(
                device: device,
                mediaURL: mediaURL,
                title: item.filename,
                mime: mime,
                itemClass: itemClass
            )
        }
        dismiss()
    }

    var body: some View {
        NavigationStack {
            List {
                if let error = dlna.errorMessage {
                    Section {
                        Text(error).font(.caption).foregroundStyle(.orange)
                    }
                }
                Section {
                    ForEach(filtered) { item in
                        Button {
                            cast(item)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: item.category == .video ? "video" : "photo")
                                    .foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.filename).lineLimit(1)
                                    Text("\(item.category.rawValue) · \(item.formattedSize)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "airplayvideo")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .foregroundStyle(.primary)
                        .accessibilityLabel("推送 \(item.filename) 到 \(device.name)")
                    }
                } header: {
                    Text("推送到 \(device.name) · \(filtered.count) 项")
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $searchText, prompt: "搜索文件名")
            .navigationTitle("选择内容")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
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
