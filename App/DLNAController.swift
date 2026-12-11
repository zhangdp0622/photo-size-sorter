import Foundation
import Network

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// DLNA 渲染设备（车机）
struct DLNADevice: Identifiable, Equatable {
    let id: String          // UDN
    let name: String        // friendlyName
    let location: URL       // 设备描述地址
    let controlURL: URL     // AVTransport 控制地址
}

/// DLNA 投屏控制器：SSDP 发现车机 + UPnP AVTransport 推送。
/// 媒体本身由 MediaCastServer 的本地 HTTP 服务提供，车机拿到 URL 后自行拉流。
@MainActor
final class DLNAController: ObservableObject {

    @Published private(set) var isSearching = false
    @Published private(set) var devices: [DLNADevice] = []
    @Published private(set) var errorMessage: String?
    @Published private(set) var statusMessage: String?
    @Published private(set) var isCasting = false

    private var searchTask: Task<Void, Never>?

    /// 供 UI 报告前置条件错误（如本地服务未开启、地址不可用）。
    func reportError(_ message: String) {
        errorMessage = message
    }

    // MARK: - 发现设备

    func discover() {
        searchTask?.cancel()
        isSearching = true
        errorMessage = nil
        devices = []
        statusMessage = "正在检查本地网络权限…"

        searchTask = Task { [weak self] in
            guard let self else { return }
            // 裸 BSD socket 发 SSDP 不会触发 iOS 的本地网络授权弹窗，
            // 先用 Network.framework 起临时 NWListener 主动触发授权，避免组播被系统静默丢弃。
            await Self.primeLocalNetworkPermission()
            guard !Task.isCancelled else { return }
            self.statusMessage = "正在搜索车机…"

            let locations = await Self.ssdpDiscover()

            guard !Task.isCancelled else { return }
            if locations.isEmpty {
                self.isSearching = false
                self.statusMessage = nil
                self.errorMessage = "没有找到车机。请确认：① 系统弹出「本地网络」授权时点了「允许」（可到 设置-隐私与安全性-本地网络 检查）；② 手机与车机连的是同一个 WiFi；③ 车机的投屏/DLNA 接收已开启。首次授权后请再点一次搜索。"
                return
            }

            var found: [DLNADevice] = []
            for location in locations {
                if Task.isCancelled { break }
                if let device = await Self.fetchDevice(at: location) {
                    if !found.contains(where: { $0.id == device.id }) {
                        found.append(device)
                    }
                }
            }

            guard !Task.isCancelled else { return }
            self.devices = found
            self.isSearching = false
            self.statusMessage = nil
            if found.isEmpty {
                self.errorMessage = "发现了车机，但没有一个支持 AVTransport 播放控制。这台车机可能只能接收推送、不能被 App 主动控制。"
            }
        }
    }

    // MARK: - 推送播放

    /// - Parameters:
    ///   - device: 目标车机
    ///   - mediaURL: 本地 HTTP 服务提供的媒体地址（http://手机IP:8088/media?id=...）
    ///   - title: 显示标题
    ///   - mime: 必须与 /media 实际返回的 Content-Type 完全一致，严格 DMR 会据此校验
    ///   - itemClass: DIDL-Lite 的 upnp:class
    func cast(device: DLNADevice, mediaURL: URL, title: String, mime: String, itemClass: String) async {
        isCasting = true
        errorMessage = nil
        statusMessage = "正在连接 \(device.name)…"
        defer {
            isCasting = false
        }

        do {
            let metadata = Self.didlMetadata(title: title, mediaURL: mediaURL, mime: mime, itemClass: itemClass)
            try await Self.setAVTransportURI(controlURL: device.controlURL, mediaURL: mediaURL, metadata: metadata)
            guard !Task.isCancelled else { return }
            statusMessage = "已载入，正在播放…"
            try await Self.play(controlURL: device.controlURL)
            guard !Task.isCancelled else { return }
            statusMessage = "已推送到 \(device.name)，请在车机上查看。"
        } catch {
            guard !Task.isCancelled else { return }
            self.errorMessage = "推送失败：\(error.localizedDescription)。车机可能拒绝了播放请求，或媒体地址无法访问。"
            self.statusMessage = nil
        }
    }

    func stop(device: DLNADevice) async {
        do {
            try await Self.stopPlayback(controlURL: device.controlURL)
            statusMessage = "已停止播放。"
        } catch {
            errorMessage = "停止失败：\(error.localizedDescription)"
        }
    }

