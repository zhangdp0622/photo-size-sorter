import Foundation
import Photos
import UIKit
import Network

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// 局域网投屏服务：在本机起一个 HTTP 服务，车机浏览器访问同一 WiFi 下的手机 IP 即可浏览/播放。
/// 只监听局域网，不绑定 0.0.0.0 之外的转发；App 退到后台会被系统挂起，使用时请保持前台。
@MainActor
final class MediaCastServer: ObservableObject {

    @Published private(set) var isRunning = false
    @Published private(set) var address: String?
    @Published private(set) var errorMessage: String?

    /// 网络连接回调在后台队列，这些成员必须显式 nonisolated。
    nonisolated private let queue = DispatchQueue(label: "com.example.photosizesorter.cast", qos: .utility)

    private var listener: NWListener?
    private var provider: (@MainActor () -> [PhotoLibraryManager.AssetItem])?
    private var thumbnailCache: [String: Data] = [:]

    private static let port: UInt16 = 8088
    private static let maxChunk = 2 * 1024 * 1024

    // MARK: - 生命周期

    func configure(provider: @escaping @MainActor () -> [PhotoLibraryManager.AssetItem]) {
        self.provider = provider
    }

    func start() {
        // listener 也已占位，避免 .ready 尚未异步到达时重复 start 创建多个监听。
        guard !isRunning, listener == nil else { return }
        errorMessage = nil

        // 地址同步算好：DLNA 推送在选择器弹出时就要用，不能等 .ready 的异步回调。
        if let ip = Self.localIPAddress() {
            address = "http://\(ip):\(Self.port)"
        } else {
            address = "http://<手机IP>:\(Self.port)"
            errorMessage = "未取到局域网 IP，请确认手机已连接 WiFi 或个人热点。"
        }

        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            let newListener = try NWListener(
                using: parameters,
                on: NWEndpoint.Port(integerLiteral: Self.port)
            )

            newListener.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                self.queue.async { self.handle(connection) }
            }

