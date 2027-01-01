import AVFoundation
import Combine
import Darwin
import Foundation
import ImageIO
import Network
import os

private let dlnaLogger = Logger(subsystem: "ru.aleksandr.macAmp", category: "DLNA")

struct DLNARenderer: Identifiable {
    let id: String
    let name: String
    let host: String
    let location: URL
    let transport: DLNAService
    let connectionManager: DLNAService?
}

struct DLNATrackMetadata {
    var title: String?
    var artist: String?
    var album: String?
    var genre: String?
    var year: String?

    func didl(fallbackTitle: String, fileFields: [(label: String, value: String)]) -> String {
        func value(_ override: String?, _ label: String) -> String? {
            let text = override ?? fileFields.first { $0.label == label }?.value
            guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return text
        }
        let title = value(title, "Title:") ?? fallbackTitle
        var xml = "<dc:title>\(xmlEscape(title))</dc:title>"
        if let artist = value(artist, "Artist:") {
            xml += "<dc:creator>\(xmlEscape(artist))</dc:creator><upnp:artist>\(xmlEscape(artist))</upnp:artist>"
        }
        if let album = value(album, "Album:") { xml += "<upnp:album>\(xmlEscape(album))</upnp:album>" }
        if let genre = value(genre, "Genre:") { xml += "<upnp:genre>\(xmlEscape(genre))</upnp:genre>" }
        if let date = value(year, "Year:").flatMap(Self.dlnaDate) {
            xml += "<dc:date>\(date)</dc:date>"
        }
        return xml
    }

    private static func dlnaDate(_ value: String) -> String? {
        // Receivers expect a full date. Supply January/day 1 when the tag
        // contains only a year/month; retain complete dates from TDRC.
        let parts = String(value.prefix(10)).split(separator: "-", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count), parts[0].count == 4,
              parts.dropFirst().allSatisfy({ $0.count == 2 }),
              parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let year = Int(parts[0]), (1...9999).contains(year) else { return nil }
        let month = parts.count > 1 ? Int(parts[1])! : 1
        let day = parts.count > 2 ? Int(parts[2])! : 1
        let calendar = Calendar(identifier: .gregorian)
        let components = DateComponents(year: year, month: month, day: day)
        guard let date = calendar.date(from: components) else { return nil }
        let actual = calendar.dateComponents([.year, .month, .day], from: date)
        guard actual.year == year, actual.month == month, actual.day == day else { return nil }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }
}

enum DLNAError: LocalizedError {
    case unavailable, rendererNotFound, unsupportedFormat, invalidResponse, invalidAudio
    case command(String, String)

    var errorDescription: String? {
        switch self {
        case .unavailable, .rendererNotFound: return "DLNA DEVICE UNAVAILABLE"
        case .unsupportedFormat: return "DLNA PCM FORMAT UNSUPPORTED"
        case .invalidResponse: return "DLNA INVALID RESPONSE"
        case .invalidAudio: return "DLNA AUDIO UNAVAILABLE"
        case .command(let action, let code): return "DLNA \(action.uppercased()) FAILED (\(code))"
        }
    }
}

private func xmlEscape(_ text: String) -> String {
    text.replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "'", with: "&apos;")
}

private final class DLNAXML: NSObject, XMLParserDelegate {
    final class Element {
        let name: String
        var children: [Element] = []
        var text = ""
        init(_ name: String) { self.name = name }
        subscript(_ name: String) -> String? {
            children.first { $0.name == name }?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private let root = Element("")
    private var stack: [Element] = []

    static func parse(_ data: Data) -> Element? {
        guard data.count <= 512 * 1024 else { return nil }
        let reader = DLNAXML()
        reader.stack = [reader.root]
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        return parser.parse() ? reader.root.children.first : nil
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        guard stack.count < 64 else { parser.abortParsing(); return }
        let child = Element(name.components(separatedBy: ":").last ?? name)
        stack.last?.children.append(child)
        stack.append(child)
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        _ = stack.popLast()
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text.append(string) }
}

private final class DLNALocalHTTP: NSObject {
    static let shared = DLNALocalHTTP()
    private let session: URLSession

    override init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 6
        config.connectionProxyDictionary = [:]
        config.urlCache = nil
        session = URLSession(configuration: config, delegate: DLNARedirectDelegate(), delegateQueue: nil)
        super.init()
    }

