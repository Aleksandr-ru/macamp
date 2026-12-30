import AVFoundation
import AppKit
import Combine
import Accelerate
import CoreAudio
import AudioToolbox
import os

/// A title-bar drag has a much stricter latency budget than normal playback.
/// Timers use this main-thread gate to defer cosmetic updates until mouse-up.
enum InterfaceRenderGate {
    static var isSuspended = false
}

enum ShuffleMode: Int, CaseIterable {
    case off = 0
    case currentPlaylist = 1
    case allPlaylists = 2

    var title: String {
        switch self {
        case .off: return "Off"
        case .currentPlaylist: return "Current Playlist"
        case .allPlaylists: return "All Playlists"
        }
    }
}

enum RepeatMode: Int, CaseIterable {
    case off = 0
    case currentTrack = 1
    case currentPlaylist = 2

    var title: String {
        switch self {
        case .off: return "Off"
        case .currentTrack: return "Current Track"
        case .currentPlaylist: return "Current Playlist"
        }
    }
}

enum VisualizationMode: Int {
    case off
    case spectrum
    case oscilloscope

    var analyzer: VisualizationAnalyzer {
        switch self {
        case .off: return .off
        case .spectrum: return .spectrum
        case .oscilloscope: return .oscilloscope
        }
    }

    mutating func advance() {
        self = VisualizationMode(rawValue: rawValue == VisualizationMode.oscilloscope.rawValue ? 0 : rawValue + 1) ?? .off
    }
}

enum VisualizationAnalyzer: String, CaseIterable, Identifiable {
    case off
    case spectrum
    case oscilloscope

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "Off"
        case .spectrum: return "Spectrum analyzer"
        case .oscilloscope: return "Oscilloscope"
        }
    }

    var visualizationMode: VisualizationMode {
        switch self {
        case .off: return .off
        case .spectrum: return .spectrum
        case .oscilloscope: return .oscilloscope
        }
    }
}

/// High-frequency state is kept separate from transport state so spectrum
/// frames do not invalidate the whole player interface.
struct SpectrumFrame: Equatable {
    var levels: [CGFloat]
    var peaks: [CGFloat]

    static let empty = SpectrumFrame(
        levels: Array(repeating: 0, count: 16),
        peaks: Array(repeating: 0, count: 16)
    )
}

/// Low-frequency visualization choices are kept apart from the live audio
/// frame stream. Views that only need the mode or peak preference must not
/// subscribe to every analyzer frame.
final class VisualizationPreferences: ObservableObject {
    private static let showsPeaksPreferenceKey = "macAmp.visualization.showsPeaks"
    private static let analyzerPreferenceKey = "macAmp.visualization.analyzer"

    @Published var analyzer: VisualizationAnalyzer {
        didSet {
            guard oldValue != analyzer else { return }
            UserDefaults.standard.set(analyzer.rawValue, forKey: Self.analyzerPreferenceKey)
        }
    }

    @Published var showsPeaks: Bool {
        didSet {
            guard oldValue != showsPeaks else { return }
            UserDefaults.standard.set(showsPeaks, forKey: Self.showsPeaksPreferenceKey)
        }
    }

    init() {
        let defaults = UserDefaults.standard
        analyzer = defaults.string(forKey: Self.analyzerPreferenceKey)
            .flatMap(VisualizationAnalyzer.init(rawValue:)) ?? .spectrum
        showsPeaks = defaults.object(forKey: Self.showsPeaksPreferenceKey) == nil
            ? true
            : defaults.bool(forKey: Self.showsPeaksPreferenceKey)
    }
}

/// High-frequency analyzer frames are isolated from low-frequency preferences
/// so changing a bar does not invalidate the complete player interface.
final class PlaybackVisualizationState: ObservableObject {
    /// Bars and peak markers belong to the same visual frame. Publishing them
    /// together prevents two observer passes and two display invalidations for
    /// one FFT result.
    @Published var spectrumFrame = SpectrumFrame.empty
    /// Unquantized FFT levels for the MilkDrop renderer. The classic analyzer
    /// intentionally keeps its 15-row falloff, which is too coarse and slow
    /// for beat-reactive preset equations.
    @Published var milkDropSpectrumLevels = Array(repeating: CGFloat(0), count: 16)
    @Published var waveformSamples = Array(repeating: CGFloat(0), count: 76)

}

/// High-frequency clock updates are isolated from transport and settings.
/// A position tick must not invalidate every player and playlist view that
/// observes PlaybackController.
final class PlaybackClockState: ObservableObject {
    @Published fileprivate(set) var position: Double = 0
    @Published fileprivate(set) var pendingSeekPosition: Double?
}

/// Reuses all FFT storage. The spectrum queue is serial, so one workspace per
/// transform size avoids heap traffic without adding synchronization.
private final class FFTWorkspace {
    let size: Int
    private let halfSize: Int
    private let log2Size: vDSP_Length
    private let setup: FFTSetup
    private var window: [Float]
    private var windowed: [Float]
    private var real: [Float]
    private var imaginary: [Float]
    private var power: [Float]

    init?(size: Int) {
        self.size = size
        halfSize = size / 2
        log2Size = vDSP_Length(log2(Float(size)))
        guard let setup = vDSP_create_fftsetup(log2Size, FFTRadix(kFFTRadix2)) else { return nil }
        self.setup = setup
        window = Array(repeating: 0, count: size)
        windowed = Array(repeating: 0, count: size)
        real = Array(repeating: 0, count: halfSize)
        imaginary = Array(repeating: 0, count: halfSize)
        power = Array(repeating: 0, count: halfSize)
        vDSP_hann_window(&window, vDSP_Length(size), Int32(vDSP_HANN_NORM))
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    func withPower<R>(samples: ArraySlice<Float>, _ body: ([Float]) -> R) -> R? {
        guard samples.count >= size else { return nil }
        let source = samples.suffix(size)
        source.withUnsafeBufferPointer { sourceBuffer in
            window.withUnsafeBufferPointer { windowBuffer in
                vDSP_vmul(sourceBuffer.baseAddress!, 1, windowBuffer.baseAddress!, 1,
                          &windowed, 1, vDSP_Length(size))
            }
        }
        windowed.withUnsafeMutableBufferPointer { sourceBuffer in
            real.withUnsafeMutableBufferPointer { realBuffer in
                imaginary.withUnsafeMutableBufferPointer { imaginaryBuffer in
                    var split = DSPSplitComplex(realp: realBuffer.baseAddress!, imagp: imaginaryBuffer.baseAddress!)
                    sourceBuffer.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfSize) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(halfSize))
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2Size, FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(halfSize))
                }
            }
        }
        power[0] = real[0] * real[0]
        return body(power)
    }
}

struct StreamingEqualizerSettings {
    var version: UInt64 = 0
    var isEnabled = false
    var preamp = 0.0
    var bands = Array(repeating: 0.0, count: 10)
}

/// Per-tap DSP storage. AVPlayer does not pass URL playback through the
/// AVAudioEngine graph, so its audio processing tap owns an equivalent bank
/// of lightweight peaking filters. All storage is allocated in `prepare`;
/// the real-time callback only updates coefficients and processes in place.
final class StreamingAudioTapContext {
    private struct Coefficients {
        var b0 = Float(1), b1 = Float(0), b2 = Float(0)
        var a1 = Float(0), a2 = Float(0)
    }

    private struct FilterState {
        var z1 = Float(0), z2 = Float(0)
    }

    weak var controller: PlaybackController?
    private(set) var format = AudioStreamBasicDescription()
    private var coefficients = Array(repeating: Coefficients(), count: 10)
    private var activeBands = Array(repeating: false, count: 10)
    private var states: [FilterState] = []
    private var settingsVersion = UInt64.max
    private var appliesEqualizer = false
    private var preampScale = Float(1)

    init(controller: PlaybackController? = nil) {
        self.controller = controller
    }

    func prepare(format: AudioStreamBasicDescription) {
        self.format = format
        let channelCount = max(1, Int(format.mChannelsPerFrame))
        states = Array(repeating: FilterState(), count: channelCount * 10)
        settingsVersion = .max
    }

    func processEqualizer(
        bufferList: UnsafeMutablePointer<AudioBufferList>,
        frameCount: Int,
        settings: StreamingEqualizerSettings
    ) {
        guard frameCount > 0,
              format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBitsPerChannel == 32 else { return }
        if settings.version != settingsVersion {
            updateCoefficients(settings)
            settingsVersion = settings.version
        }
        guard appliesEqualizer else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        let isInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        if isInterleaved {
            guard let buffer = buffers.first, let data = buffer.mData else { return }
            let channelCount = max(1, Int(buffer.mNumberChannels))
            let samples = data.assumingMemoryBound(to: Float.self)
            for frame in 0..<frameCount {
                for channel in 0..<channelCount {
                    let index = frame * channelCount + channel
                    samples[index] = process(samples[index] * preampScale, channel: channel)
                }
            }
        } else {
            var channel = 0
            for buffer in buffers {
                guard let data = buffer.mData else { continue }
                let samples = data.assumingMemoryBound(to: Float.self)
                let bufferChannelCount = max(1, Int(buffer.mNumberChannels))
                for bufferChannel in 0..<bufferChannelCount {
                    let channelIndex = channel + bufferChannel
                    for frame in 0..<frameCount {
                        let index = frame * bufferChannelCount + bufferChannel
                        samples[index] = process(samples[index] * preampScale, channel: channelIndex)
                    }
                }
                channel += bufferChannelCount
            }
        }
    }

    private func updateCoefficients(_ settings: StreamingEqualizerSettings) {
        appliesEqualizer = settings.isEnabled && (
            abs(settings.preamp) >= 0.001 || settings.bands.contains { abs($0) >= 0.001 }
        )
        preampScale = appliesEqualizer ? Float(pow(10, settings.preamp / 20)) : 1
        guard appliesEqualizer, format.mSampleRate > 0 else {
            for index in activeBands.indices { activeBands[index] = false }
            for index in states.indices { states[index] = FilterState() }
            return
        }
        let nyquist = format.mSampleRate / 2
        for index in coefficients.indices {
            let wasActive = activeBands[index]
            activeBands[index] = abs(settings.bands[index]) >= 0.001
            if wasActive != activeBands[index] {
                for stateIndex in stride(from: index, to: states.count, by: coefficients.count) {
                    states[stateIndex] = FilterState()
                }
            }
            guard activeBands[index] else {
                coefficients[index] = Coefficients()
                continue
            }
            let frequency = min(Double(EqualizerController.frequencies[index]), nyquist - 1)
            let gain = settings.bands[index]
            let amplitude = pow(10, gain / 40)
            let omega = 2 * Double.pi * frequency / format.mSampleRate
            let sine = sin(omega)
            let alpha = sine * sinh(log(2) * 0.5 * omega / max(abs(sine), 0.000_001))
            let cosine = cos(omega)
            let a0 = 1 + alpha / amplitude
            coefficients[index] = Coefficients(
                b0: Float((1 + alpha * amplitude) / a0),
                b1: Float((-2 * cosine) / a0),
                b2: Float((1 - alpha * amplitude) / a0),
                a1: Float((-2 * cosine) / a0),
                a2: Float((1 - alpha / amplitude) / a0)
            )
        }
    }

    private func process(_ input: Float, channel: Int) -> Float {
        var value = input
        for band in coefficients.indices {
            guard activeBands[band] else { continue }
            let stateIndex = channel * coefficients.count + band
            guard states.indices.contains(stateIndex) else { break }
            let coefficient = coefficients[band]
            let output = coefficient.b0 * value + states[stateIndex].z1
            states[stateIndex].z1 = coefficient.b1 * value - coefficient.a1 * output + states[stateIndex].z2
            states[stateIndex].z2 = coefficient.b2 * value - coefficient.a2 * output
            value = output
        }
        return value
    }
}

struct AudioOutputDevice: Identifiable, Equatable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let type: String
    let isDefault: Bool
}

/// Keeps the output-device list in sync with Core Audio and remembers the
/// user's last explicit choice separately from the currently available route.
/// The preferred UID is intentionally retained when a device is unplugged so
/// the next launch can try that device again.
final class AudioOutputDeviceManager: ObservableObject {
    @Published private(set) var devices: [AudioOutputDevice] = []
    @Published private(set) var selectedDeviceID: AudioDeviceID?
    @Published private(set) var selectedDeviceUID: String?
    @Published private(set) var defaultDeviceID: AudioDeviceID?
    @Published private(set) var usesSystemDefault = true

    static let systemDefaultSelectionID = AudioDeviceID(kAudioObjectUnknown)

    var selectionDeviceID: AudioDeviceID? {
        if usesSystemDefault { return Self.systemDefaultSelectionID }
        guard let preferredDeviceUID else { return nil }
        return devices.first(where: { $0.uid == preferredDeviceUID })?.id
    }

    /// AVPlayer follows changes made in macOS only when this value is nil.
    /// A concrete UID pins playback to that device independently of the
    /// current system default.
    var playbackDeviceUID: String? {
        guard !usesSystemDefault, let preferredDeviceUID,
              devices.contains(where: { $0.uid == preferredDeviceUID }) else { return nil }
        return preferredDeviceUID
    }

    var onDeviceSelected: ((AudioDeviceID) -> Void)?
    var onSelectedDeviceUnavailable: ((AudioDeviceID?) -> Void)?

