import AppKit
import Combine
import SwiftUI

struct ContentView: View {
    @ObservedObject private var skin = WinampSkinStore.shared
    @ObservedObject var playback: PlaybackController
    private let visualization: PlaybackVisualizationState
    @ObservedObject private var visualizationPreferences: VisualizationPreferences
    @ObservedObject var interfaceScale: InterfaceScale
    @ObservedObject var timeDisplayPreference: TimeDisplayPreference
    @ObservedObject var windowFocus: WindowFocusState
    @ObservedObject var windowShade: WindowShadeState
    @ObservedObject var equalizerState: EqualizerWindowState
    @ObservedObject var playlistState: PlaylistWindowState
    @ObservedObject var infoState: InfoWindowState
    @ObservedObject var visualizationState: VisualizationWindowState
    @ObservedObject var alwaysOnTopState: AlwaysOnTopState
    @ObservedObject var settingsWindowState: SettingsWindowState
    @State private var isAdjustingVolume = false
    @State private var isAdjustingBalance = false
    @State private var isEqualizerPressed = false
    @State private var isPlaylistPressed = false
    @State private var pressedPlayerControl: WinampSkinStore.PlayerControl?
    @State private var isShufflePressed = false
    @State private var isRepeatPressed = false
    @State private var pressedClutterbarButton: Int?
    @State private var pressedWindowShadeControl: Int?
    @State private var visualizationMode: VisualizationMode = .spectrum

    init(
        playback: PlaybackController,
        interfaceScale: InterfaceScale,
        timeDisplayPreference: TimeDisplayPreference,
        windowFocus: WindowFocusState,
        windowShade: WindowShadeState,
        equalizerState: EqualizerWindowState,
        playlistState: PlaylistWindowState,
        infoState: InfoWindowState,
        visualizationState: VisualizationWindowState,
        alwaysOnTopState: AlwaysOnTopState,
        settingsWindowState: SettingsWindowState
    ) {
        self.playback = playback
        self.visualization = playback.visualization
        self._visualizationPreferences = ObservedObject(wrappedValue: playback.visualizationPreferences)
        self.interfaceScale = interfaceScale
        self.timeDisplayPreference = timeDisplayPreference
        self.windowFocus = windowFocus
        self.windowShade = windowShade
        self.equalizerState = equalizerState
        self.playlistState = playlistState
        self.infoState = infoState
        self.visualizationState = visualizationState
        self.alwaysOnTopState = alwaysOnTopState
        self.settingsWindowState = settingsWindowState
        self._visualizationMode = State(initialValue: playback.visualizationPreferences.analyzer.visualizationMode)
    }

    var body: some View {
        Group {
            if windowShade.isEnabled {
                skinTitleBar
                    .frame(width: 275, height: 14)
            } else {
                mainPlayerContent
            }
        }
        .scaleEffect(CGFloat(interfaceScale.factor), anchor: .topLeading)
        .frame(width: 275 * CGFloat(interfaceScale.factor),
               height: (windowShade.isEnabled ? 14 : 116) * CGFloat(interfaceScale.factor),
               alignment: .topLeading)
        .onAppear {
            visualizationMode = visualizationPreferences.analyzer.visualizationMode
            updateVisualizationDemand()
        }
        .onChange(of: visualizationMode) { _ in updateVisualizationDemand() }
        .onChange(of: visualizationPreferences.analyzer) { _ in
            visualizationMode = visualizationPreferences.analyzer.visualizationMode
        }
    }

    private var mainPlayerContent: some View {
        ZStack(alignment: .topLeading) {
            if let main = skin.mainWindowBackgroundImage() {
                Image(nsImage: main)
                    .interpolation(.none)
                    .frame(width: 275, height: 116, alignment: .topLeading)
            } else {
                Color(red: 0.12, green: 0.13, blue: 0.18)
            }
            skinTitleBar
            playbackIndicator
            MainTimeDisplay(
                skin: skin,
                clock: playback.clock,
                duration: playback.duration,
                preference: timeDisplayPreference
            )
            spectrumAnalyzer
            visualizationModeButtons
            ticker
            bitrateIndicator
            sampleRateIndicator
            channelIndicator
            MainProgressBar(skin: skin, clock: playback.clock, duration: playback.duration)
            volumeBar
            balanceBar
            equalizerButton
            playlistButton
            shuffleButton
            repeatButton
            controls
        }
        .frame(width: 275, height: 116)
    }

    private func updateVisualizationDemand() {
        playback.setVisualization(
            enabled: visualizationMode != .off,
            waveform: visualizationMode == .oscilloscope
        )
    }

    private func advanceVisualization() {
        visualizationMode.advance()
        visualizationPreferences.analyzer = visualizationMode.analyzer
    }

    private var skinTitleBar: some View {
        ZStack {
            if let image = skin.titleBarImage(isActive: windowFocus.isKey,
                                               isWindowShaded: windowShade.isEnabled) {
                Image(nsImage: image)
                    .interpolation(.none)
            }
            SkinWindowDragArea(cursor: skin.cursor(named: "TITLEBAR.CUR"))
                .frame(width: 210, height: 14)
                .position(x: 132, y: 7)
            titleBarControlButton(.minimize, x: 248.5, isWindowActive: windowFocus.isKey, action: { AppDelegate.shared?.hideMainPlayer(nil) })
            titleBarControlButton(.windowShade, x: 257.5, isWindowActive: windowFocus.isKey, action: { AppDelegate.shared?.toggleWindowShade(nil) })
            titleBarControlButton(.close, x: 266.5, isWindowActive: windowFocus.isKey, action: { AppDelegate.shared?.terminateApplication(nil) })
            if windowShade.isEnabled {
                windowShadeSpectrum
                WindowShadeTimeDisplay(
                    skin: skin,
                    clock: playback.clock,
                    duration: playback.duration,
                    preference: timeDisplayPreference
                )
                windowShadeTimeControl
                WindowShadePositionDisplay(skin: skin, clock: playback.clock, duration: playback.duration)
                windowShadePositionControl
                windowShadeControls
            }
        }
        .frame(width: 275, height: 14)
        .position(x: 137.5, y: 7)
    }

    /// Winamp toggles elapsed/remaining time from the compact display at x: 129...157, y: 3...9.
    private var windowShadeTimeControl: some View {
        Color.clear
            .frame(width: 28, height: 6)
            .contentShape(Rectangle())
            .highPriorityGesture(TapGesture().onEnded {
                timeDisplayPreference.toggle()
            })
            .position(x: 143, y: 6)
    }

