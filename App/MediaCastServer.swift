import Foundation
import Photos
import UIKit
import Network
import AVFoundation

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

    /// 视频导出/转码任务去重：同一资源只跑一次，多个 Range 请求共享结果。
    private var videoTasks: [String: Task<URL, Error>] = [:]
    /// 转码失败的原因，播放页据此给出明确提示而非黑屏。
    private var videoErrors: [String: String] = [:]
    /// 大图 JPEG 转换结果缓存：HEIC 解码重编码很贵，同一张只做一次。
    private var imageCache: [String: Data] = [:]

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
        imageCache.removeAll()
        videoErrors.removeAll()
        // 已完成的转码文件保留在磁盘供下次复用；只取消尚未完成的内存任务。
        videoTasks.values.forEach { $0.cancel() }
        videoTasks.removeAll()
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

        case "/status":
            guard let id else { return .notFound }
            return await videoStatus(for: id)

        case "/prepare":
            guard let id else { return .notFound }
            return await prepareVideo(for: id)

        default:
            return .notFound
        }
    }

    // MARK: - 视频准备（后台转码 + 状态轮询）

    private struct PrepareStatus: Encodable {
        let state: String      // preparing / ready / failed
        let message: String
        let percent: Int
    }

    private nonisolated static func jsonResponse<T: Encodable>(_ value: T) -> HTTPResponse {
        let encoder = JSONEncoder()
        let data = (try? encoder.encode(value)) ?? Data("{}".utf8)
        return HTTPResponse(data: data, contentType: "application/json; charset=utf-8")
    }

    /// 播放页打开时调用：触发后台转码（若尚未开始），立即返回不阻塞。
    private func prepareVideo(for id: String) async -> HTTPResponse {
        guard let item = await item(with: id), item.category == .video else {
            return Self.jsonResponse(PrepareStatus(state: "failed", message: "视频不存在", percent: 0))
        }
        startVideoTaskIfNeeded(item: item)
        return await statusResponse(for: id)
    }

    /// 播放页轮询：返回当前转码进度/结果，不触发阻塞等待。
    private func videoStatus(for id: String) async -> HTTPResponse {
        await statusResponse(for: id)
    }

    private func statusResponse(for id: String) async -> HTTPResponse {
        if videoErrors[id] != nil {
            return Self.jsonResponse(
                PrepareStatus(state: "failed", message: videoErrors[id] ?? "准备失败", percent: 0)
            )
        }
        if Self.cachedVideoURL(for: id) != nil {
            return Self.jsonResponse(PrepareStatus(state: "ready", message: "", percent: 100))
        }
        // 文件还没就绪：如果对应 item 在列表里，顺手启动任务（覆盖直接访问 /status 的情况）。
        if let item = await item(with: id), item.category == .video {
            startVideoTaskIfNeeded(item: item)
        }
        let pct = videoTasks[id] != nil ? 5 : 0
        return Self.jsonResponse(
            PrepareStatus(state: "preparing", message: "正在准备视频，首次需转码，请稍候…", percent: pct)
        )
    }

    /// 后台启动一次转码任务并去重；失败原因写入 videoErrors 供轮询读取。
    private func startVideoTaskIfNeeded(item: PhotoLibraryManager.AssetItem) {
        guard videoTasks[item.id] == nil, videoErrors[item.id] == nil else { return }
        guard Self.cachedVideoURL(for: item.id) == nil else { return }

        let task = Task<URL, Error> { [weak self] in
            guard let self else { throw CastError.exportFailed }
            return try await self.transcodeVideo(asset: item.asset, id: item.id)
        }
        videoTasks[item.id] = task

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await task.value
                self.videoErrors.removeValue(forKey: item.id)
            } catch {
                self.videoErrors[item.id] = error.localizedDescription
            }
            self.videoTasks.removeValue(forKey: item.id)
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
            // HEIC 解码 + JPEG 重编码很贵，放后台线程做并缓存结果，避免阻塞主线程与其他请求。
            if let cached = imageCache[id] {
                return HTTPResponse(data: cached, contentType: "image/jpeg")
            }
            guard let data = await originalData(for: item.asset) else { return .notFound }
            let jpeg: Data? = await Task.detached(priority: .userInitiated) {
                guard let image = UIImage(data: data) else { return nil }
                return image.jpegData(compressionQuality: 0.85)
            }.value
            guard let jpeg else {
                return HTTPResponse(data: data, contentType: "application/octet-stream")
            }
            imageCache[id] = jpeg
            return HTTPResponse(data: jpeg, contentType: "image/jpeg")

        case .gif:
            guard let data = await originalData(for: item.asset) else { return .notFound }
            return HTTPResponse(data: data, contentType: "image/gif")

        case .video:
            // 播放页会先轮询 /status 等转码完成；这里若尚未就绪则等待同一任务，避免重复导出。
            if let url = Self.cachedVideoURL(for: id) {
                return Self.fileResponse(fileURL: url, request: request, maxChunk: Self.maxChunk)
            }
            startVideoTaskIfNeeded(item: item)
            guard let task = videoTasks[id] else {
                return Self.serviceUnavailable("视频准备失败，请重试")
            }
            do {
                let url = try await task.value
                return Self.fileResponse(fileURL: url, request: request, maxChunk: Self.maxChunk)
            } catch {
                return Self.serviceUnavailable("视频准备失败：\(error.localizedDescription)")
            }
        }
    }

    private nonisolated static func serviceUnavailable(_ message: String) -> HTTPResponse {
        HTTPResponse(
            data: Data(message.utf8),
            status: "503 Service Unavailable",
            contentType: "text/plain; charset=utf-8",
            extraHeaders: ["Retry-After": "2"]
        )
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

    /// 已转码好的 MP4 缓存路径（Caches 会被系统清理，用 Application Support 更稳）。
    private nonisolated static func cachedVideoURL(for id: String) -> URL? {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PhotoCast", isDirectory: true)
        let safeName = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
        // 转码后统一 .mp4（H.264/AAC），与 fileResponse 声明的 video/mp4 一致。
        let url = folder.appendingPathComponent(safeName).appendingPathExtension("mp4")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 把相册视频转码为 H.264/AAC 的 MP4 并开启 faststart（moov 前置）。
    /// 这一步解决两个黑屏根因：① HEVC/MOV 车机浏览器解不了；② moov 在尾部无法边下边播。
    /// 用 AVAssetExportSession 直接读 PHAsset 对应的 AVAsset，不再 writeData 全量落地原片。
    private nonisolated func transcodeVideo(asset: PHAsset, id: String) async throws -> URL {
        let avAsset: AVAsset? = await withCheckedContinuation { (continuation: CheckedContinuation<AVAsset?, Never>) in
            let options = PHVideoRequestOptions()
            options.version = .current
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { result, _, _ in
                continuation.resume(returning: result)
            }
        }
        guard let avAsset else { throw CastError.noVideoResource }

        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PhotoCast", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let safeName = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
        let target = folder.appendingPathComponent(safeName).appendingPathExtension("mp4")

        // MediumQuality 是分辨率无关的 H.264/AAC 预设，兼容性最好且比 HighestQuality 快很多；
        // 车机屏幕看片足够清晰，避免几百 MB 的 4K 原片转码耗时过长。
        guard let exporter = AVAssetExportSession(asset: avAsset, presetName: AVAssetExportPresetMediumQuality) else {
            throw CastError.exportFailed
        }
        exporter.outputURL = target
        exporter.outputFileType = .mp4
        // faststart：把 moov atom 移到文件头，浏览器拿到头部即可开始播放，无需等整段下完。
        exporter.shouldOptimizeForNetworkUse = true
        // 若上一次转码中断留下残片，先清掉，否则 export 会因目标已存在而失败。
        try? FileManager.default.removeItem(at: target)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            exporter.exportAsynchronously {
                switch exporter.status {
                case .completed:
                    continuation.resume(returning: ())
                case .failed:
                    continuation.resume(throwing: exporter.error ?? CastError.exportFailed)
                case .cancelled:
                    continuation.resume(throwing: CastError.exportCancelled)
                default:
                    break
                }
            }
        }
        return target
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
        <title>视频播放</title>
        <style>
        html,body{margin:0;height:100%;background:#000;color:#eee;font-family:system-ui,sans-serif}
        #stage{position:relative;width:100vw;height:100vh}
        video{width:100%;height:100%;background:#000}
        #mask{position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:14px;background:#000}
        .spin{width:38px;height:38px;border:3px solid #444;border-top-color:#fff;border-radius:50%;animation:r .9s linear infinite}
        @keyframes r{to{transform:rotate(360deg)}}
        #msg{font-size:14px;color:#bbb;padding:0 24px;text-align:center;line-height:1.6}
        #err{color:#ff9f9f;display:none;font-size:14px;padding:0 24px;text-align:center;line-height:1.6}
        button{margin-top:8px;padding:8px 20px;font-size:14px;color:#fff;background:#2c2c2e;border:0;border-radius:8px}
        </style></head><body>
        <div id="stage">
          <video id="v" controls playsinline></video>
          <div id="mask">
            <div class="spin" id="spin"></div>
            <div id="msg">正在准备视频…</div>
            <div id="err"></div>
            <button id="retry" style="display:none" onclick="location.reload()">重试</button>
          </div>
        </div>
        <script>
        (function(){
          var v=document.getElementById('v'), mask=document.getElementById('mask'),
              spin=document.getElementById('spin'), msg=document.getElementById('msg'),
              err=document.getElementById('err'), retry=document.getElementById('retry'),
              started=false, tries=0;
          var id='\(encoded)';
          function fail(text){
            spin.style.display='none'; msg.style.display='none';
            err.style.display='block'; err.textContent=text; retry.style.display='inline-block';
          }
          function poll(){
            fetch('/status?id='+encodeURIComponent(id),{cache:'no-store'})
              .then(function(r){return r.json()})
              .then(function(s){
                if(s.state==='ready'){
                  if(started) return; started=true;
                  mask.style.display='none';
                  v.src='/media?id='+encodeURIComponent(id);
                  v.play().catch(function(){});
                }else if(s.state==='failed'){
                  fail(s.message||'视频准备失败');
                }else{
                  tries++;
                  msg.textContent=(s.message||'正在准备视频…')+'（'+tries+'）';
                  setTimeout(poll,1500);
                }
              })
              .catch(function(){ setTimeout(poll,2000); });
          }
          fetch('/prepare?id='+encodeURIComponent(id),{cache:'no-store'})
            .then(function(r){return r.json()})
            .then(function(s){
              if(s.state==='ready'){
                started=true; mask.style.display='none';
                v.src='/media?id='+encodeURIComponent(id); v.play().catch(function(){});
              }else if(s.state==='failed'){ fail(s.message||'视频准备失败'); }
              else { msg.textContent=s.message||'正在准备视频…'; poll(); }
            })
            .catch(function(){ poll(); });
          v.addEventListener('error',function(){
            fail('视频已就绪，但车机浏览器无法解码此格式。若持续失败，请换一个视频或改用系统「照片」App 播放。');
          });
        })();
        </script>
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

private enum CastError: Error, LocalizedError {
    case noVideoResource
    case exportFailed
    case exportCancelled

    var errorDescription: String? {
        switch self {
        case .noVideoResource:
            return "找不到可导出的视频资源"
        case .exportFailed:
            return "视频转码失败，请确认该视频可正常播放后重试"
        case .exportCancelled:
            return "视频转码已取消"
        }
    }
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