    // MARK: - SSDP 发现（UDP 组播 M-SEARCH）

    /// 在后台线程同步发组播并收集响应，避免阻塞 UI。
    private nonisolated static func ssdpDiscover(timeout: TimeInterval = 5) async -> [URL] {
        await Task.detached(priority: .utility) {
            var results: [URL] = []

            let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard sock >= 0 else { return results }
            defer { close(sock) }

            // 允许地址复用、设置接收超时（避免用 fd_set 这类平台宏）
            var reuse: Int32 = 1
            _ = withUnsafePointer(to: &reuse) {
                setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, $0, socklen_t(MemoryLayout<Int32>.size))
            }
            var recvTimeout = timeval(tv_sec: 1, tv_usec: 0)
            _ = withUnsafePointer(to: &recvTimeout) {
                setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, $0, socklen_t(MemoryLayout<timeval>.size))
            }

            // 绑定到随机本地端口，接收车机的单播回包。
            var local = sockaddr_in()
            local.sin_family = sa_family_t(AF_INET)
            local.sin_addr.s_addr = INADDR_ANY
            local.sin_port = 0
            let bindOK = withUnsafePointer(to: &local) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindOK == 0 else { return results }

            var target = sockaddr_in()
            target.sin_family = sa_family_t(AF_INET)
            target.sin_port = in_port_t(1900).bigEndian
            _ = inet_pton(AF_INET, "239.255.255.250", &target.sin_addr)

            // 两种 ST 都发：严格 DMR 响应 MediaRenderer，部分车机只对 ssdp:all 应答。
            let searchTargets = [
                "urn:schemas-upnp-org:device:MediaRenderer:1",
                "ssdp:all"
            ]
            // 对每个活跃网卡都发一遍：手机可能同时连着车机 WiFi(en0) 与个人热点(bridge100)，
            // 只选一个接口会漏掉车机所在网段。
            let interfaces = activeIPv4Addresses()

            for ip in interfaces.isEmpty ? [""] : interfaces {
                if !ip.isEmpty {
                    var iface = in_addr()
                    if inet_pton(AF_INET, ip, &iface) == 1 {
                        _ = withUnsafePointer(to: &iface) {
                            setsockopt(sock, IPPROTO_IP, IP_MULTICAST_IF, $0, socklen_t(MemoryLayout<in_addr>.size))
                        }
                    }
                }
                for st in searchTargets {
                    let search = "M-SEARCH * HTTP/1.1\r\n" +
                                 "HOST: 239.255.255.250:1900\r\n" +
                                 "MAN: \"ssdp:discover\"\r\n" +
                                 "MX: 2\r\n" +
                                 "ST: \(st)\r\n" +
                                 "\r\n"
                    for _ in 0..<2 {
                        _ = search.withCString { cstr in
                            withUnsafePointer(to: &target) { ptr in
                                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                    sendto(sock, cstr, strlen(cstr), 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                                }
                            }
                        }
                    }
                }
            }

            // 关键补充：手机连的是车机自己开的热点（AP），组播常到不了车机本身。
            // 直接对同网段每个 IP 发单播 M-SEARCH，网关 .1 优先（车机热点通常就是网关）。
            for host in unicastTargets(for: interfaces) {
                var uTarget = sockaddr_in()
                uTarget.sin_family = sa_family_t(AF_INET)
                uTarget.sin_port = in_port_t(1900).bigEndian
                guard inet_pton(AF_INET, host, &uTarget.sin_addr) == 1 else { continue }
                // HOST 头按 SSDP 规范固定写组播地址，只是传输走单播目标；
                // 严格 DMR 会校验该头，写成目标 IP 会被丢弃。
                let search = "M-SEARCH * HTTP/1.1\r\n" +
                             "HOST: 239.255.255.250:1900\r\n" +
                             "MAN: \"ssdp:discover\"\r\n" +
                             "MX: 1\r\n" +
                             "ST: ssdp:all\r\n" +
                             "\r\n"
                _ = search.withCString { cstr in
                    withUnsafePointer(to: &uTarget) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(sock, cstr, strlen(cstr), 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }

            let deadline = Date().addingTimeInterval(timeout)

            while Date() < deadline {
                // 每轮重新分配缓冲区，避免上一次响应残留混入；按 received 截断，不依赖 null 结尾。
                var buffer = [UInt8](repeating: 0, count: 8192)
                let received = buffer.withUnsafeMutableBytes { raw in
                    recv(sock, raw.baseAddress, raw.count, 0)
                }
                guard received > 0 else { continue }

                let text = String(decoding: buffer.prefix(received), as: UTF8.self)
                for line in text.split(separator: "\r\n") {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.lowercased().hasPrefix("location:") {
                        let value = String(trimmed.dropFirst("location:".count))
                            .trimmingCharacters(in: .whitespaces)
                        if let url = URL(string: value), !results.contains(url) {
                            results.append(url)
                        }
                    }
                }
            }

            return results
        }.value
    }