    /// Winamp's windowshade visualizer is a separate 38×5-pixel surface at x: 79, y: 5.
    private var windowShadeSpectrum: some View {
        visualizationView(isWindowShade: true)
        .frame(width: 38, height: 5)
        .contentShape(Rectangle())
        .highPriorityGesture(TapGesture().onEnded { advanceVisualization() })
        .position(x: 98, y: 7.5)
    }

    /// The compact position bar is draggable in the original player.
    /// Its active portion excludes the two-pixel left border: x 228...242, y 3...12.
    private var windowShadePositionControl: some View {
        Color.clear
            .frame(width: 14, height: 9)
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        seekFromWindowShadePosition(value.location.x)
                    }
                    .onEnded { value in
                        seekFromWindowShadePosition(value.location.x)
                    }
            )
            .position(x: 235, y: 7.5)
    }

    private func seekFromWindowShadePosition(_ location: CGFloat) {
        guard playback.duration > 0 else { return }
        // Winamp maps 13 pixels of the compact slider onto the entire track.
        let fraction = min(1, max(0, Double(location / 13)))
        AppDelegate.shared?.seekPlayback(to: playback.duration * fraction)
    }

    private var windowShadeControls: some View {
        // Winamp uses one continuous 58 px button strip at x: 167...225, y: 3...12.
        // A single gesture keeps it above the title-bar drag area in windowshade mode.
        Color.clear
            .frame(width: 58, height: 9)
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        pressedWindowShadeControl = windowShadeControlIndex(at: value.location.x)
                    }
                    .onEnded { value in
                        let pressed = pressedWindowShadeControl
                        let released = windowShadeControlIndex(at: value.location.x)
                        pressedWindowShadeControl = nil
                        guard let pressed, pressed == released else { return }
                        performWindowShadeControl(pressed)
                    }
            )
            .position(x: 196, y: 7.5)
    }

    private func windowShadeControlIndex(at x: CGFloat) -> Int? {
        switch x {
        case 0..<9: return 0       // previous: x 167...176
        case 9..<19: return 1      // play:     x 176...186
        case 19..<28: return 2     // pause:    x 186...195
        case 28..<37: return 3     // stop:     x 195...204
        case 37..<48: return 4     // next:     x 204...215
        case 48..<58: return 5     // eject:    x 215...225
        default: return nil
        }
    }

    private func performWindowShadeControl(_ control: Int) {
        switch control {
        case 0: AppDelegate.shared?.playlistTransportAction(0)
        case 1: AppDelegate.shared?.playFromActivePlaylist()
        case 2: AppDelegate.shared?.pausePlayback()
        case 3: AppDelegate.shared?.stopPlayback()
        case 4: AppDelegate.shared?.playlistTransportAction(4)
        case 5: AppDelegate.shared?.chooseTracksForPlaybackPlaylist()
        default: break
        }
    }

    private func titleBarControlButton(
        _ control: WinampSkinStore.TitleBarControl,
        x: CGFloat,
        isWindowActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        SkinTitleControlHotspot(
            normalImage: isWindowActive ? skin.titleBarControlImage(control, pressed: false) : nil,
            pressedImage: isWindowActive ? skin.titleBarControlImage(control, pressed: true) : nil,
            action: action
        )
        .frame(width: 9, height: 9)
        .position(x: x, y: 7)
    }
}

private struct SkinTitleBarButtonStyle: ButtonStyle {
    let normalImage: NSImage?
    let pressedImage: NSImage?

    func makeBody(configuration: Configuration) -> some View {
        Group {
            if let image = configuration.isPressed ? pressedImage : normalImage {
                Image(nsImage: image)
                    .interpolation(.none)
            } else {
                Color.clear
            }
        }
        .frame(width: 9, height: 9)
        .contentShape(Rectangle())
    }
}

extension ContentView {
    private var ticker: some View {
        TickerDisplay(
            skin: skin,
            playback: playback,
            isAdjustingVolume: isAdjustingVolume,
            isAdjustingBalance: isAdjustingBalance
        )
        .position(x: 188, y: 32)
    }

