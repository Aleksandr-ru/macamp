import AppKit
import Darwin
import Foundation

enum DLNAServerIdentity {
    static let server = "macOS/1.0 UPnP/1.0 DLNADOC/1.50 macAmp/1.0"
    static let clientInfo = "av=5.0; hn=\"macAmp\"; cn=\"macAmp\"; mn=\"macAmp\"; mv=\"1.0\";"
    static let physicalInfo = "pa=\"macAmp\";"
}

/// Publishes the audio source as a UPnP media server during a DLNA session.
final class DLNAIdentity {
    let udn: String
    let icons: [String: Data]
    var icon: Data? { icons["icon120.png"] }
    private let queue = DispatchQueue(label: "ru.aleksandr.macAmp.dlna.identity", qos: .utility)
    private var reader: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var descriptor: Int32 = -1
    private var baseURL = ""
    private var peer = ""

    init() {
        let key = "macAmp.dlna.serverUUID"
        let defaults = UserDefaults.standard
        let identifier = defaults.string(forKey: key).flatMap(UUID.init(uuidString:)) ?? UUID()
        defaults.set(identifier.uuidString, forKey: key)
        udn = "uuid:" + identifier.uuidString.lowercased()
        var images: [String: Data] = [:]
        if let source = NSImage(named: NSImage.Name("AppIcon")) {
            for size in [48, 120] {
                guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                      let context = NSGraphicsContext(bitmapImageRep: bitmap) else { continue }
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                let rect = NSRect(x: 0, y: 0, width: size, height: size)
                NSColor.white.setFill()
                rect.fill()
                source.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
                NSGraphicsContext.restoreGraphicsState()
                images["icon\(size).png"] = bitmap.representation(using: .png, properties: [:])
                images["icon\(size).jpg"] = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.9])
            }
        }
        icons = images
    }

    deinit {
        timer?.cancel()
        reader?.cancel()
    }

    var description: Data {
        let iconXML = "<iconList>" + [48, 120].flatMap { size in
            ["png", "jpg"].compactMap { suffix -> String? in
                let file = "icon\(size).\(suffix)"
                guard icons[file] != nil else { return nil }
                let mime = suffix == "png" ? "image/png" : "image/jpeg"
                let depth = suffix == "png" ? 32 : 24
                return "<icon><mimetype>\(mime)</mimetype><width>\(size)</width><height>\(size)</height><depth>\(depth)</depth><url>/macamp/\(file)</url></icon>"
            }
        }.joined() + "</iconList>"
        let services = ["ContentDirectory", "ConnectionManager", "X_MS_MediaReceiverRegistrar"].map { name in
            let domain = name == "X_MS_MediaReceiverRegistrar" ? "microsoft.com" : "schemas-upnp-org"
            let idDomain = name == "X_MS_MediaReceiverRegistrar" ? "microsoft.com" : "upnp-org"
            return "<service><serviceType>urn:\(domain):service:\(name):1</serviceType><serviceId>urn:\(idDomain):serviceId:\(name)</serviceId><SCPDURL>/macamp/\(name).xml</SCPDURL><controlURL>/macamp/\(name)/control</controlURL><eventSubURL>/macamp/\(name)/event</eventSubURL></service>"
        }.joined()
        return Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <root xmlns="urn:schemas-upnp-org:device-1-0" xmlns:dlna="urn:schemas-dlna-org:device-1-0"><specVersion><major>1</major><minor>0</minor></specVersion><device><deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType><friendlyName>macAmp</friendlyName><manufacturer>macAmp</manufacturer><modelDescription>macAmp audio server</modelDescription><modelName>macAmp</modelName><modelNumber>1</modelNumber><serialNumber>\(udn.dropFirst(5))</serialNumber><UDN>\(udn)</UDN>\(iconXML)<serviceList>\(services)</serviceList><dlna:X_DLNADOC>DMS-1.50</dlna:X_DLNADOC></device></root>
        """.utf8)
    }

    private var types: [String] {
        ["upnp:rootdevice", udn, "urn:schemas-upnp-org:device:MediaServer:1",
         "urn:schemas-upnp-org:service:ContentDirectory:1", "urn:schemas-upnp-org:service:ConnectionManager:1",
         "urn:microsoft.com:service:X_MS_MediaReceiverRegistrar:1"]
    }

    func start(localHost: String, peer: String, port: UInt16) {
        queue.async { [self] in
            guard descriptor < 0 else { return }
            self.peer = peer
            baseURL = "http://\(localHost):\(port)"
            let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { return }
            var reuse: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))
            var bindAddress = address("0.0.0.0", port: 1900)
            let bound = withUnsafePointer(to: &bindAddress) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0 else { close(fd); return }
            var membership = ip_mreq()
            _ = "239.255.255.250".withCString { inet_pton(AF_INET, $0, &membership.imr_multiaddr) }
            _ = localHost.withCString { inet_pton(AF_INET, $0, &membership.imr_interface) }
            guard setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &membership, socklen_t(MemoryLayout<ip_mreq>.size)) == 0,
                  fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { close(fd); return }
            var local = membership.imr_interface
            _ = setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &local, socklen_t(MemoryLayout<in_addr>.size))
            var ttl: UInt8 = 2
            _ = setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, 1)
            descriptor = fd
            let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            reader.setEventHandler { [weak self] in self?.receive() }
            reader.setCancelHandler { close(fd) }
            self.reader = reader
            reader.resume()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: 60, leeway: .seconds(5))
            timer.setEventHandler { [weak self] in self?.announce(alive: true) }
            self.timer = timer
            timer.resume()
        }
    }

    func stop() {
        queue.async { [self] in
            guard descriptor >= 0 else { return }
            announce(alive: false)
            timer?.cancel()
            timer = nil
            reader?.cancel()
            reader = nil
            descriptor = -1
        }
    }

    private func usn(_ type: String) -> String { type == udn ? udn : udn + "::" + type }

    private func announce(alive: Bool) {
        for type in types {
            var fields = ["NOTIFY * HTTP/1.1", "HOST: 239.255.255.250:1900", "NT: \(type)",
                          "NTS: ssdp:\(alive ? "alive" : "byebye")", "USN: \(usn(type))"]
            if alive {
                fields += ["CACHE-CONTROL: max-age=180", "LOCATION: \(baseURL)/macamp/device.xml",
                           "X-AV-Server-Info: \(DLNAServerIdentity.clientInfo)",
                           "X-AV-Physical-Unit-Info: \(DLNAServerIdentity.physicalInfo)",
                           "SERVER: \(DLNAServerIdentity.server)"]
            }
            var target = address("239.255.255.250", port: 1900)
            send(fields, to: &target)
            target = address(peer, port: 1900)
            send(fields, to: &target)
        }
    }

    private func receive() {
        var buffer = [UInt8](repeating: 0, count: 8192)
        // Bound each callback so malformed traffic cannot monopolize the queue.
        for _ in 0..<32 {
            var remote = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &remote) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(descriptor, &buffer, buffer.count, MSG_DONTWAIT, $0, &size)
                }
            }
            guard count > 0 else { return }
            let expected = address(peer, port: 1900)
            guard remote.sin_addr.s_addr == expected.sin_addr.s_addr else { continue }
            let lines = String(decoding: buffer.prefix(count), as: UTF8.self).components(separatedBy: "\r\n")
            guard lines.first == "M-SEARCH * HTTP/1.1",
                  let field = lines.first(where: { $0.lowercased().hasPrefix("st:") }) else { continue }
            let requested = field.dropFirst(3).trimmingCharacters(in: .whitespaces)
            for type in types where requested == "ssdp:all" || requested == type {
                send(["HTTP/1.1 200 OK", "CACHE-CONTROL: max-age=180", "EXT:",
                      "LOCATION: \(baseURL)/macamp/device.xml",
                      "X-AV-Server-Info: \(DLNAServerIdentity.clientInfo)",
                      "X-AV-Physical-Unit-Info: \(DLNAServerIdentity.physicalInfo)", "SERVER: \(DLNAServerIdentity.server)",
                      "ST: \(type)", "USN: \(usn(type))"], to: &remote)
            }
        }
    }

    private func send(_ fields: [String], to remote: inout sockaddr_in) {
        let bytes = Data((fields + ["", ""]).joined(separator: "\r\n").utf8)
        bytes.withUnsafeBytes { bytes in
            _ = withUnsafePointer(to: &remote) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(descriptor, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private func address(_ host: String, port: UInt16) -> sockaddr_in {
        var value = sockaddr_in()
        value.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        value.sin_family = sa_family_t(AF_INET)
        value.sin_port = port.bigEndian
        _ = host.withCString { inet_pton(AF_INET, $0, &value.sin_addr) }
        return value
    }
}