    private static let preferredDeviceUIDKey = "macAmp.audio.preferredOutputDeviceUID"
    private let defaults: UserDefaults
    private let listenerQueue = DispatchQueue(label: "ru.aleksandr.macAmp.audio.devices", qos: .utility)
    private let systemObjectID = AudioObjectID(kAudioObjectSystemObject)
    private var devicesListener: AudioObjectPropertyListenerBlock?
    private var defaultOutputListener: AudioObjectPropertyListenerBlock?
    private var hasResolvedInitialSelection = false
    private var preferredDeviceUID: String?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        preferredDeviceUID = defaults.string(forKey: Self.preferredDeviceUIDKey)
        usesSystemDefault = preferredDeviceUID == nil
        refreshDevices()
        installListeners()
    }

    deinit {
        var devicesAddress = Self.propertyAddress(kAudioHardwarePropertyDevices)
        if let devicesListener {
            AudioObjectRemovePropertyListenerBlock(systemObjectID, &devicesAddress, listenerQueue, devicesListener)
        }
        var defaultAddress = Self.propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        if let defaultOutputListener {
            AudioObjectRemovePropertyListenerBlock(systemObjectID, &defaultAddress, listenerQueue, defaultOutputListener)
        }
    }

    func selectDevice(_ deviceID: AudioDeviceID) {
        guard let device = devices.first(where: { $0.id == deviceID }) else { return }
        let selectionChanged = usesSystemDefault || preferredDeviceUID != device.uid
        let routeChanged = selectedDeviceID != device.id
        usesSystemDefault = false
        preferredDeviceUID = device.uid
        defaults.set(device.uid, forKey: Self.preferredDeviceUIDKey)
        setCurrentDevice(device)
        if selectionChanged || routeChanged { onDeviceSelected?(device.id) }
    }

    func selectSystemDefault() {
        let selectionChanged = !usesSystemDefault
        usesSystemDefault = true
        preferredDeviceUID = nil
        defaults.removeObject(forKey: Self.preferredDeviceUIDKey)
        let systemDevice = devices.first(where: { $0.id == defaultDeviceID }) ?? devices.first
        let routeChanged = selectedDeviceID != systemDevice?.id
        setCurrentDevice(systemDevice)
        if selectionChanged || routeChanged, let systemDevice {
            onDeviceSelected?(systemDevice.id)
        }
    }

    func refreshDevices() {
        let defaultID = Self.defaultOutputDeviceID()
        let refreshedDevices = Self.availableOutputDevices(defaultID: defaultID)
        let oldSelectedID = selectedDeviceID
        let oldSelectedUID = selectedDeviceUID
        let oldDefaultID = defaultDeviceID

        devices = refreshedDevices
        defaultDeviceID = defaultID

        let fallback = refreshedDevices.first(where: { $0.id == defaultID }) ?? refreshedDevices.first
        if usesSystemDefault {
            setCurrentDevice(fallback)
            if hasResolvedInitialSelection, oldSelectedID != fallback?.id, let fallback {
                onDeviceSelected?(fallback.id)
            }
            hasResolvedInitialSelection = true
            return
        }

        if let preferredDeviceUID,
           let preferredDevice = refreshedDevices.first(where: { $0.uid == preferredDeviceUID }) {
            // A reconnect can expose a new AudioDeviceID for the same device.
            // A system-default change can also move the live Core Audio route,
            // so reassert the fixed choice even when its ID did not change.
            let shouldApply = oldSelectedID != preferredDevice.id
                || oldSelectedUID != preferredDevice.uid
                || oldDefaultID != defaultID
            setCurrentDevice(preferredDevice)
            if hasResolvedInitialSelection, shouldApply {
                onDeviceSelected?(preferredDevice.id)
            }
            hasResolvedInitialSelection = true
            return
        }

        // Keep preferredDeviceUID intact while the fixed device is absent.
        // Playback temporarily falls back to the system route, then returns to
        // the preferred device when a later refresh sees it again.
        let preferredRouteWasAvailable = oldSelectedUID == preferredDeviceUID
        setCurrentDevice(fallback)
        if hasResolvedInitialSelection,
           preferredRouteWasAvailable || oldSelectedID != fallback?.id {
            onSelectedDeviceUnavailable?(fallback?.id)
        }
        hasResolvedInitialSelection = true
    }

    private func setCurrentDevice(_ device: AudioOutputDevice?) {
        selectedDeviceID = device?.id
        selectedDeviceUID = device?.uid
    }

    private func installListeners() {
        var devicesAddress = Self.propertyAddress(kAudioHardwarePropertyDevices)
        let devicesListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            DispatchQueue.main.async { self?.refreshDevices() }
        }
        if AudioObjectAddPropertyListenerBlock(systemObjectID, &devicesAddress, listenerQueue, devicesListener) == noErr {
            self.devicesListener = devicesListener
        }

        var defaultAddress = Self.propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        let defaultOutputListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            DispatchQueue.main.async { self?.refreshDevices() }
        }
        if AudioObjectAddPropertyListenerBlock(systemObjectID, &defaultAddress, listenerQueue, defaultOutputListener) == noErr {
            self.defaultOutputListener = defaultOutputListener
        }
    }

    private static func propertyAddress(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    private static func defaultOutputDeviceID() -> AudioDeviceID? {
        var address = propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        ) == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else { return nil }
        return deviceID
    }

    private static func availableOutputDevices(defaultID: AudioDeviceID?) -> [AudioOutputDevice] {
        var address = propertyAddress(kAudioHardwarePropertyDevices)
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize
        ) == noErr else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.stride
        guard count > 0 else { return [] }
        var deviceIDs = Array(repeating: AudioDeviceID(kAudioObjectUnknown), count: count)
        let status = deviceIDs.withUnsafeMutableBufferPointer { buffer in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, buffer.baseAddress!
            )
        }
        guard status == noErr else { return [] }

        return deviceIDs.compactMap { deviceID in
            guard deviceID != AudioDeviceID(kAudioObjectUnknown),
                  isAlive(deviceID),
                  outputChannelCount(deviceID) > 0,
                  let uid = stringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID),
                  let rawName = stringProperty(deviceID, selector: kAudioObjectPropertyName),
                  let presentation = outputPresentation(deviceID),
                  !uid.isEmpty else { return nil }
            let isServiceDevice = isSystemRouteProxy(name: rawName, uid: uid)
            guard !isServiceDevice else { return nil }
            return AudioOutputDevice(
                id: deviceID,
                uid: uid,
                name: presentation.name,
                type: presentation.type,
                isDefault: deviceID == defaultID
            )
        }
        .sorted {
            if $0.isDefault != $1.isDefault { return $0.isDefault }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private static func isAlive(_ deviceID: AudioDeviceID) -> Bool {
        var address = propertyAddress(kAudioDevicePropertyDeviceIsAlive)
        var value: UInt32 = 1
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr else { return true }
        return value != 0
    }

    private static func outputPresentation(_ deviceID: AudioDeviceID) -> (name: String, type: String)? {
        guard let rawName = stringProperty(deviceID, selector: kAudioObjectPropertyName),
              let rawTransport = transportTypeID(deviceID) else { return nil }

        if rawTransport == kAudioDeviceTransportTypeAggregate ||
           rawTransport == kAudioDeviceTransportTypeAutoAggregate,
           let airPlaySubdevice = airPlaySubdeviceID(in: deviceID),
           let airPlayName = stringProperty(airPlaySubdevice, selector: kAudioObjectPropertyName),
           !airPlayName.isEmpty {
            return (airPlayName, "AirPlay")
        }

        return (rawName, transportTypeName(rawTransport))
    }

    /// AVFoundation can create a per-process `CADefaultDeviceAggregate-*` route.
    /// It is an implementation detail (rather than a selectable hardware or
    /// network output), so it must never be shown in the device picker.
    private static func isSystemRouteProxy(name: String, uid: String) -> Bool {
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalizedName.range(of: "CADefaultDevice", options: [.caseInsensitive, .anchored]) != nil ||
            uid.range(of: "CADefaultDeviceAggregate-", options: [.caseInsensitive, .anchored]) != nil
    }

    /// AirPlay can be wrapped in an automatically created aggregate device.
    /// The active list is not always populated for that wrapper, so also use
    /// its declared main subdevice and resolve the persistent UID back to an
    /// AudioDeviceID. This is a bounded lookup, not recursive traversal.
    private static func airPlaySubdeviceID(in aggregateID: AudioDeviceID) -> AudioDeviceID? {
        aggregateSubdeviceIDs(aggregateID).first(where: {
            transportTypeID($0) == kAudioDeviceTransportTypeAirPlay
        })
    }

    private static func aggregateSubdeviceIDs(_ aggregateID: AudioDeviceID) -> [AudioDeviceID] {
        var identifiers = activeSubdeviceIDs(aggregateID)
        if let mainSubdeviceUID = stringProperty(
            aggregateID,
            selector: kAudioAggregateDevicePropertyMainSubDevice
        ), let mainSubdeviceID = deviceID(forUID: mainSubdeviceUID) {
            identifiers.append(mainSubdeviceID)
        }
        for uid in stringArrayProperty(
            aggregateID,
            selector: kAudioAggregateDevicePropertyFullSubDeviceList
        ) {
            if let subdeviceID = deviceID(forUID: uid) {
                identifiers.append(subdeviceID)
            }
        }
        var seen = Set<AudioDeviceID>()
        return identifiers.filter { $0 != AudioDeviceID(kAudioObjectUnknown) && seen.insert($0).inserted }
    }

    private static func deviceID(forUID uid: String) -> AudioDeviceID? {
        var address = propertyAddress(kAudioHardwarePropertyTranslateUIDToDevice)
        let cfUID = uid as CFString
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: cfUID) { pointer in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<CFString>.size),
                pointer,
                &size,
                &deviceID
            )
        }
        guard status == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else { return nil }
        return deviceID
    }

    private static func transportTypeID(_ deviceID: AudioDeviceID) -> UInt32? {
        var address = propertyAddress(kAudioDevicePropertyTransportType)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func transportTypeName(_ value: UInt32) -> String {
        switch value {
        case kAudioDeviceTransportTypeBuiltIn: return "Built-in"
        case kAudioDeviceTransportTypeAggregate: return "Aggregate"
        case kAudioDeviceTransportTypeAutoAggregate: return "Aggregate"
        case kAudioDeviceTransportTypeVirtual: return "Virtual"
        case kAudioDeviceTransportTypePCI: return "PCI"
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeFireWire: return "FireWire"
        case kAudioDeviceTransportTypeBluetooth: return "Bluetooth"
        case kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth LE"
        case kAudioDeviceTransportTypeHDMI: return "HDMI"
        case kAudioDeviceTransportTypeDisplayPort: return "DisplayPort"
        case kAudioDeviceTransportTypeAirPlay: return "AirPlay"
        case kAudioDeviceTransportTypeAVB: return "AVB"
        case kAudioDeviceTransportTypeThunderbolt: return "Thunderbolt"
        default: return "Other"
        }
    }

    private static func activeSubdeviceIDs(_ deviceID: AudioDeviceID) -> [AudioDeviceID] {
        var address = propertyAddress(kAudioAggregateDevicePropertyActiveSubDeviceList)
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr else { return [] }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.stride
        guard count > 0 else { return [] }

        var subdeviceIDs = Array(repeating: AudioDeviceID(kAudioObjectUnknown), count: count)
        let status = subdeviceIDs.withUnsafeMutableBufferPointer { buffer in
            AudioObjectGetPropertyData(
                deviceID, &address, 0, nil, &dataSize, buffer.baseAddress!
            )
        }
        guard status == noErr else { return [] }
        return subdeviceIDs
    }

    private static func stringArrayProperty(
        _ deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector
    ) -> [String] {
        var address = propertyAddress(selector)
        var value: Unmanaged<CFArray>?
        var size = UInt32(MemoryLayout<Unmanaged<CFArray>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, let value else { return [] }
        let values = value.takeRetainedValue() as NSArray
        return values.compactMap { $0 as? String }
    }

    private static func outputChannelCount(_ deviceID: AudioDeviceID) -> Int {
        var address = propertyAddress(
            kAudioDevicePropertyStreamConfiguration,
            scope: kAudioObjectPropertyScopeOutput
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr,
              dataSize >= UInt32(MemoryLayout<AudioBufferList>.size) else { return 0 }

        let rawList = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize), alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawList.deallocate() }
        let bufferList = rawList.assumingMemoryBound(to: AudioBufferList.self)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, bufferList) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(bufferList).reduce(0) {
            $0 + Int($1.mNumberChannels)
        }
    }

    private static func stringProperty(
        _ deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector
    ) -> String? {
        var address = propertyAddress(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}

/// A source-file interval; public transport time is relative to its start.
struct AudioPlaybackRange {
    let start: TimeInterval
    let end: TimeInterval?
}

final class PlaybackController: NSObject, ObservableObject, AVPlayerItemMetadataOutputPushDelegate {
    var onTrackFinished: (() -> Void)?
    /// These callbacks identify the source rather than relying on a global UI
    /// flag, so PlaylistManager can update only the entry being attempted.
    var onPlaybackError: ((URL) -> Void)?
    var onPlaybackReady: ((URL) -> Void)?
    var onStreamMetadata: ((URL, String) -> Void)?
    var onBitrateUpdated: ((URL, Int?) -> Void)?
    var onStreamFormatUpdated: ((URL, Double?, Int) -> Void)?
    @Published private(set) var title = "MACAMP — READY"
    @Published private(set) var isPlaying = false
    @Published private(set) var isPaused = false
    @Published private(set) var sourceStatus = ""
    @Published private(set) var streamBufferPercent: Int?
    let clock = PlaybackClockState()
    var position: Double {
        get { clock.position }
        set { clock.position = newValue }
    }
    @Published private(set) var duration: Double = 0
    @Published private(set) var bitrateKbps: Int?
    @Published private(set) var sampleRateKHz: Int?
    @Published private(set) var channelCount = 0
    @Published private(set) var isVisualUpdatesSuspended = false
    /// Mirrors Winamp's `draw_playicon(8)`: play glyph with the red
    /// lost-synchronization lamp after a source/opening failure.
    @Published private(set) var hasPlaybackError = false
    /// Keeps UI seeking ahead of a stale timer tick while the player node
    /// replaces its scheduled segment.
    private(set) var pendingSeekPosition: Double? {
        get { clock.pendingSeekPosition }
        set { clock.pendingSeekPosition = newValue }
    }
    let visualization = PlaybackVisualizationState()
    let visualizationPreferences = VisualizationPreferences()
    @Published var volume: Double = 0.8 {
        didSet {
            if !isApplyingStopFade { cancelStopFadeout() }
            streamingEqualizerSettingsLock.lock()
            dlnaVolume = Float(volume)
            streamingEqualizerSettingsLock.unlock()
            playerNode.volume = Float(volume)
            streamingPlayer?.volume = Float(volume)
        }
    }
    @Published var balance: Double = 0 { didSet { playerNode.pan = Float(min(1, max(-1, balance))) } }
    @Published var shuffleMode: ShuffleMode = .off {
        didSet {
            UserDefaults.standard.set(shuffleMode.rawValue, forKey: Self.shuffleModePreferenceKey)
            if shuffleMode != .off, repeatMode != .off {
                repeatMode = .off
            }
        }
    }
    @Published var repeatMode: RepeatMode = .off {
        didSet {
            UserDefaults.standard.set(repeatMode.rawValue, forKey: Self.repeatModePreferenceKey)
            if repeatMode != .off, shuffleMode != .off {
                shuffleMode = .off
            }
        }
    }

    var currentURL: URL? { scopedURL }
    /// Changes only when `open` starts a new source attempt. Seeking and
    /// resuming may invoke onPlaybackReady again, but remain in this generation.
    var currentTrackGeneration: Int { fileOpenGeneration }

    private func publishBitrate(_ value: Int?, for url: URL? = nil) {
        bitrateKbps = value
        if let url { onBitrateUpdated?(url, value) }
    }

    let equalizer = EqualizerController()
    let networkPreferences = NetworkPreferences()
    let outputDeviceManager = AudioOutputDeviceManager()
    let dlnaDevices = DLNADevices()
    private let dlnaPlayback = DLNAPlayback()
    private var dlnaVolume: Float = 0.8
    private var dlnaBookmark: Data?
    private var dlnaMetadata = DLNATrackMetadata()
    private var dlnaProxy: NetworkProxySnapshot?
    private var dlnaGeneration: Int?
    private var dlnaAnalysisGeneration: Int?
    private var dlnaAnalysisEnabled = false
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let equalizerNode = AVAudioUnitEQ(numberOfBands: 10)
    private var sourceFile: AVAudioFile?
    /// AVAudioFile may block while indexing a VBR file on an SMB/NAS volume.
    /// AVPlayer can begin buffering such an URL without waiting for that index,
    /// so it is used as a time-bounded fallback for the initial start.
    private var streamingPlayer: AVPlayer?
    /// The AVPlayer route has no audio-engine mixer to tap. Keep its selected
    /// track so the same lightweight PCM tap can be installed only while the
    /// visualizer (or AUTO EQ) actually needs it.
    private var streamingAudioTrack: AVAssetTrack?
    private var streamingStatusObservation: NSKeyValueObservation?
    private var streamingMetadataOutput: AVPlayerItemMetadataOutput?
    private var streamingHasReportedReady = false
    private var streamingIsPreparingRange = false
    private var streamingDidFinish = false
    private var streamingEndObserver: Any?
    private var streamingTimeObserver: Any?
    private var streamingOpenGeneration: Int?
    private var decodedHTTPStream: HTTPAudioStreamDecoder?
    private var decodedHTTPFormat: AVAudioFormat?
    private var decodedHasStarted = false
    private var httpPlaybackURL: URL?
    private var openedHTTPProxy: NetworkProxySnapshot?
    private let networkLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ru.aleksandr.macAmp", category: "network-playback")
    /// Once a volume has demonstrated that AVAudioFile indexing is slow, do
    /// not repeat that speculative open for every following track from it.
    private var streamingPreferredVolumeRoots = Set<String>()
    /// Opening a file on a network volume can block on I/O for seconds. Keep
    /// that work off the main run loop; the engine itself is still configured
    /// on the main thread once the file is ready.
    // Do not serialize potentially stalled network opens: a newly selected
    // track must be able to supersede an earlier URL immediately.
    private let fileOpenQueue = DispatchQueue(label: "ru.aleksandr.macAmp.audio.open", qos: .userInitiated, attributes: .concurrent)
    /// Technical display data is cosmetic: never let its AVFoundation query
    /// compete with opening, buffering or rendering the selected track.
    private let formatDetailsQueue = DispatchQueue(label: "ru.aleksandr.macAmp.audio.format", qos: .utility)
    private var fileOpenGeneration = 0
    /// A tiny PCM snapshot from the live audio graph. This avoids repeatedly
    /// seeking and decoding the source file just to draw the visualizer.
    private let analysisSamplesLock = NSLock()
    /// Audio-device render quanta are not guaranteed to match the tap's
    /// requested buffer size. Keep a circular history so 256/512-frame USB,
    /// Bluetooth and AirPlay callbacks still form one complete FFT window.
    private var liveAnalysisSamples = Array(repeating: Float(0), count: 1_024)
    private var liveAnalysisMixScratch = Array(repeating: Float(0), count: 1_024)
    private var analysisSnapshot = Array(repeating: Float(0), count: 1_024)
    private var liveAnalysisWriteIndex = 0
    private var liveAnalysisSampleCount = 0
    private var liveAnalysisSampleRate = 0.0
    private let streamingEqualizerSettingsLock = NSLock()
    private var streamingEqualizerSettings = StreamingEqualizerSettings()
    /// Protected by `analysisSamplesLock`. A new playback segment requests one
    /// immediate analyzer frame from the first fresh PCM buffer instead of
    /// waiting as long as a complete 6 Hz timer interval.
    private var requestsSpectrumOnNextBuffer = false
    private var liveAnalysisGeneration: UInt64 = 0
    private var timer: Timer?
    private var scopedURL: URL?
    /// The playlist is the authority for the user-facing track name. Keep it
    /// separately from transient states such as OPENING and decoder errors.
    private var preferredDisplayTitle = ""
    private var hasSecurityScope = false
    private var scheduledStartFrame: AVAudioFramePosition = 0
    private var playbackRange: AudioPlaybackRange?
    /// Resolved on the file-opening queue, including EOF and sample-rate rounding.
    private var sourceFrameRange: Range<AVAudioFramePosition>?
    /// Invalidates completion handlers from segments replaced by seek/restart.
    private var playbackGeneration = 0
    private var isSpectrumAnalysisScheduled = false
    private let spectrumQueue = DispatchQueue(label: "ru.aleksandr.macAmp.spectrum", qos: .utility)
    /// Winamp stores the visible bar height in Q4 and the peak position in
    /// Q8.  Keeping the same fixed-point domains preserves the old one-pixel
    /// hold before a marker starts to fall, without adding a timer per bar.
    private var visualBarHeightsQ4 = Array(repeating: 0, count: 16)
    private var visualPeakPositionsQ8 = Array(repeating: 0, count: 16)
    private var visualPeakVelocities = Array(repeating: Float(0), count: 16)
    private var lastClassicSpectrumUpdate: TimeInterval?
    private var lastAnalyzedSampleGeneration: UInt64 = 0
    private let visualBarFalloffQ4 = 12
    private let visualPeakFalloff: Float = 1.1
    private let visualAnalysisInterval: TimeInterval = 1.0 / 12.0
    /// Keep the tap cadence below the visual update interval. The analyzer
    /// retains only the newest 1024 samples, so a 4096-frame tap would throw
    /// away three quarters of the possible refresh points.
    private let visualAnalysisBufferSize: AVAudioFrameCount = 2_048
    private var routesThroughEqualizer = false
    private var isLiveAnalysisTapInstalled = false
    private var isStreamingAnalysisTapInstalled = false
    /// The classic analyzer and MilkDrop are separate consumers of the same
    /// PCM snapshot.  Keeping their demands independent lets closing one view
    /// stop its work without turning the other view off.
    private var mainVisualizationEnabled = true
    private var mainNeedsWaveformSamples = false
    private var milkDropVisualizationEnabled = false
    private var isVisualizationEnabled = true
    private var needsWaveformSamples = false
    private var isInterfaceVisible = true
    private var lastPublishedPosition = Date.distantPast
    private let positionPublishInterval: TimeInterval = 0.25
    /// Spectrum animation is updated at 12 FPS, but the less visible AUTO EQ
    /// correction only needs 3 FPS. Keeping the two cadences separate avoids
    /// spending an FFT on every visual frame.
    private let adaptiveAnalysisInterval: TimeInterval = 1.0 / 3.0
    private var lastAdaptiveAnalysis = Date.distantPast
    /// The visible analyzer uses the complete live sample snapshot. The extra
    /// frequency resolution is important for bass and for notes between the
    /// logarithmic band centres.
    private let visualFFTSize = 1_024
    private let visualLowestFrequency = 45.0
    private let visualOctaveSpan = 8.7
    private let visualDisplayFloorDB = -72.0
    private let visualDisplayGainDB = 6.0
    private var fftSize: Int { equalizer.adaptiveConfiguration.fftSize }
    private lazy var adaptiveFFTWorkspace = FFTWorkspace(size: fftSize)
    private lazy var visualFFTWorkspace = FFTWorkspace(size: visualFFTSize)
    private var smoothedBandEnergy = Array(repeating: -60.0, count: 10)
    private var hasAdaptiveAnalysisHistory = false
    private static let shuffleModePreferenceKey = "macAmp.playback.shuffleMode"
    private static let repeatModePreferenceKey = "macAmp.playback.repeatMode"
    private static let legacyShufflePreferenceKey = "macAmp.playback.shuffleEnabled"
    private static let legacyRepeatPreferenceKey = "macAmp.playback.repeatEnabled"
    private var stopFadeGeneration = 0
    private var stopFadeRestoreVolume: Double?
    private var isApplyingStopFade = false

    override init() {
        super.init()
        // Keep these choices independent from window-layout persistence: a
        // damaged/older layout snapshot must never reset playback modes.
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.shuffleModePreferenceKey) != nil {
            shuffleMode = ShuffleMode(rawValue: defaults.integer(forKey: Self.shuffleModePreferenceKey)) ?? .off
        } else if defaults.bool(forKey: Self.legacyShufflePreferenceKey) {
            shuffleMode = .currentPlaylist
        }
        if defaults.object(forKey: Self.repeatModePreferenceKey) != nil {
            repeatMode = RepeatMode(rawValue: defaults.integer(forKey: Self.repeatModePreferenceKey)) ?? .off
        } else if defaults.bool(forKey: Self.legacyRepeatPreferenceKey) {
            repeatMode = .currentTrack
        }
        configureAudioGraph()
        outputDeviceManager.onDeviceSelected = { [weak self] deviceID in
            self?.switchOutputDevice(to: deviceID)
        }
        outputDeviceManager.onSelectedDeviceUnavailable = { [weak self] fallbackID in
            self?.handleOutputDeviceUnavailable(fallbackID: fallbackID)
        }
        applyOutputDevice(outputDeviceManager.selectedDeviceID)
        dlnaPlayback.onEvent = { [weak self] event in self?.handleDLNAEvent(event) }
        equalizer.onChange = { [weak self] in self?.applyEqualizer() }
    }

    deinit {
        dlnaPlayback.stop()
        timer?.invalidate()
        decodedHTTPStream?.cancel()
        if let streamingEndObserver { NotificationCenter.default.removeObserver(streamingEndObserver) }
        if let streamingTimeObserver { streamingPlayer?.removeTimeObserver(streamingTimeObserver) }
        engine.mainMixerNode.removeTap(onBus: 0)
        engine.stop()
    }

    func chooseTrack() {
        let panel = NSOpenPanel()
        panel.allowedFileTypes = ["mp3", "m4a", "aac", "wav", "aiff", "flac"]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url)
    }

    func togglePlayback() { isPlaying ? pause() : play() }

    func play() {
        if dlnaDevices.selectedID != nil {
            if dlnaPlayback.isOpen, scopedURL?.isFileURL == true || dlnaProxy == networkPreferences.snapshot {
                dlnaPlayback.play()
            } else if let scopedURL {
                open(scopedURL, bookmarkData: dlnaBookmark, displayTitle: preferredDisplayTitle, range: playbackRange, metadata: dlnaMetadata)
            } else {
                chooseTrack()
            }
            return
        }
        // A paused URLSession retains the configuration from its creation.
        // Reopen it if the user changed the proxy before pressing Play.
        if let url = httpPlaybackURL,
           openedHTTPProxy != networkPreferences.snapshot || decodedHTTPStream == nil {
            open(url, displayTitle: preferredDisplayTitle)
            return
        }
        if let decodedHTTPStream {
            decodedHTTPStream.resume()
            if decodedHasStarted {
                var playError: NSError?
                guard MacAmpPlayAudioPlayerNode(playerNode, &playError) else {
                    reportPlaybackError(for: scopedURL, title: "AUDIO ENGINE ERROR")
                    return
                }
                startTimer()
            }
            isPlaying = decodedHasStarted
            isPaused = false
            sourceStatus = decodedHasStarted ? "" : "BUFFERING"
            return
        }
        if let streamingPlayer {
            guard streamingHasReportedReady else { isPaused = false; return }
            if streamingTimeObserver == nil { installStreamingTimeObserver(on: streamingPlayer) }
            streamingPlayer.play(); isPlaying = true; isPaused = false
            sourceStatus = ""
            return
        }
        guard sourceFile != nil else {
            // Stop releases a network AVPlayer completely so its decoder and
            // buffering work cannot delay input. Re-open the retained URL on
            // the next Play rather than showing a file picker.
            if let scopedURL { open(scopedURL, displayTitle: preferredDisplayTitle, range: playbackRange, metadata: dlnaMetadata) } else { chooseTrack() }
            return
        }
        start(at: isPaused ? scheduledStartFrame : scheduledStartFrame + currentPlayedFrames())
    }

    func pause() {
        cancelStopFadeout()
        if dlnaPlayback.isOpen {
            dlnaPlayback.pause()
            return
        }
        if let decodedHTTPStream {
            decodedHTTPStream.suspend()
            playerNode.pause()
            timer?.invalidate(); timer = nil
            isPlaying = false; isPaused = true
            sourceStatus = ""
            return
        }
        if let streamingPlayer {
            streamingPlayer.pause()
            isPlaying = false; isPaused = true
            sourceStatus = ""
            return
        }
        scheduledStartFrame += currentPlayedFrames()
        playerNode.pause()
        timer?.invalidate()
        timer = nil
        isPlaying = false
        isPaused = true
    }

    /// Mirrors Winamp's Stop with Fadeout command without sleeping the main
    /// thread. The user's volume is restored immediately before the caller
    /// performs the final stop, just as Winamp restored its configured volume.
    func stopWithFadeout(duration: TimeInterval = 2, completion: @escaping () -> Void) {
        cancelStopFadeout()
        guard isPlaying, volume > 0 else {
            completion()
            return
        }

        let initialVolume = volume
        let stepCount = 30
        let generation = stopFadeGeneration
        stopFadeRestoreVolume = initialVolume

        func schedule(step: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + duration / Double(stepCount)) { [weak self] in
                guard let self, self.stopFadeGeneration == generation else { return }
                if step >= stepCount {
                    self.setVolumeForStopFade(initialVolume)
                    self.stopFadeRestoreVolume = nil
                    completion()
                    return
                }
                self.setVolumeForStopFade(initialVolume * (1 - Double(step) / Double(stepCount)))
                schedule(step: step + 1)
            }
        }

        schedule(step: 1)
    }

    private func cancelStopFadeout() {
        stopFadeGeneration &+= 1
        if let restoreVolume = stopFadeRestoreVolume {
            stopFadeRestoreVolume = nil
            setVolumeForStopFade(restoreVolume)
        }
    }

    /// Cancels only a pending Stop with Fadeout, preserving the current track.
    func cancelPendingStopFadeout() {
        cancelStopFadeout()
    }

    private func setVolumeForStopFade(_ value: Double) {
        isApplyingStopFade = true
        volume = value
        isApplyingStopFade = false
    }

    func stop() {
        cancelStopFadeout()
        stopDLNA()
        // Stop during a background open must invalidate its pending result
        // and fallback; otherwise a late CUE seek could restart playback.
        if sourceFile == nil { fileOpenGeneration &+= 1 }
        playbackGeneration += 1
        if decodedHTTPStream != nil {
            stopDecodedHTTPPlayback()
            position = 0
            pendingSeekPosition = nil
            isPlaying = false
            isPaused = false
            visualization.spectrumFrame = .empty
            visualization.milkDropSpectrumLevels = Array(repeating: 0, count: 16)
            visualization.waveformSamples = Array(repeating: 0, count: 76)
            resetSpectrumAnimation()
            return
        }
        if streamingPlayer != nil {
            // AVPlayer can retain a decoder and continue network buffering
            // after `pause()`. That work was visible as 40 ms mouse-event
            // queue delays after Play → Stop. Release it fully; `play()`
            // retains the URL and opens it again when requested.
            stopStreamingPlayback()
            if hasSecurityScope { scopedURL?.stopAccessingSecurityScopedResource() }
            hasSecurityScope = false
            position = 0
            pendingSeekPosition = nil
            isPlaying = false
            isPaused = false
            visualization.spectrumFrame = .empty
            visualization.milkDropSpectrumLevels = Array(repeating: 0, count: 16)
            visualization.waveformSamples = Array(repeating: 0, count: 76)
            resetSpectrumAnimation()
            return
        }
        playerNode.stop()
        timer?.invalidate()
        timer = nil
        // Unlike a cold launch, an AVAudioEngine keeps rendering silence after
        // its player node stops. Its mixer tap then continues taking locks and
        // copying PCM buffers, which is needless work and made window drags
        // slower after a Play → Stop cycle. Keep the graph configured, but
        // pause rendering and reinstall the tap only when playback resumes.
        engine.mainMixerNode.removeTap(onBus: 0)
        isLiveAnalysisTapInstalled = false
        engine.pause()
        scheduledStartFrame = sourceFrameRange?.lowerBound ?? 0
        position = 0
        pendingSeekPosition = nil
        isPlaying = false
        isPaused = false
        visualization.spectrumFrame = .empty
        visualization.milkDropSpectrumLevels = Array(repeating: 0, count: 16)
        visualization.waveformSamples = Array(repeating: 0, count: 76)
        resetSpectrumAnimation()
    }

    /// Keeps display analysis work proportional to what is actually on screen.
    /// AUTO EQ remains an audio consumer while both EQ ON and AUTO are active.
    func setVisualization(enabled: Bool, waveform: Bool) {
        mainVisualizationEnabled = enabled
        mainNeedsWaveformSamples = enabled && waveform
        updateVisualizationDemand()
    }

    /// MilkDrop reuses the analyzer's live PCM tap instead of decoding a
    /// second stream.  It is enabled only while the visualization window is
    /// visible and playback is active.
    func setMilkDropVisualization(enabled: Bool) {
        guard milkDropVisualizationEnabled != enabled else { return }
        milkDropVisualizationEnabled = enabled
        updateVisualizationDemand()
        if let streamingPlayer {
            installStreamingTimeObserver(on: streamingPlayer)
        } else if isPlaying, sourceFile != nil {
            startTimer()
        }
    }

    private func updateVisualizationDemand() {
        updateDLNAAnalysisDemand()
        isVisualizationEnabled = mainVisualizationEnabled || milkDropVisualizationEnabled
        needsWaveformSamples = mainNeedsWaveformSamples || milkDropVisualizationEnabled
        updateLiveAnalysisTap()
        guard !isVisualizationEnabled else { return }
        visualization.spectrumFrame = .empty
        visualization.milkDropSpectrumLevels = Array(repeating: 0, count: 16)
        visualization.waveformSamples = Array(repeating: 0, count: 76)
        resetSpectrumAnimation()
    }

    /// State used by the classic peak animation belongs to the serial
    /// spectrum queue.  Reset it there so stopping or hiding the visualizer
    /// cannot race an in-flight FFT frame.
    private func resetSpectrumAnimation() {
        spectrumQueue.async { [weak self] in
            guard let self else { return }
            self.visualBarHeightsQ4 = Array(repeating: 0, count: 16)
            self.visualPeakPositionsQ8 = Array(repeating: 0, count: 16)
            self.visualPeakVelocities = Array(repeating: 0, count: 16)
            self.lastClassicSpectrumUpdate = nil
        }
    }

    /// The audio graph keeps running in the background. Display analysis is
    /// paused while the player is occluded, while active AUTO EQ still needs
    /// its PCM input when both EQ ON and AUTO are enabled.
    func setInterfaceVisible(_ visible: Bool) {
        guard isInterfaceVisible != visible else { return }
        isInterfaceVisible = visible
        updateDLNAAnalysisDemand()
        updateLiveAnalysisTap()
        if let streamingPlayer {
            installStreamingTimeObserver(on: streamingPlayer)
            return
        }
        // AVPlayer owns its own periodic observer; installing the engine timer
        // as well would create a second wakeup source that can never produce a
        // position because streaming playback has no sourceFile.
        if isPlaying, streamingPlayer == nil, !dlnaPlayback.isOpen { startTimer() }
    }

    /// Preserve playback while a connected player-window group is dragged,
    /// but stop publishing animation frames that would otherwise contend with
    /// AppKit's mouse-tracking loop.
    func setVisualUpdatesSuspended(_ suspended: Bool) {
        guard isVisualUpdatesSuspended != suspended else { return }
        isVisualUpdatesSuspended = suspended
        InterfaceRenderGate.isSuspended = suspended
        guard !suspended else { return }
        // Refresh the static position immediately; the next regular tick
        // restores spectrum/waveform animation without a burst of work.
        if let streamingPlayer {
            position = relativePosition(streamingPlayer.currentTime().seconds)
        } else if sourceFile != nil, isPlaying {
            startTimer()
        }
    }

    func seek(to value: Double) {
        guard value.isFinite else { return }
        if dlnaDevices.selectedID != nil {
            guard dlnaPlayback.isReady, duration > 0 else { return }
            let target = min(max(0, value), duration)
            pendingSeekPosition = target
            dlnaPlayback.seek(target)
            return
        }
        if let streamingPlayer {
            guard streamingHasReportedReady else { return }
            let target = min(max(0, value), duration)
            pendingSeekPosition = target
            position = target
            let generation = fileOpenGeneration
            streamingPlayer.seek(to: CMTime(seconds: target + (playbackRange?.start ?? 0), preferredTimescale: 600),
                                 toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak streamingPlayer] finished in
                DispatchQueue.main.async {
                    guard let self, self.fileOpenGeneration == generation,
                          self.streamingPlayer === streamingPlayer, finished else { return }
                    self.pendingSeekPosition = nil
                }
            }
            return
        }
        guard let sourceFile else { return }
        let target = min(max(0, value), duration)
        // Publish the target before scheduling the segment so the skin thumb does
        // not briefly fall back to its previous playback position on mouse-up.
        pendingSeekPosition = target
        position = target
        start(at: (sourceFrameRange?.lowerBound ?? 0) + AVAudioFramePosition(target * sourceFile.processingFormat.sampleRate))
    }

    func restoreOutputDeviceAtLaunch() {
        guard let rendererID = dlnaDevices.selectedID else { return }
        let devices = dlnaDevices
        Task { @MainActor [weak self] in
            if let _ = await devices.renderer(id: rendererID) { return }
            guard let self, self.dlnaDevices.selectedID == rendererID,
                  !self.dlnaPlayback.isReady else { return }
            self.selectLocalOutputDevice(AudioOutputDeviceManager.systemDefaultSelectionID)
        }
    }

    func selectDLNADevice(_ id: String) {
        guard dlnaDevices.selectedID != id, dlnaDevices.devices.contains(where: { $0.id == id }) else { return }
        dlnaDevices.select(id)
        reopenForOutputSelection()
    }

    func selectLocalOutputDevice(_ id: AudioDeviceID) {
        let wasDLNA = dlnaDevices.selectedID != nil
        let shouldReopen = wasDLNA && (isPlaying || isPaused || !sourceStatus.isEmpty)
        if wasDLNA {
            stopDLNA()
            dlnaDevices.select(nil)
        }
        if id == AudioOutputDeviceManager.systemDefaultSelectionID {
            outputDeviceManager.selectSystemDefault()
        } else {
            outputDeviceManager.selectDevice(id)
        }
        if wasDLNA {
            applyOutputDevice(outputDeviceManager.selectedDeviceID)
            if shouldReopen, let scopedURL {
                open(scopedURL, bookmarkData: dlnaBookmark, displayTitle: preferredDisplayTitle, range: playbackRange, metadata: dlnaMetadata)
            }
        }
    }

    private func reopenForOutputSelection() {
        guard let scopedURL, isPlaying || isPaused || !sourceStatus.isEmpty else { return }
        open(scopedURL, bookmarkData: dlnaBookmark, displayTitle: preferredDisplayTitle, range: playbackRange, metadata: dlnaMetadata)
    }

    func stopDLNA() {
        dlnaPlayback.stop()
        guard dlnaGeneration != nil else { return }
        dlnaGeneration = nil
        analysisSamplesLock.lock()
        dlnaAnalysisGeneration = nil
        analysisSamplesLock.unlock()
        timer?.invalidate()
        timer = nil
        sourceStatus = ""
    }

    private func updateDLNAAnalysisDemand() {
        analysisSamplesLock.lock()
        dlnaAnalysisEnabled = needsLiveAnalysis
        analysisSamplesLock.unlock()
    }

    private func openDLNA(_ url: URL, range: AudioPlaybackRange?, rendererID: String, generation: Int) {
        guard url.isFileURL || isHTTPURL(url) else {
            reportPlaybackError(for: url, title: "DLNA SOURCE UNSUPPORTED")
            return
        }
        scopedURL = url
        dlnaGeneration = generation
        let proxy = networkPreferences.snapshot
        dlnaProxy = proxy
        sourceStatus = "CONNECTING"
        resetLiveAnalysisSamples()
        analysisSamplesLock.lock()
        dlnaAnalysisGeneration = generation
        dlnaAnalysisEnabled = needsLiveAnalysis
        analysisSamplesLock.unlock()
        dlnaPlayback.open(url: url, title: preferredDisplayTitle, metadata: dlnaMetadata, range: range, proxy: proxy,
                          devices: dlnaDevices, rendererID: rendererID,
                          settings: { [weak self] in
            guard let self else { return (StreamingEqualizerSettings(), 1) }
            self.streamingEqualizerSettingsLock.lock()
            defer { self.streamingEqualizerSettingsLock.unlock() }
            return (self.streamingEqualizerSettings, self.dlnaVolume)
        }, analysis: { [weak self] buffer in
            self?.captureDLNAAnalysis(buffer, generation: generation)
        })
    }

    private func captureDLNAAnalysis(_ buffer: AVAudioPCMBuffer, generation: Int) {
        guard analysisSamplesLock.try() else { return }
        defer { analysisSamplesLock.unlock() }
        guard dlnaAnalysisEnabled, dlnaAnalysisGeneration == generation, let samples = buffer.floatChannelData else { return }
        let count = min(Int(buffer.frameLength), liveAnalysisMixScratch.count)
        guard count > 0 else { return }
        let offset = Int(buffer.frameLength) - count
        let stereo = buffer.format.channelCount > 1
        for index in 0..<count {
            let frame = offset + index
            liveAnalysisMixScratch[index] = stereo ? (samples[0][frame] + samples[1][frame]) * 0.5 : samples[0][frame]
        }
        appendLiveAnalysisSamplesLocked(count: count, sampleRate: buffer.format.sampleRate)
    }

    private func handleDLNAEvent(_ event: DLNAPlayback.Event) {
        guard dlnaGeneration == fileOpenGeneration, let url = scopedURL else { return }
        switch event {
        case .buffering:
            sourceStatus = "BUFFERING"
        case .ready(let duration):
            self.duration = duration ?? 0
            isPlaying = true
            isPaused = false
            title = preferredDisplayTitle
            sourceStatus = ""
            onPlaybackReady?(url)
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: visualAnalysisInterval, repeats: true) { [weak self] _ in
                guard let self, self.isPlaying, self.sourceStatus.isEmpty,
                      self.needsLiveAnalysis, !self.isVisualUpdatesSuspended else { return }
                self.updateSpectrum(includesWaveform: self.needsWaveformSamples)
            }
        case .state(let playing, let paused, let time):
            sourceStatus = ""
            if isPlaying != playing { isPlaying = playing }
            if isPaused != paused { isPaused = paused }
            if let time, pendingSeekPosition == nil { position = min(time, duration) }
            if !playing, !paused { stopDLNA() }
        case .seekCompleted(let error):
            if let error { sourceStatus = (error as? DLNAError)?.errorDescription ?? "DLNA SEEK FAILED" }
            else {
                sourceStatus = ""
                if let pendingSeekPosition { position = pendingSeekPosition }
            }
            pendingSeekPosition = nil
        case .metadata(let title):
            onStreamMetadata?(url, title)
        case .format(let format, let bitrate):
            sampleRateKHz = Int((format.sampleRate / 1000).rounded())
            channelCount = Int(format.channelCount)
            if !url.isFileURL { onStreamFormatUpdated?(url, format.sampleRate, channelCount) }
            if let bitrate { publishBitrate(bitrate, for: url) }
        case .bitrate(let bitrate):
            publishBitrate(bitrate, for: url)
        case .finished:
            stopDLNA()
            position = duration
            pendingSeekPosition = nil
            isPlaying = false
            isPaused = false
            onTrackFinished?()
        case .failed(let error):
            if let error = error as? DLNAError, case .rendererNotFound = error {
                selectLocalOutputDevice(AudioOutputDeviceManager.systemDefaultSelectionID)
                return
            }
            stopDLNA()
            isPlaying = false
            isPaused = false
            pendingSeekPosition = nil
            let message = (error as? DLNAError)?.errorDescription ?? "DLNA CONNECTION LOST"
            hasPlaybackError = true
            title = message
            sourceStatus = message
        }
    }

    private func configureAudioGraph() {
        engine.attach(playerNode)
        engine.attach(equalizerNode)
        for (index, band) in equalizerNode.bands.enumerated() {
            band.filterType = .parametric
            band.frequency = EqualizerController.frequencies[index]
            band.bandwidth = 1.0
            band.gain = 0
            band.bypass = false
        }
        equalizerNode.globalGain = 0
        applyEqualizer()
    }

    @discardableResult
    private func applyOutputDevice(_ deviceID: AudioDeviceID?) -> Bool {
        guard let deviceID else { return false }
        if let streamingPlayer {
            streamingPlayer.audioOutputDeviceUniqueID = outputDeviceManager.playbackDeviceUID
            return true
        }
        guard let outputUnit = engine.outputNode.audioUnit else { return false }
        var currentDeviceID = deviceID
        let setStatus = AudioUnitSetProperty(
            outputUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &currentDeviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard setStatus == noErr else { return false }

        var appliedDeviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let getStatus = AudioUnitGetProperty(
            outputUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &appliedDeviceID,
            &size
        )
        return getStatus == noErr && appliedDeviceID == deviceID
    }

    /// `AVAudioEngine.reset()` resets every node, including the output node.
    /// Reapply the persistent route before reconnecting the graph; otherwise a
    /// cold launch can display the saved device while rendering through the
    /// system default that was active when the output node was recreated.
    private func resetAudioEnginePreservingOutputDevice() {
        // A radio stream can announce a new PCM format while playing. Rebind
        // the tap after reconnecting the graph instead of retaining its old
        // format and letting the installed flag skip the new connection.
        engine.mainMixerNode.removeTap(onBus: 0)
        isLiveAnalysisTapInstalled = false
        resetLiveAnalysisSamples()
        engine.reset()
        applyOutputDevice(outputDeviceManager.selectedDeviceID)
    }

    private func switchOutputDevice(to deviceID: AudioDeviceID) {
        guard dlnaDevices.selectedID == nil else { return }
        if let streamingPlayer {
            streamingPlayer.audioOutputDeviceUniqueID = outputDeviceManager.playbackDeviceUID
            return
        }

        guard let file = sourceFile else {
            applyOutputDevice(deviceID)
            return
        }

        let wasPlaying = isPlaying || playerNode.isPlaying
        let wasPaused = isPaused
        let resumeFrame = scheduledStartFrame + (playerNode.isPlaying ? currentPlayedFrames() : 0)

        playbackGeneration += 1
        playerNode.stop()
        timer?.invalidate()
        timer = nil
        engine.stop()
        resetAudioEnginePreservingOutputDevice()
        connectAudioGraph(for: file.processingFormat)
        if wasPlaying {
            engine.prepare()
        }

        do {
            if wasPlaying { try engine.start() }
            scheduledStartFrame = min(max(0, resumeFrame), file.length)
            if wasPlaying {
                start(at: scheduledStartFrame)
            } else {
                engine.mainMixerNode.removeTap(onBus: 0)
                isLiveAnalysisTapInstalled = false
                isPlaying = false
                isPaused = wasPaused
            }
        } catch {
            reportPlaybackError(for: scopedURL, title: "AUDIO ENGINE ERROR")
        }
    }

    private func handleOutputDeviceUnavailable(fallbackID: AudioDeviceID?) {
        guard dlnaDevices.selectedID == nil else { return }
        let hadPlayback = isPlaying || isPaused || playerNode.isPlaying || streamingPlayer != nil
        if hadPlayback { stop() }
        applyOutputDevice(fallbackID)
    }

    private func applyEqualizer() {
        equalizerNode.globalGain = Float(equalizer.preamp)
        for (band, value) in zip(equalizerNode.bands, equalizer.bands) { band.gain = Float(value) }
        equalizerNode.bypass = !hasEffectiveEqualizerCorrection
        streamingEqualizerSettingsLock.lock()
        streamingEqualizerSettings.version &+= 1
        streamingEqualizerSettings.isEnabled = equalizer.isEnabled
        streamingEqualizerSettings.preamp = equalizer.preamp
        streamingEqualizerSettings.bands = equalizer.bands
        streamingEqualizerSettingsLock.unlock()
        updateDLNAAnalysisDemand()
        updateLiveAnalysisTap()

        // Bypassing AVAudioUnitEQ still leaves its ten filters on the render
        // route. Rebuild only when the user toggles EQ, so normal slider and
        // AUTO-EQ updates remain allocation-free graph parameter changes.
        guard sourceFile != nil, routesThroughEqualizer != equalizer.isEnabled else { return }
        reconfigureAudioGraphForEqualizerState()
    }

    private func connectAudioGraph(for format: AVAudioFormat, forceEqualizerNode: Bool = false) {
        engine.disconnectNodeOutput(playerNode)
        engine.disconnectNodeOutput(equalizerNode)
        routesThroughEqualizer = equalizer.isEnabled || forceEqualizerNode
        if routesThroughEqualizer {
            equalizerNode.bypass = !hasEffectiveEqualizerCorrection
            engine.connect(playerNode, to: equalizerNode, format: format)
            engine.connect(equalizerNode, to: engine.mainMixerNode, format: format)
        } else {
            equalizerNode.bypass = true
            engine.connect(playerNode, to: engine.mainMixerNode, format: format)
        }
        updateLiveAnalysisTap()
    }

    /// A flat EQ should be acoustically identical to a direct route. Keeping
    /// the unit connected makes later slider changes cheap, while bypassing it
    /// lets Core Audio skip ten inactive filters during ordinary playback.
    private var hasEffectiveEqualizerCorrection: Bool {
        guard equalizer.isEnabled else { return false }
        if abs(equalizer.preamp) >= 0.001 { return true }
        return equalizer.bands.contains { abs($0) >= 0.001 }
    }

    /// Changing a graph connection requires stopping the engine. Preserve the
    /// exact source frame and immediately reschedule it, keeping an EQ toggle a
    /// short, deterministic transition instead of continuous DSP overhead.
    private func reconfigureAudioGraphForEqualizerState() {
        guard let file = sourceFile else { return }
        let wasPlaying = playerNode.isPlaying
        let resumeFrame = scheduledStartFrame + (wasPlaying ? currentPlayedFrames() : 0)
        playbackGeneration += 1
        playerNode.stop()
        engine.stop()
        resetAudioEnginePreservingOutputDevice()
        connectAudioGraph(for: file.processingFormat)
        engine.prepare()
        do {
            try engine.start()
            scheduledStartFrame = resumeFrame
            if wasPlaying { start(at: resumeFrame) }
        } catch {
            reportPlaybackError(for: scopedURL, title: "AUDIO ENGINE ERROR")
        }
    }

    private var needsLiveAnalysis: Bool {
        milkDropVisualizationEnabled
            || (isInterfaceVisible
                && mainVisualizationEnabled)
            || (equalizer.isEnabled && equalizer.isAdaptiveEnabled)
    }

    private var liveAnalysisInterval: TimeInterval {
        if milkDropVisualizationEnabled { return 1.0 / 30.0 }
        if isInterfaceVisible, mainVisualizationEnabled {
            return visualAnalysisInterval
        }
        if equalizer.isEnabled, equalizer.isAdaptiveEnabled {
            return adaptiveAnalysisInterval
        }
        return 1.0
    }

    /// Tapping a node invokes code on the real-time audio render thread. Do not
    /// leave a no-op tap installed when neither the analyser nor AUTO EQ needs
    /// PCM data. The mixer is downstream from the optional EQ node, so it also
    /// works when the EQ is removed from the playback route.
    private func updateLiveAnalysisTap() {
        if streamingPlayer != nil {
            updateStreamingAnalysisTap()
            return
        }
        // The decoder exists while HTTP headers and the source format are
        // still loading. Do not tap the previous graph during that interval.
        let shouldInstall = (sourceFile != nil || decodedHTTPFormat != nil) && needsLiveAnalysis
        guard shouldInstall != isLiveAnalysisTapInstalled else { return }
        engine.mainMixerNode.removeTap(onBus: 0)
        isLiveAnalysisTapInstalled = false
        guard shouldInstall else { return }
        resetLiveAnalysisSamples()
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: self.visualAnalysisBufferSize, format: nil) { [weak self] buffer, _ in
            guard let self,
                  let channels = buffer.floatChannelData else { return }
            let count = min(Int(buffer.frameLength), self.liveAnalysisMixScratch.count)
            guard count > 0 else { return }
            let sourceOffset = max(0, Int(buffer.frameLength) - count)
            // Audio rendering must never wait for the utility FFT queue. If a
            // snapshot is being copied, dropping this cosmetic slice is safer
            // than risking an audible output underrun.
            guard self.analysisSamplesLock.try() else { return }
            let channelCount = Int(buffer.format.channelCount)
            if channelCount == 1 {
                self.liveAnalysisMixScratch.withUnsafeMutableBufferPointer {
                    $0.baseAddress!.update(from: channels[0].advanced(by: sourceOffset), count: count)
                }
            } else {
                self.liveAnalysisMixScratch.withUnsafeMutableBufferPointer { destination in
                    let output = destination.baseAddress!
                    output.update(from: channels[0].advanced(by: sourceOffset), count: count)
                    for channel in 1..<channelCount {
                        vDSP_vadd(output, 1, channels[channel].advanced(by: sourceOffset), 1,
                                  output, 1, vDSP_Length(count))
                    }
                    var scale = Float(1) / Float(channelCount)
                    vDSP_vsmul(output, 1, &scale, output, 1, vDSP_Length(count))
                }
            }
            self.appendLiveAnalysisSamplesLocked(count: count, sampleRate: buffer.format.sampleRate)
            let shouldRequestSpectrum = self.requestsSpectrumOnNextBuffer
                && self.liveAnalysisSampleCount >= self.visualFFTSize
            if shouldRequestSpectrum { self.requestsSpectrumOnNextBuffer = false }
            self.analysisSamplesLock.unlock()
            if shouldRequestSpectrum {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isPlaying, self.needsLiveAnalysis,
                          !self.isVisualUpdatesSuspended else { return }
                    self.updateSpectrum(
                        includesWaveform: self.needsWaveformSamples,
                        allowsAdaptiveAnalysis: false
                    )
                }
            }
        }
        isLiveAnalysisTapInstalled = true
    }

    /// Caller must own `analysisSamplesLock`. Samples in the scratch buffer
    /// are appended in chronological order without allocating on the audio
    /// render thread.
    private func appendLiveAnalysisSamplesLocked(count: Int, sampleRate: Double) {
        let capacity = liveAnalysisSamples.count
        guard count > 0, capacity > 0 else { return }
        let firstCount = min(count, capacity - liveAnalysisWriteIndex)
        liveAnalysisSamples.withUnsafeMutableBufferPointer { destination in
            liveAnalysisMixScratch.withUnsafeBufferPointer { source in
                destination.baseAddress!.advanced(by: liveAnalysisWriteIndex)
                    .update(from: source.baseAddress!, count: firstCount)
                let remaining = count - firstCount
                if remaining > 0 {
                    destination.baseAddress!.update(
                        from: source.baseAddress!.advanced(by: firstCount),
                        count: remaining
                    )
                }
            }
        }
        liveAnalysisWriteIndex = (liveAnalysisWriteIndex + count) % capacity
        liveAnalysisSampleCount = min(capacity, liveAnalysisSampleCount + count)
        liveAnalysisSampleRate = sampleRate
        liveAnalysisGeneration &+= 1
    }

    private func resetLiveAnalysisSamples() {
        analysisSamplesLock.lock()
        liveAnalysisWriteIndex = 0
        liveAnalysisSampleCount = 0
        liveAnalysisSampleRate = 0
        requestsSpectrumOnNextBuffer = false
        analysisSamplesLock.unlock()
    }

    private func requestSpectrumFromNextPCMBuffer() {
        guard needsLiveAnalysis else { return }
        analysisSamplesLock.lock()
        requestsSpectrumOnNextBuffer = true
        analysisSamplesLock.unlock()
    }

    /// AVPlayer is used for network volumes so opening them cannot block the
    /// UI. Its decoded audio bypasses `engine.mainMixerNode`, therefore the
    /// visualizer must receive PCM through an `MTAudioProcessingTap` attached
    /// to the player's item.  Do not keep that tap active while it has no
    /// visual or adaptive-EQ consumer: its callback runs on the audio thread.
    private func updateStreamingAnalysisTap() {
        // The same tap supplies visualization PCM and applies URL EQ. It must
        // remain installed for audible EQ correction even when every visual
        // surface and AUTO analysis are hidden.
        let shouldInstall = streamingPlayer != nil
            && streamingAudioTrack != nil
            && (needsLiveAnalysis || hasEffectiveEqualizerCorrection)
        guard shouldInstall != isStreamingAnalysisTapInstalled else { return }
        guard let item = streamingPlayer?.currentItem else {
            isStreamingAnalysisTapInstalled = false
            return
        }
        if shouldInstall { resetLiveAnalysisSamples() }
        item.audioMix = shouldInstall
            ? streamingAudioTrack.flatMap { streamingAudioMix(for: $0) }
            : nil
        isStreamingAnalysisTapInstalled = shouldInstall && item.audioMix != nil
    }

    /// PlaylistManager owns selection; the audio engine only opens the chosen URL.
    func open(_ requestedURL: URL, bookmarkData: Data? = nil, displayTitle: String? = nil, range: AudioPlaybackRange? = nil, metadata: DLNATrackMetadata = DLNATrackMetadata()) {
        cancelStopFadeout()
        let url: URL
        if let bookmarkData {
            var isStale = false
            if let resolvedURL = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                url = resolvedURL
            } else {
                // Invalid persistent access must not suppress the original
                // URL. Unsandboxed Debug builds can still read it directly;
                // sandboxed builds will report a real access failure from the
                // normal AVAudioFile/AVPlayer opening path below.
                url = requestedURL
            }
        } else {
            url = requestedURL
        }
        let playlistTitle = displayTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let playlistTitle, !playlistTitle.isEmpty {
            preferredDisplayTitle = playlistTitle
        } else {
            preferredDisplayTitle = url.deletingPathExtension().lastPathComponent.uppercased()
        }
        fileOpenGeneration &+= 1
        let generation = fileOpenGeneration
        stopDLNA()
        dlnaBookmark = bookmarkData
        dlnaMetadata = metadata
        httpPlaybackURL = nil
        openedHTTPProxy = nil
        stopDecodedHTTPPlayback()
        stopStreamingPlayback()
        // Commit the track switch before touching the new URL. Apart from
        // making the Playlist highlight immediate, this lets the progressive
        // fallback start even when the previous AVAudioFile is still present.
        playbackGeneration &+= 1
        playerNode.stop()
        timer?.invalidate(); timer = nil
        sourceFile = nil
        sourceFrameRange = nil
        playbackRange = url.isFileURL ? range : nil
        if hasSecurityScope { scopedURL?.stopAccessingSecurityScopedResource() }
        scopedURL = nil; hasSecurityScope = false
        isPlaying = false; isPaused = false
        hasPlaybackError = false
        sourceStatus = isHTTPURL(url) ? "CONNECTING" : ""
        streamBufferPercent = nil
        title = "OPENING…"
        duration = 0
        position = 0
        pendingSeekPosition = nil
        scheduledStartFrame = 0
        bitrateKbps = nil
        sampleRateKHz = nil
        channelCount = 0
        visualization.spectrumFrame = .empty
        visualization.milkDropSpectrumLevels = Array(repeating: 0, count: 16)
        visualization.waveformSamples = Array(repeating: 0, count: 76)
        resetSpectrumAnimation()
        if isHTTPURL(url) {
            publishBitrate(nil, for: url)
            onStreamFormatUpdated?(url, nil, 0)
        }
        if let playbackRange {
            guard playbackRange.start.isFinite, playbackRange.start >= 0,
                  playbackRange.end.map({ $0.isFinite && $0 > playbackRange.start }) ?? true else {
                reportPlaybackError(for: url, title: "INVALID AUDIO RANGE")
                return
            }
        }
        let openingRange = playbackRange
        if let rendererID = dlnaDevices.selectedID {
            openDLNA(url, range: openingRange, rendererID: rendererID, generation: generation)
            return
        }
        if isHTTPURL(url) {
            startDecodedHTTPStream(for: url, generation: generation)
            return
        }
        if streamingPreferredVolumeRoots.contains(streamingVolumeRoot(for: url)) {
            startStreamingFallback(for: url, generation: generation)
            return
        }
        fileOpenQueue.async { [weak self] in
            // Security-scoped and remote-volume access may synchronously
            // contact a file provider. It must never delay painting the newly
            // active Playlist row on the main run loop.
            let obtainedSecurityScope = url.startAccessingSecurityScopedResource()
            // Do this filesystem query on the opening queue as well.  An SMB
            // or other network volume is not a candidate for AVAudioFile:
            // even when constructed off-main, later graph setup can force a
            // synchronous index/read on the event loop. AVPlayer buffers it
            // asynchronously and keeps all macAmp windows responsive.
            let isNetworkVolume = (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == false
            if isNetworkVolume {
                DispatchQueue.main.async { [weak self] in
                    if obtainedSecurityScope { url.stopAccessingSecurityScopedResource() }
                    guard let self, generation == self.fileOpenGeneration else { return }
                    self.startStreamingFallback(for: url, generation: generation)
                }
                return
            }
            let result = Result {
                let file = try AVAudioFile(forReading: url)
                let frames = try openingRange.map { try Self.resolveFrameRange($0, file: file) }
                return (file: file, frames: frames)
            }
            DispatchQueue.main.async { [self] in
                guard let self else {
                    if obtainedSecurityScope { url.stopAccessingSecurityScopedResource() }
                    return
                }
                guard generation == self.fileOpenGeneration else {
                    if obtainedSecurityScope { url.stopAccessingSecurityScopedResource() }
                    return
                }
                // The streaming fallback already accepted this source. Do not
                // replace an audible, buffered track with a late AVAudioFile.
                guard self.streamingOpenGeneration != generation else {
                    if obtainedSecurityScope { url.stopAccessingSecurityScopedResource() }
                    return
                }
                guard case let .success(opened) = result else {
                    self.reportPlaybackError(for: url, title: "UNSUPPORTED AUDIO FILE")
                    if obtainedSecurityScope { url.stopAccessingSecurityScopedResource() }
                    return
                }
                let file = opened.file
                // AVAudioPlayerNode's segment count is UInt32. Very long CUE
                // ranges use AVPlayer rather than overflowing that count.
                if let frames = opened.frames, frames.upperBound - frames.lowerBound > Int64(UInt32.max) {
                    if obtainedSecurityScope { url.stopAccessingSecurityScopedResource() }
                    self.startStreamingFallback(for: url, generation: generation)
                    return
                }
                if self.hasSecurityScope { self.scopedURL?.stopAccessingSecurityScopedResource() }
                do {
            self.playerNode.stop()
            // A file may use another format/sample rate. Reset the live graph
            // before reconnecting it so a previous scheduled segment cannot keep
            // the engine in a reconfiguration state after a second Open.
            self.engine.stop()
            self.resetAudioEnginePreservingOutputDevice()
            self.engine.disconnectNodeOutput(self.playerNode)
            self.engine.disconnectNodeOutput(self.equalizerNode)
            self.sourceFile = file
            self.sourceFrameRange = opened.frames
            if let frames = opened.frames {
                self.duration = Double(frames.upperBound - frames.lowerBound) / file.processingFormat.sampleRate
            }
            self.connectAudioGraph(for: file.processingFormat)
            self.engine.prepare()
            try self.engine.start()
            self.scopedURL = url
            self.hasSecurityScope = obtainedSecurityScope
            self.position = 0
            self.scheduledStartFrame = opened.frames?.lowerBound ?? 0
            self.title = self.preferredDisplayTitle
            // Reading AVAudioFile.length can make AVFoundation scan a large
            // VBR file end-to-end, particularly on a network volume. Start
            // decoding first; duration remains unknown until it can be read
            // without holding up the initial playback path.
            self.sampleRateKHz = Int((file.processingFormat.sampleRate / 1_000).rounded())
            self.channelCount = Int(file.processingFormat.channelCount)
            self.smoothedBandEnergy = Array(repeating: -60, count: 10)
            self.hasAdaptiveAnalysisHistory = false
            self.start()
            self.loadFormatDetails(for: url, file: file, generation: generation)
                } catch {
                    self.sourceFile = nil
                    self.reportPlaybackError(for: url, title: "UNSUPPORTED AUDIO FILE")
                    if obtainedSecurityScope { url.stopAccessingSecurityScopedResource() }
                }
            }
        }
        // Give AVAudioFile a brief chance for normal local files. If it is
        // still opening, let AVPlayer buffer progressively instead of keeping
        // the UI in OPENING… behind a potentially unbounded index operation.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in
            self?.startStreamingFallback(for: url, generation: generation)
        }
    }

    /// Metadata scanning may finish after playback has already started. This
    /// keeps the main ticker synchronized with the live playlist row without
    /// replacing OPENING or an error message prematurely.
    func updateDisplayTitle(_ value: String) {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        preferredDisplayTitle = normalized
        guard title != "OPENING…", !hasPlaybackError, currentURL != nil else { return }
        title = normalized
    }

    private func startStreamingFallback(for url: URL, generation: Int) {
        // AVPlayer does not use our URLSession proxy configuration. Keep this
        // fallback for files; HTTP audio, metadata and analyzer PCM must all
        // originate from the same explicitly configured decoder connection.
        guard !isHTTPURL(url) else {
            reportPlaybackError(for: url, title: "UNSUPPORTED URL FORMAT")
            return
        }
        guard generation == fileOpenGeneration, sourceFile == nil,
              streamingPlayer == nil, streamingOpenGeneration == nil else { return }
        streamingPreferredVolumeRoots.insert(streamingVolumeRoot(for: url))
        // AVPlayerItem(url:) can synchronously ask a file provider for header
        // data. Reserve this generation first, then construct it away from the
        // event loop so a second network click cannot freeze all windows.
        streamingOpenGeneration = generation
        streamingHasReportedReady = false
        fileOpenQueue.async { [weak self] in
            let obtainedSecurityScope = url.startAccessingSecurityScopedResource()
            let asset = AVURLAsset(url: url)
            // Track discovery can contact a file provider. It belongs on the
            // opening queue alongside AVPlayerItem construction, never in the
            // ready-to-play callback on the main run loop.
            let audioTrack = asset.tracks(withMediaType: .audio).first
            let bitrateKbps = audioTrack.map(\.estimatedDataRate).flatMap {
                $0 > 0 ? Int(($0 / 1_000).rounded()) : nil
            }
            let item = AVPlayerItem(asset: asset)
            let metadataOutput = AVPlayerItemMetadataOutput(identifiers: nil)
            metadataOutput.setDelegate(self, queue: .main)
            item.add(metadataOutput)
            DispatchQueue.main.async {
                guard let self, self.fileOpenGeneration == generation,
                      self.streamingOpenGeneration == generation else {
                    if obtainedSecurityScope { url.stopAccessingSecurityScopedResource() }
                    return
                }
                let player = AVPlayer(playerItem: item)
                player.volume = Float(self.volume)
                player.audioOutputDeviceUniqueID = self.outputDeviceManager.playbackDeviceUID
                self.streamingPlayer = player
                self.streamingAudioTrack = audioTrack
                self.streamingMetadataOutput = metadataOutput
                if let bitrateKbps { self.publishBitrate(bitrateKbps, for: url) }
                self.scopedURL = url
                self.hasSecurityScope = obtainedSecurityScope
                self.updateLiveAnalysisTap()
                self.streamingEndObserver = NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
                ) { [weak self] _ in
                    guard let self, self.fileOpenGeneration == generation,
                          self.streamingOpenGeneration == generation, !self.streamingDidFinish else { return }
                    self.streamingDidFinish = true
                    self.isPlaying = false
                    self.isPaused = false
                    self.position = self.duration
                    self.onTrackFinished?()
                }
                self.streamingStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                    DispatchQueue.main.async {
                        guard let self, self.fileOpenGeneration == generation,
                              self.streamingOpenGeneration == generation else { return }
                        guard item.status == .readyToPlay else {
                            if item.status == .failed {
                                self.stopStreamingPlayback()
                                if self.hasSecurityScope { self.scopedURL?.stopAccessingSecurityScopedResource() }
                                self.scopedURL = nil; self.hasSecurityScope = false
                                self.reportPlaybackError(for: url, title: "SOURCE UNAVAILABLE")
                            }
                            return
                        }
                        guard !self.streamingHasReportedReady, !self.streamingIsPreparingRange else { return }
                        let fullDuration = item.duration.seconds
                        if let range = self.playbackRange, fullDuration.isFinite, fullDuration > 0,
                           range.start >= fullDuration {
                            self.stopStreamingPlayback()
                            self.reportPlaybackError(for: url, title: "INVALID AUDIO RANGE")
                            return
                        }
                        self.streamingIsPreparingRange = true
                        self.playerNode.stop()
                        self.timer?.invalidate(); self.timer = nil
                        self.duration = self.relativeDuration(fullDuration)
                        if let range = self.playbackRange {
                            let end = fullDuration.isFinite && fullDuration > 0
                                ? min(range.end ?? fullDuration, fullDuration) : range.end
                            if let end { item.forwardPlaybackEndTime = CMTime(seconds: end, preferredTimescale: 600) }
                        }
                        self.position = 0
                        self.title = self.preferredDisplayTitle
                        self.sourceStatus = ""
                        // Remote assets frequently expose no tracks while the
                        // AVPlayerItem is being constructed. Resolve the item
                        // track after it becomes ready, then attach the tap.
                        self.streamingAudioTrack = item.tracks
                            .compactMap(\.assetTrack)
                            .first(where: { $0.mediaType == .audio }) ?? self.streamingAudioTrack
                        self.loadStreamingFormatDetails(asset: item.asset, track: self.streamingAudioTrack,
                                                        for: url, generation: generation)
                        self.updateStreamingAnalysisTap()
                        let beginPlayback: (Bool) -> Void = { [weak self, weak player] finished in
                            DispatchQueue.main.async {
                                guard let self, let player,
                                      self.fileOpenGeneration == generation,
                                      self.streamingPlayer === player else { return }
                                guard finished else {
                                    self.stopStreamingPlayback()
                                    self.reportPlaybackError(for: url, title: "SOURCE UNAVAILABLE")
                                    return
                                }
                                self.streamingIsPreparingRange = false
                                self.streamingHasReportedReady = true
                                if !self.isPaused {
                                    player.play()
                                    self.isPlaying = true
                                }
                                self.installStreamingTimeObserver(on: player)
                                self.requestSpectrumFromNextPCMBuffer()
                                self.onPlaybackReady?(url)
                            }
                        }
                        if let range = self.playbackRange {
                            player.seek(to: CMTime(seconds: range.start, preferredTimescale: 600),
                                        toleranceBefore: .zero, toleranceAfter: .zero,
                                        completionHandler: beginPlayback)
                        } else {
                            beginPlayback(true)
                        }
                    }
                }
            }
        }
    }

    private func startDecodedHTTPStream(for url: URL, generation: Int) {
        guard generation == fileOpenGeneration, decodedHTTPStream == nil else { return }
        let proxy = networkPreferences.snapshot
        httpPlaybackURL = url
        openedHTTPProxy = proxy
        guard let decoder = try? HTTPAudioStreamDecoder(
            url: url,
            proxy: proxy
        ) else {
            reportPlaybackError(for: url, title: "INVALID PROXY")
            return
        }
        streamingOpenGeneration = generation
        decodedHTTPStream = decoder
        decoder.onReady = { [weak self, weak decoder] format, bitrate in
            guard let self, let decoder, self.decodedHTTPStream === decoder,
                  self.fileOpenGeneration == generation else { return }
            do {
                self.playerNode.stop()
                self.engine.stop()
                self.resetAudioEnginePreservingOutputDevice()
                self.engine.disconnectNodeOutput(self.playerNode)
                self.engine.disconnectNodeOutput(self.equalizerNode)
                self.decodedHTTPFormat = format
                self.connectAudioGraph(for: format, forceEqualizerNode: true)
                self.engine.prepare()
                try self.engine.start()
                self.scopedURL = url
                self.position = 0
                self.scheduledStartFrame = 0
                self.sampleRateKHz = Int((format.sampleRate / 1_000).rounded())
                self.channelCount = Int(format.channelCount)
                self.onStreamFormatUpdated?(url, format.sampleRate, self.channelCount)
                if let bitrate { self.publishBitrate(bitrate, for: url) }
                self.sourceStatus = "BUFFERING"
                self.title = self.preferredDisplayTitle
                self.smoothedBandEnergy = Array(repeating: -60, count: 10)
                self.hasAdaptiveAnalysisHistory = false
                self.updateLiveAnalysisTap()
                self.requestSpectrumFromNextPCMBuffer()
            } catch {
                self.failDecodedHTTPStream(url: url, generation: generation, error: error)
            }
        }
        decoder.onBitrate = { [weak self, weak decoder] bitrate in
            guard let self, let decoder, self.decodedHTTPStream === decoder,
                  self.fileOpenGeneration == generation else { return }
            self.publishBitrate(bitrate, for: url)
        }
        decoder.onBuffer = { [weak self, weak decoder] buffer in
            guard let self, let decoder, self.decodedHTTPStream === decoder,
                  self.fileOpenGeneration == generation else { return }
            self.playerNode.scheduleBuffer(buffer)
            if self.decodedHasStarted {
                if !self.isPaused, !self.playerNode.isPlaying {
                    var playError: NSError?
                    if !MacAmpPlayAudioPlayerNode(self.playerNode, &playError) {
                        self.failDecodedHTTPStream(url: url, generation: generation)
                    }
                }
                return
            }
            // URLSession and AudioConverter already buffer compressed input.
            // Waiting for an additional arbitrary PCM threshold here can
            // deadlock startup when AVAudioPlayerNode applies backpressure to
            // scheduled buffers. Start as soon as the first decoded block is
            // available; the underrun branch above resumes the node safely.
            var playError: NSError?
            guard MacAmpPlayAudioPlayerNode(self.playerNode, &playError) else {
                self.failDecodedHTTPStream(url: url, generation: generation)
                return
            }
            self.decodedHasStarted = true
            self.hasPlaybackError = false
            self.sourceStatus = ""
            self.isPlaying = true
            self.isPaused = false
            self.startTimer()
            self.onPlaybackReady?(url)
        }
        decoder.onMetadata = { [weak self, weak decoder] title in
            guard let self, let decoder, self.decodedHTTPStream === decoder else { return }
            self.onStreamMetadata?(url, title)
        }
        decoder.onFailure = { [weak self, weak decoder] error in
            guard let self, let decoder, self.decodedHTTPStream === decoder,
                  self.fileOpenGeneration == generation else { return }
            self.failDecodedHTTPStream(url: url, generation: generation, error: error)
        }
        decoder.start()
    }

    private func failDecodedHTTPStream(url: URL, generation: Int, error: Error? = nil) {
        guard generation == fileOpenGeneration else { return }
        let mode = openedHTTPProxy?.mode.rawValue ?? "unknown"
        let failure = error.map { String(describing: $0) } ?? "Audio engine could not start playback"
        networkLogger.error("HTTP audio failed; generation=\(generation); proxy mode=\(mode, privacy: .public); error=\(failure, privacy: .private)")
        stopDecodedHTTPPlayback()
        isPlaying = false
        isPaused = false
        reportPlaybackError(for: url, title: "SOURCE UNAVAILABLE")
    }

    private func stopDecodedHTTPPlayback() {
        decodedHTTPStream?.cancel()
        decodedHTTPStream = nil
        decodedHTTPFormat = nil
        decodedHasStarted = false
        if streamingPlayer == nil { streamingOpenGeneration = nil }
        playerNode.stop()
        timer?.invalidate(); timer = nil
        engine.mainMixerNode.removeTap(onBus: 0)
        isLiveAnalysisTapInstalled = false
        engine.pause()
        sourceStatus = ""
    }

    private func installStreamingTimeObserver(on player: AVPlayer) {
        // Until the initial CUE seek completes, rate == 0 means opening,
        // rather than a user pause. Do not let that observer suppress start.
        guard streamingHasReportedReady else { return }
        if let streamingTimeObserver { player.removeTimeObserver(streamingTimeObserver) }
        streamingTimeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: liveAnalysisInterval, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            guard let self, self.streamingPlayer === player else { return }
            guard !self.isVisualUpdatesSuspended else { return }
            let now = Date()
            if now.timeIntervalSince(self.lastPublishedPosition) >= self.positionPublishInterval {
                self.position = self.relativePosition(time.seconds)
                self.lastPublishedPosition = now
            }
            let playerIsPlaying = player.rate > 0
            if self.isPlaying != playerIsPlaying { self.isPlaying = playerIsPlaying }
            if self.isPaused == playerIsPlaying { self.isPaused = !playerIsPlaying }
            if playerIsPlaying, self.needsLiveAnalysis {
                self.updateSpectrum(includesWaveform: self.needsWaveformSamples)
            }
        }
    }

    private func isHTTPURL(_ url: URL?) -> Bool {
        guard let scheme = url?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    private func stopStreamingPlayback() {
        if let streamingEndObserver { NotificationCenter.default.removeObserver(streamingEndObserver) }
        streamingEndObserver = nil
        if let streamingTimeObserver { streamingPlayer?.removeTimeObserver(streamingTimeObserver) }
        streamingTimeObserver = nil
        streamingStatusObservation?.invalidate(); streamingStatusObservation = nil
        streamingPlayer?.pause(); streamingPlayer = nil
        streamingAudioTrack = nil
        streamingMetadataOutput = nil
        isStreamingAnalysisTapInstalled = false
        streamingOpenGeneration = nil
        streamingHasReportedReady = false
        streamingIsPreparingRange = false
        streamingDidFinish = false
        sourceStatus = ""
        streamBufferPercent = nil
    }

    private func streamingAudioMix(for track: AVAssetTrack) -> AVAudioMix? {
        let context = StreamingAudioTapContext(controller: self)
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passRetained(context).toOpaque(),
            init: streamingTapInit,
            finalize: streamingTapFinalize,
            prepare: streamingTapPrepare,
            unprepare: nil,
            process: streamingTapProcess
        )
        var tap: MTAudioProcessingTap?
        guard MTAudioProcessingTapCreate(
            kCFAllocatorDefault,
            &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects,
            &tap
        ) == noErr, let tap else {
            Unmanaged.passUnretained(context).release()
            return nil
        }
        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        return mix
    }

    func metadataOutput(
        _ output: AVPlayerItemMetadataOutput,
        didOutputTimedMetadataGroups groups: [AVTimedMetadataGroup],
        from track: AVPlayerItemTrack?
    ) {
        guard output === streamingMetadataOutput,
              let url = scopedURL,
              let title = streamMetadataTitle(from: groups) else { return }
        onStreamMetadata?(url, title)
    }

    private func streamMetadataTitle(from groups: [AVTimedMetadataGroup]) -> String? {
        let items = groups.flatMap(\.items)
        for item in items {
            guard let value = item.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { continue }
            let key = (item.key as? String)?.lowercased() ?? ""
            let identifier = item.identifier?.rawValue.lowercased() ?? ""
            let isTitle = item.commonKey == .commonKeyTitle
                || key.contains("streamtitle")
                || identifier.contains("streamtitle")
                || key == "title"
                || identifier.hasSuffix("/title")
            if isTitle { return value }
        }
        return nil
    }

    /// Called on AVPlayer's real-time audio thread. It only retains the newest
    /// small PCM slice; FFT work remains on the existing utility queue.
    fileprivate func captureStreamingAnalysisSamples(
        from bufferList: UnsafeMutablePointer<AudioBufferList>,
        frameCount: Int,
        format: AudioStreamBasicDescription
    ) {
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        guard frameCount > 0,
              format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBitsPerChannel == 32 else { return }
        let sampleCount = min(frameCount, liveAnalysisMixScratch.count)
        let sourceOffset = frameCount - sampleCount
        let isInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        // MTAudioProcessingTap also runs on a real-time audio thread. Missing
        // one visual slice is preferable to blocking playback behind the FFT
        // snapshot reader.
        guard analysisSamplesLock.try() else { return }
        liveAnalysisMixScratch.withUnsafeMutableBufferPointer { destination in
            let output = destination.baseAddress!
            vDSP_vclr(output, 1, vDSP_Length(sampleCount))
            var channelCount = 0
            if isInterleaved, let buffer = buffers.first, let data = buffer.mData {
                let channels = max(1, Int(buffer.mNumberChannels))
                let samples = data.assumingMemoryBound(to: Float.self)
                for channel in 0..<channels {
                    for frame in 0..<sampleCount {
                        output[frame] += samples[(sourceOffset + frame) * channels + channel]
                    }
                }
                channelCount = channels
            } else {
                for buffer in buffers {
                    guard let data = buffer.mData else { continue }
                    let channels = max(1, Int(buffer.mNumberChannels))
                    let samples = data.assumingMemoryBound(to: Float.self)
                    for channel in 0..<channels {
                        for frame in 0..<sampleCount {
                            output[frame] += samples[(sourceOffset + frame) * channels + channel]
                        }
                    }
                    channelCount += channels
                }
            }
            if channelCount > 1 {
                var scale = Float(1) / Float(channelCount)
                vDSP_vsmul(output, 1, &scale, output, 1, vDSP_Length(sampleCount))
            }
        }
        appendLiveAnalysisSamplesLocked(count: sampleCount, sampleRate: format.mSampleRate)
        let shouldRequestSpectrum = requestsSpectrumOnNextBuffer
            && liveAnalysisSampleCount >= visualFFTSize
        if shouldRequestSpectrum { requestsSpectrumOnNextBuffer = false }
        analysisSamplesLock.unlock()
        if shouldRequestSpectrum {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isPlaying, self.needsLiveAnalysis,
                      !self.isVisualUpdatesSuspended else { return }
                self.updateSpectrum(
                    includesWaveform: self.needsWaveformSamples,
                    allowsAdaptiveAnalysis: false
                )
            }
        }
    }

    fileprivate var needsStreamingAnalysisSamples: Bool { needsLiveAnalysis }

    fileprivate func currentStreamingEqualizerSettings() -> StreamingEqualizerSettings {
        streamingEqualizerSettingsLock.lock()
        let settings = streamingEqualizerSettings
        streamingEqualizerSettingsLock.unlock()
        return settings
    }

    /// Network shares mounted by Finder normally live at /Volumes/<share>.
    /// For other layouts, the parent directory remains a conservative session
    /// key and never changes the playback path for unrelated locations.
    private func streamingVolumeRoot(for url: URL) -> String {
        let components = url.pathComponents
        if components.count >= 3, components[1] == "Volumes" { return "/Volumes/\(components[2])" }
        return url.deletingLastPathComponent().path
    }

    private static func resolveFrameRange(_ range: AudioPlaybackRange, file: AVAudioFile) throws -> Range<AVAudioFramePosition> {
        let sampleRate = file.processingFormat.sampleRate
        let length = file.length
        guard sampleRate.isFinite, sampleRate > 0, length > 0 else { throw CocoaError(.fileReadCorruptFile) }
        func frame(_ seconds: TimeInterval) -> AVAudioFramePosition {
            if seconds >= Double(length) / sampleRate { return length }
            return AVAudioFramePosition((seconds * sampleRate).rounded(.down))
        }
        let start = frame(range.start)
        let end = range.end.map(frame) ?? length
        guard start < end else { throw CocoaError(.fileReadCorruptFile) }
        return start..<end
    }

    private func relativeDuration(_ fileDuration: TimeInterval) -> TimeInterval {
        let knownDuration = fileDuration.isFinite && fileDuration > 0 ? fileDuration : nil
        guard let range = playbackRange else { return knownDuration ?? 0 }
        let end = knownDuration.map { min(range.end ?? $0, $0) } ?? range.end ?? range.start
        return max(0, end - range.start)
    }

    private func relativePosition(_ sourcePosition: TimeInterval) -> TimeInterval {
        guard sourcePosition.isFinite else { return 0 }
        let value = max(0, sourcePosition - (playbackRange?.start ?? 0))
        return duration > 0 ? min(duration, value) : value
    }

    private func start(at requestedFrame: AVAudioFramePosition? = nil) {
        guard let file = sourceFile else { return }
        playbackGeneration += 1
        let generation = playbackGeneration
        playerNode.stop()
        let completion: AVAudioPlayerNodeCompletionCallbackType = .dataPlayedBack
        let finished: AVAudioPlayerNodeCompletionHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.playbackGeneration == generation else { return }
                self.timer?.invalidate(); self.timer = nil
                self.position = self.duration
                self.pendingSeekPosition = nil
                self.isPlaying = false; self.isPaused = false
                self.onTrackFinished?()
            }
        }
        if requestedFrame != nil || sourceFrameRange != nil {
            // CUE bounds were resolved off-main. Ordinary seeks retain their
            // existing file-length clamp; scheduling never crosses the CUE end.
            let lower = sourceFrameRange?.lowerBound ?? 0
            let upper = sourceFrameRange?.upperBound ?? file.length
            let frame = min(max(lower, requestedFrame ?? lower), upper)
            guard frame < upper else { finished(.dataPlayedBack); return }
            guard let frameCount = AVAudioFrameCount(exactly: upper - frame) else {
                reportPlaybackError(for: scopedURL, title: "AUDIO SEGMENT TOO LONG")
                return
            }
            scheduledStartFrame = frame
            playerNode.scheduleSegment(file, startingFrame: frame,
                                       frameCount: frameCount,
                                       at: nil, completionCallbackType: completion,
                                       completionHandler: finished)
        } else {
            scheduledStartFrame = 0
            // scheduleFile streams frames as the render thread needs them and
            // does not require a costly full-file length scan before playing.
            playerNode.scheduleFile(file, at: nil, completionCallbackType: completion,
                                    completionHandler: finished)
        }
        updateLiveAnalysisTap()
        do { if !engine.isRunning { try engine.start() } } catch {
            reportPlaybackError(for: scopedURL, title: "AUDIO ENGINE ERROR")
            return
        }
        guard engine.isRunning else {
            reportPlaybackError(for: scopedURL, title: "AUDIO ENGINE ERROR")
            return
        }
        requestSpectrumFromNextPCMBuffer()
        var playError: NSError?
        guard MacAmpPlayAudioPlayerNode(playerNode, &playError) else {
            playerNode.stop()
            engine.stop()
            engine.reset()
            timer?.invalidate()
            timer = nil
            isPlaying = false
            isPaused = false
            reportPlaybackError(for: scopedURL, title: "AUDIO ENGINE ERROR")
            return
        }
        hasPlaybackError = false
        title = preferredDisplayTitle
        isPlaying = true
        isPaused = false
        if let scopedURL { onPlaybackReady?(scopedURL) }
        startTimer()
    }

    private func reportPlaybackError(for url: URL?, title: String) {
        hasPlaybackError = true
        self.title = title
        if let url { onPlaybackError?(url) }
    }

    private func currentPlayedFrames() -> AVAudioFramePosition {
        guard let renderTime = playerNode.lastRenderTime,
              let playerTime = playerNode.playerTime(forNodeTime: renderTime) else { return 0 }
        return playerTime.sampleTime
    }

    private func startTimer() {
        timer?.invalidate()
        let interval = liveAnalysisInterval
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            let sampleRate: Double
            if let file = self.sourceFile { sampleRate = file.processingFormat.sampleRate }
            else if let format = self.decodedHTTPFormat { sampleRate = format.sampleRate }
            else { return }
            guard !self.isVisualUpdatesSuspended else { return }
            let startFrame = self.sourceFrameRange?.lowerBound ?? 0
            let rawPosition = max(0, Double(self.scheduledStartFrame + self.currentPlayedFrames() - startFrame) / sampleRate)
            let currentPosition = self.duration > 0 ? min(self.duration, rawPosition) : rawPosition
            // The time digits and progress thumb cannot display sub-quarter-
            // second changes.  Publishing them at the analyser cadence makes
            // the entire SwiftUI hierarchy redraw needlessly.
            if Date().timeIntervalSince(self.lastPublishedPosition) >= self.positionPublishInterval || currentPosition >= self.duration {
                self.position = currentPosition
                self.pendingSeekPosition = nil
                self.lastPublishedPosition = Date()
            }
            let nodeIsPlaying = self.playerNode.isPlaying
            if self.isPlaying != nodeIsPlaying { self.isPlaying = nodeIsPlaying }
            if nodeIsPlaying, self.needsLiveAnalysis {
                self.updateSpectrum(includesWaveform: self.needsWaveformSamples)
            }
        }
    }

    private func loadFormatDetails(for url: URL, file: AVAudioFile, generation: Int) {
        let sampleRate = Int((file.processingFormat.sampleRate / 1_000).rounded())
        let channels = Int(file.processingFormat.channelCount)
        formatDetailsQueue.async { [weak self] in
            // AVAudioFile.length may scan a VBR source. Keep that work off the
            // main thread, but always publish the result: position navigation
            // cannot operate while duration remains at its opening value (0).
            let trackDuration = Double(file.length) / file.processingFormat.sampleRate
            let asset = AVURLAsset(url: url)
            let estimatedBitrate = asset.tracks(withMediaType: .audio).first?.estimatedDataRate ?? 0
            let bitrate: Int?
            if estimatedBitrate > 0 {
                bitrate = Int((estimatedBitrate / 1_000).rounded())
            } else {
                // Some MP3s, especially VBR files without a usable Xing/VBR
                // header, expose no estimated rate. This fallback remains off
                // the main thread and runs only after playback has started.
                let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
                if let fileSize, trackDuration > 0 {
                    bitrate = Int((Double(fileSize) * 8 / trackDuration / 1_000).rounded())
                } else {
                    bitrate = nil
                }
            }
            DispatchQueue.main.async {
                guard let self, self.fileOpenGeneration == generation,
                      self.sourceFile != nil, self.streamingOpenGeneration == nil else { return }
                self.sampleRateKHz = sampleRate
                self.channelCount = channels
                self.publishBitrate(bitrate, for: url)
                if trackDuration.isFinite, trackDuration > 0 {
                    if let frames = self.sourceFrameRange {
                        self.duration = Double(frames.upperBound - frames.lowerBound) / file.processingFormat.sampleRate
                    } else {
                        self.duration = trackDuration
                    }
                }
            }
        }
    }

    /// Reuse the ready player's asset and track. Creating another URL asset
    /// here would introduce an independent network request for HTTP sources.
    private func loadStreamingFormatDetails(asset: AVAsset, track: AVAssetTrack?, for url: URL, generation: Int) {
        formatDetailsQueue.async { [weak self] in
            let audioTrack = track ?? asset.tracks(withMediaType: .audio).first
            let descriptions = audioTrack?.formatDescriptions as? [CMAudioFormatDescription] ?? []
            let format = descriptions.lazy.compactMap {
                CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee
            }.first(where: { $0.mSampleRate.isFinite && $0.mSampleRate > 0 && $0.mChannelsPerFrame > 0 })
            let rate = audioTrack?.estimatedDataRate ?? 0
            let duration = asset.duration.seconds
            let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            let bitrate: Int?
            if rate > 0 {
                bitrate = Int((rate / 1_000).rounded())
            } else if let fileSize, duration.isFinite, duration > 0 {
                bitrate = Int((Double(fileSize) * 8 / duration / 1_000).rounded())
            } else {
                bitrate = nil
            }
            DispatchQueue.main.async {
                guard let self, self.fileOpenGeneration == generation,
                      self.streamingOpenGeneration == generation else { return }
                if let bitrate { self.publishBitrate(bitrate, for: url) }
                if let format {
                    self.sampleRateKHz = Int((format.mSampleRate / 1_000).rounded())
                    self.channelCount = Int(format.mChannelsPerFrame)
                }
                if duration.isFinite, duration > 0 {
                    self.duration = self.relativeDuration(duration)
                }
            }
        }
    }

    private func updateSpectrum(includesWaveform: Bool, allowsAdaptiveAnalysis: Bool = true) {
        guard !isSpectrumAnalysisScheduled else { return }
        let now = Date()
        let needsClassicVisualization = isInterfaceVisible && mainVisualizationEnabled
        let needsAdaptiveAnalysis = allowsAdaptiveAnalysis
            && equalizer.isEnabled
            && equalizer.isAdaptiveEnabled
            && now.timeIntervalSince(lastAdaptiveAnalysis) >= adaptiveAnalysisInterval
        let needsVisualAnalysis = needsClassicVisualization || milkDropVisualizationEnabled
        guard needsVisualAnalysis || needsAdaptiveAnalysis else { return }
        isSpectrumAnalysisScheduled = true
        let generation = fileOpenGeneration
        if needsAdaptiveAnalysis { lastAdaptiveAnalysis = now }
        let analysisSize = needsAdaptiveAnalysis ? fftSize : visualFFTSize
        spectrumQueue.async { [weak self] in
            guard let self else { return }
            defer { DispatchQueue.main.async { self.isSpectrumAnalysisScheduled = false } }
            self.analysisSamplesLock.lock()
            let available = self.liveAnalysisSampleCount
            let sampleRate = self.liveAnalysisSampleRate
            let sampleGeneration = self.liveAnalysisGeneration
            if available > 0 {
                self.analysisSnapshot.withUnsafeMutableBufferPointer { destination in
                    self.liveAnalysisSamples.withUnsafeBufferPointer { source in
                        let capacity = source.count
                        let start = (self.liveAnalysisWriteIndex - available + capacity) % capacity
                        let firstCount = min(available, capacity - start)
                        destination.baseAddress!.update(
                            from: source.baseAddress!.advanced(by: start),
                            count: firstCount
                        )
                        let remaining = available - firstCount
                        if remaining > 0 {
                            destination.baseAddress!.advanced(by: firstCount).update(
                                from: source.baseAddress!,
                                count: remaining
                            )
                        }
                    }
                }
            }
            self.analysisSamplesLock.unlock()
            guard sampleRate > 0, available >= analysisSize else { return }
            guard sampleGeneration != self.lastAnalyzedSampleGeneration else { return }
            self.lastAnalyzedSampleGeneration = sampleGeneration
            let samples = self.analysisSnapshot.prefix(available)
            let latestSamples = samples.suffix(self.visualFFTSize)
            let decibels = needsAdaptiveAnalysis
                ? self.bandDecibels(samples: samples, sampleRate: sampleRate)
                : []
            // Do not calculate display-only FFT data for Adaptive EQ when both
            // visual surfaces are hidden. Adaptive EQ needs only `decibels`.
            let rawLevels = needsVisualAnalysis
                ? self.visualLevels(samples: latestSamples, sampleRate: sampleRate)
                : []
            let dynamics = needsClassicVisualization
                ? self.classicSpectrumDynamics(
                    for: rawLevels,
                    timestamp: ProcessInfo.processInfo.systemUptime
                )
                : nil
            let waveform: [CGFloat] = includesWaveform && needsVisualAnalysis
                ? (0..<76).map { column in
                    let offset = min(self.visualFFTSize - 1, column * (self.visualFFTSize - 1) / 75)
                    // ArraySlice keeps the source collection's indices, so use
                    // its start index instead of assuming the slice starts at 0.
                    let sample = latestSamples[latestSamples.index(latestSamples.startIndex, offsetBy: offset)]
                    return CGFloat(min(1, max(-1, sample)))
                }
                : []
            DispatchQueue.main.async {
                // A frame can finish after Stop or after the visualizer was
                // hidden.  Do not let that stale asynchronous result repaint
                // the cleared analyzer state.
                guard self.fileOpenGeneration == generation,
                      !self.isVisualUpdatesSuspended,
                      self.isPlaying,
                      self.needsLiveAnalysis else { return }
                if needsClassicVisualization, let dynamics {
                    let frame = SpectrumFrame(levels: dynamics.bars, peaks: dynamics.peaks)
                    if self.visualization.spectrumFrame != frame {
                        self.visualization.spectrumFrame = frame
                    }
                }
                if self.milkDropVisualizationEnabled,
                   self.visualization.milkDropSpectrumLevels != rawLevels {
                    self.visualization.milkDropSpectrumLevels = rawLevels
                }
                if includesWaveform { self.visualization.waveformSamples = waveform }
                if needsAdaptiveAnalysis { self.updateAdaptiveEqualizer(with: decibels) }
            }
        }
    }

    /// The tap already receives the current decoded PCM window, so one FFT is
    /// enough for AUTO EQ; the former second pass only existed to compensate
    /// for repeatedly seeking through the source file.
    private func bandDecibels(samples: ArraySlice<Float>, sampleRate: Double) -> [Double] {
        let frequencies = EqualizerController.frequencies.map(Double.init)
        return adaptiveFFTWorkspace?.withPower(samples: samples) { power in
            frequencies.enumerated().map { index, frequency in
                let lower = index == 0 ? frequency / sqrt(frequencies[1] / frequency) : sqrt(frequencies[index - 1] * frequency)
                let upper = index == frequencies.count - 1 ? frequency * sqrt(frequency / frequencies[index - 1]) : sqrt(frequency * frequencies[index + 1])
                let lowBin = max(1, Int(floor(lower * Double(fftSize) / sampleRate)))
                let highBin = min(fftSize / 2 - 1, max(lowBin, Int(ceil(upper * Double(fftSize) / sampleRate))))
                var sum: Float = 0
                for bin in lowBin...highBin { sum += power[bin] }
                let meanPower = Double(sum) / Double(highBin - lowBin + 1)
                return 10 * log10(max(meanPower, 1e-12))
            }
        } ?? Array(repeating: -120, count: frequencies.count)
    }

    /// A single FFT replaces sixteen independent Goertzel scans. Each display
    /// band samples its logarithmic frequency range, which keeps tonal content
    /// visible even when it falls between two band centres.
    private func visualLevels(samples: ArraySlice<Float>, sampleRate: Double) -> [CGFloat] {
        visualFFTWorkspace?.withPower(samples: samples) { power in
            let nyquist = max(2, sampleRate / 2)
            let bandRatio = pow(2.0, visualOctaveSpan / 15.0)
            return (0..<16).map { index in
                let centre = visualLowestFrequency * pow(bandRatio, Double(index))
                let lowerFrequency = max(1, centre / sqrt(bandRatio))
                let upperFrequency = min(nyquist - 1, centre * sqrt(bandRatio))
                let lowBin = max(1, min(power.count - 1,
                                        Int(floor(lowerFrequency * Double(visualFFTSize) / sampleRate))))
                let highBin = max(lowBin, min(power.count - 1,
                                              Int(ceil(upperFrequency * Double(visualFFTSize) / sampleRate))))
                var maximumPower: Float = 0
                var totalPower: Float = 0
                var binCount = 0
                for bin in lowBin...highBin {
                    let value = max(0, power[bin])
                    maximumPower = max(maximumPower, value)
                    totalPower += value
                    binCount += 1
                }
                // A single-bin peak catches tonal content that lands between
                // the old fixed centres; the mean keeps broad-band content
                // visible without making the wider high-frequency bands too
                // dominant.
                let meanPower = totalPower / Float(max(1, binCount))
                let representativePower = maximumPower * 0.75 + meanPower * 0.25
                let magnitude = sqrt(Double(representativePower)) / Double(visualFFTSize / 2)
                let db = 20 * log10(max(magnitude, 0.000_000_1)) + visualDisplayGainDB
                let level = (db - visualDisplayFloorDB) / -visualDisplayFloorDB
                return CGFloat(min(1, max(0, level)))
            }
        } ?? Array(repeating: 0, count: 16)
    }

    /// Reproduces the classic Winamp analyzer's two independent falloff
    /// stages.  `barHeight` is the smoothed column (`bx` in draw_sa.cpp),
    /// while `peakHeight` is the falling marker (`t_bx`/`t_vx`).
    private func classicSpectrumDynamics(for rawLevels: [CGFloat], timestamp: TimeInterval)
        -> (bars: [CGFloat], peaks: [CGFloat]) {
        var bars = Array(repeating: CGFloat(0), count: 16)
        var peaks = Array(repeating: CGFloat(0), count: 16)
        let elapsed = lastClassicSpectrumUpdate.map { timestamp - $0 } ?? visualAnalysisInterval
        lastClassicSpectrumUpdate = timestamp
        // Keep Winamp's original per-frame dynamics, but scale them to elapsed
        // time. This prevents MilkDrop's shared 30 Hz analysis cadence from
        // making the classic bars and peaks fall five times faster.
        let frameScale = Float(min(3, max(0.25, elapsed / visualAnalysisInterval)))
        let barFalloff = max(1, Int((Float(visualBarFalloffQ4) * frameScale).rounded()))

        for index in 0..<16 {
            let raw = rawLevels.indices.contains(index) ? rawLevels[index] : 0
            let value = min(15, max(0, Int((raw * 15).rounded(.down))))
            let valueQ4 = value << 4

            if valueQ4 < visualBarHeightsQ4[index] {
                visualBarHeightsQ4[index] = max(0, visualBarHeightsQ4[index] - barFalloff)
            } else {
                visualBarHeightsQ4[index] = valueQ4
            }
            let displayedValue = min(15, max(0, visualBarHeightsQ4[index] >> 4))
            bars[index] = CGFloat(displayedValue) / 15

            if visualPeakPositionsQ8[index] <= displayedValue * 256 {
                visualPeakPositionsQ8[index] = displayedValue * 256
                visualPeakVelocities[index] = 3
            }
            let displayedPeak = min(15, max(0, visualPeakPositionsQ8[index] / 256))
            peaks[index] = CGFloat(displayedPeak) / 15

            visualPeakPositionsQ8[index] -= Int((visualPeakVelocities[index] * frameScale).rounded())
            visualPeakVelocities[index] *= pow(visualPeakFalloff, frameScale)
            if visualPeakPositionsQ8[index] < 0 { visualPeakPositionsQ8[index] = 0 }
        }

        return (bars, peaks)
    }

    private func updateAdaptiveEqualizer(with levels: [Double]) {
        guard equalizer.isAdaptiveEnabled else { return }
        let configuration = equalizer.adaptiveConfiguration
        // AUTO may have been restored before a new track is opened. Seed the
        // analyser from its first real frame instead of easing up from the
        // placeholder −60 dB curve, which made it appear inactive for seconds.
        if !hasAdaptiveAnalysisHistory {
            smoothedBandEnergy = levels
            hasAdaptiveAnalysisHistory = true
        }
        for index in levels.indices {
            let duration = levels[index] > smoothedBandEnergy[index]
                ? configuration.spectralAttackTime : configuration.spectralReleaseTime
            let alpha = 1 - exp(-configuration.analysisInterval / duration)
            smoothedBandEnergy[index] += (levels[index] - smoothedBandEnergy[index]) * alpha
        }

        let logFrequencies = EqualizerController.frequencies.map { log10(Double($0)) }
        // Normalise to the configurable pink-noise-like reference before
        // removing the remaining global linear tilt. Only local residuals are
        // allowed to drive the EQ, so a natural spectral slope stays intact.
        let reference = EqualizerController.frequencies.map { configuration.referenceSlopeDBPerOctave * log2(Double($0) / 1_000) }
        let normalised = zip(smoothedBandEnergy, reference).map(-)
        let meanX = logFrequencies.reduce(0, +) / Double(logFrequencies.count)
        let meanY = normalised.reduce(0, +) / Double(normalised.count)
        let denominator = zip(logFrequencies, normalised).reduce(0.0) { $0 + ($1.0 - meanX) * ($1.0 - meanX) }
        let slope = denominator > 0 ? zip(logFrequencies, normalised).reduce(0.0) { $0 + ($1.0 - meanX) * ($1.1 - meanY) } / denominator : 0
        let residual = zip(logFrequencies, normalised).map { $1 - (slope * ($0 - meanX) + meanY) }
        let target = residual.map { -$0 * configuration.adaptationStrength }
        let estimatedPeakGain = target.max() ?? 0
        let preamp = estimatedPeakGain > configuration.preampHeadroom ? configuration.preampHeadroom - estimatedPeakGain : 0
        equalizer.updateAdaptive(targetBands: target, targetPreamp: preamp)
    }
}