    private var volumeBar: some View {
        ZStack(alignment: .leading) {
            if let image = skin.volumeBarImage(for: playback.volume) {
                Image(nsImage: image)
                    .interpolation(.none)
            } else {
                Color.black
            }
            if let thumb = skin.volumeThumb(pressed: isAdjustingVolume) {
                Image(nsImage: thumb)
                    .interpolation(.none)
                    .offset(x: CGFloat(playback.volume) * 54)
            }
        }
        .frame(width: 68, height: 13)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    isAdjustingVolume = true
                    setVolume(at: value.location.x)
                }
                .onEnded { value in
                    setVolume(at: value.location.x)
                    isAdjustingVolume = false
                }
        )
        .position(x: 141, y: 63.5)
    }

    private func setVolume(at location: CGFloat) {
        playback.volume = min(1, max(0, Double(location / 68)))
    }

    private var balanceBar: some View {
        ZStack(alignment: .leading) {
            if let image = skin.balanceBarImage(for: playback.balance) {
                Image(nsImage: image)
                    .interpolation(.none)
            } else {
                Color.black
            }
            if let thumb = skin.balanceThumb(pressed: isAdjustingBalance) {
                Image(nsImage: thumb)
                    .interpolation(.none)
                    .offset(x: CGFloat((playback.balance + 1) / 2) * 24)
            }
        }
        .frame(width: 38, height: 13)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    isAdjustingBalance = true
                    setBalance(at: value.location.x)
                }
                .onEnded { value in
                    setBalance(at: value.location.x)
                    isAdjustingBalance = false
                }
        )
        .position(x: 196, y: 63.5)
    }

    private func setBalance(at location: CGFloat) {
        let rawBalance = min(1, max(-1, Double(location / 38) * 2 - 1))
        // About 2.5 pixels on either side of the center snap to CENTER.
        playback.balance = abs(rawBalance) <= 0.13 ? 0 : rawBalance
    }

    private var bitrateIndicator: some View {
        skinNumber(playback.bitrateKbps, width: 27)
            .position(x: 124.5, y: 46)
    }

    private var sampleRateIndicator: some View {
        skinNumber(playback.sampleRateKHz, width: 29)
            .position(x: 170.5, y: 46)
    }

    private var channelIndicator: some View {
        let hasTrack = playback.channelCount > 0
        let isStereo = playback.channelCount >= 2
        return HStack(spacing: 0) {
            channelLabel(stereo: false, isActive: hasTrack && !isStereo, width: 27)
            channelLabel(stereo: true, isActive: hasTrack && isStereo, width: 29)
        }
        .frame(width: 56, height: 12, alignment: .leading)
        .position(x: 240, y: 47)
    }

    private func channelLabel(stereo: Bool, isActive: Bool, width: CGFloat) -> some View {
        Group {
            if let image = skin.channelIndicator(stereo: stereo, isActive: isActive) {
                Image(nsImage: image)
                    .interpolation(.none)
            } else {
                Color.clear
            }
        }
        .frame(width: width, height: 12)
    }

    private func skinNumber(_ value: Int?, width: CGFloat) -> some View {
        let digits = value.map(String.init) ?? ""
        return HStack(spacing: 0) {
            ForEach(Array(digits.enumerated()), id: \.offset) { _, character in
                if let digit = character.wholeNumberValue, let glyph = skin.textDigit(digit) {
                    Image(nsImage: glyph)
                        .interpolation(.none)
                        .frame(width: 5, height: 6)
                }
            }
        }
        .frame(width: width, height: 12, alignment: .leading)
    }

    private var equalizerButton: some View {
        windowToggleButton(
            .equalizer,
            isActive: $equalizerState.isVisible,
            isPressed: $isEqualizerPressed,
            action: { AppDelegate.shared?.toggleEqualizer(nil) }
        )
        .position(x: 230.5, y: 64)
    }

    private var playlistButton: some View {
        windowToggleButton(
            .playlist,
            isActive: $playlistState.isVisible,
            isPressed: $isPlaylistPressed,
            action: { AppDelegate.shared?.togglePlaylist(nil) }
        )
        .position(x: 253.5, y: 64)
    }

    private var shuffleButton: some View {
        playbackToggleButton(
            .shuffle,
            isActive: playback.shuffleMode != .off,
            isPressed: $isShufflePressed,
            action: { AppDelegate.shared?.toggleShuffle(nil) },
            rightClick: { event, view in
                AppDelegate.shared?.showShuffleMenu(for: view, with: event)
            }
        )
        .position(x: 187.5, y: 96.5)
    }

    private var repeatButton: some View {
        playbackToggleButton(
            .repeatTrack,
            isActive: playback.repeatMode != .off,
            isPressed: $isRepeatPressed,
            action: { AppDelegate.shared?.toggleRepeat(nil) },
            rightClick: { event, view in
                AppDelegate.shared?.showRepeatMenu(for: view, with: event)
            }
        )
        .position(x: 225, y: 96.5)
    }

    private func playbackToggleButton(
        _ toggle: WinampSkinStore.PlaybackToggle,
        isActive: Bool,
        isPressed: Binding<Bool>,
        action: @escaping () -> Void,
        rightClick: @escaping (NSEvent, NSView) -> Void
    ) -> some View {
        let width: CGFloat = toggle == .shuffle ? 47 : 28
        let identity: String = {
            switch toggle {
            case .shuffle: return "playback-toggle-shuffle"
            case .repeatTrack: return "playback-toggle-repeat"
            }
        }()
        return ZStack {
            Group {
                if let image = skin.playbackToggleImage(
                    toggle,
                    isActive: isActive,
                    isPressed: isPressed.wrappedValue
                ) {
                    Image(nsImage: image)
                        .interpolation(.none)
                } else {
                    Color.clear
                }
            }
            PlaybackToggleHotspot(
                isPressed: isPressed,
                action: action,
                rightClick: rightClick
            )
        }
        .frame(width: width, height: 15)
        .contentShape(Rectangle())
        .id(identity)
    }

    private func windowToggleButton(
        _ toggle: WinampSkinStore.WindowToggle,
        isActive: Binding<Bool>,
        isPressed: Binding<Bool>,
        action: (() -> Void)? = nil
    ) -> some View {
        Group {
            if let image = skin.windowToggleImage(
                toggle,
                isActive: isActive.wrappedValue,
                isPressed: isPressed.wrappedValue
            ) {
                Image(nsImage: image)
                    .interpolation(.none)
            } else {
                Color.clear
            }
        }
        .frame(width: 23, height: 12)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in isPressed.wrappedValue = true }
                .onEnded { _ in
                    isPressed.wrappedValue = false
                    if let action { action() } else { isActive.wrappedValue.toggle() }
                }
        )
    }

    private var playbackIndicator: some View {
        let indicator: WinampSkinStore.PlaybackIndicator = playback.hasPlaybackError
            ? .lostSync
            : (playback.isPlaying
            ? .play
            : (playback.isPaused ? .pause : .stop))
        return Group {
            if let image = skin.playbackIndicatorImage(indicator) {
                Image(nsImage: image)
                    .interpolation(.none)
            } else {
                Color.clear
            }
        }
        .frame(width: 11, height: 9)
        .position(x: 29.5, y: 32.5)
    }

    private var spectrumAnalyzer: some View {
        visualizationView(isWindowShade: false)
        .frame(width: 76, height: 15)
        .contentShape(Rectangle())
        .highPriorityGesture(TapGesture().onEnded { advanceVisualization() })
        .position(x: 62, y: 51.5)
    }

    @ViewBuilder
    private func visualizationView(isWindowShade: Bool) -> some View {
        VisualizationDisplay(
            visualization: visualization,
            showsPeaks: visualizationPreferences.showsPeaks,
            palette: skin.visualizationPalette,
            mode: visualizationMode,
            isWindowShade: isWindowShade
        )
    }

    private var visualizationModeButtons: some View {
        ZStack(alignment: .top) {
            Group {
                if let image = skin.clutterbarImage(pressedButton: pressedClutterbarButton) {
                    Image(nsImage: image)
                        .interpolation(.none)
                } else {
                    Color.clear
                }
            }
            .frame(width: 8, height: 43)
            if settingsWindowState.isVisible, pressedClutterbarButton != 0,
               let image = skin.clutterbarSelectedButtonImage(0) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .frame(width: 8, height: 8)
                    .position(x: 4, y: 7)
            }
            if alwaysOnTopState.isEnabled, pressedClutterbarButton != 1,
               let image = skin.clutterbarSelectedButtonImage(1) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .frame(width: 8, height: 7)
                    .position(x: 4, y: 14.5)
            }
            if infoState.isVisible, pressedClutterbarButton != 2,
               let image = skin.clutterbarSelectedButtonImage(2) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .frame(width: 8, height: 7)
                    .position(x: 4, y: 21.5)
            }
            if visualizationState.isVisible, pressedClutterbarButton != 4,
               let image = skin.clutterbarSelectedButtonImage(4) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .frame(width: 8, height: 7)
                    .position(x: 4, y: 36.5)
            }

        }
        .frame(width: 8, height: 43)
        // Winamp's hit region extends two pixels beyond the sprite on the right.
        .frame(width: 10, height: 43, alignment: .leading)
        .overlay(
            ClutterbarHitTarget(
                onPressed: { pressedClutterbarButton = $0 },
                onActivate: activateClutterbarButton(_:with:)
            )
        )
        .position(x: 15, y: 43.5)
    }

    private func activateClutterbarButton(_ button: Int, with event: NSEvent) {
        switch button {
        case 0:
            AppDelegate.shared?.togglePreferences(nil)
        case 1:
            AppDelegate.shared?.toggleAlwaysOnTop(nil)
        case 2:
            AppDelegate.shared?.toggleInfo(nil)
        case 3:
            AppDelegate.shared?.showOutputDeviceMenu(with: event)
        case 4:
            AppDelegate.shared?.toggleVisualization(nil)
        default:
            break
        }
    }

    private var controls: some View {
        ZStack(alignment: .topLeading) {
            playerControlButton(.previous, x: 16, width: 23, action: { AppDelegate.shared?.playlistTransportAction(0) })
            playerControlButton(.play, x: 39, width: 23, action: { AppDelegate.shared?.playFromActivePlaylist() })
            playerControlButton(.pause, x: 62, width: 23, action: playback.pause)
            playerControlButton(
                .stop,
                x: 85,
                width: 23,
                action: { AppDelegate.shared?.stopPlayback() },
                rightClick: { event, view in
                    AppDelegate.shared?.showStopMenu(for: view, with: event)
                }
            )
            playerControlButton(.next, x: 108, width: 22, action: { AppDelegate.shared?.playlistTransportAction(4) })
            playerControlButton(.eject, x: 136, y: 89, width: 22, height: 16, action: { AppDelegate.shared?.chooseTracksForPlaybackPlaylist() })
        }
    }

    private func playerControlButton(
        _ control: WinampSkinStore.PlayerControl,
        x: CGFloat,
        y: CGFloat = 88,
        width: CGFloat,
        height: CGFloat = 18,
        action: @escaping () -> Void,
        rightClick: ((NSEvent, NSView) -> Void)? = nil
    ) -> some View {
        ZStack {
            if let image = skin.playerControlImage(control, pressed: pressedPlayerControl == control) {
                Image(nsImage: image)
                    .interpolation(.none)
            } else {
                Color.clear
            }
            PlayerControlHotspot(
                onPressed: { isPressed in
                    pressedPlayerControl = isPressed ? control : nil
                },
                action: action,
                rightClick: rightClick
            )
        }
        .frame(width: width, height: height)
        .contentShape(Rectangle())
        .position(x: x + width / 2, y: y + height / 2)
    }

    private func skinButton(x: CGFloat, y: CGFloat = 88, width: CGFloat, height: CGFloat = 18, action: @escaping () -> Void) -> some View {
        Button(action: action) { Color.clear.frame(width: width, height: height) }
            .buttonStyle(PlainButtonStyle())
            .position(x: x + width / 2, y: y + height / 2)
    }
}