            newListener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.isRunning = true
                    case .failed(let error):
                        self.isRunning = false
                        self.errorMessage = "服务启动失败：\(error.localizedDescription)"
                    case .cancelled:
                        self.isRunning = false
                    default:
                        break
                    }
                }
            }

            listener = newListener
            newListener.start(queue: queue)
        } catch {
            errorMessage = "服务启动失败：\(error.localizedDescription)"
            address = nil
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        address = nil
        errorMessage = nil
        thumbnailCache.removeAll()
    }

    // MARK: - HTTP 连接

    private nonisolated func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            Task { [weak self] in
                guard let self else { connection.cancel(); return }
                let response = await self.response(for: request)
                self.send(response, on: connection)
            }
        }
    }

    private func response(for request: String) async -> HTTPResponse {
        let lines = request.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard let firstLine = lines.first else { return .notFound }

        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2,
              let components = URLComponents(string: String(parts[1]))
        else { return .notFound }

        let path = components.path
        let id = components.queryItems?.first(where: { $0.name == "id" })?.value

        switch path {
        case "/", "/index.html":
            let items = await MainActor.run { provider?() ?? [] }
            let html = indexHTML(items: items)
            return .html(html)

        case "/play":
            guard let id else { return .notFound }
            return .html(playHTML(id: id))

        case "/thumb":
            guard let id else { return .notFound }
            return await thumbnail(for: id)

        case "/media":
            guard let id else { return .notFound }
            return await media(for: id, request: request)

        default:
            return .notFound
        }
    }

    private nonisolated func send(_ response: HTTPResponse, on connection: NWConnection) {
        var header = "HTTP/1.1 \(response.status)\r\n"
        header += "Content-Type: \(response.contentType)\r\n"
        header += "Content-Length: \(response.data.count)\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "Connection: close\r\n"
        for (key, value) in response.extraHeaders {
            header += "\(key): \(value)\r\n"
        }
        header += "\r\n"

        var payload = Data(header.utf8)
        payload.append(response.data)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - 内容

    private func item(with id: String) async -> PhotoLibraryManager.AssetItem? {
        await MainActor.run { provider?().first { $0.id == id } }
    }

    private func thumbnail(for id: String) async -> HTTPResponse {
        if let cached = thumbnailCache[id] {
            return HTTPResponse(data: cached, contentType: "image/jpeg")
        }
        guard let item = await item(with: id) else { return .notFound }

        let once = OnceContinuation<UIImage?>()
        let options = PHImageRequestOptions()
        options.deliveryMode = .fastFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = false
        PHImageManager.default().requestImage(
            for: item.asset,
            targetSize: CGSize(width: 320, height: 320),
            contentMode: .aspectFill,
            options: options
        ) { image, _ in
            once.resume(with: image)
        }

        let data = await once.wait()?.jpegData(compressionQuality: 0.7)
        guard let data else { return .notFound }
        thumbnailCache[id] = data
        return HTTPResponse(data: data, contentType: "image/jpeg")
    }

    private func media(for id: String, request: String) async -> HTTPResponse {
        guard let item = await item(with: id) else { return .notFound }

        switch item.category {
        case .image, .livePhoto:
            guard let data = await originalData(for: item.asset) else { return .notFound }
            // HEIC 车机浏览器普遍不认，统一转 JPEG。
            guard let image = UIImage(data: data), let jpeg = image.jpegData(compressionQuality: 0.9) else {
                return HTTPResponse(data: data, contentType: "application/octet-stream")
            }
            return HTTPResponse(data: jpeg, contentType: "image/jpeg")

        case .gif:
            guard let data = await originalData(for: item.asset) else { return .notFound }
            return HTTPResponse(data: data, contentType: "image/gif")

        case .video:
            do {
                let fileURL = try await ensureVideoFile(for: item.asset)
                return Self.fileResponse(fileURL: fileURL, request: request, maxChunk: Self.maxChunk)
            } catch {
                return .notFound
            }
        }
    }

    private nonisolated func originalData(for asset: PHAsset) async -> Data? {
        let once = OnceContinuation<Data?>()
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        PHImageManager.default().requestImageDataAndOrientation(
            for: asset,
            options: options
        ) { data, _, _, _ in
            once.resume(with: data)
        }
        return await once.wait()
    }

    /// 视频先落地到 Caches，再按 Range 分段读出，避免把几百 MB 一次性装进内存。
    private nonisolated func ensureVideoFile(for asset: PHAsset) async throws -> URL {
        let resources = PHAssetResource.assetResources(for: asset)
        guard let videoResource = resources.first(where: { $0.type == .video }) else {
            throw CastError.noVideoResource
        }

        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PhotoCast", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let safeName = asset.localIdentifier
            .addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? UUID().uuidString
        let ext = (videoResource.originalFilename as NSString).pathExtension.lowercased()
        let fileURL = folder.appendingPathComponent(safeName)
            .appendingPathExtension(ext.isEmpty ? "mov" : ext)

        if FileManager.default.fileExists(atPath: fileURL.path) { return fileURL }

        // iOS SDK 中「写文件」的 API 是 writeData(for:toFile:options:completionHandler:)，
        // 不存在 requestData(...toFile:...)；后者只有 dataReceivedHandler 版本，参数标签不匹配会编译失败。
        // 显式标注 CheckedContinuation<Void, Error>，避免闭包内 resume()/resume(throwing:) 泛型推断失败。
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            PHAssetResourceManager.default().writeData(
                for: videoResource,
                toFile: fileURL,
                options: options,
                completionHandler: { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: ())
                    }
                }
            )
        }
        return fileURL
    }

    /// 解析 Range 并返回 206 分段响应；车机浏览器拖动进度条依赖这个。
    private nonisolated static func fileResponse(fileURL: URL, request: String, maxChunk: Int) -> HTTPResponse {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let total = attributes[.size] as? Int, total > 0
        else { return .notFound }

        var start = 0
        var end = min(total - 1, maxChunk - 1)

        // DLNA/UPnP 专属响应头：浏览器会忽略，但 DMR 常拿它们判断能否拖动进度、是否转码。
        // OP=01 表示支持 byte-range 定位，CI=0 表示原样未转码；FLAGS 为常用能力位掩码。
        var extra: [String: String] = [
            "Accept-Ranges": "bytes",
            "contentFeatures.dlna.org": "DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000",
            "transferMode.dlna.org": "Streaming"
        ]

        let rangeLine = request
            .split(separator: "\r\n")
            .first { $0.lowercased().hasPrefix("range:") }
        if let rangeLine,
           let raw = rangeLine.split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces),
           raw.lowercased().hasPrefix("bytes=") {
            let spec = raw.dropFirst(6)
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
            if let first = bounds.first, let requestedStart = Int(first) {
                start = max(0, min(requestedStart, total - 1))
            }
            if bounds.count > 1, let requestedEnd = Int(bounds[1]), requestedEnd >= start {
                end = min(requestedEnd, total - 1)
            } else {
                end = min(start + maxChunk - 1, total - 1)
            }
        }
        // 单次最多返回一段；无论客户端是否带 Range，都统一回 206 + Content-Range。
        // 关键：若不带 Range 却回 200 + 截断数据，DMR 会误判整个视频只有 maxChunk 字节（只播几秒）。
        end = min(end, start + maxChunk - 1)
        extra["Content-Range"] = "bytes \(start)-\(end)/\(total)"

        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return .notFound }
        defer { try? handle.close() }
        try? handle.seek(toOffset: UInt64(start))
        let length = end - start + 1
        let data = (try? handle.read(upToCount: length)) ?? Data()

        // iPhone 视频是 MP4/MOV（同为 ISO BMFF 容器），统一声明 video/mp4：
        // 浏览器照常播放，且与 DIDL 的 protocolInfo 保持一致（严格 DMR 会比对两者）。
        return HTTPResponse(
            data: data,
            status: "206 Partial Content",
            contentType: "video/mp4",
            extraHeaders: extra
        )
    }

    // MARK: - 网页

    private nonisolated func indexHTML(items: [PhotoLibraryManager.AssetItem]) -> String {
        let cards = items.map { item -> String in
            let encoded = escapedID(item.id)
            let isVideo = item.category == .video
            let href = isVideo ? "/play?id=\(encoded)" : "/media?id=\(encoded)"
            let badge = isVideo
                ? "<span class='badge'>▶ 视频</span>"
                : (item.category == .gif ? "<span class='badge'>GIF</span>" : "")
            let name = escapeHTML(item.filename)
            let size = item.formattedSize
            return """
            <a class="card" href="\(href)">
              <img src="/thumb?id=\(encoded)" loading="lazy">
              <div class="info"><span class="name">\(name)</span><span class="size">\(size)</span></div>
              \(badge)
            </a>
            """
        }.joined()

        return """
        <!doctype html>
        <html lang="zh-CN"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>照片投屏</title>
        <style>
        *{box-sizing:border-box}
        body{margin:0;background:#0d0d0f;color:#f2f2f7;font-family:-apple-system,system-ui,sans-serif;padding:12px}
        h1{font-size:18px;margin:8px 4px 14px}
        .grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(150px,1fr));gap:10px}
        .card{position:relative;display:block;background:#1c1c1e;border-radius:10px;overflow:hidden;text-decoration:none;color:inherit}
        .card img{width:100%;aspect-ratio:1;object-fit:cover;display:block;background:#2c2c2e}
        .info{padding:7px 8px 9px;display:flex;flex-direction:column;gap:2px}
        .name{font-size:13px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
        .size{font-size:11px;color:#98989f}
        .badge{position:absolute;top:6px;right:6px;background:#000b;color:#fff;padding:3px 7px;border-radius:10px;font-size:11px}
        </style></head><body>
        <h1>照片投屏 · 共 \(items.count) 项（点击图片看大图，视频点播放）</h1>
        <div class="grid">\(cards)</div>
        </body></html>
        """
    }

    private nonisolated func playHTML(id: String) -> String {
        let encoded = escapedID(id)
        return """
        <!doctype html>
        <html lang="zh-CN"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>视频播放</title></head>
        <body style="margin:0;background:#000">
        <video controls autoplay playsinline style="width:100vw;height:100vh"
               src="/media?id=\(encoded)"></video>
        </body></html>
        """
    }

    private nonisolated func escapedID(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? id
    }

    private nonisolated func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    // MARK: - 工具

    /// 取可用于投屏的局域网 IPv4。
    /// 优先级：bridge（iPhone 个人热点，车机连热点时用这个）> en0（同一 WiFi）> 其他 en 接口。
    private nonisolated static func localIPAddress() -> String? {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0 else { return nil }
        defer { freeifaddrs(addresses) }

        var bridge: String?
        var en0: String?
        var otherEn: String?
        var cursor = addresses
        while let current = cursor {
            let interface = current.pointee
            if let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let result = getnameinfo(
                    addr,
                    socklen_t(addr.pointee.sa_len),
                    &buffer,
                    socklen_t(buffer.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if result == 0 {
                    let ip = String(cString: buffer)
                    guard ip != "0.0.0.0", !ip.hasPrefix("127.") else {
                        cursor = interface.ifa_next
                        continue
                    }
                    if name.hasPrefix("bridge") {
                        if bridge == nil { bridge = ip }
                    } else if name == "en0" {
                        en0 = ip
                    } else if name.hasPrefix("en") && otherEn == nil {
                        otherEn = ip
                    }
                }
            }
            cursor = interface.ifa_next
        }
        return bridge ?? en0 ?? otherEn
    }
}