    func notification(_ request: URLRequest, completion: @escaping () -> Void) -> URLSessionDataTask {
        let task = session.dataTask(with: request) { _, _, _ in completion() }
        task.resume()
        return task
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        var request = request
        request.setValue("close", forHTTPHeaderField: "Connection")
        return try await withCheckedThrowingContinuation { continuation in
            session.dataTask(with: request) { data, response, error in
                if let data, let response { continuation.resume(returning: (data, response)) }
                else { continuation.resume(throwing: error ?? DLNAError.invalidResponse) }
            }.resume()
        }
    }
}

private final class DLNARedirectDelegate: NSObject, URLSessionTaskDelegate {

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct DLNAService {
    let type: String
    let url: URL

    func call(_ action: String, _ arguments: [(String, String)] = []) async throws -> [String: String] {
        let parameters = arguments.map { "<\($0.0)>\(xmlEscape($0.1))</\($0.0)>" }.joined()
        let body = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:\(action) xmlns:u="\(xmlEscape(type))">\(parameters)</u:\(action)></s:Body></s:Envelope>
        """
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(type)#\(action)\"", forHTTPHeaderField: "SOAPAction")
        request.setValue(DLNAServerIdentity.server, forHTTPHeaderField: "User-Agent")
        request.setValue(DLNAServerIdentity.clientInfo, forHTTPHeaderField: "X-AV-Client-Info")
        request.setValue(DLNAServerIdentity.physicalInfo, forHTTPHeaderField: "X-AV-Physical-Unit-Info")
        request.httpBody = Data(body.utf8)
        let (data, response) = try await DLNALocalHTTP.shared.data(for: request)
        let result = DLNAXML.parse(data)?.children.first { $0.name == "Body" }?.children.first
        if let fault = result?.children.first(where: { $0.name == "detail" })?.children.first {
            throw DLNAError.command(action, fault["errorCode"] ?? "?")
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let result, result.name == action + "Response" else { throw DLNAError.invalidResponse }
        return result.children.reduce(into: [:]) { $0[$1.name] = $1.text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
}

final class DLNADevices: ObservableObject {
    @Published private(set) var devices: [DLNARenderer] = []
    @Published private(set) var selectedID: String?
    @Published private(set) var isSearching = false
    @Published var discoverAtLaunch: Bool {
        didSet { defaults.set(discoverAtLaunch, forKey: Self.discoveryKey) }
    }
    private var search: Task<[DLNARenderer], Never>?
    private let defaults: UserDefaults
    private static let selectionKey = "macAmp.dlna.renderer"
    private static let discoveryKey = "macAmp.dlna.discoverAtLaunch"
    private static let locationKey = "macAmp.dlna.rendererLocation"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        selectedID = defaults.string(forKey: Self.selectionKey)
        discoverAtLaunch = defaults.object(forKey: Self.discoveryKey) as? Bool ?? true
    }

    func select(_ id: String?) {
        selectedID = id
        defaults.set(id, forKey: Self.selectionKey)
        defaults.set(devices.first { $0.id == id }?.location.absoluteString, forKey: Self.locationKey)
    }

    func refresh() {
        guard search == nil else { return }
        isSearching = true
        let search = Task.detached(priority: .utility) { await Self.discover() }
        self.search = search
        Task { @MainActor [weak self] in
            let devices = await search.value
            self?.devices = devices
            if let self, let device = devices.first(where: { $0.id == self.selectedID }) {
                self.defaults.set(device.location.absoluteString, forKey: Self.locationKey)
            }
            self?.search = nil
            self?.isSearching = false
        }
    }

    @MainActor func renderer(id: String) async -> DLNARenderer? {
        if let search, let device = await search.value.first(where: { $0.id == id }) { return device }
        if let device = devices.first(where: { $0.id == id }) { return device }
        guard selectedID == id, let saved = defaults.string(forKey: Self.locationKey),
              let url = URL(string: saved), let peer = url.host, IPv4Address(peer) != nil,
              Self.validLocalURL(url, peer: peer),
              let device = await Self.describe(url, peer: peer), selectedID == id, device.id == id else { return nil }
        if !devices.contains(where: { $0.id == id }) { devices.append(device) }
        return device
    }

    private static func discover() async -> [DLNARenderer] {
        let locations = searchLocations()
        return await withTaskGroup(of: DLNARenderer?.self) { group in
            for (url, peer) in locations {
                group.addTask { await describe(url, peer: peer) }
            }
            var devices: [String: DLNARenderer] = [:]
            for await device in group {
                if let device { devices[device.id] = device }
            }
            return devices.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    private static func searchLocations() -> [URL: String] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [:] }
        defer { close(fd) }
        var target = DLNAIPv4.address("239.255.255.250", port: 1900)
        let message = Data("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n\r\n".utf8)
        for _ in 0..<2 {
            message.withUnsafeBytes { bytes in
                _ = withUnsafePointer(to: &target) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 2.5
        var locations: [URL: String] = [:]
        var buffer = [UInt8](repeating: 0, count: 8192)
        while locations.count < 32 {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { break }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, Int32((remaining * 1000).rounded(.up))) > 0,
                  descriptor.revents & Int16(POLLIN) != 0 else { break }
            var source = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &source) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buffer, buffer.count, MSG_DONTWAIT, $0, &size)
                }
            }
            guard count > 0 else { continue }
            let peer = DLNAIPv4.string(source)
            let lines = String(decoding: buffer.prefix(count), as: UTF8.self).components(separatedBy: "\r\n")
            guard lines.first?.hasPrefix("HTTP/1.1 200") == true,
                  let location = lines.first(where: { $0.lowercased().hasPrefix("location:") }),
                  let url = URL(string: location.dropFirst(9).trimmingCharacters(in: .whitespaces)),
                  validLocalURL(url, peer: peer) else { continue }
            locations[url] = peer
        }
        return locations
    }

    private static func validLocalURL(_ url: URL, peer: String) -> Bool {
        url.scheme == "http" && url.host == peer && url.user == nil && url.password == nil
    }

    private static func describe(_ url: URL, peer: String) async -> DLNARenderer? {
        guard let (data, response) = try? await DLNALocalHTTP.shared.data(for: URLRequest(url: url)),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let root = DLNAXML.parse(data) else { return nil }
        let base = root["URLBase"].flatMap(URL.init(string:)) ?? url
        guard validLocalURL(base, peer: peer) else { return nil }
        var devices = root.children.filter { $0.name == "device" }
        while let device = devices.popLast() {
            if let nested = device.children.first(where: { $0.name == "deviceList" }) {
                devices += nested.children.filter { $0.name == "device" }
            }
            guard device["deviceType"]?.hasPrefix("urn:schemas-upnp-org:device:MediaRenderer:") == true,
                  let id = device["UDN"], !id.isEmpty,
                  let list = device.children.first(where: { $0.name == "serviceList" }) else { continue }
            let services: [DLNAService] = list.children.compactMap {
                guard let type = $0["serviceType"], let path = $0["controlURL"],
                      let endpoint = URL(string: path, relativeTo: base)?.absoluteURL,
                      validLocalURL(endpoint, peer: peer) else { return nil }
                return DLNAService(type: type, url: endpoint)
            }
            guard let transport = services.first(where: { $0.type.hasPrefix("urn:schemas-upnp-org:service:AVTransport:") }) else { continue }
            return DLNARenderer(id: id, name: device["friendlyName"] ?? peer, host: peer, location: url, transport: transport,
                                connectionManager: services.first { $0.type.hasPrefix("urn:schemas-upnp-org:service:ConnectionManager:") })
        }
        return nil
    }
}

private enum DLNAIPv4 {
    static func address(_ host: String, port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        _ = host.withCString { inet_pton(AF_INET, $0, &address.sin_addr) }
        return address
    }

    static func string(_ address: sockaddr_in) -> String {
        var ip = address.sin_addr
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &ip, &buffer, socklen_t(buffer.count)) != nil else { return "" }
        return String(cString: buffer)
    }

    static func localHost(to destination: String) throws -> String {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw DLNAError.unavailable }
        defer { close(fd) }
        var peer = address(destination, port: 1900)
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let status = withUnsafePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, size) }
        }
        guard status == 0 else { throw DLNAError.unavailable }
        var local = sockaddr_in()
        let result = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
        }
        guard result == 0, local.sin_addr.s_addr != 0 else { throw DLNAError.unavailable }
        return string(local)
    }
}

struct DLNAPCMFormat {
    let rate: Int
    let channels: Int
    let wave: Bool
    let mime: String
    var flac: Bool { mime == "audio/flac" || mime == "audio/x-flac" }
    var fileExtension: String { flac ? ".flac" : (wave ? ".wav" : ".lpcm") }

    static func select(from sink: String?, source: AVAudioFormat?, live: Bool, preferFLAC: Bool = false) throws -> Self {
        let types: [String] = (sink ?? "").split(separator: ",").compactMap {
            let fields = $0.split(separator: ":", maxSplits: 3)
            guard fields.count == 4, fields[0].trimmingCharacters(in: .whitespaces) == "http-get" else { return nil }
            return fields[2].trimmingCharacters(in: .whitespaces).lowercased()
        }
        let flacMIME = types.first { $0 == "audio/flac" || $0 == "audio/x-flac" }
        if preferFLAC, let mime = flacMIME {
            return Self(rate: 44_100, channels: 2, wave: false, mime: mime)
        }
        let sourceRate = source.map { Int($0.sampleRate.rounded()) } ?? 44_100
        let sourceChannels = min(2, Int(source?.channelCount ?? 2))
        for rate in [sourceRate, 44_100, 48_000] where rate == 44_100 || rate == 48_000 {
            for channels in [sourceChannels, 2, 1] {
                let mime = "audio/L16;rate=\(rate);channels=\(channels)"
                if types.contains(where: {
                    let parts = $0.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
                    return parts.first == "audio/l16"
                        && (parts.count == 1 || (parts.contains("rate=\(rate)") && parts.contains("channels=\(channels)")))
                }) {
                    return Self(rate: rate, channels: channels, wave: false, mime: mime)
                }
            }
        }
        let permitsUnlistedType = sink == nil || types.contains("*") || types.contains("audio/*")
        if live, permitsUnlistedType {
            return Self(rate: 44_100, channels: 2, wave: false, mime: "audio/L16;rate=44100;channels=2")
        }
        if !live {
            let waveMIME = types.first { ["audio/wav", "audio/x-wav", "audio/wave"].contains($0) }
            if let mime = waveMIME ?? (permitsUnlistedType ? "audio/wav" : nil) {
                let rate = sourceRate == 48_000 ? 48_000 : 44_100
                return Self(rate: rate, channels: sourceChannels, wave: true, mime: mime)
            }
        }
        if let mime = flacMIME { return Self(rate: 44_100, channels: 2, wave: false, mime: mime) }
        throw DLNAError.unsupportedFormat
    }

    var frameBytes: Int { channels * 2 }
    var bytesPerSecond: Int { rate * frameBytes }
    var floatFormat: AVAudioFormat {
        AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: AVAudioChannelCount(channels))!
    }

    func header(pcmBytes: Int64) -> Data {
        guard wave else { return Data() }
        var header = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { header.append(contentsOf: $0) }
        }
        append(UInt32(pcmBytes + 36))
        header.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(channels))
        append(UInt32(rate))
        append(UInt32(bytesPerSecond))
        append(UInt16(frameBytes))
        append(UInt16(16))
        header.append(contentsOf: "data".utf8)
        append(UInt32(pcmBytes))
        return header
    }
}

final class DLNAPCMProcessor {
    private let format: DLNAPCMFormat
    private let equalizer = StreamingAudioTapContext()
    private let settings: () -> (StreamingEqualizerSettings, Float)
    private let analysis: (AVAudioPCMBuffer) -> Void

    init(format: DLNAPCMFormat, settings: @escaping () -> (StreamingEqualizerSettings, Float),
         analysis: @escaping (AVAudioPCMBuffer) -> Void) {
        self.format = format
        self.settings = settings
        self.analysis = analysis
        equalizer.prepare(format: format.floatFormat.streamDescription.pointee)
    }

    func encode(_ buffer: AVAudioPCMBuffer, analyze: Bool = true) -> Data {
        let (eq, volume) = settings()
        let frames = Int(buffer.frameLength)
        equalizer.processEqualizer(bufferList: buffer.mutableAudioBufferList, frameCount: frames, settings: eq)
        if analyze { analysis(buffer) }
        guard let channels = buffer.floatChannelData else { return Data() }
        var data = Data(count: frames * format.frameBytes)
        data.withUnsafeMutableBytes { raw in
            let output = raw.bindMemory(to: Int16.self)
            for frame in 0..<frames {
                for channel in 0..<format.channels {
                    let sample = channels[channel][frame] * volume
                    let clipped = sample.isFinite ? min(32767, max(-32768, sample * 32768)) : 0
                    let value = Int16(clipped.rounded())
                    output[frame * format.channels + channel] = format.wave ? value.littleEndian : value.bigEndian
                }
            }
        }
        return data
    }
}

final class DLNAFileSource {
    let url: URL
    let inputFormat: AVAudioFormat
    let bitrateKbps: Int?
    let frames: Range<AVAudioFramePosition>
    let fullDuration: Double
    let positionOffset: Double
    let metadataFields: [(label: String, value: String)]
    let artwork: Data?
    private let scoped: Bool

    init(url: URL, range: AudioPlaybackRange?, startPosition: Double = 0) throws {
        self.url = url
        scoped = url.startAccessingSecurityScopedResource()
        do {
            let file = try AVAudioFile(forReading: url)
            inputFormat = file.processingFormat
            let length = file.length
            let rate = inputFormat.sampleRate
            guard length > 0, rate.isFinite, (1...384_000).contains(rate) else { throw DLNAError.invalidAudio }
            func frame(_ seconds: Double) -> Int64 {
                seconds >= Double(length) / rate ? length : Int64((seconds * rate).rounded(.down))
            }
            let start = range.map { frame($0.start) } ?? 0
            let end = range?.end.map(frame) ?? length
            guard end > start else { throw DLNAError.invalidAudio }
            fullDuration = Double(end - start) / rate
            guard startPosition.isFinite, startPosition >= 0, startPosition < fullDuration else { throw DLNAError.invalidAudio }
            let offset = Int64((startPosition * rate).rounded(.down))
            frames = (start + offset)..<end
            positionOffset = Double(offset) / rate
            // This initializer runs off the main thread. Report the original
            // file's bitrate, independently of the transcoded DLNA resource.
            let asset = AVURLAsset(url: url)
            let estimatedBitrate = asset.tracks(withMediaType: .audio).first?.estimatedDataRate ?? 0
            if estimatedBitrate.isFinite, estimatedBitrate > 0 {
                bitrateKbps = Int((estimatedBitrate / 1_000).rounded())
            } else if let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, fileSize > 0 {
                // Use the complete file duration even for CUE tracks and
                // streams reopened at a nonzero seek position.
                let fileDuration = Double(length) / rate
                bitrateKbps = Int((Double(fileSize) * 8 / fileDuration / 1_000).rounded())
            } else {
                bitrateKbps = nil
            }
            let metadata = InfoWindowModel.loadContent(for: url, metadataOnly: true, includeArtwork: true)
            metadataFields = metadata.fields
            artwork = Self.thumbnail(metadata.artworkData)
        } catch {
            if scoped { url.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    private static func thumbnail(_ data: Data?) -> Data? {
        guard let data, data.count <= 32 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 160
              ] as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    deinit { if scoped { url.stopAccessingSecurityScopedResource() } }
}

private final class DLNAFileReader {
    private let source: DLNAFileSource
    private let file: AVAudioFile
    private let converter: AVAudioConverter
    private let output: AVAudioPCMBuffer
    private let processor: DLNAPCMProcessor
    private var preroll: Int64

    init(source: DLNAFileSource, format: DLNAPCMFormat, startFrame: Int64, processor: DLNAPCMProcessor) throws {
        self.source = source
        self.processor = processor
        file = try AVAudioFile(forReading: source.url)
        guard let converter = AVAudioConverter(from: file.processingFormat, to: format.floatFormat),
              let output = AVAudioPCMBuffer(pcmFormat: format.floatFormat, frameCapacity: AVAudioFrameCount(format.rate / 20))
        else { throw DLNAError.unsupportedFormat }
        self.converter = converter
        self.output = output

        let inputRate = Int64(source.inputFormat.sampleRate.rounded())
        let outputRate = Int64(format.rate)
        var a = inputRate
        var b = outputRate
        while b != 0 { (a, b) = (b, a % b) }
        let alignment = outputRate / a
        let aligned = (max(0, startFrame - outputRate / 20) / alignment) * alignment
        file.framePosition = source.frames.lowerBound + (aligned / alignment) * (inputRate / a)
        preroll = startFrame - aligned
    }

    func read(frames: Int) throws -> Data {
        while true {
            var error: NSError?
            var readError: Error?
            let frameCount = min(Int64(output.frameCapacity), Int64(frames) + preroll)
            output.frameLength = 0
            // The converter fills up to the requested buffer capacity.
            let destination = frameCount == Int64(output.frameCapacity) ? output :
                AVAudioPCMBuffer(pcmFormat: output.format, frameCapacity: AVAudioFrameCount(frameCount))!
            let status = converter.convert(to: destination, error: &error) { [self] requested, state in
                let remaining = source.frames.upperBound - file.framePosition
                guard remaining > 0 else { state.pointee = .endOfStream; return nil }
                let count = AVAudioFrameCount(min(Int64(requested), remaining, 8192))
                guard count > 0, let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count)
                else { state.pointee = .noDataNow; return nil }
                do {
                    try file.read(into: input, frameCount: count)
                    state.pointee = input.frameLength > 0 ? .haveData : .endOfStream
                    return input.frameLength > 0 ? input : nil
                } catch {
                    readError = error
                    state.pointee = .endOfStream
                    return nil
                }
            }
            if let readError { throw readError }
            if status == .error { throw error ?? DLNAError.invalidAudio }
            let count = Int64(destination.frameLength)
            guard count > 0 else { return Data() }
            let discard = min(preroll, count)
            preroll -= discard
            let data = processor.encode(destination, analyze: discard < count)
            if discard < count { return Data(data.dropFirst(Int(discard) * Int(destination.format.channelCount) * 2)) }
        }
    }
}

// Listener, client connections and stream buffers are confined to queue.
final class DLNAAudioServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ru.aleksandr.macAmp.dlna.audio", qos: .userInitiated)
    private let identity = DLNAIdentity()
    private let path = "/audio/\(UUID().uuidString)"
    private let localHost: String
    private let peer: String
    private let format: DLNAPCMFormat
    private let source: DLNAFileSource?
    private let makeProcessor: () -> DLNAPCMProcessor
    private let header: Data
    private let length: Int64?
    private let flac: DLNAFLAC?
    let duration: Double?
    private var clients: [ObjectIdentifier: NWConnection] = [:]
    private var radioClient: ObjectIdentifier?
    private var fileClient: ObjectIdentifier?
    private let radioCondition = NSCondition()
    // Backpressure applies only to the radio decoder queue, never to the listener or UI.
    private var radioQueue = Data()
    private var radioFrameIndex: Int64 = 0
    private var radioEnded = false
    private var radioPaused = false
    private var deliveredFileEnd = false
    private var deliveredAudio = false
    private struct Subscription {
        let service: String
        let callback: URL
        var expires: Double
        var sequence: UInt32 = 0
    }
    private var subscriptions: [String: Subscription] = [:]
    private var notifications: [UUID: URLSessionDataTask] = [:]
    private var updateID: UInt32 = 1
    private var isStopped = false
    private var mediaMetadata = ""
    private var startResolver: ((Result<URL, Error>) -> Void)?

    func setMediaMetadata(_ metadata: String) {
        queue.async { [self] in
            guard !isStopped else { return }
            guard mediaMetadata != metadata else { return }
            mediaMetadata = metadata
            updateID &+= 1
            for sid in Array(subscriptions.keys) where subscriptions[sid]?.service == "ContentDirectory" {
                notify(sid)
            }
        }
    }

    func artworkMetadata(relativeTo mediaURL: URL) -> String {
        guard source?.artwork != nil,
              let url = URL(string: path + "/cover.jpg", relativeTo: mediaURL)?.absoluteURL else { return "" }
        return "<upnp:albumArtURI xmlns:dlna=\"urn:schemas-dlna-org:metadata-1-0/\" dlna:profileID=\"JPEG_TN\">\(xmlEscape(url.absoluteString))</upnp:albumArtURI>"
    }

    var resourceAttributes: String {
        guard let length else { return "" }
        let bitrate = duration.flatMap { $0 > 0 ? Int64(Double(length) / $0) : nil } ?? Int64(format.bytesPerSecond)
        return " size=\"\(length)\" bitrate=\"\(bitrate)\" sampleFrequency=\"\(format.rate)\" nrAudioChannels=\"\(format.channels)\" bitsPerSample=\"16\""
    }

    var protocolInfo: String {
        "http-get:*:\(format.mime):\(contentFeatures)"
    }

    private var contentFeatures: String {
        let profile = format.wave || format.flac ? "" : "DLNA.ORG_PN=LPCM;"
        return "\(profile)DLNA.ORG_OP=\(source == nil ? "00" : "01");DLNA.ORG_CI=1;DLNA.ORG_FLAGS=01100000000000000000000000000000"
    }

    init(renderer: DLNARenderer, format: DLNAPCMFormat, source: DLNAFileSource?,
         makeProcessor: @escaping () -> DLNAPCMProcessor) throws {
        self.format = format
        self.source = source
        self.makeProcessor = makeProcessor
        peer = renderer.host
        localHost = try DLNAIPv4.localHost(to: peer)
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(localHost), port: .any)
        listener = try NWListener(using: parameters)
        if let source {
            let count = (Double(source.frames.count) * Double(format.rate) / source.inputFormat.sampleRate).rounded(.down)
            guard count >= 1, count < Double(Int64.max / Int64(format.frameBytes)) else { throw DLNAError.invalidAudio }
            let pcmBytes = Int64(count) * Int64(format.frameBytes)
            guard !format.wave || pcmBytes <= Int64(UInt32.max) - 36 else { throw DLNAError.invalidAudio }
            guard !format.flac || count < Double(UInt64(1) << 36) else { throw DLNAError.invalidAudio }
            flac = format.flac ? DLNAFLAC(rate: format.rate, channels: format.channels, totalSamples: Int64(count)) : nil
            header = flac?.streamHeader() ?? format.header(pcmBytes: pcmBytes)
            length = flac?.length ?? (pcmBytes + Int64(header.count))
            duration = count / Double(format.rate)
        } else {
            flac = format.flac ? DLNAFLAC(rate: format.rate, channels: format.channels, totalSamples: 0) : nil
            header = flac?.streamHeader(live: true) ?? Data()
            length = nil
            duration = nil
        }
    }

    func start() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard !isStopped else { continuation.resume(throwing: CancellationError()); return }
                startResolver = { continuation.resume(with: $0) }
                listener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        guard !self.isStopped else { return }
                        guard let port = self.listener.port,
                              let url = URL(string: "http://\(self.localHost):\(port.rawValue)\(self.path)\(self.format.fileExtension)")
                        else { self.resolveStart(.failure(DLNAError.unavailable)); return }
                        self.identity.start(localHost: self.localHost, peer: self.peer, port: port.rawValue)
                        self.resolveStart(.success(url))
                    case .failed(let error): self.resolveStart(.failure(error))
                    case .cancelled: self.resolveStart(.failure(CancellationError()))
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
                listener.start(queue: queue)
                queue.asyncAfter(deadline: .now() + 4) { [weak self] in
                    self?.resolveStart(.failure(DLNAError.unavailable))
                }
            }
        }
    }

    private func resolveStart(_ result: Result<URL, Error>) {
        let resolver = startResolver
        startResolver = nil
        resolver?(result)
    }

    func stop() {
        radioCondition.lock()
        radioEnded = true
        radioQueue.removeAll()
        radioCondition.broadcast()
        radioCondition.unlock()

        queue.async { [self] in
            guard !isStopped else { return }
            isStopped = true
            resolveStart(.failure(CancellationError()))
            identity.stop()
            listener.cancel()
            for connection in clients.values { connection.cancel() }
            clients.removeAll()
            awaitingRequest.removeAll()
            radioClient = nil
            fileClient = nil
            mediaMetadata = ""
            subscriptions.removeAll()
            for task in notifications.values { task.cancel() }
            notifications.removeAll()
        }
    }

    var acceptsRadio: Bool {
        radioCondition.lock()
        defer { radioCondition.unlock() }
        return !radioEnded && !radioPaused
    }

    func appendRadio(_ data: Data) {
        let capacity = (format.rate / 4) * format.frameBytes
        radioCondition.lock()
        defer { radioCondition.unlock() }
        var offset = 0
        while offset < data.count && !radioEnded && !radioPaused {
            let count = min(capacity - radioQueue.count, data.count - offset)
            if count > 0 {
                radioQueue.append(data[offset..<(offset + count)])
                offset += count
            } else {
                radioCondition.wait()
            }
        }
    }

    func setPaused(_ paused: Bool) {
        radioCondition.lock()
        defer { radioCondition.unlock() }
        guard radioPaused != paused else { return }
        radioPaused = paused
        if paused { radioQueue.removeAll(keepingCapacity: true) }
        radioCondition.broadcast()
    }

    func hasDeliveredAudio() -> Bool {
        radioCondition.lock()
        defer { radioCondition.unlock() }
        return deliveredAudio
    }

    private func recordDelivery(fileEnd: Bool = false) {
        radioCondition.lock()
        deliveredAudio = true
        if fileEnd { deliveredFileEnd = true }
        radioCondition.unlock()
    }

    func reachedFileEnd() -> Bool {
        radioCondition.lock()
        defer { radioCondition.unlock() }
        return deliveredFileEnd
    }

    private func accept(_ connection: NWConnection) {
        guard !isStopped else { connection.cancel(); return }
        guard case let .hostPort(host, _) = connection.endpoint,
              "\(host)" == peer, clients.count < 6 else {
            dlnaLogger.notice("Rejected HTTP connection outside the selected renderer or above the connection limit")
            connection.cancel()
            return
        }
        let key = ObjectIdentifier(connection)
        clients[key] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .failed, .cancelled: self.finish(connection)
            default: break
            }
        }
        connection.start(queue: queue)
        awaitingRequest.insert(key)
        queue.asyncAfter(deadline: .now() + 5) { [weak self, weak connection] in
            guard let self, let connection, self.awaitingRequest.contains(key) else { return }
            self.finish(connection)
        }
        readRequest(connection, data: Data())
    }

    private func finish(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        guard clients.removeValue(forKey: key) != nil else { return }
        awaitingRequest.remove(key)
        if radioClient == key { radioClient = nil }
        if fileClient == key { fileClient = nil }
        connection.cancel()
    }

    private func readRequest(_ connection: NWConnection, data: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192 - data.count) { [weak self] bytes, _, end, error in
            guard let self else { return }
            var request = data
            if let bytes { request.append(bytes) }
            if let delimiter = request.range(of: Data("\r\n\r\n".utf8)) {
                let header = String(decoding: request[..<delimiter.lowerBound], as: UTF8.self)
                let lengthField = header.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                let length = lengthField.flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
                guard length >= 0, delimiter.upperBound + length <= 8192 else { self.finish(connection); return }
                if request.count >= delimiter.upperBound + length {
                    self.respond(connection, request: header,
                                 body: Data(request[delimiter.upperBound..<(delimiter.upperBound + length)]))
                } else if end || error != nil { self.finish(connection) }
                else { self.readRequest(connection, data: request) }
            } else if end || error != nil || request.count >= 8192 {
                self.finish(connection)
            } else {
                self.readRequest(connection, data: request)
            }
        }
    }

    private var awaitingRequest = Set<ObjectIdentifier>()

    private func respond(_ connection: NWConnection, request: String, body: Data) {
        awaitingRequest.remove(ObjectIdentifier(connection))
        let lines = request.components(separatedBy: "\r\n")
        let start = lines.first?.split(separator: " ") ?? []
        guard start.count == 3 else { finish(connection); return }
        let service = String(start[1]).split(separator: "/").dropFirst().first.map(String.init)
        let services = ["ContentDirectory", "ConnectionManager", "X_MS_MediaReceiverRegistrar"]
        if let service, services.contains(service), start[1] == "/macamp/\(service)/control", start[0] == "POST" {
            serveControl(connection, service: service, body: body)
            return
        }
        if let service, services.contains(service), start[1] == "/macamp/\(service)/event",
           start[0] == "SUBSCRIBE" || start[0] == "UNSUBSCRIBE" {
            serveSubscription(connection, method: String(start[0]), service: service, lines: lines)
            return
        }
        guard start[0] == "GET" || start[0] == "HEAD" else {
            sendHeader(connection, "405 Method Not Allowed", ["Content-Length: 0"])
            return
        }
        let resource: (Data, String)?
        switch start[1] {
        case "/macamp/device.xml": resource = (identity.description, "text/xml; charset=utf-8")
        case "/macamp/icon.png": resource = identity.icon.map { ($0, "image/png") }
        case "/macamp/ContentDirectory.xml": resource = (DLNAMediaServices.description("ContentDirectory"), "text/xml; charset=utf-8")
        case "/macamp/ConnectionManager.xml": resource = (DLNAMediaServices.description("ConnectionManager"), "text/xml; charset=utf-8")
        case "/macamp/X_MS_MediaReceiverRegistrar.xml": resource = (DLNAMediaServices.description("X_MS_MediaReceiverRegistrar"), "text/xml; charset=utf-8")
        case "/macamp/icon48.png", "/macamp/icon120.png", "/macamp/icon48.jpg", "/macamp/icon120.jpg":
            resource = identity.icons[String(start[1].split(separator: "/").last ?? "")].map {
                ($0, start[1].hasSuffix(".png") ? "image/png" : "image/jpeg")
            }
        case path + "/cover.jpg": resource = source?.artwork.map { ($0, "image/jpeg") }
        default: resource = nil
        }
        if let (body, mime) = resource {
            var fields = ["Content-Type: \(mime)", "Content-Length: \(body.count)"]
            if start[1] == path + "/cover.jpg" {
                fields += ["transferMode.dlna.org: Interactive",
                           "contentFeatures.dlna.org: DLNA.ORG_PN=JPEG_TN;DLNA.ORG_OP=00;DLNA.ORG_CI=1",
                           "Cache-Control: private, max-age=3600"]
            }
            if start[0] == "HEAD" { sendHeader(connection, "200 OK", fields) }
            else {
                sendHeader(connection, "200 OK", fields) { [weak self] in self?.send(connection, body) }
            }
            return
        }
        guard start[1] == path + format.fileExtension else {
            sendHeader(connection, "404 Not Found", ["Content-Length: 0"])
            return
        }
        var fields = ["Content-Type: \(format.mime)", "transferMode.dlna.org: Streaming",
                      "contentFeatures.dlna.org: \(contentFeatures)"]
        let range = lines.dropFirst().first { $0.lowercased().hasPrefix("range:") }
        let timeSeek = lines.dropFirst().contains { $0.lowercased().hasPrefix("timeseekrange.dlna.org:") }
        if let length, let source {
            guard let interval = byteRange(range, length: length), !timeSeek || range != nil else {
                sendHeader(connection, "416 Range Not Satisfiable", ["Content-Range: bytes */\(length)", "Content-Length: 0"])
                return
            }
            fields.append("Accept-Ranges: bytes")
            fields.append("Content-Length: \(interval.count)")
            if let duration { fields.append("MediaInfo.sec: SEC_Duration=\(Int64((duration * 1000).rounded()));") }
            if range != nil { fields.append("Content-Range: bytes \(interval.lowerBound)-\(interval.upperBound - 1)/\(length)") }
            let status = range == nil ? "200 OK" : "206 Partial Content"
            guard start[0] == "GET" else { sendHeader(connection, status, fields); return }
            let offset = max(0, interval.lowerBound - Int64(header.count))
            let reader: DLNAFileReader?
            do {
                reader = interval.upperBound > header.count
                    ? try DLNAFileReader(source: source, format: format, startFrame: flac.map { $0.frame(atByte: max(Int64(header.count), interval.lowerBound)) * Int64(DLNAFLAC.blockSize) } ?? (offset / Int64(format.frameBytes)), processor: makeProcessor())
                    : nil
            } catch {
                dlnaLogger.error("Could not open PCM reader: \(error.localizedDescription, privacy: .private)")
                sendHeader(connection, "500 Internal Server Error", ["Content-Length: 0"])
                return
            }
            if interval.upperBound == length {
                if let fileClient, let previous = clients[fileClient] { finish(previous) }
                fileClient = ObjectIdentifier(connection)
                radioCondition.lock()
                deliveredFileEnd = false
                radioCondition.unlock()
            }
            dlnaLogger.notice("Serving file range \(interval.lowerBound)-\(interval.upperBound - 1)")
            sendHeader(connection, status, fields) { [weak self] in
                self?.sendFile(connection, reader: reader, interval: interval)
            }
        } else {
            guard range == nil, !timeSeek else {
                sendHeader(connection, "416 Range Not Satisfiable", ["Content-Length: 0"])
                return
            }
            fields.append("Accept-Ranges: none")
            guard start[0] == "GET" else { sendHeader(connection, "200 OK", fields); return }
            if let radioClient, let old = clients[radioClient] { finish(old) }
            radioClient = ObjectIdentifier(connection)
            radioFrameIndex = 0
            sendHeader(connection, "200 OK", fields) { [weak self] in
                guard let self else { return }
                if self.header.isEmpty { self.sendRadio(connection) }
                else { self.send(connection, self.header) { [weak self] in self?.sendRadio(connection) } }
            }
        }
    }

    private func serveControl(_ connection: NWConnection, service: String, body: Data) {
        guard let action = DLNAXML.parse(body)?.children.first(where: { $0.name == "Body" })?.children.first else {
            sendHeader(connection, "400 Bad Request", ["Content-Length: 0"])
            return
        }
        var values: [(String, String)] = []
        var fault: Int?
        switch (service, action.name) {
        case ("ContentDirectory", "GetSearchCapabilities"): values = [("SearchCaps", "")]
        case ("ContentDirectory", "GetSortCapabilities"): values = [("SortCaps", "")]
        case ("ContentDirectory", "GetSystemUpdateID"): values = [("Id", String(updateID))]
        case ("ContentDirectory", "Browse"):
            let object = action["ObjectID"] ?? ""
            let flag = action["BrowseFlag"] ?? ""
            guard object == "0" || object == "track", flag == "BrowseMetadata" || flag == "BrowseDirectChildren",
                  let index = UInt(action["StartingIndex"] ?? "0") else {
                sendSOAP(connection, service: service, action: action.name, values: [], fault: 701)
                return
            }
            let empty = "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\"/>"
            var result = empty
            var returned = 0
            let total = object == "track" && flag == "BrowseDirectChildren" ? 0 :
                (object == "0" && flag == "BrowseMetadata" ? 1 : (mediaMetadata.isEmpty ? 0 : 1))
            if object == "0", flag == "BrowseMetadata" {
                result = "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\"><container id=\"0\" parentID=\"-1\" restricted=\"1\" childCount=\"\(mediaMetadata.isEmpty ? 0 : 1)\"><dc:title>macAmp</dc:title><upnp:class>object.container</upnp:class></container></DIDL-Lite>"
                returned = 1
            } else if (object == "track" && flag == "BrowseMetadata") || (object == "0" && index == 0) {
                if !mediaMetadata.isEmpty {
                    result = mediaMetadata.replacingOccurrences(of: "id=\"0\" parentID=\"-1\"", with: "id=\"track\" parentID=\"0\"")
                    returned = 1
                }
            }
            values = [("Result", result), ("NumberReturned", String(returned)),
                      ("TotalMatches", String(total)), ("UpdateID", String(updateID))]
        case ("ConnectionManager", "GetProtocolInfo"): values = [("Source", protocolInfo), ("Sink", "")]
        case ("ConnectionManager", "GetCurrentConnectionIDs"): values = [("ConnectionIDs", "0")]
        case ("ConnectionManager", "GetCurrentConnectionInfo"):
            if action["ConnectionID"] == "0" {
                values = [("RcsID", "-1"), ("AVTransportID", "-1"), ("ProtocolInfo", protocolInfo),
                          ("PeerConnectionManager", ""), ("PeerConnectionID", "-1"),
                          ("Direction", "Output"), ("Status", "OK")]
            } else { fault = 706 }
        case ("X_MS_MediaReceiverRegistrar", "IsAuthorized"), ("X_MS_MediaReceiverRegistrar", "IsValidated"):
            // This HTTP endpoint is already restricted to the selected renderer.
            values = [("Result", "1")]
        default: fault = 401
        }
        sendSOAP(connection, service: service, action: action.name, values: values, fault: fault)
    }

    private func sendSOAP(_ connection: NWConnection, service: String, action: String,
                          values: [(String, String)], fault: Int?) {
        let body: String
        if let fault {
            body = "<s:Fault><faultcode>s:Client</faultcode><faultstring>UPnPError</faultstring><detail><UPnPError xmlns=\"urn:schemas-upnp-org:control-1-0\"><errorCode>\(fault)</errorCode><errorDescription>Request failed</errorDescription></UPnPError></detail></s:Fault>"
        } else {
            let arguments = values.map { "<\($0.0)>\(xmlEscape($0.1))</\($0.0)>" }.joined()
            let domain = service == "X_MS_MediaReceiverRegistrar" ? "microsoft.com" : "schemas-upnp-org"
            body = "<u:\(action)Response xmlns:u=\"urn:\(domain):service:\(service):1\">\(arguments)</u:\(action)Response>"
        }
        let data = Data("<?xml version=\"1.0\" encoding=\"utf-8\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body>\(body)</s:Body></s:Envelope>".utf8)
        sendHeader(connection, fault == nil ? "200 OK" : "500 Internal Server Error",
                   ["Content-Type: text/xml; charset=utf-8", "Content-Length: \(data.count)"]) { [weak self] in
            self?.send(connection, data)
        }
    }

    private func serveSubscription(_ connection: NWConnection, method: String, service: String, lines: [String]) {
        func field(_ name: String) -> String? {
            lines.first { $0.lowercased().hasPrefix(name + ":") }?
                .dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces)
        }
        let now = ProcessInfo.processInfo.systemUptime
        subscriptions = subscriptions.filter { $0.value.expires > now }
        if let sid = field("sid"), var subscription = subscriptions[sid], subscription.service == service {
            if method == "UNSUBSCRIBE" { subscriptions.removeValue(forKey: sid) }
            else {
                subscription.expires = now + 180
                subscriptions[sid] = subscription
            }
            sendHeader(connection, "200 OK", ["SID: \(sid)", "TIMEOUT: Second-180", "Content-Length: 0"])
            return
        }
        guard method == "SUBSCRIBE", field("sid") == nil, field("nt")?.lowercased() == "upnp:event",
              subscriptions.count < 8, let callback = field("callback"),
              callback.hasPrefix("<"), callback.hasSuffix(">"),
              let url = URL(string: String(callback.dropFirst().dropLast())),
              url.scheme == "http", url.host == peer, url.user == nil, url.password == nil else {
            sendHeader(connection, "412 Precondition Failed", ["Content-Length: 0"])
            return
        }
        let sid = "uuid:" + UUID().uuidString.lowercased()
        subscriptions[sid] = Subscription(service: service, callback: url, expires: now + 180)
        sendHeader(connection, "200 OK", ["SID: \(sid)", "TIMEOUT: Second-180", "Content-Length: 0"]) { [weak self] in
            guard let self else { return }
            self.finish(connection)
            self.notify(sid)
        }
    }

    private func notify(_ sid: String) {
        guard !isStopped, var subscription = subscriptions[sid],
              subscription.expires > ProcessInfo.processInfo.systemUptime, notifications.count < 16 else { return }
        let values: [(String, String)]
        switch subscription.service {
        case "ContentDirectory": values = [("SystemUpdateID", String(updateID))]
        case "ConnectionManager":
            values = [("SourceProtocolInfo", protocolInfo), ("SinkProtocolInfo", ""), ("CurrentConnectionIDs", "0")]
        default:
            values = [("AuthorizationDeniedUpdateID", "0"), ("AuthorizationGrantedUpdateID", "1"),
                      ("ValidationRevokedUpdateID", "0"), ("ValidationSucceededUpdateID", "1")]
        }
        let properties = values.map { "<e:property><\($0.0)>\(xmlEscape($0.1))</\($0.0)></e:property>" }.joined()
        var request = URLRequest(url: subscription.callback)
        request.httpMethod = "NOTIFY"
        request.setValue("text/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("upnp:event", forHTTPHeaderField: "NT")
        request.setValue("upnp:propchange", forHTTPHeaderField: "NTS")
        request.setValue(sid, forHTTPHeaderField: "SID")
        request.setValue(String(subscription.sequence), forHTTPHeaderField: "SEQ")
        request.setValue("close", forHTTPHeaderField: "Connection")
        request.httpBody = Data("<e:propertyset xmlns:e=\"urn:schemas-upnp-org:event-1-0\">\(properties)</e:propertyset>".utf8)
        subscription.sequence = subscription.sequence == UInt32.max ? 1 : subscription.sequence + 1
        subscriptions[sid] = subscription
        let id = UUID()
        notifications[id] = DLNALocalHTTP.shared.notification(request) { [weak self] in
            self?.queue.async { [weak self] in self?.notifications.removeValue(forKey: id) }
        }
    }

    private func byteRange(_ field: String?, length: Int64) -> Range<Int64>? {
        guard let field else { return 0..<length }
        let value = field.dropFirst(6).trimmingCharacters(in: .whitespaces)
        guard value.lowercased().hasPrefix("bytes=") else { return nil }
        let parts = value.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        if parts[0].isEmpty {
            guard let count = Int64(parts[1]), count > 0 else { return nil }
            return max(0, length - count)..<length
        }
        guard let start = Int64(parts[0]), start >= 0, start < length else { return nil }
        if parts[1].isEmpty { return start..<length }
        guard let end = Int64(parts[1]), end >= start else { return nil }
        return start..<(min(end, length - 1) + 1)
    }

    private func sendHeader(_ connection: NWConnection, _ status: String, _ fields: [String],
                            next: (() -> Void)? = nil) {
        dlnaLogger.notice("HTTP response \(status, privacy: .public), PCM format \(self.format.mime, privacy: .public)")
        let identification = ["Server: \(DLNAServerIdentity.server)",
                              "X-AV-Server-Info: \(DLNAServerIdentity.clientInfo)",
                              "X-AV-Physical-Unit-Info: \(DLNAServerIdentity.physicalInfo)"]
        let data = Data((["HTTP/1.1 \(status)", "Connection: close"] + identification + fields + ["", ""]).joined(separator: "\r\n").utf8)
        send(connection, data, next: next)
    }

    private func send(_ connection: NWConnection, _ data: Data, next: (() -> Void)? = nil) {
        connection.send(content: data, contentContext: next == nil ? .finalMessage : .defaultMessage,
                        isComplete: true, completion: .contentProcessed { [weak self] error in
            guard let self, self.clients[ObjectIdentifier(connection)] != nil else { return }
            if let next, error == nil { next() } else { self.finish(connection) }
        })
    }

    private func sendFile(_ connection: NWConnection, reader: DLNAFileReader?, interval: Range<Int64>) {
        guard clients[ObjectIdentifier(connection)] != nil else { return }
        guard !interval.isEmpty else { finish(connection); return }
        let start = interval.lowerBound
        let chunk: Data
        if start < header.count {
            chunk = header.subdata(in: Int(start)..<min(header.count, Int(interval.upperBound)))
        } else if let flac {
            let index = flac.frame(atByte: start)
            let sampleStart = index * Int64(DLNAFLAC.blockSize)
            let count = Int(min(Int64(DLNAFLAC.blockSize), flac.totalSamples - sampleStart))
            do {
                guard let reader else { finish(connection); return }
                var pcm = Data()
                while pcm.count < count * format.frameBytes {
                    let block = try reader.read(frames: count - pcm.count / format.frameBytes)
                    guard !block.isEmpty else { throw DLNAError.invalidAudio }
                    pcm.append(block)
                }
                let encoded = flac.encode(pcm, index: index)
                chunk = Data(encoded.dropFirst(Int(start - flac.offset(of: index))).prefix(interval.count))
            } catch {
                dlnaLogger.error("Reading FLAC failed: \(error.localizedDescription, privacy: .private)")
                finish(connection)
                return
            }
        } else {
            let skipped = Int((start - Int64(header.count)) % Int64(format.frameBytes))
            let requestedFrames = Int(min(Int64(format.rate / 20),
                                          (interval.upperBound - start + Int64(skipped + format.frameBytes - 1)) / Int64(format.frameBytes)))
            do {
                guard let data = try reader?.read(frames: requestedFrames) else { finish(connection); return }
                chunk = Data(data.dropFirst(skipped).prefix(interval.count))
            } catch {
                dlnaLogger.error("Reading PCM failed: \(error.localizedDescription, privacy: .private)")
                finish(connection)
                return
            }
        }
        guard !chunk.isEmpty else { finish(connection); return }
        let nextOffset = start + Int64(chunk.count)
        send(connection, chunk) { [weak self] in
            guard let self else { return }
            if start >= self.header.count { self.recordDelivery(fileEnd: nextOffset == self.length) }
            // The renderer controls file read-ahead. Only one small write is
            // outstanding, while TCP backpressure bounds the send queue.
            self.queue.async { [weak self] in
                self?.sendFile(connection, reader: reader, interval: nextOffset..<interval.upperBound)
            }
        }
    }

    private func sendRadio(_ connection: NWConnection) {
        guard radioClient == ObjectIdentifier(connection) else { return }
        radioCondition.lock()
        let ended = radioEnded
        let paused = radioPaused
        let blockBytes = (format.flac ? DLNAFLAC.blockSize : format.rate / 20) * format.frameBytes
        let available = format.flac && radioQueue.count < blockBytes ? 0 : min(radioQueue.count, blockBytes)
        let count = ended || paused ? 0 : available
        var chunk = Data(radioQueue.prefix(count))
        radioQueue.removeFirst(count)
        if count > 0 { radioCondition.signal() }
        radioCondition.unlock()
        guard !ended else { return }
        if !chunk.isEmpty, let flac {
            chunk = flac.encode(chunk, index: radioFrameIndex)
            radioFrameIndex += 1
        }
        let delay = Double(count) / Double(format.bytesPerSecond)
        if chunk.isEmpty {
            queue.asyncAfter(deadline: .now() + (paused ? 0.25 : 0.025)) { [weak self] in self?.sendRadio(connection) }
        } else {
            send(connection, chunk) { [weak self] in
                guard let self else { return }
                self.recordDelivery()
                self.queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.sendRadio(connection)
                }
            }
        }
    }

}

final class DLNAPlayback {
    enum Event {
        case ready(duration: Double?)
        case buffering
        case state(playing: Bool, paused: Bool, position: Double?)
        case seekCompleted(Error?)
        case metadata(String)
        case format(AVAudioFormat, Int?)
        case bitrate(Int)
        case finished
        case failed(Error)
    }

    private final class Session {
        var renderer: DLNARenderer?
        var server: DLNAAudioServer?
        var decoder: HTTPAudioStreamDecoder?
        var monitor: Task<Void, Never>?
        var didPlay = false
        var commandedPause = false
        var seekRevision = 0
        var positionOffset = 0.0
        var fullDuration: Double?
        var seekTarget: Double?
        var seekStarted: Double?
        var restartAt: ((Double) -> Void)?
        var position = 0.0
        var lastPositionTick = ProcessInfo.processInfo.systemUptime
        var clockIsPlaying = false
        var lastReportedPosition: Double?
        var ignoreReportedUntil = 0.0

        func updatePosition(playing: Bool, reported: Double? = nil, duration: Double? = nil) -> Double {
            let now = ProcessInfo.processInfo.systemUptime
            if clockIsPlaying { position += max(0, now - lastPositionTick) }
            lastPositionTick = now
            clockIsPlaying = playing
            if now >= ignoreReportedUntil, let reported {
                // Some renderers report zero or freeze RelTime during FLAC playback.
                if reported > 0, reported != lastReportedPosition { position = reported }
                lastReportedPosition = reported
            }
            if let duration { position = min(position, duration) }
            return position
        }

        func seekPosition(_ target: Double) {
            position = target
            lastPositionTick = ProcessInfo.processInfo.systemUptime
            lastReportedPosition = nil
            ignoreReportedUntil = lastPositionTick + 2
        }
        var retry: (() -> Void)?
        var rememberFormat: (() -> Void)?

        func close() {
            monitor?.cancel()
            monitor = nil
            // Wake a decoder waiting on radio backpressure before releasing it.
            server?.stop()
            server = nil
            decoder?.cancel()
            decoder = nil
            retry = nil
            rememberFormat = nil
            restartAt = nil
        }
    }

    private var current: Session?
    private var commands: Task<Void, Never>?
    var onEvent: ((Event) -> Void)?
    var isOpen: Bool { current != nil }
    var isReady: Bool { current?.monitor != nil }

    func open(url: URL, title: String, metadata trackMetadata: DLNATrackMetadata, range: AudioPlaybackRange?, proxy: NetworkProxySnapshot,
              devices: DLNADevices, rendererID: String, forceFLAC: Bool = false, startPosition: Double = 0,
              settings: @escaping () -> (StreamingEqualizerSettings, Float),
              analysis: @escaping (AVAudioPCMBuffer) -> Void) {
        stop()
        let session = Session()
        current = session
        enqueue { [weak self, weak session] in
            guard let self, let session, self.current === session else { return }
            do {
                guard let renderer = await devices.renderer(id: rendererID) else { throw DLNAError.rendererNotFound }
                guard self.current === session else { return }
                let source = if url.isFileURL {
                    try await Task.detached(priority: .userInitiated) { try DLNAFileSource(url: url, range: range, startPosition: startPosition) }.value
                } else { nil as DLNAFileSource? }
                guard self.current === session else { return }
                let sink = try? await renderer.connectionManager?.call("GetProtocolInfo")["Sink"]
                let preferenceKey = "macAmp.dlna.flac." + rendererID
                let preferFLAC = forceFLAC || UserDefaults.standard.bool(forKey: preferenceKey)
                let format = try DLNAPCMFormat.select(from: sink, source: source?.inputFormat, live: source == nil, preferFLAC: preferFLAC)
                if format.flac {
                    session.rememberFormat = { UserDefaults.standard.set(true, forKey: preferenceKey) }
                } else if !forceFLAC,
                          (sink?.lowercased().contains(":audio/flac:") == true || sink?.lowercased().contains(":audio/x-flac:") == true) {
                    session.retry = { [weak self] in
                        self?.open(url: url, title: title, metadata: trackMetadata, range: range, proxy: proxy, devices: devices,
                                   rendererID: rendererID, forceFLAC: true, startPosition: startPosition, settings: settings, analysis: analysis)
                    }
                }
                dlnaLogger.notice("Selected \(format.mime, privacy: .public), \(format.rate) Hz, \(format.channels) channels")
                guard self.current === session else { return }
                session.positionOffset = source?.positionOffset ?? 0
                session.fullDuration = source?.fullDuration
                session.seekPosition(session.positionOffset)
                if source != nil {
                    session.restartAt = { [weak self] target in
                        guard let self else { return }
                        self.onEvent?(.buffering)
                        self.open(url: url, title: title, metadata: trackMetadata, range: range, proxy: proxy,
                                  devices: devices, rendererID: rendererID, forceFLAC: format.flac,
                                  startPosition: target, settings: settings, analysis: analysis)
                    }
                }
                let makeProcessor = { DLNAPCMProcessor(format: format, settings: settings, analysis: analysis) }
                let server = try DLNAAudioServer(renderer: renderer, format: format, source: source, makeProcessor: makeProcessor)
                session.server = server
                let mediaURL = try await server.start()
                guard self.current === session else { return }
                if source == nil {
                    try self.startRadio(url, proxy: proxy, session: session, format: format, processor: makeProcessor())
                } else if let source {
                    self.onEvent?(.format(source.inputFormat, source.bitrateKbps))
                }
                guard self.current === session else { return }
                session.renderer = renderer
                let duration = server.duration.map { " duration=\"\(Self.time($0))\"" } ?? ""
                let tags = trackMetadata.didl(fallbackTitle: title, fileFields: source?.metadataFields ?? [])
                    + server.artworkMetadata(relativeTo: mediaURL)
                let metadata = """
                <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/"><item id="track" parentID="0" restricted="1">\(tags)<sec:dcmInfo xmlns:sec="http://www.sec.co.kr/">CREATIONDATE=0,FOLDER=macAmp</sec:dcmInfo><upnp:class>object.item.audioItem.\(source == nil ? "audioBroadcast" : "musicTrack")</upnp:class><res protocolInfo="\(xmlEscape(server.protocolInfo))"\(duration)\(server.resourceAttributes)>\(xmlEscape(mediaURL.absoluteString))</res></item></DIDL-Lite>
                """
                server.setMediaMetadata(metadata)
                _ = try await renderer.transport.call("SetAVTransportURI",
                    [("InstanceID", "0"), ("CurrentURI", mediaURL.absoluteString), ("CurrentURIMetaData", metadata)])
                guard self.current === session else { return }
                _ = try await renderer.transport.call("Play", [("InstanceID", "0"), ("Speed", "1")])
                guard self.current === session else { return }
                self.monitor(session, renderer: renderer, server: server)
                self.onEvent?(.ready(duration: session.fullDuration))
            } catch {
                self.fail(session, error)
            }
        }
    }

    func play() { setPaused(false) }
    func pause() { setPaused(true) }

    private func setPaused(_ paused: Bool) {
        guard let session = current else { return }
        enqueue { [weak self, weak session] in
            guard let self, let session, self.current === session, let renderer = session.renderer else { return }
            do {
                let arguments = paused ? [("InstanceID", "0")] : [("InstanceID", "0"), ("Speed", "1")]
                _ = try await renderer.transport.call(paused ? "Pause" : "Play", arguments)
                guard self.current === session else { return }
                session.commandedPause = paused
                session.server?.setPaused(paused)
                let position = session.updatePosition(playing: !paused, duration: session.fullDuration)
                self.onEvent?(.state(playing: !paused, paused: paused, position: position))
            } catch {
                self.fail(session, error)
            }
        }
    }

    func seek(_ seconds: Double) {
        guard let session = current, let duration = session.fullDuration else { return }
        let target = min(max(0, seconds), max(0, duration - 0.1))
        if target < session.positionOffset {
            session.restartAt?(target)
            onEvent?(.seekCompleted(nil))
            return
        }
        session.seekRevision &+= 1
        let revision = session.seekRevision
        enqueue { [weak self, weak session] in
            guard let self, let session, self.current === session, revision == session.seekRevision,
                  let renderer = session.renderer else { return }
            do {
                session.seekTarget = target
                session.seekStarted = ProcessInfo.processInfo.systemUptime
                _ = try await renderer.transport.call("Seek", [("InstanceID", "0"), ("Unit", "REL_TIME"),
                                                               ("Target", Self.time(target - session.positionOffset))])
                if self.current === session, revision == session.seekRevision {
                    session.seekPosition(target)
                    self.onEvent?(.seekCompleted(nil))
                }
            } catch {
                if self.current === session, revision == session.seekRevision {
                    session.restartAt?(target)
                    self.onEvent?(.seekCompleted(nil))
                }
            }
        }
    }

    func stop() {
        guard let session = current else { return }
        current = nil
        session.close()
        if let renderer = session.renderer {
            enqueue { _ = try? await renderer.transport.call("Stop", [("InstanceID", "0")]) }
        }
    }

    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let previous = commands
        commands = Task { @MainActor in
            await previous?.value
            await work()
        }
    }

    private func fail(_ session: Session, _ error: Error) {
        guard current === session else { return }
        dlnaLogger.error("DLNA session failed: \(String(describing: error), privacy: .public)")
        let retry = session.didPlay ? nil : session.retry
        session.retry = nil
        stop()
        if let retry { retry() }
        else { onEvent?(.failed(error)) }
    }

    private func monitor(_ session: Session, renderer: DLNARenderer, server: DLNAAudioServer) {
        session.monitor = Task { @MainActor [weak self, weak session] in
            var failures = 0
            let startupDeadline = ProcessInfo.processInfo.systemUptime + 20
            var transitionStarted: Double?
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 750_000_000)
                guard let self, let session, self.current === session, !Task.isCancelled else { return }
                do {
                    let info = try await renderer.transport.call("GetTransportInfo", [("InstanceID", "0")])
                    guard self.current === session, !Task.isCancelled else { return }
                    let state = info["CurrentTransportState"]
                    var position: Double?
                    if server.duration != nil, state == "PLAYING" || state == "PAUSED_PLAYBACK" {
                        let clock = try? await renderer.transport.call("GetPositionInfo", [("InstanceID", "0")])
                        position = clock?["RelTime"].flatMap(Self.seconds).map { $0 + session.positionOffset }
                    }
                    guard self.current === session, !Task.isCancelled else { return }
                    failures = 0
                    if let target = session.seekTarget, let started = session.seekStarted {
                        let reached = state == "PLAYING" && position.map { abs($0 - target) < 3 } == true
                        if reached {
                            session.seekTarget = nil
                            session.seekStarted = nil
                        } else if ProcessInfo.processInfo.systemUptime - started >= 8,
                                  let restartAt = session.restartAt {
                            dlnaLogger.notice("Renderer Seek stalled; reopening at \(target) seconds")
                            restartAt(target)
                            return
                        }
                    }
                    if info["CurrentTransportStatus"] == "ERROR_OCCURRED", state != "TRANSITIONING" {
                        self.fail(session, DLNAError.command("Playback", "ERROR_OCCURRED"))
                        return
                    }
                    if state == "PLAYING" {
                        session.didPlay = true
                        session.retry = nil
                        session.rememberFormat?()
                        session.rememberFormat = nil
                        server.setPaused(false)
                        let currentPosition = session.updatePosition(playing: true, reported: position, duration: session.fullDuration)
                        self.onEvent?(.state(playing: true, paused: false, position: currentPosition))
                    } else if state == "PAUSED_PLAYBACK" {
                        server.setPaused(true)
                        let currentPosition = session.updatePosition(playing: false, reported: position, duration: session.fullDuration)
                        self.onEvent?(.state(playing: false, paused: true, position: currentPosition))
                    } else if state == "STOPPED" || state == "NO_MEDIA_PRESENT" {
                        let finished = server.duration != nil && server.reachedFileEnd()
                        if session.didPlay || finished {
                            self.stop()
                            self.onEvent?(finished && !session.commandedPause ? .finished :
                                .state(playing: false, paused: false, position: nil))
                            return
                        }
                    }
                    if state == "TRANSITIONING" {
                        _ = session.updatePosition(playing: false)
                        if transitionStarted == nil {
                            transitionStarted = ProcessInfo.processInfo.systemUptime
                            self.onEvent?(.buffering)
                        }
                        if let transitionStarted, ProcessInfo.processInfo.systemUptime - transitionStarted >= 30 {
                            self.fail(session, DLNAError.unavailable)
                            return
                        }
                    } else {
                        transitionStarted = nil
                    }
                    if (!session.didPlay || !server.hasDeliveredAudio()), !session.commandedPause,
                       ProcessInfo.processInfo.systemUptime >= startupDeadline {
                        self.fail(session, DLNAError.unavailable)
                        return
                    }
                } catch {
                    failures += 1
                    if failures >= 2 { self.fail(session, error); return }
                }
            }
        }
    }

    private func startRadio(_ url: URL, proxy: NetworkProxySnapshot, session: Session,
                            format: DLNAPCMFormat, processor: DLNAPCMProcessor) throws {
        let decoder = try HTTPAudioStreamDecoder(url: url, proxy: proxy)
        guard let server = session.server else { throw DLNAError.unavailable }
        var converter: AVAudioConverter?
        session.decoder = decoder
        decoder.onReady = { [weak self, weak session] input, bitrate in
            guard let self, let session, self.current === session else { return }
            self.onEvent?(.format(input, bitrate))
        }
        decoder.consumeDecodedBuffer = { [weak self, weak session, weak server] input in
            guard let server, server.acceptsRadio else { return }
            func failOnMain(_ error: Error) {
                DispatchQueue.main.async { [weak self, weak session] in
                    guard let self, let session else { return }
                    self.fail(session, error)
                }
            }
            if converter?.inputFormat != input.format {
                converter = AVAudioConverter(from: input.format, to: format.floatFormat)
            }
            guard let converter else { failOnMain(DLNAError.unsupportedFormat); return }
            let frames = ceil(Double(input.frameLength) * Double(format.rate) / input.format.sampleRate) + 32
            guard frames > 0, frames <= Double(format.rate),
                  let output = AVAudioPCMBuffer(pcmFormat: format.floatFormat, frameCapacity: AVAudioFrameCount(frames)) else { return }
            var consumed = false
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, flag in
                flag.pointee = consumed ? .noDataNow : .haveData
                defer { consumed = true }
                return consumed ? nil : input
            }
            if status == .error {
                failOnMain(error ?? DLNAError.invalidAudio)
            } else if output.frameLength > 0 {
                server.appendRadio(processor.encode(output))
            }
        }
        decoder.onMetadata = { [weak self, weak session] title in
            guard let self, let session, self.current === session else { return }
            self.onEvent?(.metadata(title))
        }
        decoder.onBitrate = { [weak self, weak session] bitrate in
            guard let self, let session, self.current === session else { return }
            self.onEvent?(.bitrate(bitrate))
        }
        decoder.onFailure = { [weak self, weak session] error in
            guard let self, let session else { return }
            self.fail(session, error)
        }
        decoder.start()
    }

    private static func time(_ seconds: Double) -> String {
        let seconds = Int(max(0, seconds))
        return String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }

    private static func seconds(_ time: String) -> Double? {
        let parts = time.split(separator: ":").compactMap { Double($0) }
        guard parts.count == 3, parts.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
        return parts[0] * 3600 + parts[1] * 60 + parts[2]
    }
}

private enum DLNAMediaServices {
    struct Argument {
        let name: String
        let direction: String
        let state: String
    }
    struct Definition {
        let actions: [(String, [Argument])]
        let states: [(String, String, Bool)]
    }

    static func definition(_ service: String) -> Definition {
        func input(_ name: String, _ state: String) -> Argument { Argument(name: name, direction: "in", state: state) }
        func output(_ name: String, _ state: String) -> Argument { Argument(name: name, direction: "out", state: state) }
        if service == "X_MS_MediaReceiverRegistrar" {
            return Definition(actions: [
                ("IsAuthorized", [input("DeviceID", "A_ARG_TYPE_DeviceID"), output("Result", "A_ARG_TYPE_Result")]),
                ("IsValidated", [input("DeviceID", "A_ARG_TYPE_DeviceID"), output("Result", "A_ARG_TYPE_Result")])
            ], states: [
                ("A_ARG_TYPE_DeviceID", "string", false), ("A_ARG_TYPE_Result", "int", false),
                ("AuthorizationDeniedUpdateID", "ui4", true), ("AuthorizationGrantedUpdateID", "ui4", true),
                ("ValidationRevokedUpdateID", "ui4", true), ("ValidationSucceededUpdateID", "ui4", true)
            ])
        }
        if service == "ContentDirectory" {
            return Definition(actions: [
                ("GetSearchCapabilities", [output("SearchCaps", "SearchCapabilities")]),
                ("GetSortCapabilities", [output("SortCaps", "SortCapabilities")]),
                ("GetSystemUpdateID", [output("Id", "SystemUpdateID")]),
                ("Browse", [input("ObjectID", "A_ARG_TYPE_ObjectID"), input("BrowseFlag", "A_ARG_TYPE_BrowseFlag"),
                            input("Filter", "A_ARG_TYPE_Filter"), input("StartingIndex", "A_ARG_TYPE_Index"),
                            input("RequestedCount", "A_ARG_TYPE_Count"), input("SortCriteria", "A_ARG_TYPE_SortCriteria"),
                            output("Result", "A_ARG_TYPE_Result"), output("NumberReturned", "A_ARG_TYPE_Count"),
                            output("TotalMatches", "A_ARG_TYPE_Count"), output("UpdateID", "A_ARG_TYPE_UpdateID")])
            ], states: [
                ("SearchCapabilities", "string", false), ("SortCapabilities", "string", false),
                ("SystemUpdateID", "ui4", true), ("A_ARG_TYPE_UpdateID", "ui4", false), ("A_ARG_TYPE_ObjectID", "string", false),
                ("A_ARG_TYPE_BrowseFlag", "string", false), ("A_ARG_TYPE_Filter", "string", false),
                ("A_ARG_TYPE_Index", "ui4", false), ("A_ARG_TYPE_Count", "ui4", false),
                ("A_ARG_TYPE_SortCriteria", "string", false), ("A_ARG_TYPE_Result", "string", false)
            ])
        }
        return Definition(actions: [
            ("GetProtocolInfo", [output("Source", "SourceProtocolInfo"), output("Sink", "SinkProtocolInfo")]),
            ("GetCurrentConnectionIDs", [output("ConnectionIDs", "CurrentConnectionIDs")]),
            ("GetCurrentConnectionInfo", [
                input("ConnectionID", "A_ARG_TYPE_ConnectionID"), output("RcsID", "A_ARG_TYPE_RcsID"),
                output("AVTransportID", "A_ARG_TYPE_AVTransportID"), output("ProtocolInfo", "A_ARG_TYPE_ProtocolInfo"),
                output("PeerConnectionManager", "A_ARG_TYPE_ConnectionManager"),
                output("PeerConnectionID", "A_ARG_TYPE_ConnectionID"),
                output("Direction", "A_ARG_TYPE_Direction"), output("Status", "A_ARG_TYPE_ConnectionStatus")
            ])
        ], states: [
            ("SourceProtocolInfo", "string", true), ("SinkProtocolInfo", "string", true),
            ("CurrentConnectionIDs", "string", true), ("A_ARG_TYPE_ConnectionID", "i4", false),
            ("A_ARG_TYPE_RcsID", "i4", false), ("A_ARG_TYPE_AVTransportID", "i4", false),
            ("A_ARG_TYPE_ProtocolInfo", "string", false), ("A_ARG_TYPE_ConnectionManager", "string", false),
            ("A_ARG_TYPE_Direction", "string", false), ("A_ARG_TYPE_ConnectionStatus", "string", false)
        ])
    }

    static func description(_ service: String) -> Data {
        let definition = definition(service)
        let actions = definition.actions.map { name, arguments in
            let xml = arguments.map {
                "<argument><name>\($0.name)</name><direction>\($0.direction)</direction><relatedStateVariable>\($0.state)</relatedStateVariable></argument>"
            }.joined()
            return "<action><name>\(name)</name><argumentList>\(xml)</argumentList></action>"
        }.joined()
        let states = definition.states.map { name, type, events in
            let options: [String]
            switch name {
            case "A_ARG_TYPE_BrowseFlag": options = ["BrowseMetadata", "BrowseDirectChildren"]
            case "A_ARG_TYPE_Direction": options = ["Input", "Output"]
            case "A_ARG_TYPE_ConnectionStatus":
                options = ["OK", "ContentFormatMismatch", "InsufficientBandwidth", "UnreliableChannel", "Unknown"]
            default: options = []
            }
            let allowed = options.isEmpty ? "" :
                "<allowedValueList>" + options.map { "<allowedValue>\($0)</allowedValue>" }.joined() + "</allowedValueList>"
            return "<stateVariable sendEvents=\"\(events ? "yes" : "no")\"><name>\(name)</name><dataType>\(type)</dataType>\(allowed)</stateVariable>"
        }.joined()
        return Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <scpd xmlns="urn:schemas-upnp-org:service-1-0"><specVersion><major>1</major><minor>0</minor></specVersion><actionList>\(actions)</actionList><serviceStateTable>\(states)</serviceStateTable></scpd>
        """.utf8)
    }
}