/// Only this small subtree listens to the 4 Hz playback clock. Static skin
/// controls and auxiliary windows no longer rebuild for every time tick.
private struct MainTimeDisplay: View {
    @ObservedObject var skin: WinampSkinStore
    @ObservedObject var clock: PlaybackClockState
    let duration: Double
    @ObservedObject var preference: TimeDisplayPreference

    var body: some View {
        let elapsed = max(0, Int(clock.position.rounded(.down)))
        let remaining = preference.showsRemainingTime && duration > 0
        let total = remaining ? max(0, Int((duration - clock.position).rounded(.down))) : elapsed
        let minutes = min(total / 60, 99)
        let seconds = total % 60

        return Button(action: preference.toggle) {
            ZStack(alignment: .leading) {
                if remaining {
                    Group {
                        if let glyph = skin.timeMinusSign() {
                            Image(nsImage: glyph).interpolation(.none)
                                .frame(width: glyph.size.width, height: glyph.size.height)
                                // NUMS_EX uses a full 9×13 minus cell at x=-1;
                                // NUMBERS uses a narrow 5×1 strip at x=-1.
                                .position(
                                    x: glyph.size.width > 5 ? 3.5 : 1.5,
                                    y: 6.5
                                )
                        } else {
                            Color.clear
                        }
                    }
                }
                HStack(spacing: 0) {
                    digit(minutes / 10)
                    Color.clear.frame(width: 3)
                    digit(minutes % 10)
                    Color.clear.frame(width: 9)
                    digit(seconds / 10)
                    Color.clear.frame(width: 3)
                    digit(seconds % 10)
                }
                .offset(x: 9)
            }
            .frame(width: 60, height: 13, alignment: .leading)
        }
        .buttonStyle(PlainButtonStyle())
        .frame(width: 60, height: 13)
        .position(x: 69, y: 32.5)
    }

    private func digit(_ value: Int) -> some View {
        Group {
            if let glyph = skin.timeDigit(value) {
                Image(nsImage: glyph).interpolation(.none)
            } else {
                Color.clear
            }
        }
        .frame(width: 9, height: 13)
    }
}

private struct MainProgressBar: View {
    @ObservedObject var skin: WinampSkinStore
    @ObservedObject var clock: PlaybackClockState
    let duration: Double
    @State private var isSeeking = false
    @State private var previewPosition: Double?

    var body: some View {
        let displayed = previewPosition ?? clock.pendingSeekPosition ?? clock.position
        let fraction = duration > 0 ? min(1, max(0, displayed / duration)) : 0
        return ZStack(alignment: .leading) {
            if let track = skin.positionBarTrack() {
                Image(nsImage: track).interpolation(.none)
            } else {
                Color.black
            }
            if let thumb = skin.positionBarThumb(pressed: isSeeking) {
                Image(nsImage: thumb)
                    .interpolation(.none)
                    .offset(x: CGFloat(fraction) * 219)
            }
        }
        .frame(width: 248, height: 10, alignment: .leading)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    isSeeking = true
                    preview(at: value.location.x)
                }
                .onEnded { value in
                    preview(at: value.location.x)
                    if let previewPosition { AppDelegate.shared?.seekPlayback(to: previewPosition) }
                    previewPosition = nil
                    isSeeking = false
                }
        )
        .position(x: 140, y: 77)
    }

    private func preview(at location: CGFloat) {
        guard duration > 0 else { return }
        previewPosition = duration * min(1, max(0, Double(location / 248)))
    }
}