// MARK: - 支撑类型

private struct HTTPResponse {
    let data: Data
    let status: String
    let contentType: String
    var extraHeaders: [String: String] = [:]

    static let notFound = HTTPResponse(
        data: Data("Not Found".utf8),
        status: "404 Not Found",
        contentType: "text/plain; charset=utf-8"
    )

    init(
        data: Data,
        status: String = "200 OK",
        contentType: String,
        extraHeaders: [String: String] = [:]
    ) {
        self.data = data
        self.status = status
        self.contentType = contentType
        self.extraHeaders = extraHeaders
    }

    static func html(_ string: String) -> HTTPResponse {
        HTTPResponse(data: Data(string.utf8), contentType: "text/html; charset=utf-8")
    }
}

private enum CastError: Error {
    case noVideoResource
}

/// Photos 的回调可能多次触发，也可能早于 wait() 到达。
/// 用锁同时保证「只 resume 一次」且「早到结果不丢失」。
/// 注意：T 本身常是 Optional（UIImage?/Data?），不能用 cachedValue != nil 判断是否完成，
/// 否则回调返回 nil 时会误判为「还没结果」而永久挂起，必须用独立的 hasResult 标志。
private final class OnceContinuation<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    private var cachedValue: T?
    private var hasResult = false

    func resume(with value: T) {
        lock.lock()
        guard !hasResult else {
            lock.unlock()
            return
        }
        hasResult = true
        cachedValue = value
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(returning: value)
        } else {
            lock.unlock()
        }
    }

    func wait() async -> T {
        await withCheckedContinuation { continuation in
            lock.lock()
            if hasResult {
                // hasResult 为 true 时 cachedValue 一定承载了结果（即使结果本身是 nil）。
                let value = cachedValue!
                self.continuation = nil
                lock.unlock()
                continuation.resume(returning: value)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }
}