    /// 列出所有活跃网卡的 IPv4（含车机 WiFi 与个人热点），逐个发组播以覆盖车机网段。
    private nonisolated static func activeIPv4Addresses() -> [String] {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0 else { return [] }
        defer { freeifaddrs(addresses) }

        var result: [String] = []
        var cursor = addresses
        while let current = cursor {
            let iface = current.pointee
            if let addr = iface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let ok = getnameinfo(
                    addr, socklen_t(addr.pointee.sa_len),
                    &buffer, socklen_t(buffer.count),
                    nil, 0, NI_NUMERICHOST
                )
                if ok == 0 {
                    let ip = String(cString: buffer)
                    if ip != "0.0.0.0", !ip.hasPrefix("127."), !result.contains(ip) {
                        result.append(ip)
                    }
                }
            }
            cursor = iface.ifa_next
        }
        return result
    }

    /// 生成单播探测目标：对每个活跃网卡扫同网段 1..254。
    /// 车机热点模式下组播到不了车机本身，单播 M-SEARCH 到车机 IP:1900 是兜底手段。
    private nonisolated static func unicastTargets(for interfaces: [String]) -> [String] {
        var targets: [String] = []
        var seen = Set<String>()
        // iOS 无公开 API 读网关，按 /24 扫 1..254 即可覆盖（车机热点网关通常是 .1）。
        for ip in interfaces {
            let parts = ip.split(separator: ".").compactMap { Int($0) }
            guard parts.count == 4 else { continue }
            let prefix = "\(parts[0]).\(parts[1]).\(parts[2])"
            for last in 1...254 {
                let candidate = "\(prefix).\(last)"
                if !seen.contains(candidate) {
                    seen.insert(candidate)
                    targets.append(candidate)
                }
            }
        }
        return targets
    }

    /// 主动触发 iOS 本地网络授权弹窗。
    /// 裸 BSD socket 不触发弹窗、未授权时组播被静默丢弃；且连组播/广播地址不算「本地网络访问」也不会弹窗。
    /// 因此用 Network.framework 监听 + 向真实本地单播地址连接，双管齐下触发系统授权。
    private nonisolated static func primeLocalNetworkPermission() async {
        let parameters = NWParameters.udp
        parameters.allowLocalEndpointReuse = true
        let queue = DispatchQueue.global()

        // ① 起本地 UDP 监听：会触发系统本地网络授权检查（与投屏服务的 NWListener 同款）。
        let listener = try? NWListener(using: parameters, on: NWEndpoint.Port(integerLiteral: 0))
        listener?.stateUpdateHandler = { _ in }
        listener?.start(queue: queue)

        // ② 向真实本地单播地址发起连接：连本机 IP 与常见网关 .1，组播/广播地址不算本地网络访问。
        var connections: [NWConnection] = []
        var probeHosts: [String] = []
        for ip in activeIPv4Addresses() {
            probeHosts.append(ip)
            let parts = ip.split(separator: ".").compactMap { Int($0) }
            if parts.count == 4 { probeHosts.append("\(parts[0]).\(parts[1]).\(parts[2]).1") }
        }
        for host in probeHosts {
            let connection = NWConnection(host: NWEndpoint.Host(host), port: 8088, using: parameters)
            connection.stateUpdateHandler = { _ in }
            connection.start(queue: queue)
            connections.append(connection)
        }

        // 留出时间让系统弹窗、用户点「允许」；权限是 App 级持久的，之后再发 SSDP 即可正常。
        try? await Task.sleep(nanoseconds: 2_000_000_000)

        connections.forEach { $0.cancel() }
        listener?.cancel()
    }

    // MARK: - 设备描述解析

    private nonisolated static func fetchDevice(at location: URL) async -> DLNADevice? {
        var request = URLRequest(url: location)
        request.timeoutInterval = 3
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode)
        else { return nil }

        let parser = DeviceDescriptionParser()
        guard parser.parse(data),
              let name = parser.friendlyName,
              let udn = parser.udn,
              let controlPath = parser.avTransportControlURL
        else { return nil }

        // controlURL 可能是相对路径，按设备描述地址补全。
        let controlURL = URL(string: controlPath, relativeTo: location)?.absoluteURL
            ?? location
        return DLNADevice(id: udn, name: name, location: location, controlURL: controlURL)
    }

    // MARK: - SOAP 动作

    private nonisolated static func soapRequest(controlURL: URL, action: String, body: String) async throws {
        var request = URLRequest(url: controlURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"urn:schemas-upnp-org:service:AVTransport:1#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        request.httpBody = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
          <s:Body>\(body)</s:Body>
        </s:Envelope>
        """.data(using: .utf8)

        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw DLNAError.soapFailed
        }
    }

    private nonisolated static func setAVTransportURI(controlURL: URL, mediaURL: URL, metadata: String) async throws {
        let body = """
        <u:SetAVTransportURI xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">
          <InstanceID>0</InstanceID>
          <CurrentURI>\(escapeXML(mediaURL.absoluteString))</CurrentURI>
          <CurrentURIMetaData>\(escapeXML(metadata))</CurrentURIMetaData>
        </u:SetAVTransportURI>
        """
        try await soapRequest(controlURL: controlURL, action: "SetAVTransportURI", body: body)
    }

    private nonisolated static func play(controlURL: URL) async throws {
        let body = """
        <u:Play xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">
          <InstanceID>0</InstanceID>
          <Speed>1</Speed>
        </u:Play>
        """
        try await soapRequest(controlURL: controlURL, action: "Play", body: body)
    }

    private nonisolated static func stopPlayback(controlURL: URL) async throws {
        let body = """
        <u:Stop xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">
          <InstanceID>0</InstanceID>
        </u:Stop>
        """
        try await soapRequest(controlURL: controlURL, action: "Stop", body: body)
    }

    /// DIDL-Lite 元数据，车机据此判断内容类型和标题。
    /// mime / itemClass 由调用方按 asset 分类传入，必须与 /media 实际响应保持一致。
    /// protocolInfo 第四字段补上 DLNA 能力标记，声明支持 byte-range 定位与未转码。
    private nonisolated static func didlMetadata(title: String, mediaURL: URL, mime: String, itemClass: String) -> String {
        let escapedTitle = escapeXML(title)
        let escapedURL = escapeXML(mediaURL.absoluteString)
        let protocolInfo = "http-get:*:\(mime):DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"
        return """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/" xmlns:dc="http://purl.org/dc/elements/1.1/">
          <item id="0" parentID="-1" restricted="1">
            <dc:title>\(escapedTitle)</dc:title>
            <upnp:class>\(itemClass)</upnp:class>
            <res protocolInfo="\(protocolInfo)">\(escapedURL)</res>
          </item>
        </DIDL-Lite>
        """
    }

    private nonisolated static func escapeXML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}

// MARK: - 支撑类型

private enum DLNAError: LocalizedError {
    case soapFailed

    var errorDescription: String? {
        switch self {
        case .soapFailed: return "车机返回了错误状态"
        }
    }
}

private final class DeviceDescriptionParser: NSObject, XMLParserDelegate {
    private(set) var friendlyName: String?
    private(set) var udn: String?
    private(set) var avTransportControlURL: String?

    private var currentElement = ""
    private var buffer = ""
    private var inAVTransport = false

    func parse(_ data: Data) -> Bool {
        let parser = XMLParser(data: data)
        parser.delegate = self
        return parser.parse()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        currentElement = elementName
        buffer = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        buffer += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "friendlyName":
            if friendlyName == nil { friendlyName = text }
        case "UDN":
            if udn == nil { udn = text }
        case "serviceType":
            inAVTransport = text.contains("AVTransport")
        case "controlURL":
            if inAVTransport && avTransportControlURL == nil {
                avTransportControlURL = text
                inAVTransport = false
            }
        default:
            break
        }
        buffer = ""
    }
}