private struct WindowShadeTimeDisplay: View {
    @ObservedObject var skin: WinampSkinStore
    @ObservedObject var clock: PlaybackClockState
    let duration: Double
    @ObservedObject var preference: TimeDisplayPreference

    var body: some View {
        let remaining = preference.showsRemainingTime && duration > 0
        let total = remaining
            ? max(0, Int((duration - clock.position).rounded(.down)))
            : max(0, Int(clock.position.rounded(.down)))
        return Group {
            if let image = skin.windowShadeTimeImage(
                minutes: min(total / 60, 99),
                seconds: total % 60,
                isRemaining: remaining
            ) {
                Image(nsImage: image).interpolation(.none)
            } else {
                Color.clear
            }
        }
        .frame(width: 32, height: 6, alignment: .leading)
        .position(x: 141, y: 8)
    }
}

private struct WindowShadePositionDisplay: View {
    @ObservedObject var skin: WinampSkinStore
    @ObservedObject var clock: PlaybackClockState
    let duration: Double

    var body: some View {
        let progress = duration > 0 ? clock.position / duration : 0
        return Group {
            if let image = skin.windowShadePositionImage(progress: progress) {
                Image(nsImage: image).interpolation(.none)
            } else {
                Color.clear
            }
        }
        .frame(width: 17, height: 7)
        .position(x: 234.5, y: 7.5)
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView(
            playback: PlaybackController(),
            interfaceScale: InterfaceScale(),
            timeDisplayPreference: TimeDisplayPreference(),
            windowFocus: WindowFocusState(),
            windowShade: WindowShadeState(),
            equalizerState: EqualizerWindowState(),
            playlistState: PlaylistWindowState(),
            infoState: InfoWindowState(),
            visualizationState: VisualizationWindowState(),
            alwaysOnTopState: AlwaysOnTopState(),
            settingsWindowState: SettingsWindowState()
        )
    }
}

private struct PlaybackToggleHotspot: NSViewRepresentable {
    let isPressed: Binding<Bool>
    let action: () -> Void
    let rightClick: (NSEvent, NSView) -> Void

    func makeNSView(context: Context) -> PlaybackToggleHotspotNSView {
        let view = PlaybackToggleHotspotNSView()
        view.onPressed = { isPressed in self.isPressed.wrappedValue = isPressed }
        view.action = action
        view.rightClick = rightClick
        return view
    }

    func updateNSView(_ nsView: PlaybackToggleHotspotNSView, context: Context) {
        nsView.onPressed = { isPressed in self.isPressed.wrappedValue = isPressed }
        nsView.action = action
        nsView.rightClick = rightClick
    }
}

private final class PlaybackToggleHotspotNSView: NSView {
    var onPressed: ((Bool) -> Void)?
    var action: (() -> Void)?
    var rightClick: ((NSEvent, NSView) -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        onPressed?(true)
        var releasedInside = false
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp {
                releasedInside = bounds.contains(convert(next.locationInWindow, from: nil))
                break
            }
        }
        onPressed?(false)
        if releasedInside { action?() }
    }

    override func rightMouseDown(with event: NSEvent) {
        rightClick?(event, self)
    }
}

/// Uses one AppKit hit target for the player controls, so Stop's right-click
/// menu cannot intercept or change its normal left-click behaviour.
private struct PlayerControlHotspot: NSViewRepresentable {
    let onPressed: (Bool) -> Void
    let action: () -> Void
    let rightClick: ((NSEvent, NSView) -> Void)?

    func makeNSView(context: Context) -> PlayerControlHotspotNSView {
        let view = PlayerControlHotspotNSView()
        view.onPressed = onPressed
        view.action = action
        view.rightClick = rightClick
        return view
    }

    func updateNSView(_ nsView: PlayerControlHotspotNSView, context: Context) {
        nsView.onPressed = onPressed
        nsView.action = action
        nsView.rightClick = rightClick
    }
}

private final class PlayerControlHotspotNSView: NSView {
    var onPressed: ((Bool) -> Void)?
    var action: (() -> Void)?
    var rightClick: ((NSEvent, NSView) -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        onPressed?(true)
        var releasedInside = false
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp {
                releasedInside = bounds.contains(convert(next.locationInWindow, from: nil))
                break
            }
        }
        onPressed?(false)
        if releasedInside { action?() }
    }

    override func rightMouseDown(with event: NSEvent) {
        rightClick?(event, self)
    }
}

/// AppKit handles the Clutterbar's first click directly. SwiftUI gestures can
/// be cancelled when the non-activating player panel becomes key mid-gesture.
private struct ClutterbarHitTarget: NSViewRepresentable {
    let onPressed: (Int?) -> Void
    let onActivate: (Int, NSEvent) -> Void

    func makeNSView(context: Context) -> ClutterbarHitTargetNSView {
        let view = ClutterbarHitTargetNSView()
        view.onPressed = onPressed
        view.onActivate = onActivate
        return view
    }

    func updateNSView(_ nsView: ClutterbarHitTargetNSView, context: Context) {
        nsView.onPressed = onPressed
        nsView.onActivate = onActivate
    }
}

