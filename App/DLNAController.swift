import Foundation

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

        searchTask = Task { [weak self] in
            guard let self else { return }
            let locations = await Self.ssdpDiscover()

            guard !Task.isCancelled else { return }
            if locations.isEmpty {
                self.isSearching = false
                self.errorMessage = "没有找到 DLNA 设备。请确认：手机与车机在同一 WiFi/热点；车机投屏/DLNA 功能已开启。"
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
            if found.isEmpty {
                self.errorMessage = "发现了设备，但没有一个支持 AVTransport 播放控制。这台车机可能只能接收推送、不能被 App 主动控制。"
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
    private nonisolated static func ssdpDiscover(timeout: TimeInterval = 4) async -> [URL] {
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

            // 从 WiFi 接口发包：不指定时 iOS 可能走蜂窝，车机收不到。
            if let wifiIP = localWiFiIP() {
                var iface = in_addr()
                if inet_pton(AF_INET, wifiIP, &iface) == 1 {
                    _ = withUnsafePointer(to: &iface) {
                        setsockopt(sock, IPPROTO_IP, IP_MULTICAST_IF, $0, socklen_t(MemoryLayout<in_addr>.size))
                    }
                }
            }

            let search = "M-SEARCH * HTTP/1.1\r\n" +
                         "HOST: 239.255.255.250:1900\r\n" +
                         "MAN: \"ssdp:discover\"\r\n" +
                         "MX: 2\r\n" +
                         "ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n" +
                         "\r\n"

            var target = sockaddr_in()
            target.sin_family = sa_family_t(AF_INET)
            target.sin_port = in_port_t(1900).bigEndian
            _ = inet_pton(AF_INET, "239.255.255.250", &target.sin_addr)

            // 连发两次，提高发现率。
            for _ in 0..<2 {
                _ = search.withCString { cstr in
                    withUnsafePointer(to: &target) { ptr in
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

    /// 取用于发 SSDP 组播的本地 IPv4。
    /// 优先级与 MediaCastServer.localIPAddress() 保持一致：bridge（个人热点）> en0（WiFi）> 其他 en。
    private nonisolated static func localWiFiIP() -> String? {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0 else { return nil }
        defer { freeifaddrs(addresses) }

        var bridge: String?
        var en0: String?
        var otherEn: String?
        var cursor = addresses
        while let current = cursor {
            let iface = current.pointee
            if let addr = iface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: iface.ifa_name)
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let ok = getnameinfo(
                    addr, socklen_t(addr.pointee.sa_len),
                    &buffer, socklen_t(buffer.count),
                    nil, 0, NI_NUMERICHOST
                )
                if ok == 0 {
                    let ip = String(cString: buffer)
                    guard ip != "0.0.0.0", !ip.hasPrefix("127.") else {
                        cursor = iface.ifa_next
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
            cursor = iface.ifa_next
        }
        return bridge ?? en0 ?? otherEn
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