private func streamingTapInit(
    _ tap: MTAudioProcessingTap,
    _ clientInfo: UnsafeMutableRawPointer?,
    _ tapStorageOut: UnsafeMutablePointer<UnsafeMutableRawPointer?>
) {
    tapStorageOut.pointee = clientInfo
}

private func streamingTapFinalize(_ tap: MTAudioProcessingTap) {
    let storage = MTAudioProcessingTapGetStorage(tap)
    Unmanaged<StreamingAudioTapContext>.fromOpaque(storage).release()
}

private func streamingTapPrepare(
    _ tap: MTAudioProcessingTap,
    _ maxFrames: CMItemCount,
    _ processingFormat: UnsafePointer<AudioStreamBasicDescription>
) {
    let storage = MTAudioProcessingTapGetStorage(tap)
    Unmanaged<StreamingAudioTapContext>.fromOpaque(storage)
        .takeUnretainedValue()
        .prepare(format: processingFormat.pointee)
}

private func streamingTapProcess(
    _ tap: MTAudioProcessingTap,
    _ numberFrames: CMItemCount,
    _ flags: MTAudioProcessingTapFlags,
    _ bufferList: UnsafeMutablePointer<AudioBufferList>,
    _ numberFramesOut: UnsafeMutablePointer<CMItemCount>,
    _ flagsOut: UnsafeMutablePointer<MTAudioProcessingTapFlags>
) {
    var sourceFlags: MTAudioProcessingTapFlags = 0
    var sourceFrames: CMItemCount = 0
    var sourceTimeRange = CMTimeRange()
    let status = MTAudioProcessingTapGetSourceAudio(
        tap, numberFrames, bufferList, &sourceFlags, &sourceTimeRange, &sourceFrames
    )
    numberFramesOut.pointee = status == noErr ? sourceFrames : 0
    flagsOut.pointee = sourceFlags
    guard status == noErr else { return }
    let storage = MTAudioProcessingTapGetStorage(tap)
    let context = Unmanaged<StreamingAudioTapContext>.fromOpaque(storage).takeUnretainedValue()
    guard let controller = context.controller else { return }
    context.processEqualizer(
        bufferList: bufferList,
        frameCount: Int(sourceFrames),
        settings: controller.currentStreamingEqualizerSettings()
    )
    if controller.needsStreamingAnalysisSamples {
        controller.captureStreamingAnalysisSamples(
            from: bufferList,
            frameCount: Int(sourceFrames),
            format: context.format
        )
    }
}