private final class ClutterbarHitTargetNSView: NSView {
    var onPressed: ((Int?) -> Void)?
    var onActivate: ((Int, NSEvent) -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let pressedButton = clutterbarButton(at: clutterbarPoint(for: event))
        guard let pressedButton else { return }
        onPressed?(pressedButton)

        var releasedButton: Int?
        var releaseEvent: NSEvent?
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp {
                releasedButton = clutterbarButton(at: clutterbarPoint(for: next))
                releaseEvent = next
                break
            }
        }
        onPressed?(nil)
        if releasedButton == pressedButton, let releaseEvent {
            onActivate?(pressedButton, releaseEvent)
        }
    }

    private func clutterbarPoint(for event: NSEvent) -> CGPoint {
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.width > 0, bounds.height > 0 else {
            return CGPoint(x: -1, y: -1)
        }
        // Use skin pixels even if AppKit lays out the representable at a
        // scaled size. Respect the view's coordinate orientation as well.
        let x = (point.x - bounds.minX) * 10 / bounds.width
        let y = (isFlipped ? point.y - bounds.minY : bounds.maxY - point.y)
            * 43 / bounds.height
        return CGPoint(x: floor(x), y: floor(y))
    }

    /// TITLEBAR.BMP is drawn at (10, 22). The original Winamp hit regions
    /// include x: 11...19, even though the sprite ends at x: 17. The source
    /// uses inclusive integer pixel ranges; quantizing above avoids gaps
    /// between adjacent rows when the mouse has fractional coordinates.
    private func clutterbarButton(at point: CGPoint) -> Int? {
        guard point.x >= 1, point.x < 10 else { return nil }
        switch point.y {
        case 2...9: return 0
        case 10...17: return 1
        case 18...25: return 2
        case 26...33: return 3
        case 34...40: return 4
        default: return nil
        }
    }
}

/// Keeps the periodically-updated marquee state out of the main player view.
/// This prevents a long track title from invalidating the entire skin every 200 ms.
private struct TickerDisplay: View {
    @ObservedObject var skin: WinampSkinStore
    @ObservedObject var playback: PlaybackController
    let isAdjustingVolume: Bool
    let isAdjustingBalance: Bool
    @State private var tickerOffset: CGFloat = 0
    @State private var tickerPauseTicks = 10
    @State private var tickerSourceText = ""
    @State private var tickerTextWidthValue: CGFloat = 0
    @State private var tickerCycleWidth: CGFloat = 0
    @State private var tickerTimer: Timer?

    var body: some View {
        let textColor = skinTextColor(skin.textForegroundColor())
        let backgroundColor = skinTextColor(skin.textBackgroundColor())
        ZStack(alignment: .leading) {
            Text(tickerDisplayText)
                .lineLimit(1)
                .font(Font(skin.resolvedFont(ofSize: 7)))
                .foregroundColor(textColor)
                .fixedSize(horizontal: true, vertical: false)
                .offset(y: -1)
                .offset(x: -tickerOffset)
        }
        .frame(width: 154, height: 10, alignment: .topLeading)
        .background(backgroundColor)
        .clipped()
        .onAppear {
            resetTicker(for: statusText)
        }
        .onDisappear {
            tickerTimer?.invalidate()
            tickerTimer = nil
        }
        .onChange(of: statusText) { resetTicker(for: $0) }
        .onChange(of: skin.useSkinFont) { _ in resetTicker(for: statusText) }
        .onChange(of: skin.activeSkinDirectoryName) { _ in resetTicker(for: statusText) }
    }

    private var statusText: String {
        if isAdjustingVolume {
            return "VOLUME: \(Int((playback.volume * 100).rounded()))%"
        }
        if isAdjustingBalance {
            let magnitude = Int((abs(playback.balance) * 100).rounded())
            if magnitude == 0 { return "BALANCE: CENTER" }
            return "BALANCE: \(playback.balance < 0 ? "L" : "R") \(magnitude)%"
        }
        if !playback.sourceStatus.isEmpty {
            return playback.sourceStatus.uppercased()
        }
        return playback.title.uppercased()
    }

    private var tickerDisplayText: String {
        tickerShouldScroll ? "\(statusText)  ***  \(statusText)" : statusText
    }

    private var tickerShouldScroll: Bool {
        !isAdjustingVolume && !isAdjustingBalance && tickerTextWidthValue > 154
    }

    private func tickerTextWidth(_ text: String) -> CGFloat {
        (text as NSString).size(withAttributes: [
            .font: skin.resolvedFont(ofSize: 7)
        ]).width
    }

    private func skinTextColor(_ color: NSColor) -> Color {
        let rgb = color.usingColorSpace(.deviceRGB) ?? color
        return Color(
            red: Double(rgb.redComponent),
            green: Double(rgb.greenComponent),
            blue: Double(rgb.blueComponent),
            opacity: Double(rgb.alphaComponent)
        )
    }

    private func resetTicker(for text: String) {
        tickerSourceText = text
        tickerOffset = 0
        tickerPauseTicks = 10
        tickerTextWidthValue = tickerTextWidth(text)
        tickerCycleWidth = tickerTextWidthValue + tickerTextWidth("  ***  ")
        tickerTimer?.invalidate()
        tickerTimer = nil
        if !isAdjustingVolume && !isAdjustingBalance && tickerTextWidthValue > 154 {
            startTickerTimer()
        }
    }

    private func advanceTicker() {
        guard !playback.isVisualUpdatesSuspended else { return }
        let text = statusText
        if tickerSourceText != text { resetTicker(for: text) }
        guard tickerShouldScroll else { return }
        if tickerPauseTicks > 0 {
            tickerPauseTicks -= 1
            return
        }
        tickerOffset += 5
        if tickerOffset >= tickerCycleWidth {
            tickerOffset = 0
            tickerPauseTicks = 10
        }
    }

    private func startTickerTimer() {
        tickerTimer?.invalidate()
        tickerTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in
            advanceTicker()
        }
        if let tickerTimer {
            RunLoop.main.add(tickerTimer, forMode: .common)
        }
    }
}

/// Mirrors Winamp's separate spectrum drawing surface: updates here do not
/// invalidate controls, title text, or the static skin around it.
private struct VisualizationDisplay: View {
    let visualization: PlaybackVisualizationState
    let showsPeaks: Bool
    let palette: [NSColor]
    let mode: VisualizationMode
    let isWindowShade: Bool

    var body: some View {
        VisualizationSurface(
            visualization: visualization,
            showsPeaks: showsPeaks,
            palette: palette,
            mode: mode,
            isWindowShade: isWindowShade
        )
    }
}

/// One AppKit drawing surface replaces hundreds of one-pixel SwiftUI views.
/// It subscribes directly to analyzer state, so a spectrum frame does not
/// enter SwiftUI's diff/layout pipeline at all.
private struct VisualizationSurface: NSViewRepresentable {
    let visualization: PlaybackVisualizationState
    let showsPeaks: Bool
    let palette: [NSColor]
    let mode: VisualizationMode
    let isWindowShade: Bool

    func makeNSView(context: Context) -> VisualizationNSView {
        let view = VisualizationNSView()
        view.configure(palette: palette, mode: mode, showsPeaks: showsPeaks, isWindowShade: isWindowShade)
        view.bind(to: visualization)
        return view
    }

    func updateNSView(_ nsView: VisualizationNSView, context: Context) {
        nsView.configure(palette: palette, mode: mode, showsPeaks: showsPeaks, isWindowShade: isWindowShade)
        nsView.bind(to: visualization)
    }
}

private final class VisualizationNSView: NSView {
    private weak var visualization: PlaybackVisualizationState?
    private var cancellables = Set<AnyCancellable>()
    private var palette: [NSColor] = [.black, .darkGray, .green]
    private var mode: VisualizationMode = .spectrum
    private var isWindowShade = false
    private var levels = Array(repeating: CGFloat(0), count: 16)
    private var peaks = Array(repeating: CGFloat(0), count: 16)
    private var showsPeaks = true
    private var samples = Array(repeating: CGFloat(0), count: 76)

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.magnificationFilter = .nearest
        layer?.minificationFilter = .nearest
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    func configure(palette: [NSColor], mode: VisualizationMode, showsPeaks: Bool, isWindowShade: Bool) {
        self.palette = palette.isEmpty ? [.black, .darkGray, .green] : palette
        self.mode = mode
        self.showsPeaks = showsPeaks
        self.isWindowShade = isWindowShade
        needsDisplay = true
    }

    func bind(to visualization: PlaybackVisualizationState) {
        guard self.visualization !== visualization else { return }
        self.visualization = visualization
        levels = visualization.spectrumFrame.levels
        peaks = visualization.spectrumFrame.peaks
        samples = visualization.waveformSamples
        cancellables.removeAll()
        visualization.$spectrumFrame
            .removeDuplicates()
            .sink { [weak self] frame in
                guard let self else { return }
                self.levels = frame.levels
                self.peaks = frame.peaks
                if self.mode == .spectrum { self.needsDisplay = true }
            }
            .store(in: &cancellables)
        visualization.$waveformSamples
            .removeDuplicates()
            .sink { [weak self] values in
                guard let self else { return }
                self.samples = values
                if self.mode == .oscilloscope { self.needsDisplay = true }
            }
            .store(in: &cancellables)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard mode != .off, let context = NSGraphicsContext.current?.cgContext else { return }
        context.setShouldAntialias(false)
        context.setFillColor(color(at: 0, fallback: .black).cgColor)
        context.fill(bounds)
        switch mode {
        case .off:
            break
        case .spectrum:
            isWindowShade ? drawWindowShadeSpectrum(in: context) : drawMainSpectrum(in: context)
        case .oscilloscope:
            drawOscilloscope(in: context)
        }
    }

    private func drawMainSpectrum(in context: CGContext) {
        for column in 0..<19 {
            let sourceBand = Int((Double(column) * 15 / 18).rounded())
            let level = levels.indices.contains(sourceBand) ? min(1, max(0, levels[sourceBand])) : 0
            let litRows = Int((level * 15).rounded(.down))
            for displayRow in 0..<15 {
                let row = 14 - displayRow
                let color = row < litRows
                    ? color(at: 17 - row, fallback: .green)
                    : color(at: 1, fallback: .darkGray)
                context.setFillColor(color.cgColor)
                context.fill(CGRect(x: column * 4, y: displayRow, width: 3, height: 1))
            }

            if showsPeaks {
                let peak = peaks.indices.contains(sourceBand) ? min(1, max(0, peaks[sourceBand])) : 0
                let peakRow = min(15, max(0, Int((peak * 15).rounded(.down))))
                let displayRow = min(14, max(0, 14 - peakRow))
                context.setFillColor(color(at: 23, fallback: .lightGray).cgColor)
                context.fill(CGRect(x: column * 4, y: displayRow, width: 3, height: 1))
            }
        }
    }

    private func drawWindowShadeSpectrum(in context: CGContext) {
        for column in 0..<38 where column != 37 && column & 3 != 3 {
            let sourceBand = Int((Double(column) * 15 / 36).rounded())
            let level = levels.indices.contains(sourceBand) ? min(1, max(0, levels[sourceBand])) : 0
            let litRows = Int((level * 5).rounded(.down))
            for displayRow in 0..<5 {
                let row = 4 - displayRow
                let color = row < litRows
                    ? color(at: 17 - row * 3, fallback: .green)
                    : color(at: 1, fallback: .darkGray)
                context.setFillColor(color.cgColor)
                context.fill(CGRect(x: column, y: displayRow, width: 1, height: 1))
            }

        }
    }

    private func drawOscilloscope(in context: CGContext) {
        let width = max(2, Int(bounds.width.rounded(.down)))
        let height = max(1, Int(bounds.height.rounded(.down)) - 1)
        guard samples.count > 1 else { return }
        context.setLineWidth(1)
        var points = [CGPoint]()
        points.reserveCapacity(width)
        for x in 0..<width {
            let source = x * (samples.count - 1) / (width - 1)
            let value = min(1, max(-1, samples[source]))
            let normalizedValue: CGFloat = (value + 1) / 2
            let y = (1 - normalizedValue) * CGFloat(height)
            points.append(CGPoint(x: CGFloat(x) + 0.5, y: y + 0.5))
        }

        // Winamp uses the five Oscilloscope entries (palette 18...22) based
        // on the waveform's vertical position. Draw each segment separately
        // so a skin's complete oscilloscope gradient remains visible.
        for x in 0..<(points.count - 1) {
            let start = points[x]
            let end = points[x + 1]
            let y = (start.y + end.y) * 0.5 - 0.5
            let index = oscilloscopeColorIndex(for: y, height: height)
            context.setStrokeColor(color(at: index, fallback: .green).cgColor)
            context.beginPath()
            context.move(to: start)
            context.addLine(to: end)
            context.strokePath()
        }
    }

    private func oscilloscopeColorIndex(for y: CGFloat, height: Int) -> Int {
        let normalizedRow = min(14, max(0, Int((y / CGFloat(max(1, height)) * 14).rounded(.down))))
        let offset: Int
        switch normalizedRow {
        case 14: offset = 4
        case 12...13: offset = 3
        case 10...11: offset = 2
        case 8...9: offset = 1
        case 6...7: offset = 0
        case 4...5: offset = 1
        case 2...3: offset = 2
        default: offset = 3
        }
        return 18 + offset
    }

    private func color(at index: Int, fallback: NSColor) -> NSColor {
        palette.indices.contains(index) ? palette[index] : fallback
    }
}

/// Classic Winamp spectrum area: 19 groups of three pixels, separated by one pixel.
private struct SpectrumAnalyzerView: View {
    let palette: [NSColor]
    let levels: [CGFloat]

    var body: some View {
        HStack(spacing: 1) {
            ForEach(0..<19, id: \.self) { column in
                let sourceBand = Int((Double(column) * 15 / 18).rounded())
                let level = levels.indices.contains(sourceBand) ? min(1, max(0, levels[sourceBand])) : 0
                let litRows = Int((level * 15).rounded(.down))
                VStack(spacing: 0) {
                    ForEach((0..<15).reversed(), id: \.self) { row in
                        Rectangle()
                            .fill(segmentColor(row: row, isLit: row < litRows))
                            .frame(height: 1)
                        if row > 0 { Spacer(minLength: 0) }
                    }
                }
                .frame(width: 3, height: 15, alignment: .bottom)
            }
        }
        .frame(width: 76, height: 15, alignment: .leading)
        .background(swiftUIColor(palette.first ?? .black))
        .clipped()
    }

    private func segmentColor(row: Int, isLit: Bool) -> Color {
        guard isLit else { return swiftUIColor(palette.dropFirst().first ?? .darkGray) }
        return swiftUIColor(palette[min(palette.count - 1, 17 - row)])
    }

    private func swiftUIColor(_ color: NSColor) -> Color {
        let rgb = color.usingColorSpace(.deviceRGB) ?? color
        return Color(red: Double(rgb.redComponent),
                     green: Double(rgb.greenComponent),
                     blue: Double(rgb.blueComponent),
                     opacity: Double(rgb.alphaComponent))
    }
}

/// The original windowshade uses a 38×5 surface. It leaves every fourth pixel
/// column blank (`(x & 3) == 3`) and one final trailing background pixel.
private struct WindowShadeSpectrumView: View {
    let palette: [NSColor]
    let levels: [CGFloat]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(0..<38, id: \.self) { column in
                if column == 37 || column & 3 == 3 {
                    segmentColor(row: 0, isLit: false).frame(width: 1, height: 5)
                } else {
                    let sourceBand = Int((Double(column) * 15 / 36).rounded())
                    let level = levels.indices.contains(sourceBand) ? min(1, max(0, levels[sourceBand])) : 0
                    let litRows = Int((level * 5).rounded(.down))
                    VStack(spacing: 0) {
                        ForEach((0..<5).reversed(), id: \.self) { row in
                            segmentColor(row: row, isLit: row < litRows).frame(height: 1)
                        }
                    }
                    .frame(width: 1, height: 5)
                }
            }
        }
        .frame(width: 38, height: 5, alignment: .leading)
        .background(segmentColor(row: 0, isLit: false))
        .clipped()
    }

    private func segmentColor(row: Int, isLit: Bool) -> Color {
        let color: NSColor
        if isLit { color = palette[min(palette.count - 1, 17 - row * 3)] }
        else { color = palette.dropFirst().first ?? .darkGray }
        let rgb = color.usingColorSpace(.deviceRGB) ?? color
        return Color(red: Double(rgb.redComponent), green: Double(rgb.greenComponent), blue: Double(rgb.blueComponent), opacity: Double(rgb.alphaComponent))
    }
}

/// Pixel-style oscilloscope used by the third classic Winamp visualization mode.
private struct OscilloscopeView: View {
    let palette: [NSColor]
    let samples: [CGFloat]
    let width: Int
    let height: Int

    var body: some View {
        let renderedSamples = (0..<width).map { index -> CGFloat in
            guard !samples.isEmpty else { return 0 }
            let sourceIndex = Int((Double(index) * Double(samples.count - 1) / Double(max(1, width - 1))).rounded())
            return samples[sourceIndex]
        }
        ZStack {
            swiftUIColor(palette.first ?? .black)
            WaveformShape(samples: renderedSamples)
                .stroke(swiftUIColor(palette.last ?? .green), lineWidth: 1)
        }
        .frame(width: CGFloat(width), height: CGFloat(height))
        .clipped()
    }

    private func swiftUIColor(_ color: NSColor) -> Color {
        let rgb = color.usingColorSpace(.deviceRGB) ?? color
        return Color(red: Double(rgb.redComponent),
                     green: Double(rgb.greenComponent),
                     blue: Double(rgb.blueComponent),
                     opacity: Double(rgb.alphaComponent))
    }
}

private struct WaveformShape: Shape {
    let samples: [CGFloat]

    func path(in rect: CGRect) -> Path {
        guard samples.count > 1 else { return Path() }
        var path = Path()
        for index in samples.indices {
            let value = min(1, max(-1, samples[index]))
            let x = rect.minX + CGFloat(index) * rect.width / CGFloat(samples.count - 1)
            let y = rect.minY + (1 - (value + 1) / 2) * max(0, rect.height - 1)
            let point = CGPoint(x: x, y: y)
            if index == samples.startIndex {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        return path
    }
}

/// Lets the skin title bar move a borderless AppKit window without stealing gestures from player controls.
private struct SkinWindowDragArea: NSViewRepresentable {
    let cursor: NSCursor?
    func makeNSView(context: Context) -> SkinWindowDragNSView {
        let view = SkinWindowDragNSView()
        view.dragCursor = cursor
        return view
    }
    func updateNSView(_ nsView: SkinWindowDragNSView, context: Context) {
        nsView.dragCursor = cursor
        nsView.refreshCursorIfInside()
        nsView.window?.invalidateCursorRects(for: nsView)
    }
}

private final class SkinWindowDragNSView: SkinnedTitleDragNSView {

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            AppDelegate.shared?.toggleWindowShade(nil)
            return
        }
        guard let window else { return }
        AppDelegate.shared?.beginMainWindowDrag()
        defer { AppDelegate.shared?.mainWindowDragEnded() }
        let origin = window.frame.origin
        let start = NSEvent.mouseLocation
        while let nextEvent = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if nextEvent.type == .leftMouseUp { break }
            let location = NSEvent.mouseLocation
            let frameOrigin = NSPoint(x: origin.x + location.x - start.x,
                                      y: origin.y + location.y - start.y)
            AppDelegate.shared?.beginMainDragFrame()
            window.setFrame(NSRect(origin: frameOrigin, size: window.frame.size), display: false)
            // Apply the same complete magnet pass that runs at mouse-up, so
            // releasing the button cannot visibly change the settled group.
            AppDelegate.shared?.magnetWindowWhileDragging(window)
        }
    }
}
