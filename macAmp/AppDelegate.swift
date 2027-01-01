//
//  AppDelegate.swift
//  macAmp
//
//  Created by Rebel on 27.03.2020.
//  Copyright © 2020 Aleksandr.ru. All rights reserved.
//

import Cocoa
import SwiftUI
import Combine
import UniformTypeIdentifiers
import CoreServices
import MediaPlayer
import QuartzCore
import os

/// AppKit has no built-in equivalents of the classic move and diagonal resize
/// cursors on all supported macOS versions. Render those shapes consistently
/// for every skin window that does not provide its own cursor.
enum SkinCursors {
    /// Use macOS's own four-way move cursor. The system resource includes the
    /// white outline and shadow that remain visible over both light and dark
    /// skin artwork.
    static let move: NSCursor = systemMoveCursor()
    /// The system's "busy but clickable" cursor is the arrow with the small
    /// spinning indicator used by macOS while background work continues.
    private static let busyFrames = systemBusyButClickableFrames()
    static let wait: NSCursor = busyFrames[busyFrames.index(busyFrames.startIndex, offsetBy: min(7, max(0, busyFrames.count - 1)))]
    private static var busyCursorUsers = 0
    static let resizeNorthwestSoutheast: NSCursor = {
        // macOS 15+ supplies the native, accessibility-aware outlined diagonal
        // resize cursor. Earlier macOS versions retain the visual fallback.
        if #available(macOS 15.0, *) {
            return NSCursor.__frameResize(from: .bottomRight, in: .all)
        }
        return makeCursor(symbol: "arrow.up.left.and.arrow.down.right", pointSize: 16, outlined: true)
    }()

    private static func systemMoveCursor() -> NSCursor {
        let path = "/System/Library/Frameworks/ApplicationServices.framework/Versions/A/Frameworks/HIServices.framework/Versions/A/Resources/cursors/move/cursor.pdf"
        guard let image = NSImage(contentsOf: URL(fileURLWithPath: path)) else {
            return NSCursor.arrow
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 9, y: 9))
    }

    private static func makeCursor(symbol: String, pointSize: CGFloat, outlined: Bool) -> NSCursor {
        let size = NSSize(width: 20, height: 20)
        let canvas = NSImage(size: size)
        canvas.lockFocus()
        let rectangle = NSRect(origin: .zero, size: size)
        if outlined,
           let outline = NSImage(systemSymbolName: symbol,
                                 accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: pointSize + 2, weight: .bold)) {
            NSColor.white.set()
            // Draw an explicit one-pixel halo. It remains visible even when a
            // symbol's internal metrics do not scale its outer stroke evenly.
            for dx in [-1.0, 0.0, 1.0] {
                for dy in [-1.0, 0.0, 1.0] where dx != 0 || dy != 0 {
                    outline.draw(in: rectangle.offsetBy(dx: dx, dy: dy))
                }
            }
            outline.draw(in: rectangle)
        }
        if let inner = NSImage(systemSymbolName: symbol,
                               accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: pointSize, weight: .bold)) {
            NSColor.black.set()
            inner.draw(in: rectangle)
        }
        canvas.unlockFocus()
        return NSCursor(image: canvas, hotSpot: NSPoint(x: 10, y: 10))
    }

    static func beginBusyCursor() {
        busyCursorUsers += 1
        guard busyCursorUsers == 1 else { return }
        wait.push()
        wait.set()
    }

    static func endBusyCursor() {
        guard busyCursorUsers > 0 else { return }
        busyCursorUsers -= 1
        guard busyCursorUsers == 0 else { return }
        NSCursor.pop()
    }

    private static func systemBusyButClickableFrames() -> [NSCursor] {
        let path = "/System/Library/Frameworks/ApplicationServices.framework/Versions/A/Frameworks/HIServices.framework/Versions/A/Resources/cursors/busybutclickable/cursor.pdf"
        guard let strip = NSImage(contentsOf: URL(fileURLWithPath: path)),
              let source = strip.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return [.arrow]
        }
        let frameHeight = 40
        guard source.width >= 28, source.height >= frameHeight else { return [.arrow] }
        return stride(from: 0, to: source.height, by: frameHeight).compactMap { y in
            guard let frame = source.cropping(to: CGRect(x: 0, y: y, width: 28, height: frameHeight)) else { return nil }
            // The source is a 2× cursor frame.  Keep a little extra point
            // space so the attached system busy badge is never clipped.
            return NSCursor(image: NSImage(cgImage: frame, size: NSSize(width: 18, height: 26)), hotSpot: NSPoint(x: 3.25, y: 3.25))
        }
    }
}

/// Owns the cursor for a skinned title bar and explicitly restores the
/// window's normal arrow when the pointer leaves it. Cursor rects alone can
/// remain active while a borderless SwiftUI window is being recomposed.
class SkinnedTitleDragNSView: NSView {
    var dragCursor: NSCursor?
    private var cursorTrackingArea: NSTrackingArea?
    private var isCursorInside = false

    private var effectiveCursor: NSCursor { dragCursor ?? SkinCursors.move }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateTrackingAreas()
        window?.invalidateCursorRects(for: self)
        if window == nil {
            isCursorInside = false
        }
    }

    override func updateTrackingAreas() {
        if let cursorTrackingArea {
            removeTrackingArea(cursorTrackingArea)
        }
        super.updateTrackingAreas()

        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        cursorTrackingArea = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: effectiveCursor)
    }

    override func cursorUpdate(with event: NSEvent) {
        guard AppDelegate.shared?.isSkinCursorHandlingEnabled != false else { return }
        effectiveCursor.set()
    }

    override func mouseEntered(with event: NSEvent) {
        isCursorInside = true
        guard AppDelegate.shared?.isSkinCursorHandlingEnabled != false else { return }
        effectiveCursor.set()
    }

    override func mouseExited(with event: NSEvent) {
        isCursorInside = false
    }

    func refreshCursorIfInside() {
        guard isCursorInside,
              AppDelegate.shared?.isSkinCursorHandlingEnabled != false else { return }
        effectiveCursor.set()
    }
}

private final class SkinMaskContainerView: NSView {
    override var isFlipped: Bool { true }
}

/// A classic Winamp region is a hard pixel boundary. Drawing pre-rasterized
/// source-pixel runs avoids both antialiasing and Core Graphics' polygon-edge
/// inclusion rules, either of which can expose the BMP chroma-key colour.
private final class PixelRegionMaskLayer: CALayer {
    var regionRects: [CGRect] = []

    override func draw(in context: CGContext) {
        context.clear(bounds)
        guard !regionRects.isEmpty else { return }
        context.setAllowsAntialiasing(false)
        context.setShouldAntialias(false)
        context.setBlendMode(.copy)
        context.setFillColor(NSColor.white.cgColor)
        context.fill(regionRects)
    }
}

private final class PlayerWindow: NSWindow {
    private var skinRegion: WinampSkinStore.WindowRegion?
    private var skinRegionBaseSize: NSSize?
    private var skinVisibleBounds: CGRect?

    override init(
        contentRect: NSRect,
        styleMask style: NSWindow.StyleMask,
        backing backingStoreType: NSWindow.BackingStoreType,
        defer flag: Bool
    ) {
        super.init(contentRect: contentRect,
                   styleMask: style,
                   backing: backingStoreType,
                   defer: flag)
        hidesOnDeactivate = false
        collectionBehavior = [.managed]
        acceptsMouseMovedEvents = true
        // Cursor selection for classic windows is owned by the Winamp
        // coordinate table in AppDelegate. SwiftUI rebuilds parts of its view
        // hierarchy as playback state changes; allowing AppKit to rebuild the
        // child cursor rectangles at the same time can replace that cursor
        // with the default arrow even though the mouse has not moved.
        disableCursorRects()
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func update() {
        super.update()
        // SwiftUI can update tracking state after the mouse event which chose
        // the Winamp cursor. Reconcile once at the end of that window update;
        // AppDelegate avoids calling NSCursor.set() when it is already right.
        AppDelegate.shared?.refreshSkinCursorIfNeeded(in: self)
    }

    /// Keep the region mask on an AppKit-owned layer. SwiftUI owns the
    /// NSHostingView backing layer and may replace its layer state during a
    /// root-view update, which used to expose the chroma-key corner pixels.
    func installSkinnedContentView(_ hostingView: NSView) {
        let container = SkinMaskContainerView(frame: NSRect(origin: .zero,
                                                             size: contentLayoutRect.size))
        container.wantsLayer = true
        hostingView.frame = container.bounds
        hostingView.autoresizingMask = [.width, .height]
        container.addSubview(hostingView)
        contentView = container
    }

    func applySkinRegion(_ region: WinampSkinStore.WindowRegion?, baseSize: NSSize) {
        skinRegion = region
        skinRegionBaseSize = region == nil ? nil : baseSize
        skinVisibleBounds = nil
        guard let contentView else { return }
        contentView.wantsLayer = true
        guard let region else {
            contentView.layer?.mask = nil
            return
        }
        let mask = PixelRegionMaskLayer()
        mask.frame = contentView.bounds
        mask.contentsScale = backingScaleFactor
        mask.allowsEdgeAntialiasing = false
        let regionRects = region.pixelMaskRects(in: contentView.bounds.size,
                                                baseSize: baseSize)
        mask.regionRects = regionRects
        if var bounds = regionRects.first {
            for rect in regionRects.dropFirst() {
                bounds = bounds.union(rect)
            }
            skinVisibleBounds = bounds
        }
        mask.setNeedsDisplay()
        contentView.layer?.mask = mask
    }

    /// Returns the visible skin bounds in window coordinates. REGION.TXT uses
    /// a top-left origin, while an NSWindow frame uses a bottom-left origin.
    func visibleSkinFrame(for frame: NSRect) -> NSRect? {
        guard let contentView, let skinVisibleBounds else { return nil }
        let contentSize = contentView.bounds.size
        let scaleX = frame.width / max(1, contentSize.width)
        let scaleY = frame.height / max(1, contentSize.height)
        return NSRect(
            x: frame.minX + skinVisibleBounds.minX * scaleX,
            y: frame.minY + (contentSize.height - skinVisibleBounds.maxY) * scaleY,
            width: skinVisibleBounds.width * scaleX,
            height: skinVisibleBounds.height * scaleY
        )
    }

    override func sendEvent(_ event: NSEvent) {
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type),
           let region = skinRegion,
           let baseSize = skinRegionBaseSize,
           let contentView,
           !region.contains(contentView.convert(event.locationInWindow, from: nil),
                            in: contentView.bounds.size,
                            baseSize: baseSize,
                            isFlipped: contentView.isFlipped) {
            return
        }
        // Keep the original mouse-down/up pair intact: SwiftUI drag gestures
        // depend on receiving both from the same event sequence. When a panel
        // is activated by this click, force a display after dispatching its
        // mouse-down so the skin can show the pressed frame immediately.
        let activatesPanel = event.type == .leftMouseDown && !isKeyWindow
        if activatesPanel {
            AppDelegate.shared?.bringPlayerWindowsToFront(active: self)
        }
        super.sendEvent(event)
        if activatesPanel {
            contentView?.layoutSubtreeIfNeeded()
            contentView?.displayIfNeeded()
        }
        // Winamp resolves the cursor for the complete window in WM_SETCURSOR.
        // SwiftUI/AppKit child views can otherwise restore the system arrow
        // after their own event handling, especially inside Playlist Editor.
        switch event.type {
        case .mouseMoved, .cursorUpdate,
             .mouseEntered, .mouseExited,
             .leftMouseDown, .leftMouseUp, .leftMouseDragged,
             .rightMouseDown, .rightMouseUp, .rightMouseDragged,
             .otherMouseDown, .otherMouseUp, .otherMouseDragged:
            AppDelegate.shared?.updateSkinCursor(event)
        default:
            break
        }
    }
}

final class WindowFocusState: ObservableObject {
    @Published var isKey = true
}

final class WindowShadeState: ObservableObject {
    @Published var isEnabled = false
}

final class EqualizerWindowState: ObservableObject {
    @Published var isVisible = false
}

final class PlaylistWindowState: ObservableObject {
    @Published var isVisible = false
}

final class InfoWindowState: ObservableObject {
    @Published var isVisible = false
}

final class VisualizationWindowState: ObservableObject {
    @Published var isVisible = false
}

final class AlwaysOnTopState: ObservableObject {
    @Published var isEnabled = false
}

enum SettingsTab: Hashable {
    case general
    case skin
    case output
    case system
}

final class SettingsWindowState: ObservableObject {
    @Published var isVisible = false
    @Published var selectedTab: SettingsTab = .general
}

enum RatingAdaptationPeriod: Int, CaseIterable, Identifiable {
    case fast = 10, medium = 30, slow = 100, verySlow = 250
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .fast: return "Fast adaptation — 10 plays"
        case .medium: return "Medium adaptation — 30 plays"
        case .slow: return "Slow adaptation — 100 plays"
        case .verySlow: return "Very slow adaptation — 250 plays"
        }
    }
}

final class RatingPreferences: ObservableObject {
    static let shared = RatingPreferences()
    private enum Key { static let showStars = "macAmp.rating.showStars"; static let enableAll = "macAmp.rating.enableAll"; static let period = "macAmp.rating.adaptationPeriod" }
    @Published var showsStars: Bool { didSet { UserDefaults.standard.set(showsStars, forKey: Key.showStars) } }
    @Published var enableForAllPlaylists: Bool { didSet { UserDefaults.standard.set(enableForAllPlaylists, forKey: Key.enableAll) } }
    @Published var adaptationPeriod: RatingAdaptationPeriod { didSet { UserDefaults.standard.set(adaptationPeriod.rawValue, forKey: Key.period) } }
    private init() {
        showsStars = UserDefaults.standard.bool(forKey: Key.showStars)
        enableForAllPlaylists = UserDefaults.standard.bool(forKey: Key.enableAll)
        adaptationPeriod = RatingAdaptationPeriod(rawValue: UserDefaults.standard.object(forKey: Key.period) as? Int ?? 30) ?? .medium
    }
}

final class EqualizerFocusState: ObservableObject { @Published var isKey = false }
final class EqualizerShadeState: ObservableObject { @Published var isEnabled = false }
final class PlaylistFocusState: ObservableObject { @Published var isKey = false }
final class PlaylistShadeState: ObservableObject { @Published var isEnabled = false }
final class PlaylistLayout: ObservableObject {
    @Published var width: CGFloat = 275
    @Published var height: CGFloat = 232
}

/// Owns popup menu tracking so a new button cannot inherit the previous
/// button's menu while AppKit is still finishing the prior mouse event.
private final class PopupMenuCoordinator {
    static let shared = PopupMenuCoordinator()

    private weak var activeMenu: NSMenu?

    private init() {}

    func present(_ menu: NSMenu,
                 in view: NSView,
                 at location: NSPoint,
                 onClosed: @escaping () -> Void = {}) {
        activeMenu?.cancelTracking()
        activeMenu = menu

        guard activeMenu === menu else {
            onClosed()
            return
        }

        menu.popUp(positioning: nil, at: location, in: view)
        if activeMenu === menu {
            activeMenu = nil
        }
        onClosed()
    }
}

/// Per-editor presentation state.  It deliberately lives beside the window,
/// rather than in PlaylistModel, so model persistence remains AppKit-free.
private final class PlaylistWindowContext {
    let model: PlaylistModel
    let focus = PlaylistFocusState()
    let shade = PlaylistShadeState()
    let layout = PlaylistLayout()
    init(_ model: PlaylistModel, interfaceScale: CGFloat) {
        self.model = model
        shade.isEnabled = model.isWindowShaded
        if let frame = model.windowFrame {
            layout.width = max(275, model.unshadedWindowWidth ?? frame.width / interfaceScale)
            // A magnetized resize can end between grid steps. Restore that
            // exact height so the saved origin also preserves the top edge.
            layout.height = max(SkinWindowGeometry.fullWindowHeight,
                                model.unshadedWindowHeight ?? frame.height / interfaceScale)
        }
    }
}

/// Captures a connected set of touching player windows before a scale change.
/// Origins are stored relative to one member so the whole group can be
/// reconstructed after every panel receives its new scaled size.
private struct AttachedWindowScaleGroup {
    let anchor: NSWindow
    let members: [NSWindow]
    let offsets: [ObjectIdentifier: NSPoint]
}

/// Header controls use AppKit mouse tracking so the skin's pressed frame is
/// always shown and the action is delivered even when the panel was inactive.
struct SkinTitleControlHotspot: NSViewRepresentable {
    let normalImage: NSImage?
    let pressedImage: NSImage?
    let action: () -> Void

    func makeNSView(context: Context) -> SkinTitleControlNSView {
        let view = SkinTitleControlNSView()
        view.normalImage = normalImage
        view.pressedImage = pressedImage
        view.action = action
        return view
    }

    func updateNSView(_ nsView: SkinTitleControlNSView, context: Context) {
        nsView.normalImage = normalImage
        nsView.pressedImage = pressedImage
        nsView.action = action
        nsView.needsDisplay = true
    }
}

final class SkinTitleControlNSView: NSView {
    var normalImage: NSImage?
    var pressedImage: NSImage?
    var action: (() -> Void)?
    private var isPressed = false { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        (isPressed ? pressedImage : normalImage)?.draw(in: bounds, from: .zero, operation: .copy, fraction: 1)
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        displayIfNeeded()
        var invoke = false
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp {
                invoke = bounds.contains(convert(next.locationInWindow, from: nil))
                break
            }
        }
        isPressed = false
        if invoke { action?() }
    }
}

private enum StatusBarIconMode: String, CaseIterable, Identifiable {
    case application, playbackStatus
    var id: String { rawValue }
    var title: String { self == .application ? "Application icon" : "Playback status" }
}

private enum StatusBarClickAction: String, CaseIterable, Identifiable {
    case showApplication, togglePlayback, nextTrack, playbackMenu
    var id: String { rawValue }
    var title: String {
        switch self {
        case .showApplication: return "Show application"
        case .togglePlayback: return "Toggle play/pause"
        case .nextTrack: return "Next track"
        case .playbackMenu: return "Playback menu"
        }
    }
}

private final class StatusBarPreferences: ObservableObject {
    private enum Key { static let tray = "statusBar.showTray"; static let icon = "statusBar.icon"; static let left = "statusBar.left"; static let right = "statusBar.right" }
    @Published private(set) var showsTray: Bool
    @Published var iconMode: StatusBarIconMode { didSet { store() } }
    @Published var leftAction: StatusBarClickAction { didSet { store() } }
    @Published var rightAction: StatusBarClickAction { didSet { store() } }
    var onChange: (() -> Void)?

    init(defaults: UserDefaults = .standard) {
        let savedTray = defaults.object(forKey: Key.tray) as? Bool ?? false
        showsTray = savedTray
        iconMode = StatusBarIconMode(rawValue: defaults.string(forKey: Key.icon) ?? "") ?? .application
        leftAction = StatusBarClickAction(rawValue: defaults.string(forKey: Key.left) ?? "") ?? .showApplication
        rightAction = StatusBarClickAction(rawValue: defaults.string(forKey: Key.right) ?? "") ?? .playbackMenu
    }

    func setShowsTray(_ value: Bool) { showsTray = value; store() }
    private func store() {
        let defaults = UserDefaults.standard
        defaults.set(showsTray, forKey: Key.tray)
        defaults.set(iconMode.rawValue, forKey: Key.icon); defaults.set(leftAction.rawValue, forKey: Key.left); defaults.set(rightAction.rawValue, forKey: Key.right)
        onChange?()
    }
}

/// Finder's default-app choice belongs to a content type, which can cover
/// several extensions (for example M3U and M3U8). The
/// document declarations in Info.plist make macAmp appear in Finder's “Open
/// With” menu regardless of this preference; this object changes only the
/// default handler selected by the checkboxes in Settings.
private final class FileAssociationPreferences: ObservableObject {
    struct Association: Identifiable {
        let id: String
        var extensions: [String]
    }

    struct Group: Identifiable {
        let id: String
        let title: String
        let extensions: [String]
        let associations: [Association]

        init(id: String, title: String, extensions: [String]) {
            self.id = id
            self.title = title
            self.extensions = extensions
            var associations: [Association] = []
            for fileExtension in extensions {
                let identifier = UTType(filenameExtension: fileExtension)?.identifier
                    ?? "ru.aleksandr.macAmp.file.\(fileExtension)"
                if let index = associations.firstIndex(where: { $0.id == identifier }) {
                    associations[index].extensions.append(fileExtension)
                } else {
                    associations.append(Association(id: identifier, extensions: [fileExtension]))
                }
            }
            self.associations = associations
        }
    }

    static let groups: [Group] = [
        Group(id: "music", title: "Music", extensions: PlaylistManager.supportedExtensions.sorted()),
        Group(id: "playlists", title: "Playlists", extensions: ["m3u", "m3u8", "pls"]),
        Group(id: "other", title: "Other", extensions: ["wsz", "eqf", "q1"])
    ]
    private static let associationsByExtension = Dictionary(uniqueKeysWithValues:
        groups.flatMap(\.associations).flatMap { association in
            association.extensions.map { ($0, association) }
        }
    )

    private enum Key {
        static let previousHandlerPrefix = "macAmp.fileAssociation.previousHandler."
    }

    @Published private(set) var changeRevision = 0
    @Published private(set) var statusMessage: String?
    @Published private(set) var pendingContentTypes = Set<String>()
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ru.aleksandr.macAmp", category: "file-associations")

    func isAssociated(_ fileExtension: String) -> Bool {
        guard let bundleIdentifier = Bundle.main.bundleIdentifier,
              let handler = defaultHandler(for: fileExtension) else {
            return false
        }
        return handler == bundleIdentifier
    }

    func isUpdating(_ fileExtension: String) -> Bool {
        pendingContentTypes.contains(contentTypeIdentifier(for: fileExtension))
    }

    func setAssociated(_ shouldAssociate: Bool, fileExtension: String) {
        guard let bundleIdentifier = Bundle.main.bundleIdentifier else { return }
        let identifier = contentTypeIdentifier(for: fileExtension)
        guard !pendingContentTypes.contains(identifier),
              isAssociated(fileExtension) != shouldAssociate else { return }
        let aliases = Self.associationsByExtension[fileExtension]?.extensions ?? [fileExtension]
        let key = Key.previousHandlerPrefix + identifier
        let legacyKeys = aliases.map { Key.previousHandlerPrefix + $0 }
        // Older versions saved the previous app under just the clicked
        // extension. Read every alias so an M3U choice can be undone via M3U8.
        let previousHandler = ([key] + legacyKeys).compactMap {
            UserDefaults.standard.string(forKey: $0)
        }.first(where: { $0 != bundleIdentifier })
        let handlerToRestore = shouldAssociate ? bundleIdentifier : previousHandler
        guard let handlerToRestore else {
            statusMessage = "Choose another default application for \(aliases.map { ".\($0)" }.joined(separator: " / ")) in Finder’s Get Info window."
            changeRevision &+= 1
            return
        }
        let currentHandler = defaultHandler(for: fileExtension)
        let finish: (Error?) -> Void = { [weak self] error in
            guard let self else { return }
            self.pendingContentTypes.remove(identifier)
            if let error {
                let nsError = error as NSError
                self.statusMessage = "macOS could not update .\(fileExtension): \(error.localizedDescription)"
                self.logger.error("File association failed; type=\(identifier, privacy: .public); extension=\(fileExtension, privacy: .public); handler=\(handlerToRestore, privacy: .public); error=\(nsError.domain, privacy: .public)/\(nsError.code); description=\(nsError.localizedDescription, privacy: .public)")
            } else {
                if shouldAssociate, let currentHandler, currentHandler != bundleIdentifier {
                    UserDefaults.standard.set(currentHandler, forKey: key)
                } else if !shouldAssociate {
                    ([key] + legacyKeys).forEach { UserDefaults.standard.removeObject(forKey: $0) }
                }
                self.statusMessage = nil
            }
            self.changeRevision &+= 1
        }
        pendingContentTypes.insert(identifier)
        if #available(macOS 12.0, *), let contentType = UTType(identifier) {
            let applicationURL = shouldAssociate
                ? Bundle.main.bundleURL
                : NSWorkspace.shared.urlForApplication(withBundleIdentifier: handlerToRestore)
            guard let applicationURL else {
                finish(NSError(domain: NSOSStatusErrorDomain, code: Int(kLSApplicationNotFoundErr)))
                return
            }
            // Use the consent-aware API both to select macAmp and to restore
            // the previous app. Never pass a null handler to LaunchServices.
            NSWorkspace.shared.setDefaultApplication(at: applicationURL, toOpen: contentType) { error in
                DispatchQueue.main.async { finish(error) }
            }
            return
        }
        let status = LSSetDefaultRoleHandlerForContentType(identifier as CFString, .all, handlerToRestore as CFString)
        finish(status == noErr ? nil : NSError(domain: NSOSStatusErrorDomain, code: Int(status)))
    }

    func setAssociated(_ shouldAssociate: Bool, in group: Group) {
        group.associations.forEach { association in
            if let fileExtension = association.extensions.first {
                setAssociated(shouldAssociate, fileExtension: fileExtension)
            }
        }
    }

    private func defaultHandler(for fileExtension: String) -> String? {
        LSCopyDefaultRoleHandlerForContentType(
            contentTypeIdentifier(for: fileExtension) as CFString,
            .all
        )?.takeRetainedValue() as String?
    }

    private func contentTypeIdentifier(for fileExtension: String) -> String {
        Self.associationsByExtension[fileExtension]?.id
            ?? UTType(filenameExtension: fileExtension)?.identifier
            ?? "ru.aleksandr.macAmp.file.\(fileExtension)"
    }
}

private enum StatusBarImages {
    static let application = makeApplication()
    static let play = makeGlyph("play")
    static let pause = makeGlyph("pause")
    static let stop = makeGlyph("stop")

    private static func canvas(_ draw: () -> Void) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18)); image.lockFocus(); draw(); image.unlockFocus(); return image
    }
    private static func makeApplication() -> NSImage {
        canvas {
            NSColor.black.setFill()
            let diamond = NSBezierPath(); diamond.move(to: NSPoint(x: 9, y: 17)); diamond.line(to: NSPoint(x: 18, y: 9)); diamond.line(to: NSPoint(x: 9, y: 1)); diamond.line(to: NSPoint(x: 0, y: 9)); diamond.close(); diamond.fill()
            // Match the application mark: the bolt runs bottom-left to
            // top-right and deliberately protrudes beyond the diamond at both
            // ends instead of being contained by it.
            let bolt = NSBezierPath()
            bolt.move(to: NSPoint(x: 18, y: 15.5))
            bolt.line(to: NSPoint(x: 9.5, y: 9.5))
            bolt.line(to: NSPoint(x: 14, y: 8.6))
            bolt.line(to: NSPoint(x: 0, y: 0.5))
            bolt.line(to: NSPoint(x: 7.5, y: 7.4))
            bolt.line(to: NSPoint(x: 4, y: 8.4))
            bolt.close()
            NSGraphicsContext.current?.compositingOperation = .clear; bolt.lineWidth = 3.2; bolt.stroke()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            NSColor.black.setFill(); bolt.fill()
            NSColor.black.setStroke(); bolt.lineWidth = 0.8; bolt.stroke()
        }
    }
    private static func makeGlyph(_ glyph: String) -> NSImage {
        canvas {
            NSColor.black.setFill()
            switch glyph {
            case "play": let path = NSBezierPath(); path.move(to: NSPoint(x: 5, y: 3)); path.line(to: NSPoint(x: 15, y: 9)); path.line(to: NSPoint(x: 5, y: 15)); path.close(); path.fill()
            case "pause": NSBezierPath(roundedRect: NSRect(x: 4, y: 3, width: 3.5, height: 12), xRadius: 1, yRadius: 1).fill(); NSBezierPath(roundedRect: NSRect(x: 10.5, y: 3, width: 3.5, height: 12), xRadius: 1, yRadius: 1).fill()
            default: NSBezierPath(roundedRect: NSRect(x: 4, y: 4, width: 10, height: 10), xRadius: 1, yRadius: 1).fill()
            }
        }
    }
}

@NSApplicationMain
class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {

    static weak var shared: AppDelegate?
    var currentInterfaceScale: Double { interfaceScale.factor }
    var window: NSWindow!
    private var isReadyToOpenFiles = false
    private var pendingFileOpenRequests: [[URL]] = []
    private let interfaceScale = InterfaceScale()
    private let playlistFontScale = PlaylistFontScale()
    private let timeDisplayPreference = TimeDisplayPreference()
    private let windowFocus = WindowFocusState()
    private let windowShade = WindowShadeState()
    private let equalizerState = EqualizerWindowState()
    private let playlistState = PlaylistWindowState()
    private let infoState = InfoWindowState()
    private let visualizationState = VisualizationWindowState()
    private let alwaysOnTopState = AlwaysOnTopState()
    private let settingsWindowState = SettingsWindowState()
    private let equalizerFocus = EqualizerFocusState()
    private let equalizerShade = EqualizerShadeState()
    private let playlistFocus = PlaylistFocusState()
    private let playlistShade = PlaylistShadeState()
    private let playlistLayout = PlaylistLayout()
    private let playback = PlaybackController()
    private struct PlaybackRatingEvent { let playlistID: UUID; let entryID: UUID; var invalidated = false }
    private var playbackRatingEvent: PlaybackRatingEvent?
    private let trackNotifications = TrackNotificationController()
    private let statusBarPreferences = StatusBarPreferences()
    private let fileAssociationPreferences = FileAssociationPreferences()
    private var statusItem: NSStatusItem?
    private var pendingTrackNotification: (entry: PlaylistEntry, shouldNotify: Bool)?
    /// A file opened with the "Play file" preference is not inserted into a
    /// playlist. Keep its source separate so reaching the end does not
    /// accidentally advance the active playlist.
    private var standalonePlaybackURL: URL?
    /// Winamp's Stop after Current mode: let the current source finish, then
    /// suppress the usual playlist advance exactly once.
    private var stopsAfterCurrentTrack = false
    private let playlistManager = PlaylistManager()
    private var preferencesWindow: NSWindow?
    private var equalizerWindow: NSWindow?
    private var playlistWindow: NSWindow?
    private var infoWindow: NSWindow?
    private var tagEditorWindow: NSWindow?
    private weak var tagEditorPanelView: TagEditorPanelView?
    private var visualizationWindow: NSWindow?
    private let infoFocus = WindowFocusState()
    private let visualizationFocus = WindowFocusState()
    private let infoModel = InfoWindowModel()
    private let tagEditorModel = TagEditorModel()
    private var infoTargetURL: URL?
    private var tagEditorContext: (playlistID: UUID, entryID: UUID)?
    private var tagEditorStandaloneURL: URL?
    // Keep the default auxiliary windows close to their original size while
    // placing them on the common 29 px height grid from the first display.
    private var infoLogicalSize = NSSize(width: 250, height: SkinWindowGeometry.verticalResizeStep * 11)
    private var visualizationLogicalSize = NSSize(width: 250, height: SkinWindowGeometry.verticalResizeStep * 11)
    private var playlistWindows: [UUID: NSWindow] = [:]
    private var playlistWindowContexts: [UUID: PlaylistWindowContext] = [:]
    private weak var lastActivePlaylistWindow: NSWindow?
    private var isEqualizerDocked = true
    private var equalizerDockOffset = NSPoint(x: 0, y: -116)
    private var equalizerWasMoved = false
    private var isRepositioningEqualizer = false
    private var isPlaylistDocked = true
    private var playlistDockOffset = NSPoint(x: 275, y: -116)
    private var lastAppliedInterfaceScale: CGFloat = 1
    private var playlistWasMoved = false
    private var isRepositioningPlaylist = false
    // Windows that were physically connected to the main player when its
    // title-bar drag began.  This is deliberately a group rather than a
    // single "docked playlist": every Playlist Editor is an equal window and
    // can be connected through another editor.
    private var mainDragGroupWindows: [NSWindow] = []
    private var mainDragExternalWindows: [NSWindow] = []
    private var mainDragWindowOffsets: [ObjectIdentifier: NSPoint] = [:]
    private var mainDragLastOrigin: NSPoint?
    private var mainDragShadowStates: [ObjectIdentifier: Bool] = [:]
    /// Suppresses persistence and legacy docking observers while a title-bar
    /// gesture moves a connected window group every drag tick.
    private var isMovingMainDragGroup = false
    private var scaleObserver: Any?
    private var focusObservers: [Any] = []
    private var isExplicitTerminationRequested = false
    private var persistenceCancellables = Set<AnyCancellable>()
    private var playingEntryTitleCancellable: AnyCancellable?
    private(set) var isRemovingPlaylistFiles = false
    private let playlistFileRemovalQueue = DispatchQueue(label: "macAmp.playlist.file-removal", qos: .userInitiated)
    private var pendingPersistenceWorkItem: DispatchWorkItem?
    private var pendingSkinRegionUpdate: DispatchWorkItem?
    private var lastNowPlayingUpdate = Date.distantPast
    private var lastNowPlayingTitle = ""
    private var lastNowPlayingIsPlaying = false
    private var lastDirectMediaKeyEvent = Date.distantPast
    private var mediaKeyMonitor: Any?
    private var keyboardShortcutMonitor: Any?
    private var skinCursorRunLoopObserver: CFRunLoopObserver?
    private var wasSkinCursorHandlingSuspended = false
    private var jumpToFileController: JumpToFileController?
    private var controlsMenu: NSMenu?
    private weak var windowMenu: NSMenu?
    private let persistentStateKey = "macAmp.applicationPersistentState.v1"

    private struct PersistentState: Codable {
        var volume: Double
        var balance: Double
        var shuffle: Bool
        var repeatTrack: Bool
        var mainShade: Bool
        var equalizerVisible: Bool
        var equalizerShade: Bool
        var playlistVisible: Bool
        var playlistShade: Bool
        var playlistWidth: Double
        var playlistHeight: Double
        var mainOriginX: Double
        var mainOriginY: Double
        var equalizerOriginX: Double?
        var equalizerOriginY: Double?
        var playlistOriginX: Double?
        var playlistOriginY: Double?
        // Optional for compatibility with state snapshots created before the
        // Info window became persistent.
        var infoVisible: Bool?
        var infoWidth: Double?
        var infoHeight: Double?
        var infoOriginX: Double?
        var infoOriginY: Double?
        var visualizationVisible: Bool?
        var visualizationWidth: Double?
        var visualizationHeight: Double?
        var visualizationOriginX: Double?
        var visualizationOriginY: Double?
        var equalizerDocked: Bool
        var playlistDocked: Bool
        var equalizer: EqualizerPersistentState
    }


    func applicationDidFinishLaunching(_ aNotification: Notification) {
        AppDelegate.shared = self
        trackNotifications.configure()
        trackNotifications.onPause = { [weak self] in self?.pausePlayback() }
        trackNotifications.onNext = { [weak self] in self?.playlistTransportAction(4) }
        trackNotifications.onShowWindows = { [weak self] in self?.showWindowsFromNotification() }
        if playback.dlnaDevices.discoverAtLaunch { playback.dlnaDevices.refresh() }
        playback.restoreOutputDeviceAtLaunch()
        restorePersistentState()
        playback.onTrackFinished = { [weak self] in
            guard let self else { return }
            self.evaluateAutomaticRating(completed: true)
            if self.stopsAfterCurrentTrack {
                self.stopsAfterCurrentTrack = false
                self.stopPlayback()
            } else if self.standalonePlaybackURL != nil {
                self.standalonePlaybackURL = nil
                self.stopPlayback()
            } else {
                self.advancePlaylistAfterTrackFinished()
            }
        }
        playback.onPlaybackError = { [weak self] url in
            guard let self else { return }
            if self.stopsAfterCurrentTrack {
                self.stopsAfterCurrentTrack = false
                self.stopPlayback()
                return
            }
            if self.standalonePlaybackURL == url {
                self.standalonePlaybackURL = nil
                self.pendingTrackNotification = nil
                self.trackNotifications.invalidate(removeDelivered: true)
                return
            }
            self.playlistManager.markPlaybackErrorForActiveEntry(url: url)
            self.advancePlaylistAfterTrackFinished()
        }
        playback.onStreamMetadata = { [weak self] url, title in
            self?.playlistManager.updateStreamMetadata(title, for: url)
            self?.infoModel.updateStreamMetadata(title, for: url)
        }
        playback.onBitrateUpdated = { [weak self] url, bitrate in
            self?.infoModel.updateStreamBitrate(bitrate, for: url)
        }
        playback.onStreamFormatUpdated = { [weak self] url, sampleRate, channels in
            self?.infoModel.updateStreamFormat(sampleRate: sampleRate, channels: channels, for: url)
        }
        playback.onPlaybackReady = { [weak self] url in
            guard let self else { return }
            self.playlistManager.clearPlaybackErrorForActiveEntry(url: url)
            if let pending = self.pendingTrackNotification {
                self.pendingTrackNotification = nil
                if pending.shouldNotify && !self.hasFocusedPlayerWindow {
                    var artist = pending.entry.artist
                    var title = pending.entry.trackTitle ?? pending.entry.title
                    if artist == nil, pending.entry.trackTitle == nil,
                       let inferred = TrackNotificationController.artistAndTitle(
                        fromFilename: pending.entry.url.deletingPathExtension().lastPathComponent
                       ) {
                        artist = inferred.artist
                        title = inferred.title
                    }
                    let duration = pending.entry.duration ?? (self.playback.duration > 0 ? self.playback.duration : nil)
                    self.trackNotifications.show(artist: artist, title: title, duration: duration)
                }
            }
            // The visualizer uses a distinct profile for every new track. The
            // state change is inexpensive while hidden; rendering remains
            // paused until VisualizationPanelView considers the window visible.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                (self.visualizationWindow?.contentView as? VisualizationPanelView)?
                    .playbackDidStartNewTrack(title: self.playback.title,
                                              generation: self.playback.currentTrackGeneration)
            }
        }
        // Create the SwiftUI view that provides the window contents.
        let contentView = ContentView(
            playback: playback,
            interfaceScale: interfaceScale,
            timeDisplayPreference: timeDisplayPreference,
            windowFocus: windowFocus,
            windowShade: windowShade,
            equalizerState: equalizerState,
            playlistState: playlistState,
            infoState: infoState,
            visualizationState: visualizationState,
            alwaysOnTopState: alwaysOnTopState,
            settingsWindowState: settingsWindowState
        )

        // Create the window and set the content view. 
        window = PlayerWindow(
            contentRect: NSRect(x: 0, y: 0, width: 275, height: 116),
            styleMask: .borderless,
            backing: .buffered, defer: false)
        window.center()
        window.isMovableByWindowBackground = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.setFrameAutosaveName("Main Window")
        (window as? PlayerWindow)?.installSkinnedContentView(NSHostingView(rootView: contentView))
        applyInterfaceScale()
        if hasRestoredMainOrigin { window.setFrameOrigin(restoredMainOrigin) }
        window.makeKeyAndOrderFront(nil)
        focusObservers = [
            NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification,
                                                   object: window,
                                                   queue: .main) { [weak self] _ in
                self?.windowFocus.isKey = true
            },
            NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                                                   object: window,
                                                   queue: .main) { [weak self] _ in
                self?.windowFocus.isKey = false
            },
            NotificationCenter.default.addObserver(forName: NSWindow.didMiniaturizeNotification,
                                                   object: window,
                                                   queue: .main) { [weak self] _ in
                self?.refreshInterfaceVisibility()
            },
            NotificationCenter.default.addObserver(forName: NSWindow.didDeminiaturizeNotification,
                                                   object: window,
                                                   queue: .main) { [weak self] _ in
                self?.refreshInterfaceVisibility()
            },
            NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                                                   object: window,
                                                   queue: .main) { [weak self] _ in
                self?.refreshInterfaceVisibility()
            },
            NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
                                                   object: NSApp,
                                                   queue: .main) { [weak self] _ in
                self?.refreshInterfaceVisibility()
            },
            NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                   object: NSApp,
                                                   queue: .main) { [weak self] _ in
                self?.raiseVisiblePlayerWindows()
                self?.refreshInterfaceVisibility()
            }
        ]
        refreshInterfaceVisibility()
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification,
                                               object: window,
                                               queue: .main) { [weak self] _ in
            // The title-bar drag already moves its complete connected group
            // from fixed offsets. Running the old one-window docking paths in
            // addition to that makes every mouse event reposition panels
            // repeatedly and causes visible lag.
            guard let self, self.mainDragLastOrigin == nil else { return }
            self.moveDockedEqualizer()
            self.moveDockedPlaylist()
            self.schedulePersistentStateSave()
        }
        removeFormatMenu()
        connectFileMenu()
        connectPreferencesMenu()
        connectQuitMenu()
        connectControlsMenu()
        statusBarPreferences.onChange = { [weak self] in self?.refreshStatusItem() }
        refreshStatusItem()
        installSkinCursorRunLoopObserver()
        playback.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.updateStatusItemImage() }
        }.store(in: &persistenceCancellables)
        connectWindowMenu()
        installPlaybackShortcuts()
        installMediaKeyHandling()
        observeNowPlayingState()

        scaleObserver = NotificationCenter.default.addObserver(forName: .macAmpInterfaceScaleDidChange,
                                                                object: interfaceScale,
                                                                queue: .main) { [weak self] _ in
            self?.applyInterfaceScale()
        }

        WinampSkinStore.shared.objectWillChange.sink { [weak self] _ in
            self?.scheduleSkinRegionUpdate()
        }.store(in: &persistenceCancellables)

        restoreAuxiliaryWindows()
        observePersistentState()
        // Write the current schema immediately, including on a first launch
        // after a persistence-format update.
        savePersistentState()

        // AppKit can deliver openFiles before didFinishLaunching. Wait until
        // windows, playback callbacks and restored state are ready, then reply
        // to each request after processing it in arrival order.
        isReadyToOpenFiles = true
        let fileOpenRequests = pendingFileOpenRequests
        pendingFileOpenRequests.removeAll()
        for urls in fileOpenRequests {
            let didOpen = handleOpenedFiles(urls)
            NSApp.reply(toOpenOrPrint: didOpen ? .success : .failure)
        }
    }

    func applicationWillTerminate(_ aNotification: Notification) {
        playback.stopDLNA()
        trackNotifications.invalidate(removeDelivered: true)
        if let mediaKeyMonitor { NSEvent.removeMonitor(mediaKeyMonitor) }
        if let keyboardShortcutMonitor { NSEvent.removeMonitor(keyboardShortcutMonitor) }
        if let skinCursorRunLoopObserver {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), skinCursorRunLoopObserver, .commonModes)
            CFRunLoopObserverInvalidate(skinCursorRunLoopObserver)
        }
        pendingPersistenceWorkItem?.cancel()
        playlistManager.cancelFolderScans()
        playlistManager.cancelAllSorting()
        playlistManager.flushSave()
        savePersistentState()
        playback.stop()
    }

    /// AppKit resolves cursor rectangles late in the main run loop. Resolve
    /// the Winamp cursor once after that phase from the actual frontmost window
    /// under the pointer, so updates from another skin window cannot win.
    private func installSkinCursorRunLoopObserver() {
        guard skinCursorRunLoopObserver == nil else { return }
        let observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault,
            CFRunLoopActivity.beforeWaiting.rawValue,
            true,
            CFIndex(NSApplication.resetCursorRectsRunLoopOrdering + 1)
        ) { [weak self] _, _ in
            self?.reassertFrontmostSkinCursor()
        }
        skinCursorRunLoopObserver = observer
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    private func reassertFrontmostSkinCursor() {
        guard isSkinCursorHandlingEnabled else {
            if !wasSkinCursorHandlingSuspended {
                wasSkinCursorHandlingSuspended = true
                NSCursor.arrow.set()
                if let keyWindow = NSApp.keyWindow,
                   keyWindow.areCursorRectsEnabled,
                   let contentView = keyWindow.contentView {
                    keyWindow.invalidateCursorRects(for: contentView)
                }
            }
            return
        }
        wasSkinCursorHandlingSuspended = false

        let screenPoint = NSEvent.mouseLocation
        let windowNumber = NSWindow.windowNumber(
            at: screenPoint,
            belowWindowWithWindowNumber: 0
        )
        guard let sourceWindow = NSApp.window(withWindowNumber: windowNumber),
              sourceWindow.isVisible,
              isSkinnedPlayerWindow(sourceWindow),
              let contentView = sourceWindow.contentView else { return }
        let windowPoint = sourceWindow.convertPoint(fromScreen: screenPoint)
        let contentPoint = contentView.convert(windowPoint, from: nil)
        guard contentView.bounds.contains(contentPoint) else { return }
        updateSkinCursor(in: sourceWindow, at: windowPoint, force: true)
    }

    private func installPlaybackShortcuts() {
        keyboardShortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .mouseMoved]) { [weak self] event in
            guard let self else { return event }
            if event.type == .mouseMoved {
                self.updateSkinCursor(event)
                return event
            }
            return self.handleLocalPlaybackShortcut(event) ? nil : event
        }
    }

    private func updateInfoHoverCursor(in sourceWindow: NSWindow, at windowPoint: NSPoint) {
        guard sourceWindow === infoWindow,
              let panel = infoWindow?.contentView as? InfoPanelView else { return }
        panel.updateHoverCursor(at: windowPoint)
    }

    /// Native Settings, metadata editors and system panels must retain their
    /// own AppKit cursors while focused. A nil key window is a transient state
    /// during activation and must not disable the player surface.
    var isSkinCursorHandlingEnabled: Bool {
        guard let keyWindow = NSApp.keyWindow else { return true }
        return isSkinnedPlayerWindow(keyWindow)
    }

    /// Winamp selects a cursor from a coordinate table for every classic
    /// player window. SwiftUI controls do not expose AppKit cursor rectangles
    /// for their complete hit areas, so keep the same table at the window
    /// boundary and update it from the local mouse stream.
    func updateSkinCursor(_ event: NSEvent) {
        guard isSkinCursorHandlingEnabled,
              let sourceWindow = event.window,
              isSkinnedPlayerWindow(sourceWindow) else { return }
        updateSkinCursor(in: sourceWindow, at: event.locationInWindow)
    }

    /// Reconciles cursor state after an AppKit window update. Playback changes
    /// can rebuild SwiftUI tracking state without producing a new mouse event,
    /// so event-only cursor ownership leaves the default arrow visible until
    /// the pointer moves again.
    func refreshSkinCursorIfNeeded(in sourceWindow: NSWindow) {
        guard isSkinCursorHandlingEnabled,
              sourceWindow.isVisible,
              isSkinnedPlayerWindow(sourceWindow),
              let contentView = sourceWindow.contentView else { return }
        let windowPoint = sourceWindow.convertPoint(fromScreen: NSEvent.mouseLocation)
        let contentPoint = contentView.convert(windowPoint, from: nil)
        guard contentView.bounds.contains(contentPoint) else { return }
        updateSkinCursor(in: sourceWindow, at: windowPoint)
    }

    private func updateSkinCursor(
        in sourceWindow: NSWindow,
        at windowPoint: NSPoint,
        force: Bool = false
    ) {
        let scale = max(CGFloat(interfaceScale.factor), 0.0001)
        let contentBounds = sourceWindow.contentView?.bounds
            ?? NSRect(origin: .zero, size: sourceWindow.frame.size)
        let logicalWidth = contentBounds.width / scale
        let logicalHeight = contentBounds.height / scale
        let point = NSPoint(
            x: (windowPoint.x - contentBounds.minX) / scale,
            y: logicalHeight - (windowPoint.y - contentBounds.minY) / scale
        )

        let cursor: NSCursor
        if sourceWindow === window {
            cursor = mainWindowCursor(at: point, isWindowShaded: windowShade.isEnabled)
        } else if sourceWindow === equalizerWindow {
            cursor = equalizerWindowCursor(at: point, isWindowShaded: equalizerShade.isEnabled)
        } else if let isWindowShaded = playlistWindowShadeState(for: sourceWindow) {
            cursor = playlistWindowCursor(at: point,
                                          width: logicalWidth,
                                          height: logicalHeight,
                                          isWindowShaded: isWindowShaded)
        } else if sourceWindow === infoWindow || sourceWindow === visualizationWindow {
            cursor = genericWindowCursor(at: point, width: logicalWidth, height: logicalHeight)
        } else {
            return
        }
        if force || NSCursor.current !== cursor {
            cursor.set()
        }
        // Info text has interactive links that are more specific than the
        // window-wide Winamp cursor table. Reapply that hit-test after the
        // default so a child view cannot leave the link with an arrow.
        if sourceWindow === infoWindow {
            updateInfoHoverCursor(in: sourceWindow, at: windowPoint)
        }
    }

    private func mainWindowCursor(at point: NSPoint, isWindowShaded: Bool) -> NSCursor {
        if isWindowShaded {
            if cursorRegion(point, x: 254, y: 3, width: 8, height: 9) {
                return skinCursor(named: "WINBUT.CUR", fallback: .arrow)
            }
            if cursorRegion(point, x: 244, y: 3, width: 9, height: 9) {
                return skinCursor(named: "MIN.CUR", fallback: .arrow)
            }
            if cursorRegion(point, x: 228, y: 3, width: 14, height: 9) {
                return skinCursor(named: "WSPOSBAR.CUR", fallback: .arrow)
            }
            if cursorRegion(point, x: 264, y: 3, width: 8, height: 9) {
                return skinCursor(named: "CLOSE.CUR", fallback: .arrow)
            }
            if cursorRegion(point, x: 5, y: 3, width: 12, height: 10) {
                return skinCursor(named: "MMENU.CUR", fallback: .arrow)
            }
            return skinCursor(named: "WSNORMAL.CUR", fallback: .arrow)
        }

        if cursorRegion(point, x: 107, y: 58, width: 108, height: 8) {
            return skinCursor(named: "VOLBAL.CUR", fallback: .arrow)
        }
        if cursorRegion(point, x: 18, y: 73, width: 245, height: 8) {
            return skinCursor(named: "POSBAR.CUR", fallback: .arrow)
        }
        if cursorRegion(point, x: 254, y: 3, width: 8, height: 9) {
            return skinCursor(named: "WINBUT.CUR", fallback: .arrow)
        }
        if cursorRegion(point, x: 244, y: 3, width: 9, height: 9) {
            return skinCursor(named: "MIN.CUR", fallback: .arrow)
        }
        if cursorRegion(point, x: 264, y: 3, width: 8, height: 9) {
            return skinCursor(named: "CLOSE.CUR", fallback: .arrow)
        }
        if cursorRegion(point, x: 5, y: 3, width: 12, height: 10) {
            return skinCursor(named: "MAINMENU.CUR", fallback: .arrow)
        }
        if cursorRegion(point, x: 0, y: 0, width: 275, height: 13) {
            return skinCursor(named: "TITLEBAR.CUR", fallback: SkinCursors.move)
        }
        if cursorRegion(point, x: 105, y: 24, width: 161, height: 11) {
            return skinCursor(named: "SONGNAME.CUR", fallback: .arrow)
        }
        return skinCursor(named: "NORMAL.CUR", fallback: .arrow)
    }

    private func equalizerWindowCursor(at point: NSPoint, isWindowShaded: Bool) -> NSCursor {
        if cursorRegion(point, x: 264, y: 3, width: 8, height: 9) {
            return skinCursor(named: "EQCLOSE.CUR", fallback: .arrow)
        }
        if !isWindowShaded, (39...98).contains(Int(point.y)) {
            if cursorRegion(point, x: 21, y: 39, width: 12, height: 59) {
                return skinCursor(named: "EQSLID.CUR", fallback: .arrow)
            }
            for slider in 0..<10 {
                let x = CGFloat(78 + slider * 18)
                if cursorRegion(point, x: x, y: 39, width: 12, height: 59) {
                    return skinCursor(named: "EQSLID.CUR", fallback: .arrow)
                }
            }
        }
        if isWindowShaded,
           cursorRegion(point, x: 61, y: 3, width: 145, height: 9) {
            // The windowshade volume and balance controls occupy x=61...206.
            // Although visually part of the title strip, they consume drags
            // and therefore must not advertise the window-move cursor.
            return skinCursor(named: "EQNORMAL.CUR", fallback: .arrow)
        }
        if cursorRegion(point, x: 4, y: 0, width: 245, height: 14) {
            return skinCursor(named: "EQTITLE.CUR", fallback: SkinCursors.move)
        }
        return skinCursor(named: "EQNORMAL.CUR", fallback: .arrow)
    }

    private func playlistWindowCursor(
        at point: NSPoint,
        width: CGFloat,
        height: CGFloat,
        isWindowShaded: Bool
    ) -> NSCursor {
        if isWindowShaded {
            if cursorRegion(point, x: width - 21, y: 3, width: 8, height: 9) {
                return skinCursor(named: "PWINBUT.CUR", fallback: .arrow)
            }
            if cursorRegion(point, x: width - 11, y: 3, width: 8, height: 9) {
                return skinCursor(named: "PCLOSE.CUR", fallback: .arrow)
            }
            if cursorRegion(point, x: width - 29, y: 3, width: 9, height: 9) {
                return skinCursor(named: "PWSIZE.CUR", fallback: .resizeLeftRight)
            }
            return skinCursor(named: "PWSNORM.CUR", fallback: .arrow)
        }

        if cursorRegion(point, x: width - 21, y: 3, width: 8, height: 9) {
            return skinCursor(named: "PWINBUT.CUR", fallback: .arrow)
        }
        if cursorRegion(point, x: width - 11, y: 3, width: 8, height: 9) {
            return skinCursor(named: "PCLOSE.CUR", fallback: .arrow)
        }
        if cursorRegion(point, x: 0, y: 0, width: width, height: 13) {
            return skinCursor(named: "PTBAR.CUR", fallback: SkinCursors.move)
        }
        if cursorRegion(point, x: width - 15, y: 20, width: 8, height: max(0, height - 58)) {
            return skinCursor(named: "PVSCROLL.CUR", fallback: .resizeUpDown)
        }
        if cursorRegion(point, x: width - 20, y: height - 20, width: 19, height: 19) {
            return skinCursor(named: "PSIZE.CUR", fallback: SkinCursors.resizeNorthwestSoutheast)
        }
        return skinCursor(named: "PNORMAL.CUR", fallback: .arrow)
    }

    private func genericWindowCursor(at point: NSPoint, width: CGFloat, height: CGFloat) -> NSCursor {
        if cursorRegion(point, x: width - 20, y: height - 20, width: 20, height: 20) {
            return skinCursor(named: "PSIZE.CUR", fallback: SkinCursors.resizeNorthwestSoutheast)
        }
        if cursorRegion(point, x: 0, y: 0, width: max(0, width - 20), height: 20) {
            return skinCursor(named: "TITLEBAR.CUR", fallback: SkinCursors.move)
        }
        return skinCursor(named: "NORMAL.CUR", fallback: .arrow)
    }

    private func playlistWindowShadeState(for sourceWindow: NSWindow) -> Bool? {
        if sourceWindow === playlistWindow { return playlistShade.isEnabled }
        guard let id = playlistWindows.first(where: { $0.value === sourceWindow })?.key else { return nil }
        return playlistWindowContexts[id]?.shade.isEnabled
    }

    private func cursorRegion(_ point: NSPoint, x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) -> Bool {
        point.x >= x && point.x <= x + width
            && point.y >= y && point.y <= y + height
    }

    private func skinCursor(named filename: String, fallback: NSCursor) -> NSCursor {
        WinampSkinStore.shared.cursor(named: filename) ?? fallback
    }

    /// Local monitoring is the only AppKit path that consistently carries the
    /// key event's source panel for non-activating player windows.
    private func handleLocalPlaybackShortcut(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        // Dialogs own all keyboard input, including navigation outside text
        // fields. Menu validation applies the same boundary to key equivalents.
        guard allowsPlayerKeyboardCommands(from: event.window ?? NSApp.keyWindow) else { return false }

        if handleCurrentTrackMetadataShortcut(event, modifiers: modifiers) { return true }

        // Modal dialogs and text fields still pass through the application's
        // local event monitor. Let AppKit deliver those key events to the
        // field editor; otherwise a one-letter transport shortcut (Z/X/C/V,
        // B/S/R) wins over the text being entered in a playlist name.
        guard !isEditingText(for: event) else { return false }
        if handleRatingShortcut(event, modifiers: modifiers) { return true }
        if handleWindowShadeShortcut(event, modifiers: modifiers) { return true }
        if handleFileCloseShortcut(event, modifiers: modifiers) { return true }
        if handleInfoSummaryShortcut(event, modifiers: modifiers) { return true }
        if handlePlaylistMetadataShortcut(event, modifiers: modifiers) { return true }
        if handlePlaylistSelectionShortcut(event, modifiers: modifiers) { return true }
        if handlePlaylistReorderShortcut(event, modifiers: modifiers) { return true }
        if handlePlaylistErrorRemovalShortcut(event, modifiers: modifiers) { return true }
        if handlePlaylistRemovalShortcut(event, modifiers: modifiers) { return true }
        if handlePlaylistTitleRebuildShortcut(event, modifiers: modifiers) { return true }
        if handleContextualScaleShortcut(event, modifiers: modifiers) { return true }
        if handleWindowToggleShortcut(event, modifiers: modifiers) { return true }
        if modifiers.intersection([.command, .option, .control, .shift]) == [.shift], event.keyCode == 9 {
            stopPlaybackWithFadeout()
            return true
        }
        if modifiers.intersection([.command, .option, .control, .shift]) == [.option], event.keyCode == 9 {
            toggleStopAfterCurrentPlayback()
            return true
        }
        // Arrow keys may carry AppKit's `.function` or `.numericPad` flag.
        // Those identify the hardware key; only real shortcut modifiers
        // should bypass context-sensitive Winamp bindings.
        let shortcutModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        guard modifiers.intersection(shortcutModifiers).isEmpty else { return false }

        let sourceWindowNumber = event.window?.windowNumber
        let playlistID = sourceWindowNumber.flatMap { number in
            playlistWindows.first(where: { $0.value.windowNumber == number })?.key
        }

        // Playlist navigation intentionally takes precedence over the global
        // transport mapping. In classic Winamp the same arrows have different
        // meanings depending on the focused window.
        if let playlistID, let playlist = playlistManager.playlist(id: playlistID) {
            switch event.keyCode {
            case 126: // ↑ — Previous playlist row
                movePlaylistSelection(in: playlist, by: -1)
            case 125: // ↓ — Next playlist row
                movePlaylistSelection(in: playlist, by: 1)
            default:
                break
            }
            if event.keyCode == 126 || event.keyCode == 125 {
                return true
            }
        }

        switch event.keyCode {
        case 6: // physical Z key — Previous
            playlistTransportAction(0)
        case 7: // physical X key — Play
            playFromActivePlaylist()
        case 8: // physical C key — Pause
            pausePlayback()
        case 9: // physical V key — Stop
            stopPlayback()
        case 11: // physical B key — Next
            playlistTransportAction(4)
        case 1: // physical S key — Shuffle
            toggleShuffle(nil)
        case 15: // physical R key — Repeat
            toggleRepeat(nil)
        case 38: // physical J key — Jump to File
            showJumpToFile(from: event.window)
        case 123: // ← — Back 5 seconds
            seekPlayback(to: max(0, playback.position - 5))
        case 124: // → — Forward 5 seconds
            seekPlayback(to: min(playback.duration, playback.position + 5))
        case 125: // ↓ — Volume down
            playback.volume = max(0, playback.volume - 0.05)
        case 126: // ↑ — Volume up
            playback.volume = min(1, playback.volume + 0.05)
        default: return false
        }
        return true
    }

    /// Only the skinned player surfaces participate in the Winamp key router.
    /// This also covers new native dialogs without a per-dialog key blacklist.
    private func allowsPlayerKeyboardCommands(from sourceWindow: NSWindow?) -> Bool {
        guard NSApp.modalWindow == nil,
              let sourceWindow,
              sourceWindow.attachedSheet == nil,
              isSkinnedPlayerWindow(sourceWindow) else { return false }
        // A non-activating player panel can be the event source while a native
        // dialog remains key. Do not let that bypass the dialog boundary.
        if let keyWindow = NSApp.keyWindow, !isSkinnedPlayerWindow(keyWindow) { return false }
        return true
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        var menu = menuItem.menu
        while let current = menu {
            if current === controlsMenu || current === windowMenu {
                // Returning an event from the local monitor alone is not enough:
                // AppKit checks main-menu equivalents before the field editor.
                let event = NSApp.currentEvent
                let sourceWindow = event?.type == .keyDown ? event?.window : nil
                // The status-bar Playback menu also works with no key window.
                return allowsPlayerKeyboardCommands(from: sourceWindow ?? NSApp.keyWindow ?? window)
            }
            menu = current.supermenu
        }
        return menuItem.isEnabled
    }

    private func isEditingText(for event: NSEvent) -> Bool {
        let window = event.window ?? NSApp.keyWindow
        var responder = window?.firstResponder
        while let current = responder {
            if let textView = current as? NSTextView, textView.isEditable { return true }
            if let textField = current as? NSTextField, textField.isEditable { return true }
            responder = current.nextResponder
        }
        return false
    }

    /// Windowshade is assigned to the physical W key so ⌘W remains stable
    /// across keyboard layouts. Windows without a compact skin fall back to
    /// the main player's Windowshade, matching classic Winamp behaviour.
    private func handleWindowShadeShortcut(
        _ event: NSEvent,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        guard modifiers == [.command], event.keyCode == 13 else { return false }
        toggleWindowShade(for: event.window)
        return true
    }

    /// File → Close uses the physical W key so ⌥W works in every input
    /// source, while its menu item remains the single source of the command.
    private func handleFileCloseShortcut(
        _ event: NSEvent,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        guard modifiers == [.option], event.keyCode == 13 else { return false }
        closeActiveWindow(event.window ?? NSApp.keyWindow)
        return true
    }

    /// Option+3 opens metadata for the file currently loaded by the player.
    /// The physical number-row key keeps this stable across input sources.
    private func handleCurrentTrackMetadataShortcut(
        _ event: NSEvent,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        guard modifiers == [.option], event.keyCode == 20,
              let sourceWindow = event.window ?? NSApp.keyWindow,
              isSkinnedPlayerWindow(sourceWindow) else { return false }
        showTagEditorForCurrentPlayback()
        return true
    }

    /// Control+0…5 is routed by the focused skinned window. Settings, the tag
    /// editor and other native panels deliberately do not participate.
    private func handleRatingShortcut(
        _ event: NSEvent,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        guard modifiers.intersection([.command, .option, .control, .shift]) == [.control],
              let sourceWindow = event.window ?? NSApp.keyWindow,
              sourceWindow.isKeyWindow,
              isSkinnedPlayerWindow(sourceWindow),
              let stars = ratingShortcutValue(for: event.keyCode) else { return false }

        if sourceWindow === infoWindow {
            guard let url = infoModel.content.url, infoModel.content.canSetRating else { return true }
            setManualRating(stars: stars, for: url)
            return true
        }

        if let playlistID = playlistWindows.first(where: { $0.value === sourceWindow })?.key,
           let playlist = playlistManager.playlist(id: playlistID) {
            let targetIDs: Set<UUID>
            let selectedIDs = Set(playlist.entries.filter { playlist.selectedIDs.contains($0.id) }.map(\.id))
            if !selectedIDs.isEmpty {
                targetIDs = selectedIDs
            } else if let playingID = playlistManager.playingEntryID,
                      playlist.entries.contains(where: { $0.id == playingID }) {
                targetIDs = [playingID]
            } else if let currentURL = playback.currentURL,
                      let currentID = playlist.entries.first(where: { $0.url == currentURL })?.id {
                targetIDs = [currentID]
            } else {
                return true
            }
            setManualRating(stars: stars, for: playlist, entryIDs: targetIDs)
            return true
        }

        guard let url = currentRatingTargetURL() else { return true }
        setManualRating(stars: stars, for: url)
        return true
    }

    private func ratingShortcutValue(for keyCode: UInt16) -> Int? {
        switch keyCode {
        case 29, 82: return 0
        case 18, 83: return 1
        case 19, 84: return 2
        case 20, 85: return 3
        case 21, 86: return 4
        case 23, 87: return 5
        default: return nil
        }
    }

    private func currentRatingTargetURL() -> URL? {
        if let currentURL = playback.currentURL { return currentURL }
        guard let active = playlistManager.activePlaylist,
              let playingID = playlistManager.playingEntryID else { return nil }
        return active.entries.first(where: { $0.id == playingID })?.url
    }

    private func isSkinnedPlayerWindow(_ sourceWindow: NSWindow) -> Bool {
        sourceWindow === window
            || sourceWindow === equalizerWindow
            || sourceWindow === playlistWindow
            || sourceWindow === infoWindow
            || sourceWindow === visualizationWindow
            || playlistWindows.values.contains(where: { $0 === sourceWindow })
    }

    /// Window shortcuts use physical keys, not the character emitted by the
    /// active input source. This keeps ⌥E, ⌥G and ⌥I stable across layouts.
    private func handleWindowToggleShortcut(
        _ event: NSEvent,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        guard modifiers == [.option] else { return false }
        if event.keyCode == 0 { // physical A key — Always on Top
            toggleAlwaysOnTop(nil)
            return true
        }
        guard let sourceWindow = event.window,
              sourceWindow === window
                || sourceWindow === equalizerWindow
                || sourceWindow === infoWindow
                || sourceWindow === visualizationWindow
                || playlistWindows.values.contains(where: { $0 === sourceWindow }) else {
            return false
        }
        switch event.keyCode {
        case 14: // physical E key — Playlist(s)
            togglePlaylist(nil)
        case 5: // physical G key — Equalizer
            toggleEqualizer(nil)
        case 34: // physical I key — Info
            toggleInfo(nil)
        default:
            return false
        }
        return true
    }

    /// ⌘C is deliberately local to the Info panel: it copies the panel's
    /// metadata summary without changing copy behaviour in the player or a
    /// Playlist Editor.
    private func handleInfoSummaryShortcut(
        _ event: NSEvent,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        guard event.keyCode == 8, // physical C key
              modifiers.contains(.command),
              modifiers.intersection([.option, .control, .shift]).isEmpty,
              event.window === infoWindow,
              infoWindow?.isKeyWindow == true,
              let panel = infoWindow?.contentView as? InfoPanelView else {
            return false
        }
        panel.copySummary()
        return true
    }

    /// Winamp's Playlist Editor opens File Info for the one selected row with
    /// Shift+E. It is routed from the source Playlist window, so selection in
    /// another editor cannot accidentally be edited.
    private func handlePlaylistMetadataShortcut(
        _ event: NSEvent,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        guard event.keyCode == 14, // physical E key
              modifiers == [.shift],
              let sourceWindow = event.window,
              sourceWindow.isKeyWindow,
              let playlistID = playlistWindows.first(where: { $0.value === sourceWindow })?.key,
              let playlist = playlistManager.playlist(id: playlistID),
              playlist.selectedIDs.count == 1,
              let entry = playlist.entries.first(where: { playlist.selectedIDs.contains($0.id) }) else {
            return false
        }
        showTagEditor(for: playlist, entry: entry)
        return true
    }

    /// ⌘A belongs to the Playlist Editor alone. Route it from the source
    /// panel, rather than the active playlist, so another player window can
    /// never select rows in a background editor.
    private func handlePlaylistSelectionShortcut(
        _ event: NSEvent,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        guard event.keyCode == 0, // physical A key
              modifiers.contains(.command),
              modifiers.intersection([.option, .control, .shift]).isEmpty,
              let sourceWindow = event.window,
              sourceWindow.isKeyWindow,
              let playlistID = playlistWindows.first(where: { $0.value === sourceWindow })?.key,
              let playlist = playlistManager.playlist(id: playlistID) else {
            return false
        }
        playlistManager.selectAll(in: playlist)
        return true
    }

    /// Option+Up/Down reorders the selected rows in the key Playlist Editor.
    /// It is handled before the unmodified arrow routing so it can never reach
    /// the global volume shortcuts, and another player window cannot reorder
    /// the editor merely because it is the active playlist.
    private func handlePlaylistReorderShortcut(
        _ event: NSEvent,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        // Arrow events can carry `.numericPad`/`.function`; compare only the
        // four actual shortcut modifiers, just like the Settings router.
        let shortcutModifiers = modifiers.intersection([.command, .option, .control, .shift])
        guard shortcutModifiers == [.option],
              (event.keyCode == 126 || event.keyCode == 125),
              let sourceWindow = event.window ?? NSApp.keyWindow,
              let playlistID = playlistWindows.first(where: { $0.value === sourceWindow })?.key,
              let playlist = playlistManager.playlist(id: playlistID) else {
            return false
        }

        let offset = event.keyCode == 126 ? -1 : 1
        _ = playlistManager.moveSelectedEntries(in: playlist, by: offset)
        return true
    }

    /// Delete mirrors Playlist Editor's Remove → Remove Selected command. It
    /// is deliberately scoped to the source key panel, like ⌘A above.
    private func handlePlaylistRemovalShortcut(
        _ event: NSEvent,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        guard event.keyCode == 51 || event.keyCode == 117, // Delete / Forward Delete
              modifiers.intersection([.command, .option, .control, .shift]).isEmpty,
              let sourceWindow = event.window,
              sourceWindow.isKeyWindow,
              let playlistID = playlistWindows.first(where: { $0.value === sourceWindow })?.key,
              let playlist = playlistManager.playlist(id: playlistID) else {
            return false
        }
        playlistManager.removeSelected(from: playlist)
        return true
    }

    /// Option+Delete is local to the key Playlist Editor.  It must never
    /// remove rows from another playlist merely because that playlist happens
    /// to be the global playback source.
    private func handlePlaylistErrorRemovalShortcut(
        _ event: NSEvent,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        guard event.keyCode == 51 || event.keyCode == 117, // Delete / Forward Delete
              modifiers.contains(.option),
              modifiers.intersection([.command, .control, .shift]).isEmpty,
              let sourceWindow = event.window,
              sourceWindow.isKeyWindow,
              let playlistID = playlistWindows.first(where: { $0.value === sourceWindow })?.key,
              let playlist = playlistManager.playlist(id: playlistID) else {
            return false
        }
        playlistManager.removePlaybackErrorEntries(from: playlist)
        return true
    }

    /// ⌘⌥E refreshes the selected rows in the key Playlist Editor.  The
    /// physical E key matches the other context-aware Winamp shortcuts and
    /// avoids changing behaviour with a different keyboard layout.
    private func handlePlaylistTitleRebuildShortcut(
        _ event: NSEvent,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        guard event.keyCode == 14, // physical E key
              modifiers == [.command, .option],
              let sourceWindow = event.window,
              sourceWindow.isKeyWindow,
              let playlistID = playlistWindows.first(where: { $0.value === sourceWindow })?.key,
              let playlist = playlistManager.playlist(id: playlistID),
              playlistManager.canRebuildTitles(in: playlist) else {
            return false
        }
        playlistManager.rebuildTitlesForSelection(in: playlist)
        return true
    }

    /// The same keys control the visual scale of the active player surface:
    /// Main/EQ use the skin/interface scale, while Playlist/Info/Visualization use their
    /// shared content-font scale.  Keeping this at the local event monitor
    /// preserves routing for non-activating panels and never intercepts the
    /// shortcut from Settings or another application window.
    private func handleContextualScaleShortcut(
        _ event: NSEvent,
        modifiers: NSEvent.ModifierFlags
    ) -> Bool {
        guard modifiers.contains(.command),
              !modifiers.contains(.option),
              !modifiers.contains(.control) else { return false }
        let delta: Double
        switch event.keyCode {
        case 24: // = (and + when Shift is held)
            delta = 10
        case 27: // -
            delta = -10
        default:
            return false
        }
        guard let sourceWindow = event.window else { return false }
        return adjustInterfaceScale(for: sourceWindow, by: delta)
    }

    /// Zoom commands are scoped to the key player panel.  This is shared by
    /// the local Winamp-style shortcuts and the Window menu, so both input
    /// paths preserve the same per-window routing.
    private func adjustInterfaceScale(for sourceWindow: NSWindow, by delta: Double) -> Bool {
        if sourceWindow === window || sourceWindow === equalizerWindow {
            interfaceScale.percent += delta
            return true
        }
        if sourceWindow === infoWindow || sourceWindow === visualizationWindow
            || playlistWindows.values.contains(where: { $0 === sourceWindow }) {
            playlistFontScale.percent += delta
            return true
        }
        return false
    }

    private func movePlaylistSelection(in playlist: PlaylistModel, by offset: Int) {
        guard let entry = playlistManager.moveSelection(in: playlist, by: offset) else { return }
        selectInfoTarget(entry)
        playlistManager.revealKeyboardSelectionIfNeeded(entry, in: playlist)
    }

    private func installMediaKeyHandling() {
        mediaKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .systemDefined) { [weak self] event in
            guard let self, self.handleMediaKeyEvent(event) else { return event }
            return nil
        }

        let commands = MPRemoteCommandCenter.shared()
        commands.previousTrackCommand.isEnabled = true
        commands.nextTrackCommand.isEnabled = true
        commands.playCommand.isEnabled = true
        commands.pauseCommand.isEnabled = true
        commands.togglePlayPauseCommand.isEnabled = true
        commands.previousTrackCommand.addTarget { [weak self] _ in self?.performRemoteMediaCommand(.previous) ?? .commandFailed }
        commands.nextTrackCommand.addTarget { [weak self] _ in self?.performRemoteMediaCommand(.next) ?? .commandFailed }
        commands.playCommand.addTarget { [weak self] _ in self?.performRemoteMediaCommand(.play) ?? .commandFailed }
        commands.pauseCommand.addTarget { [weak self] _ in self?.performRemoteMediaCommand(.pause) ?? .commandFailed }
        commands.togglePlayPauseCommand.addTarget { [weak self] _ in self?.performRemoteMediaCommand(.toggle) ?? .commandFailed }
    }

    private func observeNowPlayingState() {
        let transportChanges = Publishers.Merge3(
            playback.$title.map { _ in () },
            playback.$isPlaying.map { _ in () },
            playback.$duration.map { _ in () }
        )
        let clockChanges = playback.clock.$position
            .throttle(for: .seconds(1), scheduler: RunLoop.main, latest: true)
            .map { _ in () }
        transportChanges
            .merge(with: clockChanges)
            .sink { [weak self] _ in
                // ObservableObject publishes before assigning its new value.
                DispatchQueue.main.async { self?.updateNowPlayingInfo() }
            }
            .store(in: &persistenceCancellables)
        updateNowPlayingInfo()
    }

    private func updateNowPlayingInfo() {
        let titleOrStateChanged = playback.title != lastNowPlayingTitle || playback.isPlaying != lastNowPlayingIsPlaying
        guard titleOrStateChanged || Date().timeIntervalSince(lastNowPlayingUpdate) >= 1 else { return }
        lastNowPlayingUpdate = Date()
        lastNowPlayingTitle = playback.title
        lastNowPlayingIsPlaying = playback.isPlaying
        // Keep an inactive session published as well.  If we clear it while
        // no track is loaded, macOS falls back to launching Music for the
        // first hardware Play key press instead of routing that press here.
        let hasTrack = playback.duration > 0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: hasTrack ? playback.title : "macAmp",
            MPMediaItemPropertyPlaybackDuration: hasTrack ? playback.duration : 0,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: hasTrack ? playback.position : 0,
            MPNowPlayingInfoPropertyPlaybackRate: playback.isPlaying ? 1.0 : 0.0
        ]
    }

    private enum MediaCommand { case previous, play, pause, toggle, next }

    private func performRemoteMediaCommand(_ command: MediaCommand) -> MPRemoteCommandHandlerStatus {
        // The same hardware key can reach the foreground app first as an
        // NSEvent and immediately afterwards through Media Player.  The
        // NSEvent path is authoritative while the player is foreground; drop
        // only that duplicate remote delivery, keeping Control Center and
        // background controls functional.
        guard Date().timeIntervalSince(lastDirectMediaKeyEvent) > 0.35 else { return .success }
        return performMediaCommand(command)
    }

    private func performMediaCommand(_ command: MediaCommand) -> MPRemoteCommandHandlerStatus {
        switch command {
        case .previous: playlistTransportAction(0)
        case .next: playlistTransportAction(4)
        case .play:
            // A hardware Play key can be delivered once as an NSEvent and
            // once through MPRemoteCommandCenter.  The second delivery must
            // never restart the current track.
            guard !playback.isPlaying else { return .success }
            playFromActivePlaylist()
        case .pause: pausePlayback()
        case .toggle:
            if playback.isPlaying { pausePlayback() } else { playFromActivePlaylist() }
        }
        // Publish the new state in the same run-loop turn as the hardware
        // command.  The ObservableObject notification arrives before its
        // property assignment, so its deferred update is not sufficient for
        // media-session arbitration on the first press.
        DispatchQueue.main.async { [weak self] in self?.updateNowPlayingInfo() }
        return .success
    }

    private func handleMediaKeyEvent(_ event: NSEvent) -> Bool {
        // NX_SYSDEFINED subtype 8 carries the media-key identifier in the high
        // word of data1. Accept only key-down events; key-up is delivered too.
        guard event.subtype.rawValue == 8 else { return false }
        let key = Int((event.data1 & 0xFFFF_0000) >> 16)
        let state = Int((event.data1 & 0x0000_FF00) >> 8)
        // Consume both down and up events. Letting the up event propagate can
        // still make macOS hand the same media-key press to Music/another
        // default media app after macAmp has already handled it.
        switch key {
        case 16:
            if state == 0xA {
                lastDirectMediaKeyEvent = Date()
                _ = performMediaCommand(.toggle)
            }   // NX_KEYTYPE_PLAY
        case 17:
            if state == 0xA {
                lastDirectMediaKeyEvent = Date()
                _ = performMediaCommand(.next)
            }     // NX_KEYTYPE_NEXT
        case 18:
            if state == 0xA {
                lastDirectMediaKeyEvent = Date()
                _ = performMediaCommand(.previous)
            } // NX_KEYTYPE_PREVIOUS
        default: return false
        }
        return true
    }

    private var restoredMainOrigin = NSPoint(x: 0, y: 0)
    private var hasRestoredMainOrigin = false
    private var restoredEqualizerOrigin: NSPoint?
    private var restoredPlaylistOrigin: NSPoint?
    private var shouldRestoreInfoWindow = false
    private var restoredInfoOrigin: NSPoint?
    private var shouldRestoreVisualizationWindow = false
    private var restoredVisualizationOrigin: NSPoint?

    private func restorePersistentState() {
        guard let data = UserDefaults.standard.data(forKey: persistentStateKey),
              let state = try? JSONDecoder().decode(PersistentState.self, from: data) else { return }
        playback.volume = min(1, max(0, state.volume))
        playback.balance = min(1, max(-1, state.balance))
        // Shuffle/repeat are restored by PlaybackController from their own
        // small preferences, independently of this layout snapshot.
        windowShade.isEnabled = state.mainShade
        equalizerState.isVisible = state.equalizerVisible
        equalizerShade.isEnabled = state.equalizerShade
        playlistState.isVisible = state.playlistVisible
        playlistShade.isEnabled = state.playlistShade
        infoState.isVisible = state.infoVisible ?? false
        visualizationState.isVisible = state.visualizationVisible ?? false
        playlistLayout.width = max(275, CGFloat(state.playlistWidth))
        playlistLayout.height = max(SkinWindowGeometry.fullWindowHeight, CGFloat(state.playlistHeight))
        restoredMainOrigin = NSPoint(x: state.mainOriginX, y: state.mainOriginY)
        hasRestoredMainOrigin = true
        if let x = state.equalizerOriginX, let y = state.equalizerOriginY { restoredEqualizerOrigin = NSPoint(x: x, y: y) }
        if let x = state.playlistOriginX, let y = state.playlistOriginY { restoredPlaylistOrigin = NSPoint(x: x, y: y) }
        shouldRestoreInfoWindow = state.infoVisible ?? false
        // Apply resize snapping only during a user gesture, never to saved
        // geometry: magnetic alignment and backing pixels may be off-grid.
        if let width = state.infoWidth, let height = state.infoHeight {
            infoLogicalSize = NSSize(
                width: max(250, CGFloat(width)),
                height: max(SkinWindowGeometry.fullWindowHeight, CGFloat(height))
            )
        }
        if let x = state.infoOriginX, let y = state.infoOriginY { restoredInfoOrigin = NSPoint(x: x, y: y) }
        shouldRestoreVisualizationWindow = state.visualizationVisible ?? false
        if let width = state.visualizationWidth, let height = state.visualizationHeight {
            visualizationLogicalSize = NSSize(
                width: max(250, CGFloat(width)),
                height: max(SkinWindowGeometry.fullWindowHeight, CGFloat(height))
            )
        }
        if let x = state.visualizationOriginX, let y = state.visualizationOriginY {
            restoredVisualizationOrigin = NSPoint(x: x, y: y)
        }
        isEqualizerDocked = state.equalizerDocked
        equalizerWasMoved = !state.equalizerDocked
        isPlaylistDocked = state.playlistDocked
        playlistWasMoved = !state.playlistDocked
        playback.equalizer.restorePersistentState(state.equalizer)
    }

    private func restoreAuxiliaryWindows() {
        var equalizer: NSWindow?
        if equalizerState.isVisible {
            equalizer = makeEqualizerWindowIfNeeded()
        }
        // Playlist windows are restored from PlaylistManager below.  The old
        // single-window preference is intentionally not used here.
        // Layout first: it may move docked panels. Only then apply the saved
        // coordinates, so creating Playlist cannot displace restored EQ.
        applyInterfaceScale()
        if let equalizer, let restoredEqualizerOrigin {
            equalizer.setFrameOrigin(restoredEqualizerOrigin)
            if isEqualizerDocked {
                equalizerDockOffset = NSPoint(x: equalizer.frame.minX - window.frame.minX, y: equalizer.frame.minY - window.frame.minY)
            }
        }
        equalizer?.makeKeyAndOrderFront(nil)
        playlistManager.playlists.filter(\.isVisible).forEach { showPlaylistWindow(for: $0) }
        if shouldRestoreInfoWindow {
            let info = makeInfoWindowIfNeeded()
            if let restoredInfoOrigin { info.setFrameOrigin(restoredInfoOrigin) }
            infoModel.show(resolvedInfoTargetURL())
            info.makeKeyAndOrderFront(nil)
            infoState.isVisible = true
        }
        if shouldRestoreVisualizationWindow {
            let visualization = makeVisualizationWindowIfNeeded()
            if let restoredVisualizationOrigin { visualization.setFrameOrigin(restoredVisualizationOrigin) }
            visualization.makeKeyAndOrderFront(nil)
            visualizationState.isVisible = true
            (visualization.contentView as? VisualizationPanelView)?.updateRenderingState()
        }
    }

    private func savePersistentState() {
        let state = PersistentState(
            volume: playback.volume, balance: playback.balance,
            shuffle: playback.shuffleMode != .off, repeatTrack: playback.repeatMode != .off,
            mainShade: windowShade.isEnabled,
            equalizerVisible: equalizerState.isVisible, equalizerShade: equalizerShade.isEnabled,
            playlistVisible: playlistState.isVisible, playlistShade: playlistShade.isEnabled,
            playlistWidth: Double(playlistLayout.width), playlistHeight: Double(playlistLayout.height),
            mainOriginX: Double(window.frame.origin.x), mainOriginY: Double(window.frame.origin.y),
            equalizerOriginX: equalizerWindow.map { Double($0.frame.origin.x) }, equalizerOriginY: equalizerWindow.map { Double($0.frame.origin.y) },
            playlistOriginX: playlistWindow.map { Double($0.frame.origin.x) }, playlistOriginY: playlistWindow.map { Double($0.frame.origin.y) },
            infoVisible: infoState.isVisible,
            infoWidth: Double(infoLogicalSize.width), infoHeight: Double(infoLogicalSize.height),
            infoOriginX: infoWindow.map { Double($0.frame.origin.x) }, infoOriginY: infoWindow.map { Double($0.frame.origin.y) },
            visualizationVisible: visualizationState.isVisible,
            visualizationWidth: Double(visualizationLogicalSize.width), visualizationHeight: Double(visualizationLogicalSize.height),
            visualizationOriginX: visualizationWindow.map { Double($0.frame.origin.x) }, visualizationOriginY: visualizationWindow.map { Double($0.frame.origin.y) },
            equalizerDocked: isEqualizerDocked, playlistDocked: isPlaylistDocked,
            equalizer: playback.equalizer.persistentState()
        )
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: persistentStateKey)
            UserDefaults.standard.synchronize()
        }
    }

    private func observePersistentState() {
        playback.equalizer.onPersistenceChange = { [weak self] in
            self?.schedulePersistentStateSave()
        }
        let observableStates: [ObservableObjectPublisher] = [
            windowShade.objectWillChange, equalizerState.objectWillChange,
            equalizerShade.objectWillChange, playlistState.objectWillChange,
            playlistShade.objectWillChange, playlistLayout.objectWillChange,
            infoState.objectWillChange, visualizationState.objectWillChange
        ]
        observableStates.forEach { publisher in
            publisher.sink { [weak self] _ in self?.schedulePersistentStateSave() }
                .store(in: &persistenceCancellables)
        }
    }

    private func schedulePersistentStateSave() {
        pendingPersistenceWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in self?.savePersistentState() }
        pendingPersistenceWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: workItem)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard isExplicitTerminationRequested else {
            return .terminateCancel
        }
        return .terminateNow
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainPlayer(nil)
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let showPlayer = NSMenuItem(title: "Show macAmp", action: #selector(showMainPlayer(_:)), keyEquivalent: "")
        showPlayer.target = self
        menu.addItem(showPlayer)

        let settings = NSMenuItem(title: "Settings…", action: #selector(showPreferences(_:)), keyEquivalent: "")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit macAmp", action: #selector(terminateApplication(_:)), keyEquivalent: "")
        quit.target = self
        menu.addItem(quit)
        return menu
    }

    private func applyInterfaceScale() {
        let scale = CGFloat(interfaceScale.factor)
        let scaleChanged = abs(scale - lastAppliedInterfaceScale) > 0.0001
        let scaleRatio = scale / lastAppliedInterfaceScale
        let attachedScaleGroups = scaleChanged ? captureAttachedWindowScaleGroups() : []
        if scaleChanged {
            if isEqualizerDocked {
                equalizerDockOffset = NSPoint(x: equalizerDockOffset.x * scaleRatio, y: equalizerDockOffset.y * scaleRatio)
            }
            if isPlaylistDocked {
                playlistDockOffset = NSPoint(x: playlistDockOffset.x * scaleRatio, y: playlistDockOffset.y * scaleRatio)
            }
        }
        let baseHeight = windowShade.isEnabled
            ? SkinWindowGeometry.windowShadeHeight
            : SkinWindowGeometry.fullWindowHeight
        let size = NSSize(width: SkinWindowGeometry.mainWidth * scale, height: baseHeight * scale)
        let mainTop = window.frame.maxY
        window.setContentSize(size)
        window.setFrameOrigin(NSPoint(x: window.frame.minX, y: mainTop - window.frame.height))
        alignFrameToBackingPixels(window, preservingTop: true)
        window.minSize = window.frame.size
        window.maxSize = window.frame.size
        if let equalizerWindow {
            let equalizerHeight = equalizerShade.isEnabled
                ? SkinWindowGeometry.windowShadeHeight
                : SkinWindowGeometry.fullWindowHeight
            let equalizerSize = NSSize(width: SkinWindowGeometry.mainWidth * scale, height: equalizerHeight * scale)
            let equalizerTop = equalizerWindow.frame.maxY
            equalizerWindow.setContentSize(equalizerSize)
            equalizerWindow.setFrameOrigin(NSPoint(x: equalizerWindow.frame.minX, y: equalizerTop - equalizerWindow.frame.height))
            alignFrameToBackingPixels(equalizerWindow, preservingTop: true)
            if isEqualizerDocked && !scaleChanged {
                equalizerDockOffset = NSPoint(x: equalizerWindow.frame.minX - window.frame.minX, y: equalizerWindow.frame.minY - window.frame.minY)
            }
            equalizerWindow.minSize = equalizerWindow.frame.size
            equalizerWindow.maxSize = equalizerWindow.frame.size
            moveDockedEqualizer()
        }
        if let playlistWindow {
            let playlistHeight = playlistShade.isEnabled
                ? SkinWindowGeometry.windowShadeHeight
                : playlistLayout.height
            let playlistSize = NSSize(width: playlistLayout.width * scale, height: playlistHeight * scale)
            let playlistTop = playlistWindow.frame.maxY
            // Lift the compact WindowShade size constraint before restoring the
            // full editor; otherwise AppKit clamps the requested expansion.
            if !playlistShade.isEnabled {
                playlistWindow.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            }
            playlistWindow.setContentSize(playlistSize)
            playlistWindow.setFrameOrigin(NSPoint(x: playlistWindow.frame.minX, y: playlistTop - playlistWindow.frame.height))
            alignFrameToBackingPixels(playlistWindow, preservingTop: true)
            if isPlaylistDocked && !scaleChanged {
                playlistDockOffset = NSPoint(x: playlistWindow.frame.minX - window.frame.minX, y: playlistWindow.frame.minY - window.frame.minY)
            }
            if playlistShade.isEnabled {
                playlistWindow.minSize = NSSize(width: backingCeiling(275 * scale, for: playlistWindow.frame), height: playlistWindow.frame.height)
                playlistWindow.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: playlistWindow.frame.height)
            } else {
                playlistWindow.minSize = NSSize(width: backingCeiling(275 * scale, for: playlistWindow.frame), height: backingFloor(116 * scale, for: playlistWindow.frame))
            }
            moveDockedPlaylist()
        }
        // All Playlist Editors share the same logical skin size model.  Apply
        // scaling to every independently-created panel, preserving its top
        // edge and its individual windowshade state.
        for (id, playlistPanel) in playlistWindows {
            guard playlistPanel !== playlistWindow, let context = playlistWindowContexts[id] else { continue }
            let top = playlistPanel.frame.maxY
            let height = (context.shade.isEnabled ? 14 : context.layout.height) * scale
            playlistPanel.setContentSize(NSSize(width: context.layout.width * scale, height: height))
            playlistPanel.setFrameOrigin(NSPoint(x: playlistPanel.frame.minX, y: top - playlistPanel.frame.height))
            alignFrameToBackingPixels(playlistPanel, preservingTop: true)
            playlistPanel.minSize = NSSize(width: backingCeiling(275 * scale, for: playlistPanel.frame),
                                           height: context.shade.isEnabled ? playlistPanel.frame.height : backingFloor(116 * scale, for: playlistPanel.frame))
            playlistPanel.maxSize = context.shade.isEnabled
                ? NSSize(width: CGFloat.greatestFiniteMagnitude, height: playlistPanel.frame.height)
                : NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            context.model.windowFrame = playlistPanel.frame
        }
        if let infoWindow {
            let top = infoWindow.frame.maxY
            let minimumWidth = CGFloat(WinampSkinStore.shared.genericMinimumWindowWidth(title: "Info"))
            infoLogicalSize.width = max(minimumWidth, infoLogicalSize.width)
            infoLogicalSize.height = max(SkinWindowGeometry.fullWindowHeight, infoLogicalSize.height)
            infoWindow.setContentSize(NSSize(width: infoLogicalSize.width * scale, height: infoLogicalSize.height * scale))
            infoWindow.setFrameOrigin(NSPoint(x: infoWindow.frame.minX, y: top - infoWindow.frame.height))
            alignFrameToBackingPixels(infoWindow, preservingTop: true)
            infoWindow.minSize = NSSize(width: backingCeiling(minimumWidth * scale, for: infoWindow.frame),
                                        height: backingFloor(116 * scale, for: infoWindow.frame))
        }
        if let visualizationWindow {
            let top = visualizationWindow.frame.maxY
            let minimumWidth = CGFloat(WinampSkinStore.shared.genericMinimumWindowWidth(title: "Visualization"))
            visualizationLogicalSize.width = max(minimumWidth, visualizationLogicalSize.width)
            visualizationLogicalSize.height = max(SkinWindowGeometry.fullWindowHeight, visualizationLogicalSize.height)
            visualizationWindow.setContentSize(NSSize(width: visualizationLogicalSize.width * scale,
                                                       height: visualizationLogicalSize.height * scale))
            visualizationWindow.setFrameOrigin(NSPoint(x: visualizationWindow.frame.minX,
                                                       y: top - visualizationWindow.frame.height))
            alignFrameToBackingPixels(visualizationWindow, preservingTop: true)
            visualizationWindow.minSize = NSSize(
                width: backingCeiling(minimumWidth * scale, for: visualizationWindow.frame),
                height: backingFloor(116 * scale, for: visualizationWindow.frame)
            )
        }
        if scaleChanged {
            restoreAttachedWindowScaleGroups(attachedScaleGroups, scaleRatio: scaleRatio)
            for (id, panel) in playlistWindows {
                playlistWindowContexts[id]?.model.windowFrame = panel.frame
            }
        }
        lastAppliedInterfaceScale = scale
        applySkinRegions()
    }

    private func scheduleSkinRegionUpdate() {
        pendingSkinRegionUpdate?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.applySkinRegions()
        }
        pendingSkinRegionUpdate = workItem
        DispatchQueue.main.async(execute: workItem)
    }

    private func applySkinRegions() {
        let skin = WinampSkinStore.shared
        let mainBaseSize = NSSize(width: 275,
                                  height: windowShade.isEnabled ? 14 : 116)
        (window as? PlayerWindow)?.applySkinRegion(
            skin.windowRegion(for: .main, isWindowShaded: windowShade.isEnabled),
            baseSize: mainBaseSize
        )
        let equalizerBaseSize = NSSize(width: 275,
                                       height: equalizerShade.isEnabled ? 14 : 116)
        (equalizerWindow as? PlayerWindow)?.applySkinRegion(
            skin.windowRegion(for: .equalizer, isWindowShaded: equalizerShade.isEnabled),
            baseSize: equalizerBaseSize
        )
    }

    /// Keep window origins on the screen's physical-pixel grid. The rendered
    /// SwiftUI skin retains its exact scaled height; rounding that height would
    /// enlarge the hosting view and introduce a transparent strip at its bottom.
    private func alignFrameToBackingPixels(_ panel: NSWindow, preservingTop: Bool) {
        let frame = panel.frame
        let backingScale = backingScale(for: frame)
        let width = ceil(frame.width * backingScale) / backingScale
        let height = frame.height
        let x = (frame.minX * backingScale).rounded() / backingScale
        let y: CGFloat
        if preservingTop {
            let top = (frame.maxY * backingScale).rounded() / backingScale
            y = top - height
        } else {
            y = (frame.minY * backingScale).rounded() / backingScale
        }
        let aligned = NSRect(x: x, y: y, width: width, height: height)
        guard aligned != frame else { return }
        panel.setFrame(aligned, display: false)
    }

    private func backingScale(for frame: NSRect) -> CGFloat {
        let centre = NSPoint(x: frame.midX, y: frame.midY)
        return (NSScreen.screens.first(where: { $0.frame.contains(centre) }) ?? NSScreen.main)?.backingScaleFactor ?? 1
    }

    private func backingAlignedOrigin(_ origin: NSPoint, for frame: NSRect) -> NSPoint {
        let scale = backingScale(for: frame)
        return NSPoint(x: (origin.x * scale).rounded() / scale,
                       y: (origin.y * scale).rounded() / scale)
    }

    private func backingCeiling(_ value: CGFloat, for frame: NSRect) -> CGFloat {
        let scale = backingScale(for: frame)
        return ceil(value * scale) / scale
    }

    private func backingFloor(_ value: CGFloat, for frame: NSRect) -> CGFloat {
        let scale = backingScale(for: frame)
        return floor(value * scale) / scale
    }

    private func oneBackingPixel(for frame: NSRect) -> CGFloat {
        // Both adjoining bitmap skins can end with a partially covered device
        // pixel after non-integer scaling. Reserve one device pixel for each
        // surface at every shared edge, so the compositor never exposes the
        // desktop between adjacent windows.
        2 / backingScale(for: frame)
    }

    private func oneDevicePixel(for frame: NSRect) -> CGFloat {
        1 / backingScale(for: frame)
    }

    /// Build connected components from the pre-scale geometry.  A group can
    /// contain any combination of Main, EQ, Playlist, Info and Visualization, including a
    /// floating group that is not attached to Main.
    private func captureAttachedWindowScaleGroups() -> [AttachedWindowScaleGroup] {
        var remaining = ([window, equalizerWindow, infoWindow, visualizationWindow].compactMap { $0 }
            + playlistWindows.values).filter(\.isVisible)
        var groups: [AttachedWindowScaleGroup] = []
        while let first = remaining.first {
            var members = [first]
            remaining.removeFirst()
            var expanded = true
            while expanded {
                expanded = false
                for candidate in remaining where members.contains(where: { windowsAreDocked($0, candidate) }) {
                    members.append(candidate)
                    expanded = true
                }
                if expanded {
                    let memberIDs = Set(members.map(ObjectIdentifier.init))
                    remaining.removeAll { memberIDs.contains(ObjectIdentifier($0)) }
                }
            }
            let anchor = members.first(where: { $0 === window }) ?? members[0]
            let offsets = Dictionary(uniqueKeysWithValues: members.map {
                (ObjectIdentifier($0), NSPoint(x: $0.frame.minX - anchor.frame.minX, y: $0.frame.minY - anchor.frame.minY))
            })
            groups.append(AttachedWindowScaleGroup(anchor: anchor, members: members, offsets: offsets))
        }
        return groups
    }

    /// Restore the pre-scale layout as a single scaled coordinate system.
    /// Window dimensions have already changed when this runs, so scaling the
    /// old offsets keeps every shared edge shared instead of producing a gap
    /// or overlap from independently resized panels.
    private func restoreAttachedWindowScaleGroups(
        _ groups: [AttachedWindowScaleGroup],
        scaleRatio: CGFloat
    ) {
        for group in groups {
            let anchorOrigin = group.anchor.frame.origin
            for member in group.members where member !== group.anchor {
                guard let offset = group.offsets[ObjectIdentifier(member)] else { continue }
                let origin = NSPoint(
                    x: anchorOrigin.x + offset.x * scaleRatio,
                    y: anchorOrigin.y + offset.y * scaleRatio
                )
                member.setFrameOrigin(backingAlignedOrigin(origin, for: member.frame))
            }
            // Restore exact common edges without letting a nearby screen edge
            // pull one member out of its just-restored group.
            for member in group.members where member !== group.anchor {
                magnet(member, against: group.members.filter { $0 !== member }, includeScreenEdges: false)
            }
        }
    }

    private func connectFileMenu() {
        guard let fileMenu = NSApp.mainMenu?.item(withTitle: "File")?.submenu else { return }
        configureFileItem("New Playlist", action: #selector(newPlaylist(_:)), in: fileMenu)
        configureFileItem("Open…", action: #selector(openDocument(_:)), in: fileMenu)
        configureFileItem("Import Skin…", action: #selector(importSkin(_:)), in: fileMenu)
        configureFileItem("Import EQ Presets…", action: #selector(importEQPresets(_:)), in: fileMenu)
        configureFileItem("Export EQ Presets…", action: #selector(exportEQPresets(_:)), in: fileMenu)
        if fileMenu.item(withTitle: "Output Device") == nil {
            if fileMenu.items.last?.isSeparatorItem != true { fileMenu.addItem(.separator()) }
            let item = NSMenuItem(title: "Output Device", action: nil, keyEquivalent: "")
            item.submenu = makeOutputDeviceMenu()
            item.submenu?.delegate = self
            fileMenu.addItem(item)
        }
        if let recent = fileMenu.items.first(where: { $0.title == "Open Recent" })?.submenu {
            rebuildRecentMenu(recent)
        }
    }

    private func removeFormatMenu() {
        guard let mainMenu = NSApp.mainMenu,
              let formatItem = mainMenu.item(withTitle: "Format") else { return }
        mainMenu.removeItem(formatItem)
    }

    private func connectControlsMenu() {
        guard let mainMenu = NSApp.mainMenu else { return }
        if let existingItem = mainMenu.item(withTitle: "Playback") ?? mainMenu.item(withTitle: "Controls"),
           let existing = existingItem.submenu {
            existingItem.title = "Playback"
            existing.title = "Playback"
            controlsMenu = existing
            existing.removeAllItems()
        } else {
            let item = NSMenuItem(title: "Playback", action: nil, keyEquivalent: "")
            let menu = NSMenu(title: "Playback")
            item.submenu = menu
            let insertionIndex = mainMenu.items.firstIndex(where: { $0.title == "Window" }) ?? mainMenu.items.count
            mainMenu.insertItem(item, at: insertionIndex)
            controlsMenu = menu
        }
        guard let controlsMenu else { return }
        controlsMenu.delegate = self

        addControlMenuItem("Previous", action: #selector(previousTrack(_:)), key: "z", to: controlsMenu)
        addControlMenuItem("Play", action: #selector(playTrack(_:)), key: "x", to: controlsMenu)
        addControlMenuItem("Pause", action: #selector(pauseTrack(_:)), key: "c", to: controlsMenu)
        addControlMenuItem("Stop", action: #selector(stopTrack(_:)), key: "v", to: controlsMenu)
        addControlMenuItem("Stop with Fadeout", action: #selector(stopWithFadeout(_:)), key: "v", modifiers: [.shift], to: controlsMenu)
        addControlMenuItem("Stop after Current", action: #selector(toggleStopAfterCurrent(_:)), key: "v", modifiers: [.option], to: controlsMenu)
        addControlMenuItem("Next", action: #selector(nextTrack(_:)), key: "b", to: controlsMenu)
        controlsMenu.addItem(.separator())
        addControlMenuItem("Jump to File…", action: #selector(jumpToFile(_:)), key: "j", to: controlsMenu)
        controlsMenu.addItem(.separator())
        addControlMenuItem("Back 5 Seconds", action: #selector(rewindFiveSeconds(_:)), key: menuKey(NSLeftArrowFunctionKey), to: controlsMenu)
        addControlMenuItem("Forward 5 Seconds", action: #selector(forwardFiveSeconds(_:)), key: menuKey(NSRightArrowFunctionKey), to: controlsMenu)
        addControlMenuItem("Volume Down", action: #selector(volumeDown(_:)), key: menuKey(NSDownArrowFunctionKey), to: controlsMenu)
        addControlMenuItem("Volume Up", action: #selector(volumeUp(_:)), key: menuKey(NSUpArrowFunctionKey), to: controlsMenu)
        controlsMenu.addItem(.separator())
        // S/R are handled by the context-aware playback shortcut router. Do
        // not also assign them to the parent items: AppKit treats a parent
        // and its submenu item with the same key as duplicates and can hide
        // the shortcut column in the submenu.
        let shuffleItem = NSMenuItem(title: "Shuffle", action: #selector(toggleShuffle(_:)), keyEquivalent: "")
        shuffleItem.target = self
        shuffleItem.keyEquivalentModifierMask = []
        shuffleItem.submenu = makeShuffleMenu()
        controlsMenu.addItem(shuffleItem)

        let repeatItem = NSMenuItem(title: "Repeat", action: #selector(toggleRepeat(_:)), keyEquivalent: "")
        repeatItem.target = self
        repeatItem.keyEquivalentModifierMask = []
        repeatItem.submenu = makeRepeatMenu()
        controlsMenu.addItem(repeatItem)
        updateControlsMenuState()
    }

    private func connectWindowMenu() {
        guard let menu = NSApp.mainMenu?.item(withTitle: "Window")?.submenu else { return }
        windowMenu = menu
        menu.delegate = self
        configureWindowMenu(menu)
    }

    private func configureWindowMenu(_ menu: NSMenu) {
        if let alwaysOnTopItem = menu.items.first(where: { $0.title == "Always on Top" }) {
            alwaysOnTopItem.target = self
            alwaysOnTopItem.action = #selector(toggleAlwaysOnTop(_:))
            alwaysOnTopItem.keyEquivalent = "a"
            alwaysOnTopItem.keyEquivalentModifierMask = [.option]
            alwaysOnTopItem.state = alwaysOnTopState.isEnabled ? .on : .off
            alwaysOnTopItem.isEnabled = true
        }
        if let minimizeItem = menu.items.first(where: { $0.title == "Minimize" }) {
            // The borderless player panels cannot use AppKit's standard
            // `performMiniaturize:` action. Route the existing ⌘M menu item
            // through the same group-hide path as the main title-bar button.
            minimizeItem.target = self
            minimizeItem.action = #selector(hideMainPlayer(_:))
            minimizeItem.isEnabled = true
        }
        if let zoomInItem = menu.items.first(where: { $0.title == "Zoom" || $0.title == "Zoom in" }) {
            zoomInItem.title = "Zoom in"
            zoomInItem.target = self
            zoomInItem.action = #selector(zoomIn(_:))
            zoomInItem.isEnabled = true
            let zoomOutItem = menu.items.first(where: { $0.title == "Zoom out" })
                ?? NSMenuItem(title: "Zoom out", action: #selector(zoomOut(_:)), keyEquivalent: "-")
            zoomOutItem.target = self
            zoomOutItem.action = #selector(zoomOut(_:))
            zoomOutItem.isEnabled = true
            if zoomOutItem.menu == nil, let index = menu.items.firstIndex(of: zoomInItem) {
                zoomOutItem.keyEquivalentModifierMask = [.command]
                menu.insertItem(zoomOutItem, at: index + 1)
            }
        }
        configureZoomShortcutLabels(in: menu)
        let infoItem = menu.items.first(where: { $0.title == "Info" })
            ?? NSMenuItem(title: "Info", action: nil, keyEquivalent: "")
        if infoItem.menu == nil { menu.addItem(infoItem) }
        infoItem.target = self
        infoItem.action = #selector(toggleInfo(_:))
        infoItem.keyEquivalent = "i"
        infoItem.keyEquivalentModifierMask = [.option]
        infoItem.isEnabled = true

        let visualizationItem = menu.items.first(where: { $0.title == "Visualization" })
            ?? NSMenuItem(title: "Visualization", action: #selector(toggleVisualization(_:)), keyEquivalent: "")
        if visualizationItem.menu == nil { menu.addItem(visualizationItem) }
        visualizationItem.target = self
        visualizationItem.action = #selector(toggleVisualization(_:))
        visualizationItem.keyEquivalent = "k"
        visualizationItem.keyEquivalentModifierMask = [.command, .shift]
        visualizationItem.isEnabled = true

        let windowshadeItem = menu.items.first(where: { $0.title == "Windowshade" })
            ?? NSMenuItem(title: "Windowshade", action: #selector(toggleActiveWindowShade(_:)), keyEquivalent: "")
        windowshadeItem.target = self
        windowshadeItem.action = #selector(toggleActiveWindowShade(_:))
        windowshadeItem.isEnabled = true

        if let closeItem = menu.items.first(where: { $0.title == "Close" }) {
            closeItem.target = self
            closeItem.action = #selector(closeFocusedPlaylist(_:))
            closeItem.keyEquivalent = "w"
            closeItem.keyEquivalentModifierMask = [.option]
            closeItem.isEnabled = true
        }

        let equalizerItem = menu.items.first(where: { $0.title == "Equalizer" })
            ?? NSMenuItem(title: "Equalizer", action: #selector(toggleEqualizer(_:)), keyEquivalent: "")
        equalizerItem.target = self
        equalizerItem.action = #selector(toggleEqualizer(_:))
        equalizerItem.keyEquivalent = "g"
        equalizerItem.keyEquivalentModifierMask = [.option]
        equalizerItem.isEnabled = true

        let playlistItem = menu.items.first(where: { $0.title == "Playlist(s)" })
            ?? NSMenuItem(title: "Playlist(s)", action: #selector(togglePlaylist(_:)), keyEquivalent: "")
        playlistItem.target = self
        playlistItem.action = #selector(togglePlaylist(_:))
        playlistItem.keyEquivalent = "e"
        playlistItem.keyEquivalentModifierMask = [.option]
        playlistItem.isEnabled = true
        updateWindowMenuState(in: menu)

        // Keep the panel toggles next to their related Info command.
        for item in [windowshadeItem, equalizerItem, playlistItem, visualizationItem] {
            if item.menu != nil { menu.removeItem(item) }
        }
        guard let infoIndex = menu.items.firstIndex(of: infoItem) else { return }
        menu.insertItem(windowshadeItem, at: infoIndex)
        menu.insertItem(equalizerItem, at: infoIndex + 1)
        menu.insertItem(playlistItem, at: infoIndex + 2)
        menu.insertItem(visualizationItem, at: infoIndex + 3)
    }

    @objc private func zoomIn(_ sender: Any?) {
        guard let keyWindow = NSApp.keyWindow else { return }
        _ = adjustInterfaceScale(for: keyWindow, by: 10)
    }

    @objc private func zoomOut(_ sender: Any?) {
        guard let keyWindow = NSApp.keyWindow else { return }
        _ = adjustInterfaceScale(for: keyWindow, by: -10)
    }

    private func addControlMenuItem(
        _ title: String,
        action: Selector,
        key: String,
        modifiers: NSEvent.ModifierFlags = [],
        to menu: NSMenu
    ) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        item.keyEquivalentModifierMask = modifiers
        menu.addItem(item)
    }

    private func menuKey(_ keyCode: Int) -> String {
        UnicodeScalar(keyCode).map(String.init) ?? ""
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === windowMenu {
            removeUnsupportedWindowMenuItems(from: menu)
            placeMenuItem("Always on Top", before: "Center", in: menu)
            placePlayerWindowCommands(after: "Center", in: menu)
            placeMenuItem("Windowshade", after: "Zoom out", in: menu)
            placeMenuItem("Close", after: "Windowshade", in: menu)
            configureZoomShortcutLabels(in: menu)
            updateWindowMenuState(in: menu)
        }
        if menu === controlsMenu { updateControlsMenuState() }
    }

    /// These AppKit window-management commands do not apply to the skinned,
    /// independently positioned player panels. They may be inserted by the
    /// system Window menu after application launch, so remove them on display.
    private func removeUnsupportedWindowMenuItems(from menu: NSMenu) {
        let titles: Set<String> = [
            "Remove from Set", "Remove From Set", "Remove Window from Set",
            "Bring All to Front",
            "Fill",
            "Enter Full Screen", "Exit Full Screen",
            "Full Screen Tile", "Full Screen Tiled"
        ]
        menu.items
            .filter { titles.contains($0.title) }
            .forEach(menu.removeItem(_:))
    }

    private func placePlayerWindowCommands(after title: String, in menu: NSMenu) {
        guard menu.items.contains(where: { $0.title == title }) else { return }
        let commandTitles = ["Minimize", "Zoom in", "Zoom out"]
        let commands = commandTitles.compactMap { commandTitle in
            menu.items.first(where: { $0.title == commandTitle })
        }
        guard !commands.isEmpty else { return }
        commands.forEach(menu.removeItem(_:))
        guard let insertionIndex = menu.items.firstIndex(where: { $0.title == title }) else { return }
        for (offset, command) in commands.enumerated() {
            menu.insertItem(command, at: insertionIndex + offset + 1)
        }
    }

    private func placeMenuItem(_ itemTitle: String, after anchorTitle: String, in menu: NSMenu) {
        guard let item = menu.items.first(where: { $0.title == itemTitle }),
              itemTitle != anchorTitle else { return }
        menu.removeItem(item)
        guard let anchorIndex = menu.items.firstIndex(where: { $0.title == anchorTitle }) else {
            menu.addItem(item)
            return
        }
        menu.insertItem(item, at: anchorIndex + 1)
    }

    private func placeMenuItem(_ itemTitle: String, before anchorTitle: String, in menu: NSMenu) {
        guard let item = menu.items.first(where: { $0.title == itemTitle }),
              itemTitle != anchorTitle else { return }
        menu.removeItem(item)
        guard let anchorIndex = menu.items.firstIndex(where: { $0.title == anchorTitle }) else {
            menu.insertItem(item, at: 0)
            return
        }
        menu.insertItem(item, at: anchorIndex)
    }

    private func updateWindowMenuState(in menu: NSMenu) {
        menu.items.first(where: { $0.title == "Always on Top" })?.state = alwaysOnTopState.isEnabled ? .on : .off
        menu.items.first(where: { $0.title == "Equalizer" })?.state = equalizerState.isVisible ? .on : .off
        let isPlaylistVisible = playlistState.isVisible || playlistWindows.values.contains(where: \.isVisible)
        menu.items.first(where: { $0.title == "Playlist(s)" })?.state = isPlaylistVisible ? .on : .off
        menu.items.first(where: { $0.title == "Info" })?.state = infoState.isVisible ? .on : .off
        menu.items.first(where: { $0.title == "Visualization" })?.state = visualizationState.isVisible ? .on : .off
    }

    private func configureZoomShortcutLabels(in menu: NSMenu) {
        if let zoomInItem = menu.items.first(where: { $0.title == "Zoom in" }) {
            zoomInItem.keyEquivalent = "+"
            zoomInItem.keyEquivalentModifierMask = [.command]
            if #available(macOS 12.0, *) {
                zoomInItem.allowsAutomaticKeyEquivalentLocalization = false
            }
            menu.itemChanged(zoomInItem)
        }
        if let zoomOutItem = menu.items.first(where: { $0.title == "Zoom out" }) {
            zoomOutItem.keyEquivalent = "-"
            zoomOutItem.keyEquivalentModifierMask = [.command]
            if #available(macOS 12.0, *) {
                zoomOutItem.allowsAutomaticKeyEquivalentLocalization = false
            }
            menu.itemChanged(zoomOutItem)
        }
    }

    private func updateControlsMenuState() {
        if let item = controlsMenu?.item(withTitle: "Stop after Current") {
            item.state = stopsAfterCurrentTrack ? .on : .off
            item.isEnabled = true
        }
        if let menu = controlsMenu?.item(withTitle: "Shuffle")?.submenu {
            updateModeMenuState(menu, selectedRawValue: playback.shuffleMode.rawValue, toggleKey: "s")
        }
        if let menu = controlsMenu?.item(withTitle: "Repeat")?.submenu {
            updateModeMenuState(menu, selectedRawValue: playback.repeatMode.rawValue, toggleKey: "r")
        }
    }

    private func updateModeMenuState(_ menu: NSMenu, selectedRawValue: Int, toggleKey: String) {
        // The shortcut is a binary toggle: it turns the feature on in its
        // basic mode and turns every active mode off. Keep the key equivalent
        // on the item that represents the next result, so the submenu itself
        // explains what S/R will do from the current state.
        let shortcutTarget = selectedRawValue == 0 ? 1 : 0
        for item in menu.items {
            item.state = item.tag == selectedRawValue ? .on : .off
            item.keyEquivalent = item.tag == shortcutTarget ? toggleKey : ""
            item.keyEquivalentModifierMask = []
        }
    }

    @objc private func previousTrack(_ sender: Any?) { playlistTransportAction(0) }
    @objc private func playTrack(_ sender: Any?) { playFromActivePlaylist() }
    @objc private func pauseTrack(_ sender: Any?) { pausePlayback() }
    @objc private func stopTrack(_ sender: Any?) { stopPlayback() }
    @objc private func stopWithFadeout(_ sender: Any?) { stopPlaybackWithFadeout() }
    @objc private func toggleStopAfterCurrent(_ sender: Any?) { toggleStopAfterCurrentPlayback() }

    func pausePlayback() { resetInfoTarget(); playback.pause() }
    func stopPlayback() {
        stopsAfterCurrentTrack = false
        invalidateAutomaticRatingEvent()
        standalonePlaybackURL = nil
        resetInfoTarget()
        pendingTrackNotification = nil
        trackNotifications.invalidate(removeDelivered: true)
        playback.stop()
        updateControlsMenuState()
    }
    func stopPlaybackWithFadeout() {
        playback.stopWithFadeout { [weak self] in self?.stopPlayback() }
    }
    func toggleStopAfterCurrentPlayback() {
        setStopAfterCurrentPlayback(!stopsAfterCurrentTrack)
    }
    func setStopAfterCurrentPlayback(_ enabled: Bool) {
        guard playback.isPlaying || playback.isPaused,
              stopsAfterCurrentTrack != enabled else { return }
        if enabled { playback.cancelPendingStopFadeout() }
        stopsAfterCurrentTrack = enabled
        updateControlsMenuState()
    }
    var isStopAfterCurrentTrackEnabled: Bool { stopsAfterCurrentTrack }
    @objc private func nextTrack(_ sender: Any?) { playlistTransportAction(4) }
    @objc private func jumpToFile(_ sender: Any?) { showJumpToFile(from: NSApp.keyWindow) }

    private func showJumpToFile(from sourceWindow: NSWindow?) {
        if let jumpToFileController {
            jumpToFileController.show(relativeTo: nil)
            return
        }
        let sourcePlaylistID = sourceWindow.flatMap { source in
            playlistWindows.first(where: { $0.value === source })?.key
        }
        let controller = JumpToFileController(
            manager: playlistManager,
            scopedPlaylistID: sourcePlaylistID ?? playlistManager.activePlaylist?.id,
            searchesAllPlaylists: sourcePlaylistID == nil
        ) { [weak self] playlistID, entryID in
            guard let self,
                  let playlist = self.playlistManager.playlist(id: playlistID),
                  let entry = playlist.entries.first(where: { $0.id == entryID }) else { return }
            // Mirror a direct playlist-row activation: first establish the
            // row selection, then use the same retry/playback route.
            self.playlistManager.selectEntry(entry, in: playlist, extending: false, toggling: false)
            self.selectInfoTarget(entry)
            self.playPlaylistEntryFromSelection(entry, in: playlist, revealIfNotVisible: true)
        }
        controller.onClose = { [weak self, weak controller] in
            guard self?.jumpToFileController === controller else { return }
            self?.jumpToFileController = nil
        }
        jumpToFileController = controller
        if let panel = controller.window { applyAlwaysOnTopLevel(to: panel) }
        controller.show(relativeTo: sourceWindow)
    }

    @objc private func rewindFiveSeconds(_ sender: Any?) { seekPlayback(to: max(0, playback.position - 5)) }
    @objc private func forwardFiveSeconds(_ sender: Any?) { seekPlayback(to: min(playback.duration, playback.position + 5)) }
    @objc private func volumeDown(_ sender: Any?) { playback.volume = max(0, playback.volume - 0.05) }
    @objc private func volumeUp(_ sender: Any?) { playback.volume = min(1, playback.volume + 0.05) }
    @objc func toggleShuffle(_ sender: Any?) {
        let mode: ShuffleMode = playback.shuffleMode == .off ? .currentPlaylist : .off
        setShuffleMode(mode)
    }

    @objc func toggleRepeat(_ sender: Any?) {
        let mode: RepeatMode = playback.repeatMode == .off ? .currentTrack : .off
        setRepeatMode(mode)
    }

    private func setShuffleMode(_ mode: ShuffleMode) {
        playlistManager.resetShuffleOrder()
        playback.shuffleMode = mode
        updateControlsMenuState()
    }

    private func setRepeatMode(_ mode: RepeatMode) {
        playlistManager.resetShuffleOrder()
        playback.repeatMode = mode
        updateControlsMenuState()
    }

    private func makeShuffleMenu() -> NSMenu {
        let menu = NSMenu(title: "Shuffle")
        for mode in ShuffleMode.allCases {
            let item = NSMenuItem(title: mode.title, action: #selector(selectShuffleMode(_:)), keyEquivalent: "")
            item.target = self
            item.tag = mode.rawValue
            menu.addItem(item)
        }
        updateModeMenuState(menu, selectedRawValue: playback.shuffleMode.rawValue, toggleKey: "s")
        return menu
    }

    private func makeRepeatMenu() -> NSMenu {
        let menu = NSMenu(title: "Repeat")
        for mode in RepeatMode.allCases {
            let item = NSMenuItem(title: mode.title, action: #selector(selectRepeatMode(_:)), keyEquivalent: "")
            item.target = self
            item.tag = mode.rawValue
            menu.addItem(item)
        }
        updateModeMenuState(menu, selectedRawValue: playback.repeatMode.rawValue, toggleKey: "r")
        return menu
    }

    @objc private func selectShuffleMode(_ sender: NSMenuItem) {
        guard let mode = ShuffleMode(rawValue: sender.tag) else { return }
        setShuffleMode(mode)
    }

    @objc private func selectRepeatMode(_ sender: NSMenuItem) {
        guard let mode = RepeatMode(rawValue: sender.tag) else { return }
        setRepeatMode(mode)
    }

    func showShuffleMenu(for view: NSView, with event: NSEvent) {
        let location = view.convert(event.locationInWindow, from: nil)
        let menu = makeShuffleMenu()
        PopupMenuCoordinator.shared.present(menu, in: view, at: location)
    }

    func showRepeatMenu(for view: NSView, with event: NSEvent) {
        let location = view.convert(event.locationInWindow, from: nil)
        let menu = makeRepeatMenu()
        PopupMenuCoordinator.shared.present(menu, in: view, at: location)
    }

    func showStopMenu(for view: NSView, with event: NSEvent) {
        let menu = NSMenu(title: "Stop")
        let fadeout = NSMenuItem(title: "Stop with Fadeout",
                                 action: #selector(stopWithFadeout(_:)),
                                 keyEquivalent: "")
        fadeout.target = self
        menu.addItem(fadeout)

        let afterCurrent = NSMenuItem(title: "Stop after Current",
                                      action: #selector(toggleStopAfterCurrent(_:)),
                                      keyEquivalent: "")
        afterCurrent.target = self
        afterCurrent.state = stopsAfterCurrentTrack ? .on : .off
        menu.addItem(afterCurrent)

        let location = view.convert(event.locationInWindow, from: nil)
        PopupMenuCoordinator.shared.present(menu, in: view, at: location)
    }

    private func makeOutputDeviceMenu() -> NSMenu {
        let menu = NSMenu(title: "Output Device")
        populateOutputDeviceMenu(menu)
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu.title == "Output Device" { populateOutputDeviceMenu(menu) }
    }

    private func populateOutputDeviceMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let outputs = playback.outputDeviceManager
        let dlna = playback.dlnaDevices
        let systemDefault = NSMenuItem(title: "System Default", action: #selector(selectOutputDevice(_:)), keyEquivalent: "")
        systemDefault.target = self
        systemDefault.representedObject = NSNumber(value: AudioOutputDeviceManager.systemDefaultSelectionID)
        systemDefault.state = dlna.selectedID == nil && outputs.usesSystemDefault ? .on : .off
        menu.addItem(systemDefault)

        func heading(_ title: String) {
            menu.addItem(.separator())
            if #available(macOS 14, *) {
                menu.addItem(.sectionHeader(title: title))
            } else {
                menu.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""))
            }
        }

        func addLocalDevice(_ device: AudioOutputDevice, indentation: Int) {
            let item = NSMenuItem(title: device.name, action: #selector(selectOutputDevice(_:)), keyEquivalent: "")
            item.target = self
            item.indentationLevel = indentation
            item.representedObject = NSNumber(value: device.id)
            item.state = dlna.selectedID == nil && device.id == outputs.selectionDeviceID ? .on : .off
            menu.addItem(item)
        }

        func isBluetooth(_ device: AudioOutputDevice) -> Bool {
            device.type == "Bluetooth" || device.type == "Bluetooth LE"
        }

        for device in outputs.devices where !isBluetooth(device) {
            addLocalDevice(device, indentation: 0)
        }

        heading("Bluetooth")
        for device in outputs.devices where isBluetooth(device) {
            addLocalDevice(device, indentation: 1)
        }

        heading("DLNA")
        for device in dlna.devices {
            let item = NSMenuItem(title: device.name, action: #selector(selectDLNAOutputDevice(_:)), keyEquivalent: "")
            item.target = self
            item.indentationLevel = 1
            item.representedObject = device.id
            item.state = device.id == dlna.selectedID ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let refresh = NSMenuItem(title: "Refresh DLNA Devices", action: #selector(refreshDLNADevices(_:)), keyEquivalent: "")
        refresh.target = self
        menu.addItem(refresh)
    }

    @objc private func selectOutputDevice(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? NSNumber else { return }
        playback.selectLocalOutputDevice(AudioDeviceID(value.uint32Value))
    }

    @objc private func selectDLNAOutputDevice(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        playback.selectDLNADevice(id)
    }

    @objc private func refreshDLNADevices(_ sender: NSMenuItem) {
        playback.dlnaDevices.refresh()
    }

    func showOutputDeviceMenu(with event: NSEvent) {
        guard let view = event.window?.contentView else { return }
        let point = view.convert(event.locationInWindow, from: nil)
        let menu = makeOutputDeviceMenu()
        PopupMenuCoordinator.shared.present(menu, in: view, at: point)
    }

    private func configureFileItem(_ title: String, action: Selector, in menu: NSMenu) {
        guard let item = menu.items.first(where: { $0.title == title }) else { return }
        item.target = self; item.action = action; item.isEnabled = true
    }

    private func rebuildRecentMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let hasRecent = !playlistManager.recentPlaylistURLs.isEmpty
        menu.supermenu?.item(withTitle: "Open Recent")?.isEnabled = hasRecent
        guard hasRecent else { let item = NSMenuItem(title: "No Recent Playlists", action: nil, keyEquivalent: ""); item.isEnabled = false; menu.addItem(item); return }
        for url in playlistManager.recentPlaylistURLs {
            let item = NSMenuItem(title: url.deletingPathExtension().lastPathComponent, action: #selector(openRecentPlaylist(_:)), keyEquivalent: "")
            item.representedObject = url; item.target = self; item.isEnabled = !playlistManager.isOpenPlaylist(at: url); menu.addItem(item)
        }
    }

    private func connectPreferencesMenu() {
        guard let applicationMenu = NSApp.mainMenu?.item(withTitle: "macAmp")?.submenu,
              let preferencesItem = applicationMenu.items.first(where: { $0.keyEquivalent == "," }) else { return }
        preferencesItem.target = self
        preferencesItem.action = #selector(showPreferences(_:))
        preferencesItem.isEnabled = true
    }

    private func connectQuitMenu() {
        guard let applicationMenu = NSApp.mainMenu?.item(withTitle: "macAmp")?.submenu,
              let quitItem = applicationMenu.items.first(where: { $0.keyEquivalent == "q" }) else { return }
        quitItem.target = self
        quitItem.action = #selector(terminateApplication(_:))
    }

    @objc func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowedFileTypes = FileAssociationPreferences.groups
            .flatMap(\.extensions)
            .sorted()
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard handleOpenedFiles([url]) else { NSSound.beep(); return }
    }

    @objc private func importSkin(_ sender: Any?) {
        _ = WinampSkinStore.shared.chooseArchive()
    }

    @objc private func importEQPresets(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowedFileTypes = ["eqf", "q1"]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try playback.equalizer.importUserPresets(from: url)
        } catch {
            showEQPresetFileError(error, operation: "import")
        }
    }

    @objc private func exportEQPresets(_ sender: Any?) {
        guard !playback.equalizer.userPresets.isEmpty else {
            showEQPresetFileError(EqualizerPresetFileError.noPresets, operation: "export")
            return
        }
        let panel = NSSavePanel()
        panel.allowedFileTypes = ["eqf"]
        panel.canCreateDirectories = false
        panel.nameFieldStringValue = "macAmp EQ Presets.eqf"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            let alert = NSAlert()
            alert.messageText = "Replace existing EQ preset file?"
            alert.informativeText = "The selected file will be overwritten."
            alert.addButton(withTitle: "Replace")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        do {
            try playback.equalizer.exportUserPresets(to: url)
        } catch {
            showEQPresetFileError(error, operation: "export")
        }
    }

    private func showEQPresetFileError(_ error: Error, operation: String) {
        let alert = NSAlert()
        alert.messageText = "Unable to " + operation + " EQ presets"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        let urls = filenames.map(URL.init(fileURLWithPath:))
        guard isReadyToOpenFiles else {
            pendingFileOpenRequests.append(urls)
            return
        }
        let didOpen = handleOpenedFiles(urls)
        sender.reply(toOpenOrPrint: didOpen ? .success : .failure)
    }

    /// Routes each supported document type to the same action as its native
    /// UI command. Only audio documents consult the music-file preference.
    @discardableResult
    private func handleOpenedFiles(_ urls: [URL]) -> Bool {
        var didOpen = false
        var audioURLs: [URL] = []

        for url in urls {
            let extensionName = url.pathExtension.lowercased()
            if ["m3u", "m3u8", "pls"].contains(extensionName) {
                if let playlist = playlistManager.loadPlaylistAsynchronously(from: url) {
                    showPlaylistWindow(for: playlist)
                    connectFileMenu()
                    didOpen = true
                }
            } else if PlaylistManager.supportedExtensions.contains(extensionName) {
                audioURLs.append(url)
            } else if ["wsz", "zip"].contains(extensionName) {
                if WinampSkinStore.shared.importArchive(at: url) {
                    showPreferences(selecting: .skin)
                    didOpen = true
                }
            } else if ["eqf", "q1"].contains(extensionName) {
                do {
                    try playback.equalizer.importUserPresets(from: url)
                    showEqualizerWindow()
                    didOpen = true
                } catch {
                    showEQPresetFileError(error, operation: "import")
                }
            }
        }

        guard !audioURLs.isEmpty else { return didOpen }
        switch openMusicFileAction {
        case .play:
            // The menu opens one file. If Finder supplies several paths, use
            // the first one just as the single-file Open panel does.
            playOpenedMusicFile(audioURLs[0])
        case .addToActivePlaylist:
            guard let playlist = playlistManager.activePlaylist else { return didOpen }
            playlistManager.addFiles(audioURLs, to: playlist)
            showPlaylistWindow(for: playlist)
        case .addToDefaultPlaylist:
            let playlist = defaultPlaylist()
            playlistManager.addFiles(audioURLs, to: playlist)
            showPlaylistWindow(for: playlist)
        }
        return true
    }

    private var openMusicFileAction: OpenMusicFileAction {
        guard let rawValue = UserDefaults.standard.string(forKey: OpenMusicFileAction.preferenceKey),
              let action = OpenMusicFileAction(rawValue: rawValue) else { return .play }
        return action
    }

    private func defaultPlaylist() -> PlaylistModel {
        if let playlist = playlistManager.playlists.first(where: {
            $0.name.caseInsensitiveCompare("Default") == .orderedSame
        }) {
            return playlist
        }
        return playlistManager.createPlaylist(name: "Default")
    }

    private func playOpenedMusicFile(_ url: URL) {
        stopsAfterCurrentTrack = false
        let entry = PlaylistEntry(url: url)
        standalonePlaybackURL = url
        resetInfoTarget()
        prepareTrackNotification(for: entry)
        playback.open(url, displayTitle: entry.title, metadata: DLNATrackMetadata(title: entry.trackTitle, artist: entry.artist))
        observePlayingEntryTitle(entry)
        infoModel.showForPlayback(url)
    }

    @objc func newPlaylist(_ sender: Any?) {
        showPlaylistWindow(for: playlistManager.createPlaylist())
    }

    @objc func closeFocusedPlaylist(_ sender: Any?) {
        closeActiveWindow(NSApp.keyWindow)
    }

    /// Routes File → Close to the panel which currently owns the command.
    /// Non-player windows retain AppKit's standard close behaviour.
    private func closeActiveWindow(_ sourceWindow: NSWindow?) {
        guard let sourceWindow else { return }
        if sourceWindow === window {
            hideMainPlayer(nil)
        } else if sourceWindow === equalizerWindow {
            hideEqualizer(nil)
        } else if sourceWindow === infoWindow {
            sourceWindow.orderOut(nil)
            infoState.isVisible = false
            schedulePersistentStateSave()
        } else if sourceWindow === tagEditorWindow {
            closeTagEditor()
        } else if sourceWindow === visualizationWindow {
            sourceWindow.orderOut(nil)
            visualizationState.isVisible = false
            (sourceWindow.contentView as? VisualizationPanelView)?.updateRenderingState()
            schedulePersistentStateSave()
        } else if let playlistID = playlistWindows.first(where: { $0.value === sourceWindow })?.key,
                  let playlist = playlistManager.playlist(id: playlistID) {
            closePlaylistWindow(for: playlist)
        } else {
            sourceWindow.performClose(nil)
        }
    }

    @objc func savePlaylist(_ sender: Any?) {
        guard let playlist = playlistManager.editingPlaylist else { return }
        if let url = playlist.fileURL { try? playlistManager.savePlaylist(playlist, to: url) }
        else { savePlaylistAs(sender) }
    }

    @objc func savePlaylistAs(_ sender: Any?) {
        guard let playlist = playlistManager.editingPlaylist else { return }
        let panel = playlistSavePanel(for: playlist)
        if panel.runModal() == .OK, let url = panel.url { try? playlistManager.savePlaylist(playlist, to: url); connectFileMenu() }
    }

    private func savePlaylistForClose(_ playlist: PlaylistModel) -> Bool {
        let panel = playlistSavePanel(for: playlist)
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        do { try playlistManager.savePlaylist(playlist, to: url); connectFileMenu(); return true }
        catch { NSSound.beep(); return false }
    }

    /// Creates the native save panel used by both Save As and the save step
    /// of the close confirmation. A playlist's display name is intentionally
    /// independent from the name of its currently bound file, so it is always
    /// the proposed filename. A local file binding only supplies the initial
    /// directory; it never bypasses the panel by silently overwriting the
    /// existing file.
    private func playlistSavePanel(for playlist: PlaylistModel) -> NSSavePanel {
        let panel = NSSavePanel()
        panel.allowedFileTypes = ["m3u"]
        panel.nameFieldStringValue = "\(playlist.name).m3u"

        guard let fileURL = playlist.fileURL, fileURL.isFileURL else { return panel }
        let directoryURL = fileURL.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: directoryURL.path) else { return panel }
        panel.directoryURL = directoryURL
        return panel
    }

    @objc func openRecentPlaylist(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        if let playlist = playlistManager.loadPlaylistAsynchronously(from: url) { showPlaylistWindow(for: playlist); connectFileMenu() }
    }

    /// The Playlist Editor has the same six compact transport controls as
    /// classic Winamp: previous, play, pause, stop, next and eject.
    func playlistTransportAction(_ index: Int) {
        resetInfoTarget()
        guard let playlist = playlistManager.activePlaylist else { return }
        switch index {
        case 0:
            invalidateAutomaticRatingEvent()
            if playback.shuffleMode != .off {
                if let next = playlistManager.shuffledEntry(for: playback.shuffleMode, step: -1) {
                    playPlaylistEntry(next.entry, in: next.playlist)
                }
            } else if let previous = playlistManager.entryToPlay(in: playlist, step: -1, shuffle: false)
                        ?? (playback.repeatMode != .off ? playlistManager.lastPlayableEntry(in: playlist) : nil) {
                playPlaylistEntry(previous, in: playlist)
            }
        case 1: playFromActivePlaylist()
        case 2: pausePlayback()
        case 3: stopPlayback()
        case 4:
            evaluateAutomaticRating(completed: false)
            if playback.shuffleMode != .off {
                if let next = playlistManager.shuffledEntry(for: playback.shuffleMode, step: 1) {
                    playPlaylistEntry(next.entry, in: next.playlist)
                }
            } else if let next = playlistManager.entryToPlay(in: playlist, step: 1, shuffle: false)
                        ?? (playback.repeatMode != .off ? playlistManager.firstPlayableEntry(in: playlist) : nil) {
                playPlaylistEntry(next, in: playlist)
            }
        case 5: addFilesToActivePlaylist()
        default: break
        }
    }

    private func playPlaylistEntry(_ entry: PlaylistEntry, in playlist: PlaylistModel, automatic: Bool = false) {
        // Error-marked rows are retried only through a direct double-click in
        // the Playlist Editor (playPlaylistEntryFromSelection below).
        guard !entry.hasPlaybackError else { return }
        if !automatic {
            stopsAfterCurrentTrack = false
            evaluateAutomaticRating(completed: false)
        }
        standalonePlaybackURL = nil
        // Transport commands must not disturb a list the user is already
        // reading. Centre only when the newly playing row is outside its
        // current viewport (including a shuffle jump to a distant row).
        let shouldReveal = !playlistManager.isVisibleInEditor(entry, in: playlist)
        playlistManager.play(entry, in: playlist, revealIfNeeded: shouldReveal)
        prepareTrackNotification(for: entry)
        playback.open(entry.url, bookmarkData: entry.bookmarkData, displayTitle: entry.title,
                      range: entry.cue.map { AudioPlaybackRange(start: $0.start, end: $0.end) },
                      metadata: DLNATrackMetadata(title: entry.trackTitle, artist: entry.artist))
        playbackRatingEvent = PlaybackRatingEvent(playlistID: playlist.id, entryID: entry.id)
        observePlayingEntryTitle(entry)
        infoModel.showForPlayback(entry.url)
    }

    /// Playlist rows call this route as well, so their double-click has the
    /// same Info Target reset semantics as every other transport command.
    func playPlaylistEntryFromSelection(
        _ entry: PlaylistEntry,
        in playlist: PlaylistModel,
        revealIfNotVisible: Bool = false
    ) {
        resetInfoTarget()
        stopsAfterCurrentTrack = false
        // A direct row activation is the sole retry route for a failed item.
        // Keep its marker until PlaybackController confirms it opened.
        standalonePlaybackURL = nil
        evaluateAutomaticRating(completed: false)
        let shouldReveal = revealIfNotVisible && !playlistManager.isVisibleInEditor(entry, in: playlist)
        playlistManager.play(entry, in: playlist, revealIfNeeded: shouldReveal)
        prepareTrackNotification(for: entry)
        playback.open(entry.url, bookmarkData: entry.bookmarkData, displayTitle: entry.title,
                      range: entry.cue.map { AudioPlaybackRange(start: $0.start, end: $0.end) },
                      metadata: DLNATrackMetadata(title: entry.trackTitle, artist: entry.artist))
        playbackRatingEvent = PlaybackRatingEvent(playlistID: playlist.id, entryID: entry.id)
        observePlayingEntryTitle(entry)
        infoModel.showForPlayback(entry.url)
    }

    private var hasFocusedPlayerWindow: Bool {
        // NSApp.windows includes the main player, docked auxiliary panels,
        // floating playlist editors, Settings and native file panels. A key
        // visible window is enough to treat the player as being attended.
        NSApp.windows.contains {
            $0.isVisible && !$0.isMiniaturized && ($0.isKeyWindow || (NSApp.isActive && $0.isMainWindow))
        }
    }

    private func prepareTrackNotification(for entry: PlaylistEntry) {
        // During application activation a skinned panel can own keyboard
        // focus before NSApp.isActive changes. Settings and file panels count
        // as well.
        let shouldNotify = TrackNotificationController.shouldNotify(
            enabled: trackNotifications.isEnabled, hasActiveWindow: hasFocusedPlayerWindow)
        trackNotifications.invalidate(removeDelivered: !shouldNotify)
        pendingTrackNotification = (entry, shouldNotify)
    }

    private func observePlayingEntryTitle(_ entry: PlaylistEntry) {
        playingEntryTitleCancellable = entry.$title
            .removeDuplicates()
            .sink { [weak self] title in
                self?.playback.updateDisplayTitle(title)
                if !entry.url.isFileURL {
                    self?.infoModel.updateStreamMetadata(title, for: entry.url)
                }
            }
    }

    func seekPlayback(to position: TimeInterval) {
        guard playback.duration > 0 else { return }
        resetInfoTarget()
        invalidateAutomaticRatingEvent()
        playback.cancelPendingStopFadeout()
        playback.seek(to: position)
    }

    func toggleAutomaticRating(for playlist: PlaylistModel) {
        guard canUseAutomaticRating(for: playlist) else { return }
        playlistManager.setAutomaticRating(!playlist.automaticRatingEnabled, for: playlist)
    }

    private func invalidateAutomaticRatingEvent() { playbackRatingEvent?.invalidated = true }

    private func evaluateAutomaticRating(completed: Bool) {
        guard let event = playbackRatingEvent, !event.invalidated,
              let playlist = playlistManager.playlist(id: event.playlistID), playlist.automaticRatingEnabled,
              let entry = playlist.entries.first(where: { $0.id == event.entryID }),
              let updateStart = TrackRatingStore.ratingForAutomaticUpdate(url: entry.url) else { return }
        let fraction = completed ? 1.0 : min(1, max(0, playback.duration > 0 ? playback.position / playback.duration : 0))
        let next: TrackRating
        switch updateStart {
        case .unrated:
            // The first automatic rating reflects this listen directly instead
            // of beginning at a neutral rating and applying an adaptation.
            let stars = min(5, max(1, Int((fraction * 5).rounded(.up))))
            next = TrackRating(rating: UInt8(stars * 51), counter: 1)
        case let .existing(old):
            guard old.rating > 0 else { return }
            let factor = fraction < 0.5 ? 1 - 2 * fraction : 2 * fraction - 1
            let delta = max(1, Int((Double(RatingPreferences.shared.adaptationPeriod.rawValue) * factor / (Double(old.counter) + 1)).rounded()))
            let signed = fraction < 0.5 ? -delta : delta
            next = TrackRating(rating: UInt8(min(255, max(1, Int(old.rating) + signed))), counter: old.counter == UInt32.max ? old.counter : old.counter + 1)
        }
        do {
            try TrackRatingStore.write(next, to: entry.url)
            updateRating(next.rating, for: entry.url)
        } catch {
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "ru.aleksandr.macAmp", category: "automatic-rating").error("Automatic rating write failed; path=\(entry.url.path, privacy: .public); error=\(error.localizedDescription, privacy: .public)")
        }
        playbackRatingEvent = nil
    }

    func setManualRating(stars: Int, for playlist: PlaylistModel) {
        setManualRating(stars: stars, for: playlist, entryIDs: playlist.selectedIDs)
    }

    func setManualRating(stars: Int, for playlist: PlaylistModel, entryIDs: Set<UUID>) {
        let value: UInt8 = stars == 0 ? 0 : UInt8(min(255, max(1, stars * 51)))
        for entry in playlist.entries where entryIDs.contains(entry.id)
            && entry.url.isFileURL && !entry.url.path.isEmpty {
            do { try TrackRatingStore.write(TrackRating(rating: value, counter: TrackRatingStore.readOwn(url: entry.url)?.counter ?? 0), to: entry.url); updateRating(value, for: entry.url) }
            catch { presentRatingWriteError(error) }
        }
    }

    func setManualRating(stars: Int, for url: URL) {
        guard url.isFileURL, !url.path.isEmpty else { return }
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        guard let playlist = playlistManager.playlists.first(where: {
            $0.entries.contains { $0.url.standardizedFileURL.resolvingSymlinksInPath() == canonical }
        }) else {
            let value: UInt8 = stars == 0 ? 0 : UInt8(min(255, max(1, stars * 51)))
            do {
                let counter = TrackRatingStore.readOwn(url: url)?.counter ?? 0
                try TrackRatingStore.write(TrackRating(rating: value, counter: counter), to: url)
                infoModel.applyKnownRating(value, for: url)
            } catch { presentRatingWriteError(error) }
            return
        }
        let previous = playlist.selectedIDs
        playlist.selectedIDs = Set(playlist.entries.filter { $0.url.standardizedFileURL.resolvingSymlinksInPath() == canonical }.map(\.id))
        setManualRating(stars: stars, for: playlist)
        playlist.selectedIDs = previous
    }

    private func updateRating(_ rating: UInt8, for url: URL) {
        playlistManager.applyKnownRating(rating, for: url)
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        if let infoURL = infoModel.content.url,
           infoURL.standardizedFileURL.resolvingSymlinksInPath() == canonical {
            infoModel.applyKnownRating(rating, for: infoURL)
        }
    }

    private func presentRatingWriteError(_ error: Error) {
        Logger(subsystem: Bundle.main.bundleIdentifier ?? "ru.aleksandr.macAmp", category: "automatic-rating").error("Manual rating write failed: \(error.localizedDescription, privacy: .public)")
        let alert = NSAlert(); alert.messageText = "Could not save rating"; alert.informativeText = error.localizedDescription; alert.runModal()
    }

    /// Main Play never opens a file picker.  A playlist is the playback
    /// source: resume its last cursor, otherwise use selection, then entry 1.
    func playFromActivePlaylist() {
        resetInfoTarget()
        stopsAfterCurrentTrack = false
        standalonePlaybackURL = nil
        guard let playlist = playlistManager.activePlaylist,
              let entry = playlistManager.preferredEntryToPlay(in: playlist) else { return }
        if playback.currentURL == entry.url, playlistManager.playingEntryID == entry.id {
            observePlayingEntryTitle(entry)
            if !playback.isPlaying { playback.play() }
        } else {
            playPlaylistEntry(entry, in: playlist)
        }
    }

    private func advancePlaylistAfterTrackFinished() {
        resetInfoTarget()
        guard let playlist = playlistManager.activePlaylist else { stopPlayback(); return }
        if playback.repeatMode == .currentTrack {
            if let current = playlist.entries.first(where: { $0.id == playlistManager.playingEntryID && !$0.hasPlaybackError }) {
                playPlaylistEntry(current, in: playlist, automatic: true)
            } else {
                stopPlayback()
            }
            return
        }
        if playback.shuffleMode != .off {
            if let next = playlistManager.shuffledEntry(for: playback.shuffleMode, step: 1) {
                playPlaylistEntry(next.entry, in: next.playlist, automatic: true)
            } else {
                stopPlayback()
            }
            return
        }

        if let next = playlistManager.entryToPlay(in: playlist, step: 1, shuffle: false) {
            playPlaylistEntry(next, in: playlist, automatic: true)
            return
        }

        switch playback.repeatMode {
        case .currentPlaylist:
            if let first = playlistManager.firstPlayableEntry(in: playlist) {
                playPlaylistEntry(first, in: playlist, automatic: true)
            } else {
                stopPlayback()
            }
        case .currentTrack, .off:
            stopPlayback()
        }
    }

    /// Commands used by the skinned Playlist Editor menus.  NSOpenPanel is
    /// deliberately kept at the AppKit boundary; PlaylistManager remains UI-free.
    func addFilesToActivePlaylist() {
        guard let playlist = playlistManager.editingPlaylist else { return }
        let panel = NSOpenPanel()
        panel.allowedFileTypes = Array(PlaylistManager.supportedExtensions)
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK { playlistManager.addFiles(panel.urls, to: playlist) }
    }

    /// Shows the Add URL interaction at the AppKit boundary. The entered
    /// source is always appended to the selected playlist; this path never
    /// clears the playlist or starts playback implicitly.
    func addURLToActivePlaylist() {
        guard let playlist = playlistManager.editingPlaylist else { return }
        let alert = NSAlert()
        alert.messageText = "Add URL"
        alert.informativeText = "Enter a radio stream or playlist URL:"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.usesSingleLineMode = true
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byClipping
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.placeholderString = "http://example.com/stream.mp3"
        alert.accessoryView = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        playlistManager.addURL(field.stringValue, to: playlist, proxy: playback.networkPreferences.snapshot) { [weak self, weak playlist] result in
            guard let self, let playlist else { return }
            switch result {
            case .success:
                self.showPlaylistWindow(for: playlist)
                self.connectFileMenu()
            case .failure(let error):
                let errorAlert = NSAlert()
                errorAlert.messageText = "Could Not Add URL"
                errorAlert.informativeText = error.localizedDescription
                errorAlert.addButton(withTitle: "OK")
                errorAlert.runModal()
            }
        }
    }

    func chooseTracksForPlaybackPlaylist() {
        let playlist = playlistManager.editingPlaylist ?? playlistManager.createPlaylist()
        let panel = NSOpenPanel()
        panel.allowedFileTypes = Array(PlaylistManager.supportedExtensions)
        panel.allowsMultipleSelection = true; panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        let firstNew = panel.urls.first { url in !playlist.entries.contains(where: { $0.url == url }) }
        playlistManager.addFiles(panel.urls, to: playlist) { [weak self, weak playlist] in
            guard let self, let playlist,
                  let url = firstNew, let entry = playlist.entries.first(where: { $0.url == url }) else { return }
            self.playPlaylistEntry(entry, in: playlist)
        }
    }

    func openPlaylistURL(_ url: URL) {
        guard let playlist = playlistManager.loadPlaylistAsynchronously(from: url) else { NSSound.beep(); return }
        showPlaylistWindow(for: playlist)
        connectFileMenu()
    }

    func addFolderToActivePlaylist() {
        guard let playlist = playlistManager.editingPlaylist else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        if panel.runModal() == .OK, let url = panel.url { playlistManager.addFolder(url, to: playlist) }
    }

    func removeSelectedFromActivePlaylist() {
        if let playlist = playlistManager.editingPlaylist { playlistManager.removeSelected(from: playlist) }
    }

    func moveSelectedFilesToTrash(in playlist: PlaylistModel) {
        guard !isRemovingPlaylistFiles, playlist.sortingProgress == nil,
              !playlist.selectedIDs.isEmpty else { return }
        // Read observable models only on main. Freeze selection before any
        // background work or modal run loop can change it.
        let entries = playlist.entries.map {
            PlaylistFileRemoval.Entry(url: $0.url, sheetURL: $0.cue?.sheetURL,
                                      selected: playlist.selectedIDs.contains($0.id))
        }
        isRemovingPlaylistFiles = true
        playlistFileRemovalQueue.async { [weak self, weak playlist] in
            let result = Result { try PlaylistFileRemoval.prepare(entries) }
            DispatchQueue.main.async {
                guard let self else { return }
                guard let playlist, self.playlistManager.playlists.contains(where: { $0 === playlist }) else {
                    self.isRemovingPlaylistFiles = false
                    return
                }
                switch result {
                case .failure(let error):
                    self.isRemovingPlaylistFiles = false
                    self.showPlaylistFileRemovalError(error, completed: 0)
                case .success(let plan):
                    guard !plan.files.isEmpty else {
                        self.isRemovingPlaylistFiles = false
                        let alert = NSAlert()
                        alert.messageText = "No files to move to Trash"
                        alert.informativeText = "The selection contains only URLs. They were skipped and remain in the playlist."
                        alert.runModal()
                        return
                    }
                    guard PlaylistFileRemoval.confirmation(for: plan).runModal() == .alertSecondButtonReturn,
                          self.playlistManager.playlists.contains(where: { $0 === playlist }) else {
                        self.isRemovingPlaylistFiles = false
                        return
                    }
                    // Release the decoder before touching its source file.
                    if let current = self.playback.currentURL, current.isFileURL,
                       plan.files.contains(where: { $0.audioPaths.contains(current.standardizedFileURL.path) }) {
                        self.stopPlayback()
                    }
                    self.playlistFileRemovalQueue.async {
                        let outcome = PlaylistFileRemoval.execute(plan)
                        DispatchQueue.main.async {
                            self.playlistManager.removeFileEntries(from: playlist,
                                audioPaths: outcome.audioPaths, sheetPaths: outcome.sheetPaths)
                            self.isRemovingPlaylistFiles = false
                            if let error = outcome.error {
                                self.showPlaylistFileRemovalError(error, completed: outcome.completed)
                            }
                        }
                    }
                }
            }
        }
    }

    private func showPlaylistFileRemovalError(_ error: Error, completed: Int) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "File operation stopped"
        alert.informativeText = "\(error.localizedDescription)\n\nFiles successfully processed: \(completed). No further files were processed. Completed changes were not rolled back."
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    func removePlaybackErrorEntriesFromActivePlaylist() {
        if let playlist = playlistManager.editingPlaylist {
            playlistManager.removePlaybackErrorEntries(from: playlist)
        }
    }

    func clearActivePlaylist() { if let playlist = playlistManager.editingPlaylist { playlistManager.clear(playlist) } }
    func cropActivePlaylist() { if let playlist = playlistManager.editingPlaylist { playlistManager.cropToSelection(playlist) } }
    func selectAllInActivePlaylist() { if let playlist = playlistManager.editingPlaylist { playlistManager.selectAll(in: playlist) } }
    func selectNoneInActivePlaylist() { if let playlist = playlistManager.editingPlaylist { playlistManager.selectNone(in: playlist) } }
    func invertSelectionInActivePlaylist() { if let playlist = playlistManager.editingPlaylist { playlistManager.invertSelection(in: playlist) } }
    func selectPlaylistEntriesByRating(_ stars: Int, in playlist: PlaylistModel) {
        playlistManager.selectByRating(stars, in: playlist)
    }

    func canSort(_ playlist: PlaylistModel, by option: PlaylistManager.SortOption) -> Bool {
        playlistManager.canSort(option, in: playlist)
    }

    func sort(_ playlist: PlaylistModel, by option: PlaylistManager.SortOption) {
        playlistManager.sort(playlist, by: option)
    }

    func canRebuildTitles(for playlist: PlaylistModel) -> Bool {
        playlistManager.canRebuildTitles(in: playlist)
    }

    func canUseAutomaticRating(for playlist: PlaylistModel) -> Bool {
        playlist.entries.contains { entry in
            entry.url.isFileURL
                && !entry.url.path.isEmpty
                && entry.url.pathExtension.lowercased() == "mp3"
        }
    }

    func rebuildTitles(for playlist: PlaylistModel) {
        playlistManager.rebuildTitlesForSelection(in: playlist)
    }

    /// Returns the one file that the Playlist Editor's File Info command may
    /// act on. With no selection, the current track is valid only when this
    /// editor is the playlist that owns the active playback cursor.
    func fileInfoTarget(for playlist: PlaylistModel) -> URL? {
        let selectedEntries = playlist.entries.filter { playlist.selectedIDs.contains($0.id) }
        guard selectedEntries.count <= 1 else { return nil }
        if let selected = selectedEntries.first { return selected.url }

        guard playlistManager.activePlaylistID == playlist.id else { return nil }
        if let playingEntryID = playlistManager.playingEntryID,
           let playingEntry = playlist.entries.first(where: { $0.id == playingEntryID }) {
            return playingEntry.url
        }
        if let currentURL = playback.currentURL,
           let currentEntry = playlist.entries.first(where: { $0.url == currentURL }) {
            return currentEntry.url
        }
        return nil
    }

    /// Shows File Info for the selected row without toggling an already open
    /// window. This is the Playlist Editor command, so its target is resolved
    /// against the editor that opened the menu rather than global selection.
    func showFileInfo(for playlist: PlaylistModel) {
        guard let url = fileInfoTarget(for: playlist) else { return }
        infoTargetURL = url
        let panel = makeInfoWindowIfNeeded()
        infoModel.show(url)
        panel.makeKeyAndOrderFront(nil)
        infoState.isVisible = true
        schedulePersistentStateSave()
    }

    /// Opens the separate native File Info editor for exactly one Playlist
    /// Editor row. The existing skinned Info panel deliberately remains a
    /// read-only metadata summary.
    func showTagEditor(for playlist: PlaylistModel, entry: PlaylistEntry) {
        guard hasExactlyOneSelectedEntry(in: playlist),
              playlist.selectedIDs.contains(entry.id),
              entry.url.isFileURL,
              !entry.url.path.isEmpty else { return }
        openTagEditor(for: entry.url, playlist: playlist, entry: entry)
    }

    private func showTagEditorForCurrentPlayback() {
        guard let url = playback.currentURL,
              url.isFileURL,
              !url.path.isEmpty else { return }

        if standalonePlaybackURL == nil,
           let playlist = playlistManager.activePlaylist,
           let playingEntryID = playlistManager.playingEntryID,
           let entry = playlist.entries.first(where: { $0.id == playingEntryID }),
           entry.url == url {
            openTagEditor(for: url, playlist: playlist, entry: entry)
        } else {
            openStandaloneTagEditor(for: url)
        }
    }

    private func openTagEditor(for url: URL, playlist: PlaylistModel, entry: PlaylistEntry) {
        guard url.isFileURL, !url.path.isEmpty else { return }
        tagEditorContext = (playlist.id, entry.id)
        tagEditorStandaloneURL = nil
        let panel = makeTagEditorWindowIfNeeded()
        tagEditorModel.load(url, bookmarkData: entry.bookmarkData)
        updateTagEditorNavigation()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func openStandaloneTagEditor(for url: URL) {
        guard url.isFileURL, !url.path.isEmpty else { return }
        tagEditorContext = nil
        tagEditorStandaloneURL = url
        let panel = makeTagEditorWindowIfNeeded()
        tagEditorModel.load(url)
        updateTagEditorNavigation()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func navigateTagEditor(by offset: Int) {
        guard offset == -1 || offset == 1,
              let context = tagEditorContext,
              let playlist = playlistManager.playlist(id: context.playlistID),
              let currentIndex = playlist.entries.firstIndex(where: { $0.id == context.entryID }) else {
            updateTagEditorNavigation()
            return
        }
        let targetIndex = currentIndex + offset
        guard playlist.entries.indices.contains(targetIndex) else {
            updateTagEditorNavigation()
            return
        }
        let target = playlist.entries[targetIndex]
        guard target.url.isFileURL, !target.url.path.isEmpty else { return }
        openTagEditor(for: target.url, playlist: playlist, entry: target)
    }

    private func updateTagEditorNavigation() {
        guard let tagEditorPanelView,
              let context = tagEditorContext,
              let playlist = playlistManager.playlist(id: context.playlistID),
              let currentIndex = playlist.entries.firstIndex(where: { $0.id == context.entryID }) else {
            tagEditorPanelView?.setNavigationAvailability(previous: false, next: false)
            return
        }
        tagEditorPanelView.setNavigationAvailability(
            previous: currentIndex > playlist.entries.startIndex,
            next: currentIndex + 1 < playlist.entries.endIndex
        )
    }

    private func saveTagEditor(_ fields: TagEditorFields) {
        let context = tagEditorContext
        let standaloneURL = tagEditorStandaloneURL
        let playlist: PlaylistModel?
        let entry: PlaylistEntry?
        let url: URL
        if let context,
           let resolvedPlaylist = playlistManager.playlist(id: context.playlistID),
           let resolvedEntry = resolvedPlaylist.entries.first(where: { $0.id == context.entryID }) {
            playlist = resolvedPlaylist
            entry = resolvedEntry
            url = resolvedEntry.url
        } else if let standaloneURL {
            playlist = nil
            entry = nil
            url = standaloneURL
        } else {
            return
        }
        tagEditorModel.save(fields) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                if let context {
                    guard self.tagEditorContext?.playlistID == context.playlistID,
                          self.tagEditorContext?.entryID == context.entryID,
                          let playlist,
                          let entry else { return }
                    let appliedFields = self.tagEditorModel.values.tagEnabled ? fields : TagEditorFields()
                    self.playlistManager.applyEditedMetadata(appliedFields, to: entry, in: playlist)
                } else {
                    guard self.tagEditorStandaloneURL == standaloneURL else { return }
                }
                self.infoModel.reload(url)
                if let context,
                   let playlist,
                   self.playback.currentURL == url,
                   let updatedEntry = playlist.entries.first(where: { $0.id == context.entryID }) {
                    self.playback.updateDisplayTitle(updatedEntry.title)
                }
                self.tagEditorWindow?.orderOut(nil)
                self.tagEditorContext = nil
                self.tagEditorStandaloneURL = nil
            case .failure:
                NSSound.beep()
            }
        }
    }

    private func closeTagEditor() {
        tagEditorWindow?.orderOut(nil)
        tagEditorContext = nil
        tagEditorStandaloneURL = nil
    }

    /// Returns the one file that the Playlist Editor's Reveal in Finder
    /// command may act on. A multi-selection deliberately has no target;
    /// with no selection, use the currently playing track instead.
    func revealInFinderTarget(for playlist: PlaylistModel) -> URL? {
        let selectedEntries = playlist.entries.filter { playlist.selectedIDs.contains($0.id) }
        guard selectedEntries.count <= 1 else { return nil }
        if let selected = selectedEntries.first {
            return selected.url.isFileURL && !selected.url.path.isEmpty ? selected.url : nil
        }

        if let currentURL = playback.currentURL,
           currentURL.isFileURL, !currentURL.path.isEmpty { return currentURL }
        if let activePlaylist = playlistManager.activePlaylist,
           let playingEntryID = playlistManager.playingEntryID,
           let playingEntry = activePlaylist.entries.first(where: { $0.id == playingEntryID }) {
            return playingEntry.url.isFileURL && !playingEntry.url.path.isEmpty ? playingEntry.url : nil
        }
        return nil
    }

    /// Opens the containing folder in Finder and asks Finder to select the
    /// same URL represented by the Playlist Editor row.
    func revealInFinder(for playlist: PlaylistModel) {
        guard let url = revealInFinderTarget(for: playlist), url.isFileURL, !url.path.isEmpty else { return }
        revealInFinder(url: url)
    }

    func revealInFinder(url: URL) {
        guard url.isFileURL, !url.path.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func renameActivePlaylist() {
        guard let playlist = playlistManager.editingPlaylist else { return }

        let alert = NSAlert()
        alert.messageText = "Rename"
        alert.informativeText = "Enter a new name for the playlist."
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(string: playlist.name)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { NSSound.beep(); return }
        playlist.name = name
        playlistManager.save()
    }

    @objc func showMainPlayer(_ sender: Any?) {
        window.orderFrontRegardless()
        raiseVisiblePlayerWindows()
        NSApp.activate(ignoringOtherApps: true)
        refreshInterfaceVisibility()
    }

    private func refreshStatusItem() {
        if statusBarPreferences.showsTray {
            if statusItem == nil {
                let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
                item.button?.target = self
                item.button?.action = #selector(statusItemClicked(_:))
                item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
                statusItem = item
            }
            updateStatusItemImage()
        } else if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }

    private func updateStatusItemImage() {
        guard let button = statusItem?.button else { return }
        let image: NSImage
        if statusBarPreferences.iconMode == .application { image = StatusBarImages.application }
        else if playback.isPlaying { image = StatusBarImages.play }
        else if playback.isPaused { image = StatusBarImages.pause }
        else { image = StatusBarImages.stop }
        image.isTemplate = true
        button.image = image
        button.toolTip = playback.isPlaying || playback.isPaused ? playback.title : "macAmp"
    }

    @objc private func statusItemClicked(_ sender: Any?) {
        let action = NSApp.currentEvent?.type == .rightMouseUp ? statusBarPreferences.rightAction : statusBarPreferences.leftAction
        switch action {
        case .showApplication: showWindowsFromNotification()
        case .togglePlayback: if playback.isPlaying { pausePlayback() } else { playFromActivePlaylist() }
        case .nextTrack: playlistTransportAction(4)
        case .playbackMenu: if let controlsMenu { statusItem?.popUpMenu(controlsMenu) }
        }
    }

    private func showWindowsFromNotification() {
        let auxiliary = [equalizerState.isVisible ? equalizerWindow : nil,
                         infoState.isVisible ? infoWindow : nil,
                         visualizationState.isVisible ? visualizationWindow : nil,
                         settingsWindowState.isVisible ? preferencesWindow : nil].compactMap { $0 }
        let playlists = playlistState.isVisible ? Array(playlistWindows.values) : []
        NSApp.unhide(nil)
        for panel in [window!] + auxiliary + playlists {
            if panel.isMiniaturized { panel.deminiaturize(nil) }
            panel.orderFrontRegardless()
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        refreshInterfaceVisibility()
    }

    @objc func hideMainPlayer(_ sender: Any?) {
        window.orderOut(nil)
        equalizerWindow?.orderOut(nil)
        playlistWindows.values.forEach { $0.orderOut(nil) }
        infoWindow?.orderOut(nil)
        tagEditorWindow?.orderOut(nil)
        visualizationWindow?.orderOut(nil)
        refreshInterfaceVisibility()
    }

    private func refreshInterfaceVisibility() {
        // Occluded windows keep playing audio but do not need analyzer PCM,
        // FFT work or visual publishes until they become visible again.
        let isVisible = window.isVisible
            && !window.isMiniaturized
            && window.occlusionState.contains(.visible)
        playback.setInterfaceVisible(isVisible)
        (visualizationWindow?.contentView as? VisualizationPanelView)?.updateRenderingState()
    }

    /// The classic player is a set of panels: activating any one panel must
    /// raise the complete visible set above other applications.
    func bringPlayerWindowsToFront(active: NSWindow) {
        NSApp.activate(ignoringOtherApps: true)
        raiseVisiblePlayerWindows()
        active.makeKeyAndOrderFront(nil)
    }

    /// All classic windows belong to one player surface. Keep the separate
    /// borderless windows together when the application becomes active.
    private func raiseVisiblePlayerWindows() {
        // A minimized main panel owns the visibility of the complete player
        // surface.  Activation notifications must not reveal auxiliary panels
        // until the player itself is explicitly restored.
        guard window.isVisible else { return }
        window.orderFrontRegardless()
        if equalizerState.isVisible { equalizerWindow?.orderFrontRegardless() }
        if playlistState.isVisible { playlistWindows.values.forEach { $0.orderFrontRegardless() } }
        if infoState.isVisible { infoWindow?.orderFrontRegardless() }
        if tagEditorWindow?.isVisible == true { tagEditorWindow?.orderFrontRegardless() }
        if visualizationState.isVisible { visualizationWindow?.orderFrontRegardless() }
        (visualizationWindow?.contentView as? VisualizationPanelView)?.updateRenderingState()
    }

    private func showPreferences(selecting tab: SettingsTab) {
        settingsWindowState.selectedTab = tab
        showPreferences(nil)
    }

    @objc func showPreferences(_ sender: Any?) {
        trackNotifications.refreshPermission()
        if let preferencesWindow {
            preferencesWindow.makeKeyAndOrderFront(nil)
            settingsWindowState.isVisible = true
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let preferences = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 560),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        preferences.title = "Settings"
        preferences.isReleasedWhenClosed = false
        applyAlwaysOnTopLevel(to: preferences)
        preferences.contentView = NSHostingView(rootView: SettingsView(
            interfaceScale: interfaceScale,
            playlistFontScale: playlistFontScale,
            timeDisplayPreference: timeDisplayPreference,
            trackNotifications: trackNotifications,
            equalizer: playback.equalizer,
            visualization: playback.visualizationPreferences,
            skin: WinampSkinStore.shared,
            settingsWindowState: settingsWindowState,
            statusBarPreferences: statusBarPreferences,
            outputDevices: playback.outputDeviceManager,
            dlnaDevices: playback.dlnaDevices,
            selectLocalOutput: playback.selectLocalOutputDevice,
            selectDLNAOutput: playback.selectDLNADevice,
            networkPreferences: playback.networkPreferences,
            fileAssociationPreferences: fileAssociationPreferences
        ))
        preferences.center()
        preferences.makeKeyAndOrderFront(nil)
        preferencesWindow = preferences
        settingsWindowState.isVisible = true
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                               object: preferences,
                                               queue: .main) { [weak self] _ in
            self?.settingsWindowState.isVisible = false
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func togglePreferences(_ sender: Any?) {
        if settingsWindowState.isVisible {
            preferencesWindow?.performClose(nil)
        } else {
            showPreferences(sender)
        }
    }

    @objc func toggleAlwaysOnTop(_ sender: Any?) {
        alwaysOnTopState.isEnabled.toggle()
        [window, preferencesWindow, equalizerWindow, infoWindow, tagEditorWindow, visualizationWindow]
            .compactMap { $0 }
            .forEach(applyAlwaysOnTopLevel(to:))
        playlistWindows.values.forEach(applyAlwaysOnTopLevel(to:))
        if let jumpWindow = jumpToFileController?.window { applyAlwaysOnTopLevel(to: jumpWindow) }
        windowMenu?.items.first(where: { $0.title == "Always on Top" })?.state = alwaysOnTopState.isEnabled ? .on : .off
    }

    private func applyAlwaysOnTopLevel(to panel: NSWindow) {
        panel.level = alwaysOnTopState.isEnabled ? .floating : .normal
    }

    @objc func toggleWindowShade(_ sender: Any?) {
        windowShade.isEnabled.toggle()
        applyInterfaceScale()
        repairWindowSeams(for: window)
    }

    @objc private func toggleActiveWindowShade(_ sender: Any?) {
        toggleWindowShade(for: NSApp.keyWindow)
    }

    private func toggleWindowShade(for sourceWindow: NSWindow?) {
        if sourceWindow === equalizerWindow {
            toggleEqualizerWindowShade(nil)
            return
        }
        if let sourceWindow,
           let playlistID = playlistWindows.first(where: { $0.value === sourceWindow })?.key {
            if sourceWindow === playlistWindow {
                togglePlaylistWindowShade(nil)
                return
            } else if let context = playlistWindowContexts[playlistID] {
                toggleFloatingPlaylistShade(sourceWindow, context: context)
                return
            }
        }
        toggleWindowShade(nil)
    }

    @objc func toggleEqualizer(_ sender: Any?) {
        if equalizerState.isVisible {
            equalizerWindow?.orderOut(nil)
            equalizerState.isVisible = false
            return
        }

        showEqualizerWindow()
    }

    private func showEqualizerWindow() {
        let isFirstPresentation = equalizerWindow == nil
        let equalizer = makeEqualizerWindowIfNeeded()
        if isFirstPresentation { dockEqualizerBelowPlayer() }
        equalizer.makeKeyAndOrderFront(nil)
        equalizerState.isVisible = true
    }

    @objc func hideEqualizer(_ sender: Any?) {
        equalizerWindow?.orderOut(nil)
        equalizerState.isVisible = false
    }

    @objc func togglePlaylist(_ sender: Any?) {
        let visible = playlistWindows.values.contains { $0.isVisible } || playlistState.isVisible
        if visible {
            playlistWindows.forEach { id, window in
                window.orderOut(nil)
                if let model = playlistManager.playlist(id: id) { playlistManager.setVisible(false, for: model) }
            }
            playlistWindow?.orderOut(nil); playlistState.isVisible = false
            return
        }
        playlistManager.playlists.forEach { showPlaylistWindow(for: $0) }
    }

    @objc func toggleInfo(_ sender: Any?) {
        if let infoWindow, infoWindow.isVisible {
            infoWindow.orderOut(nil)
            infoState.isVisible = false
            schedulePersistentStateSave()
            return
        }
        let panel = makeInfoWindowIfNeeded()
        infoModel.show(resolvedInfoTargetURL())
        panel.makeKeyAndOrderFront(nil)
        infoState.isVisible = true
        schedulePersistentStateSave()
    }

    @objc func toggleVisualization(_ sender: Any?) {
        if let visualizationWindow, visualizationWindow.isVisible {
            visualizationWindow.orderOut(nil)
            visualizationState.isVisible = false
            (visualizationWindow.contentView as? VisualizationPanelView)?.updateRenderingState()
            schedulePersistentStateSave()
            return
        }
        let panel = makeVisualizationWindowIfNeeded()
        panel.makeKeyAndOrderFront(nil)
        visualizationState.isVisible = true
        (panel.contentView as? VisualizationPanelView)?.updateRenderingState()
        schedulePersistentStateSave()
    }

    func selectInfoTarget(_ entry: PlaylistEntry) {
        infoTargetURL = entry.url
        infoModel.show(entry.url)
    }

    private func resetInfoTarget() {
        infoTargetURL = nil
        infoModel.show(resolvedInfoTargetURL())
    }

    /// Info may open before playback is started (including after restoring a
    /// session). In that case it still has a meaningful target: first an
    /// explicitly selected row, then the active playlist's playable entry.
    private func resolvedInfoTargetURL() -> URL? {
        if let infoTargetURL { return infoTargetURL }
        if let currentURL = playback.currentURL { return currentURL }

        // PlaybackController has no open AVAudioFile immediately after launch,
        // but PlaylistManager restores the playback cursor. That cursor is the
        // current playback target and takes precedence over a mere selection.
        if let active = playlistManager.activePlaylist {
            if let playingID = playlistManager.playingEntryID,
               let playing = active.entries.first(where: { $0.id == playingID }) { return playing.url }
            if let lastPlayedID = active.lastPlayedEntryID,
               let lastPlayed = active.entries.first(where: { $0.id == lastPlayedID }) { return lastPlayed.url }
        }

        let preferredPlaylists = [playlistManager.editingPlaylist, playlistManager.activePlaylist].compactMap { $0 }
        for playlist in preferredPlaylists {
            if let selected = playlist.entries.first(where: { playlist.selectedIDs.contains($0.id) }) { return selected.url }
        }
        for playlist in playlistManager.playlists where !preferredPlaylists.contains(where: { $0.id == playlist.id }) {
            if let selected = playlist.entries.first(where: { playlist.selectedIDs.contains($0.id) }) { return selected.url }
        }
        if let active = playlistManager.activePlaylist,
           let entry = playlistManager.preferredEntryToPlay(in: active) { return entry.url }
        return playlistManager.playlists.lazy.compactMap { $0.entries.first?.url }.first
    }

    private func makeInfoWindowIfNeeded() -> NSWindow {
        if let infoWindow { return infoWindow }
        let scale = CGFloat(interfaceScale.factor)
        let skin = WinampSkinStore.shared
        let minimumWidth = CGFloat(skin.genericMinimumWindowWidth(title: "Info"))
        infoLogicalSize.width = max(minimumWidth, infoLogicalSize.width)
        let panel = PlayerWindow(contentRect: NSRect(x: 0, y: 0, width: infoLogicalSize.width * scale, height: infoLogicalSize.height * scale), styleMask: .borderless, backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true; panel.isMovableByWindowBackground = false
        applyAlwaysOnTopLevel(to: panel)
        panel.minSize = NSSize(width: minimumWidth * scale, height: 116 * scale)
        panel.contentView = InfoPanelView(model: infoModel, scale: interfaceScale, fontScale: playlistFontScale, focus: infoFocus,
            onClose: { [weak self, weak panel] in panel?.orderOut(nil); self?.infoState.isVisible = false; self?.schedulePersistentStateSave() },
            onResize: { [weak self, weak panel] width, height in self?.resizeInfo(panel, width: width, height: height) },
            onDragChanged: { [weak self, weak panel] in
                if let panel { self?.magnetWindowWhileDragging(panel) }
            },
            onDragEnded: { [weak self] in self?.schedulePersistentStateSave() })
        panel.setFrameOrigin(NSPoint(x: window.frame.maxX, y: window.frame.maxY - panel.frame.height))
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: panel, queue: .main) { [weak self] _ in self?.infoFocus.isKey = true }
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak self] _ in self?.infoFocus.isKey = false }
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak self] _ in
            guard let self, !self.isMovingMainDragGroup else { return }
            self.schedulePersistentStateSave()
        }
        infoWindow = panel
        return panel
    }

    private func makeTagEditorWindowIfNeeded() -> NSWindow {
        if let tagEditorWindow { return tagEditorWindow }
        let panel = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Metadata Editor"
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 730, height: 620)
        applyAlwaysOnTopLevel(to: panel)
        let content = TagEditorPanelView(
            model: tagEditorModel,
            onSave: { [weak self] fields in self?.saveTagEditor(fields) },
            onCancel: { [weak self] in self?.closeTagEditor() },
            onPrevious: { [weak self] in self?.navigateTagEditor(by: -1) },
            onNext: { [weak self] in self?.navigateTagEditor(by: 1) }
        )
        tagEditorPanelView = content
        panel.contentView = content
        panel.initialFirstResponder = content.initialFirstResponder
        panel.center()
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            self?.tagEditorContext = nil
            self?.tagEditorStandaloneURL = nil
        }
        tagEditorWindow = panel
        return panel
    }

    private func resizeInfo(_ panel: NSWindow?, width: CGFloat, height: CGFloat) {
        guard let panel else { return }
        let scale = CGFloat(interfaceScale.factor)
        let minimumWidth = CGFloat(WinampSkinStore.shared.genericMinimumWindowWidth(title: "Info"))
        let logicalWidth = snappedResizeDimension(
            width,
            minimum: minimumWidth,
            step: horizontalResizeStep(for: panel, scale: scale),
            alignment: 275
        )
        let logicalHeight = snappedResizeDimension(
            height,
            minimum: 116,
            step: verticalResizeStep(for: panel, scale: scale),
            alignment: 116
        )
        let left = panel.frame.minX
        let top = panel.frame.maxY
        let requestedFrame = NSRect(x: left,
                                    y: top - logicalHeight * scale,
                                    width: logicalWidth * scale,
                                    height: logicalHeight * scale)
        let frame = magnetizedResizeFrame(requestedFrame, for: panel, fixedLeft: left, verticalAnchor: .top(top))
        infoLogicalSize = NSSize(width: frame.width / scale, height: frame.height / scale)
        panel.setFrame(frame, display: true)
        schedulePersistentStateSave()
    }

    private func makeVisualizationWindowIfNeeded() -> NSWindow {
        if let visualizationWindow { return visualizationWindow }
        let scale = CGFloat(interfaceScale.factor)
        let skin = WinampSkinStore.shared
        let minimumWidth = CGFloat(skin.genericMinimumWindowWidth(title: "Visualization"))
        visualizationLogicalSize.width = max(minimumWidth, visualizationLogicalSize.width)
        let panel = PlayerWindow(
            contentRect: NSRect(x: 0, y: 0,
                                width: visualizationLogicalSize.width * scale,
                                height: visualizationLogicalSize.height * scale),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = false
        applyAlwaysOnTopLevel(to: panel)
        panel.minSize = NSSize(width: minimumWidth * scale, height: 116 * scale)
        panel.contentView = VisualizationPanelView(
            scale: interfaceScale,
            focus: visualizationFocus,
            playback: playback,
            onClose: { [weak self, weak panel] in
                panel?.orderOut(nil)
                self?.visualizationState.isVisible = false
                (panel?.contentView as? VisualizationPanelView)?.updateRenderingState()
                self?.schedulePersistentStateSave()
            },
            onResize: { [weak self, weak panel] width, height in
                self?.resizeVisualization(panel, width: width, height: height)
            },
            onDragChanged: { [weak self, weak panel] in
                if let panel { self?.magnetWindowWhileDragging(panel) }
            },
            onDragEnded: { [weak self] in self?.schedulePersistentStateSave() }
        )
        panel.setFrameOrigin(NSPoint(x: window.frame.maxX,
                                     y: window.frame.maxY - panel.frame.height))
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in self?.visualizationFocus.isKey = true }
        NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in self?.visualizationFocus.isKey = false }
        NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            guard let self, !self.isMovingMainDragGroup else { return }
            self.schedulePersistentStateSave()
        }
        visualizationWindow = panel
        return panel
    }

    private func resizeVisualization(_ panel: NSWindow?, width: CGFloat, height: CGFloat) {
        guard let panel else { return }
        let scale = CGFloat(interfaceScale.factor)
        let minimumWidth = CGFloat(WinampSkinStore.shared.genericMinimumWindowWidth(title: "Visualization"))
        let logicalWidth = snappedResizeDimension(
            width,
            minimum: minimumWidth,
            step: horizontalResizeStep(for: panel, scale: scale),
            alignment: 275
        )
        let logicalHeight = snappedResizeDimension(
            height,
            minimum: 116,
            step: verticalResizeStep(for: panel, scale: scale),
            alignment: 116
        )
        let left = panel.frame.minX
        let top = panel.frame.maxY
        let requestedFrame = NSRect(x: left,
                                    y: top - logicalHeight * scale,
                                    width: logicalWidth * scale,
                                    height: logicalHeight * scale)
        let frame = magnetizedResizeFrame(requestedFrame, for: panel, fixedLeft: left, verticalAnchor: .top(top))
        visualizationLogicalSize = NSSize(width: frame.width / scale, height: frame.height / scale)
        panel.setFrame(frame, display: true)
        schedulePersistentStateSave()
    }

    private func showPlaylistEditor() {
        let playlist = makePlaylistWindowIfNeeded()
        if !playlistWasMoved { dockPlaylistToPlayerRight() }
        playlist.makeKeyAndOrderFront(nil)
        playlistState.isVisible = true
    }

    /// Every model gets a real NSPanel.  This retains the classic skin while
    /// eliminating the old "one model, one reusable window" limitation.
    private func showPlaylistWindow(for model: PlaylistModel) {
        if let existing = playlistWindows[model.id] {
            playlistManager.setVisible(true, for: model)
            lastActivePlaylistWindow = existing
            playlistState.isVisible = true
            existing.makeKeyAndOrderFront(nil); return
        }
        let scale = CGFloat(interfaceScale.factor)
        let context = PlaylistWindowContext(model, interfaceScale: scale)
        let initialHeight = (context.shade.isEnabled ? 14 : context.layout.height) * scale
        let panel = PlayerWindow(contentRect: NSRect(x: 0, y: 0, width: context.layout.width * scale, height: initialHeight), styleMask: .borderless, backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true; panel.isMovableByWindowBackground = false
        applyAlwaysOnTopLevel(to: panel)
        panel.contentView = NSHostingView(rootView: PlaylistView(interfaceScale: interfaceScale, fontScale: playlistFontScale, focus: context.focus, shade: context.shade, layout: context.layout, playback: playback, timeDisplayPreference: timeDisplayPreference, manager: playlistManager, playlist: model, onClose: { [weak self] in self?.closePlaylistWindow(for: model) }, onToggleShade: { [weak self] in self?.toggleFloatingPlaylistShade(panel, context: context) }, onDragEnded: { [weak self] in self?.finishFloatingPlaylistGesture(panel, model: model) }, onResize: { [weak self] width, height in self?.resizeFloatingPlaylist(panel, context: context, width: width, height: height) }, onShadeResize: { [weak self] width in self?.resizeFloatingPlaylist(panel, context: context, width: width, height: 14) }))
        let activeWindow = lastActivePlaylistWindow ?? playlistWindows.values.first(where: { $0.isKeyWindow }) ?? playlistWindows.values.first
        let origin = model.windowFrame.map { NSPoint(x: $0.minX, y: $0.minY) } ?? activeWindow.map { NSPoint(x: $0.frame.minX + 25 * scale, y: $0.frame.minY - 29 * scale) } ?? NSPoint(x: window.frame.maxX, y: window.frame.maxY - panel.frame.height)
        panel.setFrameOrigin(origin)
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak self, weak panel, weak model] _ in
            guard let self, let panel, let model else { return }
            model.windowFrame = panel.frame
            // A main-window drag may update several connected editors dozens
            // of times per second. Their final positions are saved once when
            // that gesture ends.
            guard !self.isMovingMainDragGroup else { return }
            self.playlistManager.save()
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: panel, queue: .main) { [weak self, weak model] _ in
            context.focus.isKey = true
            if let model {
                self?.playlistManager.focus(model)
                self?.lastActivePlaylistWindow = panel
            }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { _ in
            context.focus.isKey = false
        }
        playlistWindows[model.id] = panel; playlistWindowContexts[model.id] = context
        playlistManager.setVisible(true, for: model)
        playlistState.isVisible = true
        lastActivePlaylistWindow = panel
        panel.makeKeyAndOrderFront(nil)
    }

    @objc func hidePlaylist(_ sender: Any?) {
        playlistWindow?.orderOut(nil)
        playlistState.isVisible = false
    }

    @objc func togglePlaylistWindowShade(_ sender: Any?) {
        playlistShade.isEnabled.toggle()
        applyInterfaceScale()
        if let playlistWindow {
            repairWindowSeams(for: playlistWindow)
        }
    }

    private func makePlaylistWindowIfNeeded() -> NSWindow {
        if let playlistWindow { return playlistWindow }
        let model = playlistManager.activePlaylist ?? playlistManager.createPlaylist()
        let scale = CGFloat(interfaceScale.factor)
        let playlist = PlayerWindow(
            contentRect: NSRect(x: 0, y: 0, width: playlistLayout.width * scale, height: playlistLayout.height * scale),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        playlist.isOpaque = false
        playlist.backgroundColor = .clear
        playlist.hasShadow = true
        playlist.isMovableByWindowBackground = false
        applyAlwaysOnTopLevel(to: playlist)
        playlist.contentView = NSHostingView(rootView: PlaylistView(
            interfaceScale: interfaceScale,
            fontScale: playlistFontScale,
            focus: playlistFocus,
            shade: playlistShade,
            layout: playlistLayout,
            playback: playback,
            timeDisplayPreference: timeDisplayPreference,
            manager: playlistManager,
            playlist: model,
            onClose: { [weak self] in if let model = self?.playlistManager.activePlaylist { self?.closePlaylistWindow(for: model) } },
            onToggleShade: { [weak self] in self?.togglePlaylistWindowShade(nil) },
            onDragEnded: { [weak self] in self?.playlistDragEnded() },
            onResize: { [weak self] width, height in self?.resizePlaylist(toLogicalWidth: width, height: height) },
            onShadeResize: { [weak self] width in self?.resizePlaylistWindowShade(toLogicalWidth: width) }
        ))
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: playlist, queue: .main) { [weak self, weak playlist] _ in
            guard let self, let playlist else { return }
            self.playlistFocus.isKey = true; self.lastActivePlaylistWindow = playlist
            if let id = self.playlistWindows.first(where: { $0.value === playlist })?.key,
               let model = self.playlistManager.playlist(id: id) {
                self.playlistManager.focus(model)
            }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: playlist, queue: .main) { [weak self] _ in self?.playlistFocus.isKey = false }
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: playlist, queue: .main) { [weak self] _ in
            guard let self, !self.isRepositioningPlaylist, !self.isMovingMainDragGroup else { return }
            self.schedulePersistentStateSave()
        }
        playlistWindow = playlist
        // This window can also be created during state restoration, before
        // showPlaylistWindow(for:) runs.  Register it here so it participates
        // in magnetism with every subsequently opened editor.
        playlistWindows[model.id] = playlist
        lastActivePlaylistWindow = playlist
        return playlist
    }

    private func refreshPlaylistWindow() {
        guard let playlistWindow, let model = playlistManager.activePlaylist else { return }
        playlistWindow.contentView = NSHostingView(rootView: PlaylistView(
            interfaceScale: interfaceScale, fontScale: playlistFontScale, focus: playlistFocus, shade: playlistShade,
            layout: playlistLayout, playback: playback,
            timeDisplayPreference: timeDisplayPreference, manager: playlistManager, playlist: model,
            onClose: { [weak self] in self?.closePlaylistWindow(for: model) },
            onToggleShade: { [weak self] in self?.togglePlaylistWindowShade(nil) },
            onDragEnded: { [weak self] in self?.playlistDragEnded() },
            onResize: { [weak self] width, height in self?.resizePlaylist(toLogicalWidth: width, height: height) },
            onShadeResize: { [weak self] width in self?.resizePlaylistWindowShade(toLogicalWidth: width) }
        ))
    }

    private func resizeFloatingPlaylist(_ panel: NSWindow, context: PlaylistWindowContext, width: CGFloat, height: CGFloat) {
        let scale = CGFloat(interfaceScale.factor)
        let logicalWidth = snappedResizeDimension(
            width,
            minimum: 275,
            step: horizontalResizeStep(for: panel, scale: scale),
            alignment: 275
        )
        let logicalHeight = context.shade.isEnabled
            ? context.layout.height
            : snappedResizeDimension(
                height,
                minimum: 116,
                step: verticalResizeStep(for: panel, scale: scale),
                alignment: 116
            )
        let displayedHeight = context.shade.isEnabled ? 14 : logicalHeight
        let left = panel.frame.minX
        let verticalAnchor: ResizeVerticalAnchor = context.shade.isEnabled
            ? .bottom(panel.frame.minY)
            : .top(panel.frame.maxY)
        let requestedFrame: NSRect
        switch verticalAnchor {
        case .top(let top):
            requestedFrame = NSRect(x: left,
                                    y: top - displayedHeight * scale,
                                    width: logicalWidth * scale,
                                    height: displayedHeight * scale)
        case .bottom(let bottom):
            requestedFrame = NSRect(x: left,
                                    y: bottom,
                                    width: logicalWidth * scale,
                                    height: displayedHeight * scale)
        }
        let frame = magnetizedResizeFrame(requestedFrame,
                                          for: panel,
                                          fixedLeft: left,
                                          verticalAnchor: verticalAnchor,
                                          minimumSize: NSSize(width: 275 * scale, height: (context.shade.isEnabled ? 14 : 116) * scale))
        let actualWidth = max(275, frame.width / scale)
        let actualHeight = max(context.shade.isEnabled ? 14 : 116, frame.height / scale)
        context.layout.width = actualWidth
        if !context.shade.isEnabled { context.layout.height = actualHeight }
        context.model.unshadedWindowWidth = actualWidth
        context.model.unshadedWindowHeight = context.layout.height
        panel.setFrame(frame, display: true)
        context.model.windowFrame = panel.frame; playlistManager.save()
    }

    private func toggleFloatingPlaylistShade(_ panel: NSWindow, context: PlaylistWindowContext) {
        let top = panel.frame.maxY
        context.model.unshadedWindowWidth = context.layout.width
        context.model.unshadedWindowHeight = context.layout.height
        context.shade.isEnabled.toggle()
        context.model.isWindowShaded = context.shade.isEnabled
        let scale = CGFloat(interfaceScale.factor)
        let height = (context.shade.isEnabled ? 14 : context.layout.height) * scale
        panel.setContentSize(NSSize(width: context.layout.width * scale, height: height))
        panel.setFrameOrigin(NSPoint(x: panel.frame.minX, y: top - panel.frame.height))
        repairWindowSeams(for: panel)
        panel.minSize = NSSize(width: 275 * scale, height: context.shade.isEnabled ? 14 * scale : 116 * scale)
        panel.maxSize = context.shade.isEnabled
            ? NSSize(width: CGFloat.greatestFiniteMagnitude, height: 14 * scale)
            : NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        context.model.windowFrame = panel.frame
        playlistManager.save()
    }

    private func finishFloatingPlaylistGesture(_ panel: NSWindow, model: PlaylistModel) {
        magnet(panel, against: [window, equalizerWindow, infoWindow, visualizationWindow].compactMap { $0 } + playlistWindows.values.filter { $0 !== panel })
        model.windowFrame = panel.frame; playlistManager.save()
    }

    private func closePlaylistWindow(for model: PlaylistModel) {
        // A playlist without a file binding has no external saved version to
        // preserve when it is closed, so it must go through the same decision
        // even when it has not yet acquired the dirty flag.
        if model.isDirty || model.fileURL == nil {
            let alert = NSAlert()
            alert.messageText = model.isDirty ? "Save changes to \(model.name)?" : "Save \(model.name)?"
            alert.informativeText = model.isDirty
                ? "This playlist has unsaved changes."
                : "This playlist has not been saved to a file."
            alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Don't Save"); alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn: guard savePlaylistForClose(model) else { return }
            case .alertSecondButtonReturn: break
            default: return
            }
        }
        if playlistManager.playlists.count == 1 {
            playlistManager.setVisible(false, for: model)
            playlistWindows[model.id]?.orderOut(nil)
            playlistState.isVisible = false
            return
        }
        if playlistManager.activePlaylistID == model.id { playback.stop() }
        if let panel = playlistWindows[model.id] {
            if lastActivePlaylistWindow === panel { lastActivePlaylistWindow = playlistWindows.values.first(where: { $0 !== panel }) }
            panel.orderOut(nil); panel.close()
        }
        playlistWindows[model.id] = nil; playlistWindowContexts[model.id] = nil
        playlistManager.close(model); connectFileMenu()
    }

    func playlistDragEnded() {
        playlistWasMoved = true
        snapPlaylistIfNeeded()
        if let playlistWindow {
            magnet(playlistWindow, against: [window, equalizerWindow, infoWindow, visualizationWindow].compactMap { $0 } + playlistWindows.values.filter { $0 !== playlistWindow })
            updatePlaylistDocking()
        }
    }

    /// The 29 px logical step is close to the 25 px horizontal grid and is an
    /// exact divisor of the fixed 116 px Main Player and Equalizer heights.
    /// Four vertical steps therefore land exactly on either fixed window,
    /// while the intermediate steps keep resizable windows fine-grained.
    func resizePlaylist(toLogicalWidth width: CGFloat, height: CGFloat) {
        guard let playlistWindow else { return }
        let scale = CGFloat(interfaceScale.factor)
        let snappedWidth = snappedResizeDimension(
            width,
            minimum: 275,
            step: horizontalResizeStep(for: playlistWindow, scale: scale),
            alignment: 275
        )
        let snappedHeight = snappedResizeDimension(
            height,
            minimum: 116,
            step: verticalResizeStep(for: playlistWindow, scale: scale),
            alignment: 116
        )
        let left = playlistWindow.frame.minX
        let top = playlistWindow.frame.maxY
        let requestedFrame = NSRect(x: left,
                                    y: top - snappedHeight * scale,
                                    width: snappedWidth * scale,
                                    height: snappedHeight * scale)
        let frame = magnetizedResizeFrame(requestedFrame,
                                          for: playlistWindow,
                                          fixedLeft: left,
                                          verticalAnchor: .top(top),
                                          minimumSize: NSSize(width: 275 * scale, height: 116 * scale))
        isRepositioningPlaylist = true
        playlistLayout.width = max(275, frame.width / scale)
        playlistLayout.height = max(116, frame.height / scale)
        playlistWindow.setFrame(frame, display: true)
        playlistWindow.minSize = NSSize(width: 275 * scale, height: 116 * scale)
        isRepositioningPlaylist = false
        playlistWasMoved = true
        // Resizing must preserve the user's chosen top-left relationship.
        // Docking is resolved only after a drag, never as a side effect here.
    }

    /// Keep the horizontal resize grid close to the classic 25 logical px
    /// increment, choosing a smaller step only when the current interface
    /// scale would turn it into a fractional device pixel.
    private func horizontalResizeStep(for panel: NSWindow, scale: CGFloat) -> CGFloat {
        resizeStep(maximum: SkinWindowGeometry.horizontalResizeStep, scale: scale, frame: panel.frame)
    }

    private func verticalResizeStep(for panel: NSWindow, scale: CGFloat) -> CGFloat {
        // Keep the logical step fixed across interface scales. A scale-
        // dependent device-pixel step would make the grid differ between
        // windows and would break exact 116 px alignment at some scales.
        SkinWindowGeometry.verticalResizeStep
    }

    private enum ResizeVerticalAnchor {
        case top(CGFloat)
        case bottom(CGFloat)
    }

    /// Magnetizes only the edges that are being dragged during a resize.
    /// The opposite horizontal edge and the selected vertical anchor remain
    /// untouched, so a window attached on its left or top side cannot move as
    /// a side effect of another window edge becoming nearby.
    private func magnetizedResizeFrame(
        _ proposedFrame: NSRect,
        for panel: NSWindow,
        fixedLeft: CGFloat,
        verticalAnchor: ResizeVerticalAnchor,
        minimumSize: NSSize = NSSize(width: 1, height: 1)
    ) -> NSRect {
        var frame = proposedFrame
        frame.origin.x = fixedLeft
        let movesBottomEdge: Bool
        let fixedTop: CGFloat?
        switch verticalAnchor {
        case .top(let top):
            frame.origin.y = top - frame.height
            movesBottomEdge = true
            fixedTop = top
        case .bottom(let bottom):
            frame.origin.y = bottom
            movesBottomEdge = false
            fixedTop = nil
        }

        let threshold: CGFloat = 12
        let visibleFrame = visibleSkinFrame(for: panel, frame: frame)
        let rightRatio = (visibleFrame.maxX - frame.minX) / max(1, frame.width)
        let bottomInsetRatio = (visibleFrame.minY - frame.minY) / max(1, frame.height)
        let heightRatio = 1 - bottomInsetRatio
        var rightTarget: CGFloat?
        var rightDistance = threshold + 1
        var bottomTarget: CGFloat?
        var bottomDistance = threshold + 1

        func considerRight(_ target: CGFloat) {
            guard rightRatio > 0 else { return }
            let targetWidth = (target - fixedLeft) / rightRatio
            // Magnetic alignment must obey the same minimum as the resize
            // grid; otherwise PLEDIT's renderer can reject the entire frame.
            guard targetWidth >= minimumSize.width else { return }
            let distance = abs(visibleFrame.maxX - target)
            guard distance <= threshold, distance < rightDistance else { return }
            rightDistance = distance
            rightTarget = fixedLeft + (target - fixedLeft) / rightRatio
        }

        func considerBottom(_ target: CGFloat) {
            guard movesBottomEdge, heightRatio > 0, let fixedTop else { return }
            let targetHeight = (fixedTop - target) / heightRatio
            guard targetHeight >= minimumSize.height else { return }
            let distance = abs(visibleFrame.minY - target)
            guard distance <= threshold, distance < bottomDistance else { return }
            bottomDistance = distance
            bottomTarget = fixedTop - targetHeight
        }

        let neighbours = [window, equalizerWindow, infoWindow, visualizationWindow].compactMap { $0 }
            + playlistWindows.values
        for neighbour in neighbours where neighbour !== panel && neighbour.isVisible {
            let other = neighbour.frame
            let otherVisibleFrame = visibleSkinFrame(for: neighbour, frame: other)
            let verticallyClose = visibleFrame.maxY >= otherVisibleFrame.minY - threshold
                && visibleFrame.minY <= otherVisibleFrame.maxY + threshold
            let horizontallyClose = visibleFrame.maxX >= otherVisibleFrame.minX - threshold
                && visibleFrame.minX <= otherVisibleFrame.maxX + threshold
            if verticallyClose {
                considerRight(otherVisibleFrame.minX)
                considerRight(otherVisibleFrame.maxX)
            }
            if horizontallyClose {
                considerBottom(otherVisibleFrame.minY)
                considerBottom(otherVisibleFrame.maxY)
            }
        }

        if let screen = screenFrame(containing: frame) ?? NSScreen.main?.visibleFrame {
            considerRight(screen.maxX)
            considerBottom(screen.minY)
        }

        if let rightTarget {
            frame.size.width = max(1, rightTarget - fixedLeft)
        }
        if let bottomTarget, case .top(let top) = verticalAnchor {
            frame.size.height = max(1, top - bottomTarget)
            frame.origin.y = top - frame.height
        }
        return frame
    }

    private func resizeStep(maximum: CGFloat, scale: CGFloat, frame: NSRect) -> CGFloat {
        let deviceScale = scale * backingScale(for: frame)
        let upperBound = max(1, Int(maximum.rounded(.down)))
        for candidate in stride(from: upperBound, through: 1, by: -1) {
            let devicePixels = CGFloat(candidate) * deviceScale
            if abs(devicePixels - devicePixels.rounded()) < 0.0001 {
                return CGFloat(candidate)
            }
        }
        // This fallback is only possible on an unusual non-rational display
        // scale. It still obeys the user's upper bound and never enlarges the
        // existing resize step.
        return 1
    }

    private func snappedResizeDimension(
        _ value: CGFloat,
        minimum: CGFloat,
        step: CGFloat,
        alignment: CGFloat
    ) -> CGFloat {
        let lowerBound = max(0, minimum)
        let distance = max(0, value - lowerBound)
        let stepped = lowerBound + ceil(distance / max(1, step)) * max(1, step)
        // Keep Main/Equalizer landmarks reachable even when a scale-specific
        // pixel-safe step (for example 25 instead of 29) is active.
        let aligned = max(lowerBound, (value / alignment).rounded() * alignment)
        return abs(aligned - value) <= max(1, step) * 0.5 ? aligned : stepped
    }

    private func repairWindowSeams(for panel: NSWindow) {
        let neighbours = [window, equalizerWindow, infoWindow, visualizationWindow].compactMap { $0 }
            + playlistWindows.values
        let visibleNeighbours = neighbours.filter { $0 !== panel && $0.isVisible }
        magnet(panel, against: visibleNeighbours, includeScreenEdges: false)
    }

    /// In WindowShade mode the Playlist Editor exposes only its 9 px horizontal
    /// resize grip. Width remains on Winamp's 25 px grid; height stays 14 px.
    func resizePlaylistWindowShade(toLogicalWidth width: CGFloat) {
        guard playlistShade.isEnabled, let playlistWindow else { return }
        let scale = CGFloat(interfaceScale.factor)
        let snappedWidth = snappedResizeDimension(
            width,
            minimum: 275,
            step: horizontalResizeStep(for: playlistWindow, scale: scale),
            alignment: 275
        )
        playlistLayout.width = snappedWidth
        let left = playlistWindow.frame.minX
        let frame = magnetizedResizeFrame(
            NSRect(x: left,
                   y: playlistWindow.frame.minY,
                   width: snappedWidth * scale,
                   height: 14 * scale),
            for: playlistWindow,
            fixedLeft: left,
            verticalAnchor: .bottom(playlistWindow.frame.minY),
            minimumSize: NSSize(width: 275 * scale, height: 14 * scale)
        )
        playlistLayout.width = max(275, frame.width / scale)
        playlistWindow.setFrame(frame, display: true)
        playlistWindow.minSize = NSSize(width: 275 * scale, height: 14 * scale)
        playlistWindow.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: 14 * scale)
        playlistWasMoved = true
    }

    /// First appearance follows the classic layout: Playlist Editor to the right
    /// of Main Player, with a 232 px logical height (Main + Equalizer).
    private func dockPlaylistToPlayerRight() {
        guard let playlistWindow else { return }
        isRepositioningPlaylist = true
        playlistWindow.setFrameOrigin(NSPoint(x: window.frame.maxX, y: window.frame.maxY - playlistWindow.frame.height))
        playlistDockOffset = NSPoint(x: playlistWindow.frame.minX - window.frame.minX, y: playlistWindow.frame.minY - window.frame.minY)
        isRepositioningPlaylist = false
        isPlaylistDocked = true
    }

    private func moveDockedPlaylist() {
        guard isPlaylistDocked, playlistState.isVisible else { return }
        isRepositioningPlaylist = true
        if let playlistWindow {
            playlistWindow.setFrameOrigin(NSPoint(x: window.frame.minX + playlistDockOffset.x, y: window.frame.minY + playlistDockOffset.y))
            // Re-run the common edge alignment after a scale change. This is
            // needed when a 10% scale step produces a fractional screen-pixel
            // window size.
            magnet(playlistWindow, against: [window])
        }
        isRepositioningPlaylist = false
    }

    private func snapPlaylistIfNeeded() {
        guard let playlistWindow else { return }
        let expected = NSPoint(x: window.frame.maxX, y: window.frame.maxY - playlistWindow.frame.height)
        let delta = hypot(playlistWindow.frame.minX - expected.x, playlistWindow.frame.minY - expected.y)
        isPlaylistDocked = delta <= 12
        if isPlaylistDocked { dockPlaylistToPlayerRight() }
    }

    private func updatePlaylistDocking() {
        guard let playlistWindow else { return }
        isPlaylistDocked = isMagneticallyAttached(playlistWindow.frame, to: window.frame)
        if isPlaylistDocked { playlistDockOffset = NSPoint(x: playlistWindow.frame.minX - window.frame.minX, y: playlistWindow.frame.minY - window.frame.minY) }
    }

    private func makeEqualizerWindowIfNeeded() -> NSWindow {
        if let equalizerWindow { return equalizerWindow }
        let scale = CGFloat(interfaceScale.factor)
        let equalizer = PlayerWindow(
            contentRect: NSRect(x: 0, y: 0, width: 275 * scale, height: 116 * scale),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        equalizer.isOpaque = false
        equalizer.backgroundColor = .clear
        equalizer.hasShadow = true
        equalizer.isMovableByWindowBackground = false
        applyAlwaysOnTopLevel(to: equalizer)
        equalizer.installSkinnedContentView(NSHostingView(rootView: EqualizerView(
            interfaceScale: interfaceScale,
            focus: equalizerFocus,
            shade: equalizerShade,
            playback: playback,
            equalizer: playback.equalizer
        )))
        equalizer.applySkinRegion(
            WinampSkinStore.shared.windowRegion(for: .equalizer, isWindowShaded: equalizerShade.isEnabled),
            baseSize: NSSize(width: 275, height: equalizerShade.isEnabled ? 14 : 116)
        )
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: equalizer, queue: .main) { [weak self] _ in self?.equalizerFocus.isKey = true }
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: equalizer, queue: .main) { [weak self] _ in self?.equalizerFocus.isKey = false }
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification,
                                               object: equalizer,
                                               queue: .main) { [weak self] _ in
            guard let self, !self.isRepositioningEqualizer, !self.isMovingMainDragGroup else { return }
            self.schedulePersistentStateSave()
        }
        equalizerWindow = equalizer
        return equalizer
    }

    func equalizerDragEnded() {
        equalizerWasMoved = true
        snapEqualizerIfNeeded()
        if let equalizerWindow {
            magnet(equalizerWindow, against: [window, infoWindow, visualizationWindow].compactMap { $0 } + playlistWindows.values)
            updateEqualizerDocking()
        }
    }

    func mainWindowDragEnded() {
        defer {
            isMovingMainDragGroup = false
            playback.setVisualUpdatesSuspended(false)
        }
        // The complete magnet pass is performed for every drag event. Do not
        // repeat it here: a second pass after mouse-up can resolve another
        // nearby edge and make the already settled group visibly jump.
        mainDragGroupWindows.removeAll()
        mainDragExternalWindows.removeAll()
        mainDragWindowOffsets.removeAll()
        mainDragLastOrigin = nil
        restoreMainDragShadows()
        playlistManager.save()
        schedulePersistentStateSave()
    }

    /// Starts a main-window gesture.  Determine the full connected component
    /// before the first movement, since after the player has moved even one
    /// pixel its neighbours no longer touch it.
    func beginMainWindowDrag() {
        playback.setVisualUpdatesSuspended(true)
        isMovingMainDragGroup = true
        // EQ has a persistent docking relationship with the player.  Do not
        // infer it solely from frame contact: after interface scaling AppKit
        // can leave a sub-pixel gap even though the windows are still docked.
        let dockedEqualizer = isEqualizerDocked && equalizerState.isVisible ? equalizerWindow : nil
        let candidates = ([equalizerWindow, infoWindow, visualizationWindow].compactMap { $0 } + playlistWindows.values)
            .filter { candidate in dockedEqualizer.map { candidate !== $0 } ?? true }
        var group: [NSWindow] = [window]
        if let dockedEqualizer { group.append(dockedEqualizer) }
        var remaining = candidates.filter { $0.isVisible }
        var expanded = true
        while expanded {
            expanded = false
            for candidate in remaining where group.contains(where: { windowsAreDocked($0, candidate) }) {
                group.append(candidate)
                expanded = true
            }
            if expanded {
                let groupIDs = Set(group.map(ObjectIdentifier.init))
                remaining.removeAll { groupIDs.contains(ObjectIdentifier($0)) }
            }
        }
        mainDragGroupWindows = group.filter { $0 !== window }
        let groupIDs = Set(group.map(ObjectIdentifier.init))
        mainDragExternalWindows = ([equalizerWindow, infoWindow, visualizationWindow].compactMap { $0 } + playlistWindows.values)
            .filter { $0.isVisible && !groupIDs.contains(ObjectIdentifier($0)) }
        mainDragWindowOffsets = Dictionary(uniqueKeysWithValues: mainDragGroupWindows.map {
            return (ObjectIdentifier($0), NSPoint(
                x: $0.frame.minX - window.frame.minX,
                y: $0.frame.minY - window.frame.minY
            ))
        })
        mainDragLastOrigin = window.frame.origin
        // A group of transparent borderless windows makes the compositor
        // recalculate several blurred shadows for every pixel of movement.
        // The skins themselves remain visible; restore the shadows at rest.
        let draggedWindows = [window].compactMap { $0 } + mainDragGroupWindows
        mainDragShadowStates = Dictionary(uniqueKeysWithValues: draggedWindows.map {
            (ObjectIdentifier($0), $0.hasShadow)
        })
        draggedWindows.forEach { $0.hasShadow = false }
    }

    /// Start one window-server transaction for the main panel and all of its
    /// attached panels. Called immediately before a drag-frame is positioned.
    func beginMainDragFrame() {
        window.disableScreenUpdatesUntilFlush()
    }

    private func restoreMainDragShadows() {
        let draggedWindows = [window].compactMap { $0 } + mainDragGroupWindows
        for panel in draggedWindows {
            if let hadShadow = mainDragShadowStates[ObjectIdentifier(panel)] {
                panel.hasShadow = hadShadow
            }
            panel.displayIfNeeded()
        }
        mainDragShadowStates.removeAll()
    }

    /// Moves every attached player panel by the same delta. The
    /// model frame is updated immediately, so its persisted position matches
    /// what the user sees even before the drag finishes.
    func moveAttachedWindowsWithMain() {
        guard mainDragLastOrigin != nil else { return }
        // Position from the original relative coordinates, instead of adding
        // successive deltas.  AppKit may coalesce drag events, so deltas can
        // be observed after the main frame has already been redrawn.
        for panel in mainDragGroupWindows {
            guard let offset = mainDragWindowOffsets[ObjectIdentifier(panel)] else { continue }
            let origin = NSPoint(x: window.frame.minX + offset.x, y: window.frame.minY + offset.y)
            if panel.frame.origin != origin {
                panel.setFrame(NSRect(origin: origin, size: panel.frame.size), display: false)
            }
            if let id = playlistWindows.first(where: { $0.value === panel })?.key,
               let model = playlistManager.playlist(id: id) {
                model.windowFrame = panel.frame
            }
        }
        mainDragLastOrigin = window.frame.origin
    }

    /// Called for every drag event, rather than only on mouse-up, so the
    /// attraction is visible while the user is moving a skin window.
    func magnetWindowWhileDragging(_ movingWindow: NSWindow) {
        if movingWindow === window {
            magnet(movingWindow, against: mainDragExternalWindows, includeScreenEdges: false)
            moveAttachedWindowsWithMain()
            magnetMainDragGroupToScreen()
        } else {
            let allPlaylistWindows = playlistWindows.values.filter { $0 !== movingWindow }
            let visibleAuxiliary = [infoWindow, visualizationWindow].compactMap { panel -> NSWindow? in
                guard let panel, panel.isVisible, panel !== movingWindow else { return nil }
                return panel
            }
            if movingWindow === equalizerWindow {
                magnet(movingWindow, against: [window].compactMap { $0 } + visibleAuxiliary + allPlaylistWindows)
            } else {
                magnet(movingWindow, against: [window, equalizerWindow].compactMap { $0 } + visibleAuxiliary + allPlaylistWindows)
            }
        }
    }

    /// Snaps a window to a screen edge or to a touching edge of another player
    /// panel. Existing EQ/playlist docking remains responsible for group moves.
    private func magnet(
        _ movingWindow: NSWindow,
        against neighbours: [NSWindow],
        includeScreenEdges: Bool = true
    ) {
        let threshold: CGFloat = 12
        var frame = movingWindow.frame
        let seamOverlap = oneBackingPixel(for: frame)
        var snappedScreenLeft: CGFloat?
        var snappedScreenRight: CGFloat?
        var snappedScreenBottom: CGFloat?
        var snappedScreenTop: CGFloat?
        typealias SnapTarget = (origin: CGFloat, distance: CGFloat)
        var horizontalAlignment: SnapTarget?
        var verticalAlignment: SnapTarget?
        var horizontalContact: SnapTarget?
        var verticalContact: SnapTarget?

        func consider(_ origin: CGFloat, from current: CGFloat, best: inout SnapTarget?) {
            let distance = abs(origin - current)
            if let previous = best {
                // Resolve equal-distance targets by coordinate, rather than
                // whichever neighbour happened to be visited last.
                guard distance < previous.distance
                    || (distance == previous.distance && origin < previous.origin) else { return }
            }
            best = (origin, distance)
        }

        // Collect candidates from the original frame. Mutating it inside
        // this loop made later neighbours undo earlier edge alignments.
        for neighbour in neighbours where neighbour !== movingWindow && neighbour.isVisible {
            let other = neighbour.frame
            // Snap to a neighbouring playlist even while the windows have not
            // started overlapping yet.  The old overlap-only branch made two
            // vertically offset editors feel like they had no magnetism.
            let verticallyClose = frame.maxY >= other.minY - threshold && frame.minY <= other.maxY + threshold
            let horizontallyClose = frame.maxX >= other.minX - threshold && frame.minX <= other.maxX + threshold
            let nearLeft = abs(frame.minX - other.maxX) <= threshold
            let nearRight = abs(frame.maxX - other.minX) <= threshold
            let nearBottom = abs(frame.minY - other.maxY) <= threshold
            let nearTop = abs(frame.maxY - other.minY) <= threshold
            if verticallyClose {
                if nearLeft {
                    consider(other.maxX - seamOverlap, from: frame.minX, best: &horizontalContact)
                }
                if nearRight {
                    consider(other.minX - frame.width + seamOverlap, from: frame.minX, best: &horizontalContact)
                }
            }
            if horizontallyClose {
                if nearBottom {
                    consider(other.maxY - seamOverlap, from: frame.minY, best: &verticalContact)
                }
                if nearTop {
                    consider(other.minY - frame.height + seamOverlap, from: frame.minY, best: &verticalContact)
                }
            }
            // Side-by-side windows also align to a common top or bottom edge.
            // Do not attract unrelated windows elsewhere on the same row.
            if verticallyClose && (nearLeft || nearRight) {
                if abs(frame.maxY - other.maxY) <= threshold {
                    consider(other.maxY - frame.height, from: frame.minY, best: &verticalAlignment)
                }
                if abs(frame.minY - other.minY) <= threshold {
                    consider(other.minY, from: frame.minY, best: &verticalAlignment)
                }
            }
            // Stacked windows also align to a common left or right edge.
            if horizontallyClose && (nearBottom || nearTop) {
                if abs(frame.minX - other.minX) <= threshold {
                    consider(other.minX, from: frame.minX, best: &horizontalAlignment)
                }
                if abs(frame.maxX - other.maxX) <= threshold {
                    consider(other.maxX - frame.width, from: frame.minX, best: &horizontalAlignment)
                }
            }
        }
        // Preserve a common group edge before applying seam overlap against
        // another neighbour. Each axis is settled exactly once; the nearest
        // alignment wins even when both left/right or top/bottom are in range.
        if let target = horizontalAlignment ?? horizontalContact {
            frame.origin.x = target.origin
        }
        if let target = verticalAlignment ?? verticalContact {
            frame.origin.y = target.origin
        }
        // Screen edges have the final priority over window-to-window alignment.
        if includeScreenEdges, let screen = screenFrame(containing: frame) ?? NSScreen.main?.visibleFrame {
            let visibleFrame = visibleSkinFrame(for: movingWindow, frame: frame)
            if abs(visibleFrame.minX - screen.minX) <= threshold {
                let visibleLeftInset = visibleFrame.minX - frame.minX
                frame.origin.x = screen.minX - visibleLeftInset
                snappedScreenLeft = frame.origin.x
            }
            if abs(visibleFrame.maxX - screen.maxX) <= threshold {
                let visibleRightOffset = visibleFrame.maxX - frame.minX
                frame.origin.x = screen.maxX - visibleRightOffset
                snappedScreenRight = frame.origin.x
            }
            if abs(visibleFrame.minY - screen.minY) <= threshold {
                let visibleBottomInset = visibleFrame.minY - frame.minY
                frame.origin.y = screen.minY - visibleBottomInset
                snappedScreenBottom = frame.origin.y
            }
            if abs(visibleFrame.maxY - screen.maxY) <= threshold {
                let visibleTopOffset = visibleFrame.maxY - frame.minY
                frame.origin.y = screen.maxY - visibleTopOffset
                snappedScreenTop = frame.origin.y
            }
        }
        frame.origin = backingAlignedOrigin(frame.origin, for: frame)
        // Screen edges are hard boundaries. Use directional rounding there:
        // the left/bottom edge must not be rounded inward, and the
        // right/top edge must not be rounded toward the screen interior.
        // Other window origins continue to use nearest-pixel alignment.
        if let snappedScreenLeft {
            frame.origin.x = backingFloor(snappedScreenLeft - oneDevicePixel(for: frame), for: frame)
        } else if let snappedScreenRight {
            frame.origin.x = backingCeiling(snappedScreenRight + oneDevicePixel(for: frame), for: frame)
        }
        if let snappedScreenBottom {
            frame.origin.y = backingFloor(snappedScreenBottom - oneDevicePixel(for: frame), for: frame)
        } else if let snappedScreenTop {
            frame.origin.y = backingCeiling(snappedScreenTop + oneDevicePixel(for: frame), for: frame)
        }
        if movingWindow.frame.origin != frame.origin {
            movingWindow.setFrameOrigin(frame.origin)
        }
    }

    private func magnetDockedGroupToScreen() {
        var groupFrame = window.frame
        if isEqualizerDocked, let equalizerWindow { groupFrame = groupFrame.union(equalizerWindow.frame) }
        if isPlaylistDocked, let playlistWindow { groupFrame = groupFrame.union(playlistWindow.frame) }
        guard let screen = screenFrame(containing: window.frame) ?? NSScreen.main?.visibleFrame else { return }
        let threshold: CGFloat = 12
        var delta = NSPoint.zero
        if abs(groupFrame.minX - screen.minX) <= threshold { delta.x = screen.minX - groupFrame.minX }
        if abs(groupFrame.maxX - screen.maxX) <= threshold { delta.x = screen.maxX - groupFrame.maxX }
        if abs(groupFrame.minY - screen.minY) <= threshold { delta.y = screen.minY - groupFrame.minY }
        if abs(groupFrame.maxY - screen.maxY) <= threshold { delta.y = screen.maxY - groupFrame.maxY }
        guard delta != .zero else { return }
        window.setFrameOrigin(NSPoint(x: window.frame.minX + delta.x, y: window.frame.minY + delta.y))
        moveDockedEqualizer()
        moveDockedPlaylist()
    }

    private func magnetMainDragGroupToScreen() {
        var groupFrame = visibleSkinFrame(for: window, frame: window.frame)
        for panel in mainDragGroupWindows {
            groupFrame = groupFrame.union(visibleSkinFrame(for: panel, frame: panel.frame))
        }
        guard let screen = screenFrame(containing: groupFrame) ?? screenFrame(containing: window.frame)
            ?? NSScreen.main?.visibleFrame else { return }
        let threshold: CGFloat = 12
        var targetOrigin = window.frame.origin
        var snappedLeft = false
        var snappedRight = false
        var snappedBottom = false
        var snappedTop = false
        if abs(groupFrame.minX - screen.minX) <= threshold {
            targetOrigin.x += screen.minX - groupFrame.minX
            snappedLeft = true
        }
        if abs(groupFrame.maxX - screen.maxX) <= threshold {
            targetOrigin.x += screen.maxX - groupFrame.maxX
            snappedRight = true
        }
        if abs(groupFrame.minY - screen.minY) <= threshold {
            targetOrigin.y += screen.minY - groupFrame.minY
            snappedBottom = true
        }
        if abs(groupFrame.maxY - screen.maxY) <= threshold {
            targetOrigin.y += screen.maxY - groupFrame.maxY
            snappedTop = true
        }
        guard targetOrigin != window.frame.origin else { return }
        if snappedLeft {
            targetOrigin.x = backingFloor(targetOrigin.x - oneDevicePixel(for: window.frame), for: window.frame)
        } else if snappedRight {
            targetOrigin.x = backingCeiling(targetOrigin.x + oneDevicePixel(for: window.frame), for: window.frame)
        }
        if snappedBottom {
            targetOrigin.y = backingFloor(targetOrigin.y - oneDevicePixel(for: window.frame), for: window.frame)
        } else if snappedTop {
            targetOrigin.y = backingCeiling(targetOrigin.y + oneDevicePixel(for: window.frame), for: window.frame)
        }
        window.setFrameOrigin(targetOrigin)
        moveAttachedWindowsWithMain()
    }

    private func screenFrame(containing frame: NSRect) -> NSRect? {
        let centre = NSPoint(x: frame.midX, y: frame.midY)
        return NSScreen.screens.first(where: { $0.frame.contains(centre) })?.visibleFrame
    }

    private func visibleSkinFrame(for panel: NSWindow, frame: NSRect) -> NSRect {
        (panel as? PlayerWindow)?.visibleSkinFrame(for: frame) ?? frame
    }

    private func isMagneticallyAttached(_ frame: NSRect, to other: NSRect) -> Bool {
        let epsilon: CGFloat = 0.5
        return abs(frame.minX - other.minX) <= epsilon || abs(frame.maxX - other.maxX) <= epsilon ||
            abs(frame.minX - other.maxX) <= epsilon || abs(frame.maxX - other.minX) <= epsilon ||
            abs(frame.minY - other.minY) <= epsilon || abs(frame.maxY - other.maxY) <= epsilon ||
            abs(frame.minY - other.maxY) <= epsilon || abs(frame.maxY - other.minY) <= epsilon
    }

    private func windowsAreDocked(_ first: NSWindow, _ second: NSWindow) -> Bool {
        let a = first.frame, b = second.frame
        let epsilon: CGFloat = 1
        let verticalContact = a.maxY >= b.minY - epsilon && a.minY <= b.maxY + epsilon
        let horizontalContact = a.maxX >= b.minX - epsilon && a.minX <= b.maxX + epsilon
        return (verticalContact && (abs(a.minX - b.maxX) <= epsilon || abs(a.maxX - b.minX) <= epsilon)) ||
            (horizontalContact && (abs(a.minY - b.maxY) <= epsilon || abs(a.maxY - b.minY) <= epsilon))
    }

    @objc func toggleEqualizerWindowShade(_ sender: Any?) {
        equalizerShade.isEnabled.toggle()
        applyInterfaceScale()
        if let equalizerWindow {
            repairWindowSeams(for: equalizerWindow)
        }
    }

    private func dockEqualizerBelowPlayer() {
        guard let equalizerWindow else { return }
        let size = equalizerWindow.frame.size
        isRepositioningEqualizer = true
        equalizerWindow.setFrameOrigin(NSPoint(x: window.frame.minX, y: window.frame.minY - size.height))
        equalizerDockOffset = NSPoint(x: equalizerWindow.frame.minX - window.frame.minX, y: equalizerWindow.frame.minY - window.frame.minY)
        isRepositioningEqualizer = false
        isEqualizerDocked = true
    }

    private func moveDockedEqualizer() {
        guard isEqualizerDocked, equalizerState.isVisible else { return }
        isRepositioningEqualizer = true
        if let equalizerWindow {
            equalizerWindow.setFrameOrigin(NSPoint(x: window.frame.minX + equalizerDockOffset.x, y: window.frame.minY + equalizerDockOffset.y))
            magnet(equalizerWindow, against: [window])
        }
        isRepositioningEqualizer = false
    }

    private func snapEqualizerIfNeeded() {
        guard let equalizerWindow else { return }
        let expected = NSPoint(x: window.frame.minX, y: window.frame.minY - equalizerWindow.frame.height)
        let delta = hypot(equalizerWindow.frame.minX - expected.x, equalizerWindow.frame.minY - expected.y)
        isEqualizerDocked = delta <= 12
        if isEqualizerDocked {
            isRepositioningEqualizer = true
            equalizerWindow.setFrameOrigin(expected)
            isRepositioningEqualizer = false
        }
    }

    private func updateEqualizerDocking() {
        guard let equalizerWindow else { return }
        isEqualizerDocked = isMagneticallyAttached(equalizerWindow.frame, to: window.frame)
        if isEqualizerDocked { equalizerDockOffset = NSPoint(x: equalizerWindow.frame.minX - window.frame.minX, y: equalizerWindow.frame.minY - window.frame.minY) }
    }

    @objc func terminateApplication(_ sender: Any?) {
        playback.stop()
        isExplicitTerminationRequested = true
        NSApp.terminate(sender)
    }


}

/// Kept outside PlaylistView so playback's frequent position publications
/// redraw only this 90 px status field, never the full playlist editor.
private struct PlaylistStatusField: View {
    @ObservedObject var skin: WinampSkinStore
    @ObservedObject var playback: PlaybackController
    @ObservedObject var manager: PlaylistManager
    @ObservedObject var playlist: PlaylistModel

    var body: some View {
        let counter = manager.statusCounter(for: playlist)
        let counterWidth = CGFloat((counter?.count ?? 0) * 5)
        let indicator: String = {
            guard manager.activePlaylistID == playlist.id else { return "" }
            if playback.isPlaying { return "▶" }
            if playback.isPaused { return "⏸" }
            return "■"
        }()
        let textColor = skin.textForegroundColor()
        let color = textColor.usingColorSpace(.deviceRGB) ?? textColor
        return HStack(spacing: 2) {
            if !indicator.isEmpty { Text(indicator) }
            Text(verbatim: manager.statusText(for: playlist, playbackIndicator: nil).uppercased())
                .lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
            if let counter,
               let glyphs = skin.playlistWindowShadeGlyphTextImage(counter, width: Int(counterWidth), rightAligned: false) {
                Image(nsImage: glyphs).interpolation(.none).frame(width: counterWidth, height: 6)
            }
        }
        .font(Font(skin.resolvedFont(ofSize: 7)))
        .foregroundColor(Color(red: Double(color.redComponent), green: Double(color.greenComponent), blue: Double(color.blueComponent)))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

private enum OpenMusicFileAction: String, CaseIterable, Identifiable {
    case play
    case addToActivePlaylist
    case addToDefaultPlaylist

    static let preferenceKey = "macAmp.openMusicFileAction"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .play: return "Play file"
        case .addToActivePlaylist: return "Add to active playlist"
        case .addToDefaultPlaylist: return "Add to \"Default\" playlist (created if missing)"
        }
    }
}

private struct SettingsView: View {
    private enum TrayIconSelection: String, CaseIterable, Identifiable {
        case off
        case application
        case playbackStatus

        var id: String { rawValue }

        var title: String {
            switch self {
            case .off: return "Off"
            case .application: return "Application icon"
            case .playbackStatus: return "Playback status"
            }
        }
    }

    @ObservedObject var interfaceScale: InterfaceScale
    @ObservedObject var playlistFontScale: PlaylistFontScale
    @ObservedObject var timeDisplayPreference: TimeDisplayPreference
    @ObservedObject var trackNotifications: TrackNotificationController
    @ObservedObject var equalizer: EqualizerController
    @ObservedObject var visualization: VisualizationPreferences
    @ObservedObject var skin: WinampSkinStore
    @ObservedObject var settingsWindowState: SettingsWindowState
    @ObservedObject var statusBarPreferences: StatusBarPreferences
    @ObservedObject var outputDevices: AudioOutputDeviceManager
    @ObservedObject var dlnaDevices: DLNADevices
    let selectLocalOutput: (AudioDeviceID) -> Void
    let selectDLNAOutput: (String) -> Void

    private enum OutputSelection: Hashable {
        case local(AudioDeviceID)
        case dlna(String)
    }
    @ObservedObject var networkPreferences: NetworkPreferences
    @ObservedObject var fileAssociationPreferences: FileAssociationPreferences
    @ObservedObject private var ratingPreferences = RatingPreferences.shared
    @AppStorage(OpenMusicFileAction.preferenceKey) private var openMusicFileActionRawValue = OpenMusicFileAction.play.rawValue

    var body: some View {
        VStack(spacing: 0) {
            Picker("Settings section", selection: $settingsWindowState.selectedTab) {
                Text("General").tag(SettingsTab.general)
                Text("Skin").tag(SettingsTab.skin)
                Text("Output").tag(SettingsTab.output)
                Text("System").tag(SettingsTab.system)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 8)

            Group {
                switch settingsWindowState.selectedTab {
                case .general:
                    ScrollView(.vertical) {
                        generalSettings
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                case .skin:
                    skinSettings
                case .output:
                    ScrollView(.vertical) {
                        outputSettings
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                case .system:
                    ScrollView(.vertical) {
                        networkSettings
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(width: 620, height: 560, alignment: .topLeading)
    }

    private var generalSettings: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup(title: "Interface") {
                VStack(alignment: .leading, spacing: 12) {
                    SettingsSlider(title: "Scale", value: $interfaceScale.percent, range: 100...300, step: 10, valueText: "\(Int(interfaceScale.percent))%")
                    SettingsSlider(title: "Playlist font", value: $playlistFontScale.percent, range: 100...200, step: 10, valueText: "\(Int(playlistFontScale.percent))%")
                }
            }

            SettingsGroup(title: "Rating") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Show rating stars in playlist", isOn: $ratingPreferences.showsStars)
                    Toggle("Enable automatic rating for all playlists", isOn: $ratingPreferences.enableForAllPlaylists)
                    Picker("Rating adaptation period", selection: $ratingPreferences.adaptationPeriod) {
                        ForEach(RatingAdaptationPeriod.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }
            }

            SettingsGroup(title: "Time display") {
                Picker("Time display", selection: $timeDisplayPreference.showsRemainingTime) {
                    Text("Show elapsed time").tag(false)
                    Text("Show remaining time").tag(true)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }

            SettingsGroup(title: "Notifications") {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Enable track change notifications", isOn: $trackNotifications.isEnabled)
                    if !trackNotifications.permissionMessage.isEmpty {
                        Text(trackNotifications.permissionMessage)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            SettingsGroup(title: "Tray icon") {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Tray icon", selection: trayIconSelection) {
                        ForEach(TrayIconSelection.allCases) { selection in
                            Text(selection.title).tag(selection)
                        }
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()

                    VStack(alignment: .leading, spacing: 8) {
                        SettingsLabeledRow(label: "Left click") {
                            Picker("Left click", selection: $statusBarPreferences.leftAction) {
                                ForEach(StatusBarClickAction.allCases) { action in
                                    Text(action.title).tag(action)
                                }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                        }

                        SettingsLabeledRow(label: "Right click") {
                            Picker("Right click", selection: $statusBarPreferences.rightAction) {
                                ForEach(StatusBarClickAction.allCases) { action in
                                    Text(action.title).tag(action)
                                }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                        }
                    }
                    .disabled(!statusBarPreferences.showsTray)
                }
            }
        }
        .padding(20)
    }

    private var outputSettings: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroup(title: "Spectrum analyzer") {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Spectrum analyzer", selection: $visualization.analyzer) {
                        ForEach(VisualizationAnalyzer.allCases) { analyzer in
                            Text(analyzer.title).tag(analyzer)
                        }
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    Toggle("Show peaks", isOn: $visualization.showsPeaks)
                }
            }

            SettingsGroup(title: "Automatic EQ") {
                Picker("Automatic EQ range", selection: $equalizer.adaptiveCorrectionRange) {
                    ForEach(AdaptiveEQCorrectionRange.allCases) { range in
                        Text("Range: \(range.title)").tag(range)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }

            SettingsGroup(title: "Output device") {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 10) {
                        Text("Name")
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text("Type")
                            .frame(width: 110, alignment: .leading)
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)

                    List(selection: selectedOutputDevice) {
                        HStack(spacing: 10) {
                            Text("System Default")
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text("macOS")
                                .foregroundColor(.secondary)
                                .frame(width: 110, alignment: .leading)
                        }
                        .tag(OutputSelection.local(AudioOutputDeviceManager.systemDefaultSelectionID))

                        ForEach(outputDevices.devices) { device in
                            HStack(spacing: 10) {
                                Text(device.name)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text(device.type)
                                    .foregroundColor(.secondary)
                                    .frame(width: 110, alignment: .leading)
                            }
                            .tag(OutputSelection.local(device.id))
                        }
                        ForEach(dlnaDevices.devices) { device in
                            HStack(spacing: 10) {
                                Text(device.name)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text("DLNA")
                                    .foregroundColor(.secondary)
                                    .frame(width: 110, alignment: .leading)
                            }
                            .tag(OutputSelection.dlna(device.id))
                        }
                    }
                    .listStyle(.inset)
                    .frame(minHeight: 150, maxHeight: 240)

                    HStack {
                        Button("Refresh DLNA Devices") { dlnaDevices.refresh() }
                            .disabled(dlnaDevices.isSearching)
                        Toggle("Search for DLNA devices at launch", isOn: $dlnaDevices.discoverAtLaunch)
                    }
                    .padding(.top, 8)
                }
            }
        }
        .padding(20)
    }

    private var networkSettings: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(FileAssociationPreferences.groups) { group in
                SettingsGroup(title: group.title) {
                    VStack(alignment: .leading, spacing: 8) {
                        LazyVGrid(
                            columns: Array(
                                repeating: GridItem(.flexible(minimum: 74, maximum: 96), spacing: 8),
                                count: 4
                            ),
                            alignment: .leading,
                            spacing: 6
                        ) {
                            ForEach(group.extensions, id: \.self) { fileExtension in
                                Toggle(".\(fileExtension)", isOn: fileAssociationBinding(for: fileExtension))
                                    .disabled(fileAssociationPreferences.isUpdating(fileExtension))
                            }
                        }

                        HStack(spacing: 10) {
                            SettingsTextLink("Select all") {
                                fileAssociationPreferences.setAssociated(true, in: group)
                            }
                            SettingsTextLink("Select none") {
                                fileAssociationPreferences.setAssociated(false, in: group)
                            }
                        }
                    }
                }
            }

            if let message = fileAssociationPreferences.statusMessage {
                Text(message)
                    .font(.caption)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            SettingsGroup(title: "Open music file action") {
                VStack(alignment: .leading, spacing: 6) {
                    Picker("When opening a music file", selection: $openMusicFileActionRawValue) {
                        ForEach(OpenMusicFileAction.allCases) { action in
                            Text(action.title).tag(action.rawValue)
                        }
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()

                    Text("This setting applies only to music files.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            SettingsGroup(title: "Network") {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Proxy mode", selection: $networkPreferences.proxyMode) {
                        ForEach(NetworkProxyMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()

                    TextField(
                        "http://host:port, https://host:port, or socks://host:port",
                        text: $networkPreferences.customProxyAddress
                    )
                    .textFieldStyle(.roundedBorder)
                    .disabled(networkPreferences.proxyMode != .custom)

                    if let message = networkPreferences.validationMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundColor(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("The selected proxy is used when a URL stream is opened.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func fileAssociationBinding(for fileExtension: String) -> Binding<Bool> {
        Binding(
            get: {
                _ = fileAssociationPreferences.changeRevision
                return fileAssociationPreferences.isAssociated(fileExtension)
            },
            set: { fileAssociationPreferences.setAssociated($0, fileExtension: fileExtension) }
        )
    }

    private var selectedOutputDevice: Binding<OutputSelection?> {
        Binding(
            get: {
                if let id = dlnaDevices.selectedID { return .dlna(id) }
                return outputDevices.selectionDeviceID.map(OutputSelection.local)
            },
            set: { selection in
                switch selection {
                case .local(let id): selectLocalOutput(id)
                case .dlna(let id): selectDLNAOutput(id)
                case nil: break
                }
            }
        )
    }

    private var trayIconSelection: Binding<TrayIconSelection> {
        Binding(
            get: {
                guard statusBarPreferences.showsTray else { return .off }
                switch statusBarPreferences.iconMode {
                case .application: return .application
                case .playbackStatus: return .playbackStatus
                }
            },
            set: { selection in
                switch selection {
                case .off:
                    statusBarPreferences.setShowsTray(false)
                case .application:
                    statusBarPreferences.iconMode = .application
                    statusBarPreferences.setShowsTray(true)
                case .playbackStatus:
                    statusBarPreferences.iconMode = .playbackStatus
                    statusBarPreferences.setShowsTray(true)
                }
            }
        )
    }

    private var skinSettings: some View {
        SkinSettingsView(skin: skin, settingsWindowState: settingsWindowState)
    }
}

private struct SettingsGroup<Content: View>: View {
    let title: String
    let content: Content

    init(title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            Text(title)
                .font(.headline)
                .frame(width: 145, alignment: .leading)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// A compact text action for Settings. AppKit's cursor stack is balanced on
/// both hover exit and view removal so it cannot leak into the skinned player.
private struct SettingsTextLink: View {
    let title: String
    let action: () -> Void
    @State private var isHovering = false

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .foregroundColor(.black)
                .underline()
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            guard hovering != isHovering else { return }
            isHovering = hovering
            if hovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
            }
        }
        .onDisappear {
            guard isHovering else { return }
            isHovering = false
            NSCursor.pop()
        }
    }
}

private struct SettingsLabeledRow<Content: View>: View {
    let label: String
    let content: Content

    init(label: String, @ViewBuilder content: () -> Content) {
        self.label = label
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .frame(width: 78, alignment: .leading)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct SettingsSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let valueText: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer(minLength: 8)
                Text(valueText)
                    .font(.system(.body, design: .monospaced))
            }
            Slider(value: $value, in: range, step: step)
        }
    }
}

private struct SkinSettingsView: View {
    @ObservedObject var skin: WinampSkinStore
    @ObservedObject var settingsWindowState: SettingsWindowState
    @State private var selectedSkinDirectoryName: String?

    private var selectedSkin: WinampSkinStore.SkinDescriptor? {
        let selectedName = selectedSkinDirectoryName ?? skin.activeSkinDirectoryName
        return skin.availableSkins.first(where: {
            $0.directoryName.caseInsensitiveCompare(selectedName) == .orderedSame
        }) ?? skin.availableSkins.first
    }

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Installed skins")
                    .font(.headline)

                ScrollViewReader { proxy in
                    List(selection: $selectedSkinDirectoryName) {
                        ForEach(skin.availableSkins) { item in
                            HStack(spacing: 6) {
                                Text(item.displayName)
                                    .lineLimit(1)
                                if item.isBundled {
                                    Spacer(minLength: 4)
                                    Text("Built-in")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                            .tag(item.directoryName as String?)
                            .id(item.directoryName)
                        }
                    }
                    .listStyle(.inset)
                    .frame(minWidth: 220, maxWidth: 250)
                    .disabled(skin.isImporting)
                    .onAppear {
                        selectedSkinDirectoryName = skin.activeSkinDirectoryName
                        centerSelectedSkin(using: proxy)
                    }
                    .onChange(of: selectedSkinDirectoryName) { selectedName in
                        guard let selectedName,
                              selectedName.caseInsensitiveCompare(skin.activeSkinDirectoryName) != .orderedSame else {
                            centerSelectedSkin(using: proxy)
                            return
                        }
                        _ = skin.selectSkin(named: selectedName)
                        centerSelectedSkin(named: selectedName, using: proxy)
                    }
                    .onChange(of: skin.activeSkinDirectoryName) { activeName in
                        selectedSkinDirectoryName = activeName
                        centerSelectedSkin(named: activeName, using: proxy)
                    }
                    .onChange(of: skin.availableSkins.map(\.directoryName)) { _ in
                        centerSelectedSkin(using: proxy)
                    }
                    .onChange(of: skin.isImporting) { isImporting in
                        guard !isImporting else { return }
                        selectedSkinDirectoryName = skin.activeSkinDirectoryName
                        centerSelectedSkin(using: proxy)
                    }
                    .onChange(of: settingsWindowState.isVisible) { isVisible in
                        guard isVisible else { return }
                        selectedSkinDirectoryName = skin.activeSkinDirectoryName
                        centerSelectedSkin(using: proxy)
                    }
                }

                HStack(spacing: 0) {
                    Button(action: importSkin) {
                        Image(systemName: "plus")
                    }
                    .frame(width: 28, height: 22)
                    .help("Import skin")
                    .disabled(skin.isImporting)

                    Button(action: deleteSelectedSkin) {
                        Image(systemName: "minus")
                    }
                    .frame(width: 28, height: 22)
                    .help("Delete skin")
                    .disabled(skin.isImporting || selectedSkin?.isBundled != false)
                }

            }
            .frame(minWidth: 250, maxWidth: 250, maxHeight: .infinity, alignment: .topLeading)

            Divider()

            if let selectedSkin {
                SkinInformationView(information: skin.information(for: selectedSkin), skin: skin)
            } else {
                Text("No skin selected")
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .padding(18)
    }

    private func centerSelectedSkin(using proxy: ScrollViewProxy) {
        centerSelectedSkin(named: selectedSkinDirectoryName ?? skin.activeSkinDirectoryName, using: proxy)
    }

    private func centerSelectedSkin(named directoryName: String, using proxy: ScrollViewProxy) {
        guard skin.availableSkins.contains(where: {
            $0.directoryName.caseInsensitiveCompare(directoryName) == .orderedSame
        }) else { return }
        // List lays out its rows after the state update. Defer the scroll until
        // that pass so the target row exists in the ScrollViewReader proxy.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            proxy.scrollTo(directoryName, anchor: .center)
        }
    }

    private func importSkin() {
        _ = skin.chooseArchive()
        selectedSkinDirectoryName = skin.activeSkinDirectoryName
    }

    private func deleteSelectedSkin() {
        guard let selectedSkin, !selectedSkin.isBundled else { return }
        if skin.deleteSkin(named: selectedSkin.directoryName) {
            selectedSkinDirectoryName = skin.activeSkinDirectoryName
        }
    }
}

private struct SkinInformationView: View {
    let information: WinampSkinStore.SkinInformation
    @ObservedObject var skin: WinampSkinStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("Skin information")
                    .font(.headline)

                if let preview = information.preview {
                    Image(nsImage: preview)
                        .resizable()
                        .interpolation(.none)
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: 290, maxHeight: 140, alignment: .leading)
                        .background(Color(NSColor.textBackgroundColor))
                        .border(Color.secondary.opacity(0.35))
                }

                skinInfoRow("Name", information.name)
                supportedWindowsRow
                if !information.author.isEmpty {
                    skinInfoRow("Author", information.author)
                }
                if !information.version.isEmpty {
                    skinInfoRow("Version", information.version)
                }
                if !information.comment.isEmpty {
                    Divider()
                    Text(information.comment)
                        .font(.body)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider()
                Toggle("Use skin cursors", isOn: $skin.useSkinCursors)
                    .disabled(skin.isImporting || !skin.skinCursorsAvailable)
                Toggle("Use skin font", isOn: $skin.useSkinFont)
                    .disabled(skin.isImporting || !skin.skinFontAvailable)
                if let skinFontName = skin.skinFontName {
                    Text("Skin font: \(skinFontName)")
                        .foregroundColor(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func skinInfoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .foregroundColor(.secondary)
                .frame(width: 58, alignment: .trailing)
            Text(value)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var supportedWindowsRow: some View {
        HStack(alignment: .top, spacing: 8) {
            Text("Windows")
                .foregroundColor(.secondary)
                .frame(width: 58, alignment: .trailing)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(WinampSkinStore.SkinInformation.SupportedWindow.allCases) { window in
                    let isSupported = information.supportedWindows.contains(window)
                    HStack(spacing: 6) {
                        Text(verbatim: isSupported ? "✓" : "−")
                            .font(.system(.body, design: .monospaced))
                            .frame(width: 14, alignment: .center)
                            .foregroundColor(isSupported ? .accentColor : .secondary)
                        Text(window.title)
                    }
                }
            }
        }
    }
}

/// Classic Playlist Editor rendered from `PLEDIT.BMP`, backed by a persistent
/// PlaylistModel and its independent window context.
private struct PlaylistView: View {
    @ObservedObject private var skin = WinampSkinStore.shared
    @ObservedObject private var ratingPreferences = RatingPreferences.shared
    @ObservedObject var interfaceScale: InterfaceScale
    @ObservedObject var fontScale: PlaylistFontScale
    @ObservedObject var focus: PlaylistFocusState
    @ObservedObject var shade: PlaylistShadeState
    @ObservedObject var layout: PlaylistLayout
    // Playback position changes several times per second. The large editor
    // must not observe it directly, otherwise SwiftUI rebuilds every lazy row
    // and the skinned background for each time tick.
    let playback: PlaybackController
    @ObservedObject var timeDisplayPreference: TimeDisplayPreference
    @ObservedObject var manager: PlaylistManager
    @ObservedObject var playlist: PlaylistModel
    @State private var dropInsertionIndex: Int?

    var body: some View {
        Group {
            if shade.isEnabled {
                playlistWindowShade
            } else {
                playlistEditor
            }
        }
        .scaleEffect(CGFloat(interfaceScale.factor), anchor: .topLeading)
        .frame(width: layout.width * CGFloat(interfaceScale.factor), height: (shade.isEnabled ? 14 : layout.height) * CGFloat(interfaceScale.factor), alignment: .topLeading)
    }

    private var playlistEditor: some View {
        ZStack(alignment: .topLeading) {
            if let image = skin.playlistEditorImage(width: Int(layout.width), height: Int(layout.height), isActive: focus.isKey) {
                Image(nsImage: image).interpolation(.none)
            } else {
                Color.black
            }
            PlaylistDragArea(cursor: skin.cursor(named: "PTBAR.CUR"), onEnded: onDragEnded, onDoubleClick: onToggleShade)
                .frame(width: max(1, layout.width - 30), height: 14)
                .position(x: (layout.width - 30) / 2, y: 7)
            // Winamp's coordinates are left edges: width−20 and width−11.
            // SwiftUI's `position` is the centre of this 9 px control.
            playlistTitleButton(close: false, x: layout.width - 15.5, action: onToggleShade)
            playlistTitleButton(close: true, x: layout.width - 6.5, action: onClose)
            PlaylistResizeArea(cursor: skin.cursor(named: "PSIZE.CUR"), onResize: onResize)
                .frame(width: 20, height: 20)
                .position(x: layout.width - 10, y: layout.height - 10)
            playlistEntries
            playlistBottomControls
        }
        .frame(width: layout.width, height: layout.height)
    }

    private var playlistWindowShade: some View {
        // The resize grip occupies width−29...width−20.  End compact text at
        // width−31, leaving a two-pixel guard gap before that control.
        let compactLeft: CGFloat = 6
        let compactRight = max(compactLeft, layout.width - 31)
        let trackWidth = max(0, Int(compactRight - compactLeft))
        let isActivePlaylist = manager.activePlaylistID == playlist.id
        let current = playlist.entries.first { $0.id == manager.playingEntryID }
        let trackTitle = isActivePlaylist ? (current?.title ?? playlist.name) : playlist.name
        let compactDuration = isActivePlaylist ? (current?.duration ?? playback.duration) : playlist.totalDuration
        let hasTrack = isActivePlaylist ? compactDuration > 0 : !playlist.entries.isEmpty
        let textColor = playlistColor(skin.textForegroundColor())
        let totalSeconds = max(0, Int(compactDuration.rounded(.down)))
        let inactiveSuffix = isActivePlaylist ? "" : "[\(playlist.entries.count)] \(formattedLongTime(playlist.totalDuration))"
        let durationTextWidth = isActivePlaylist && hasTrack
            ? (String(format: "%d:%02d", totalSeconds / 60, totalSeconds % 60).count + 2) * 5 : inactiveSuffix.count * 5
        // In WindowShade the playback state has one home: immediately before
        // the current title. The full editor shows that same state in its
        // lower status field instead of inside every list row.
        let compactIndicator = isActivePlaylist ? playbackIndicator : ""
        let indicatorWidth = compactIndicator.isEmpty ? 0 : 9
        let titleWidth = max(0, trackWidth - durationTextWidth - indicatorWidth - 4)
        return ZStack(alignment: .topLeading) {
            if let image = skin.playlistWindowShadeTitleImage(width: Int(layout.width), isActive: focus.isKey) {
                Image(nsImage: image).interpolation(.none)
            }
            if let track = skin.playlistWindowShadeTrackImage(
                time: compactDuration,
                showsTime: isActivePlaylist && hasTrack,
                width: trackWidth
            ) {
                Image(nsImage: track)
                    .interpolation(.none)
                    .frame(width: CGFloat(trackWidth), height: 6, alignment: .leading)
                    .position(x: compactLeft + CGFloat(trackWidth) / 2, y: 8)
            }
            if !isActivePlaylist,
               let statistics = skin.playlistWindowShadeGlyphTextImage(inactiveSuffix, width: trackWidth) {
                Image(nsImage: statistics)
                    .interpolation(.none)
                    .frame(width: CGFloat(trackWidth), height: 6, alignment: .leading)
                    .position(x: compactLeft + CGFloat(trackWidth) / 2, y: 8)
            }
            if !compactIndicator.isEmpty {
                Text(compactIndicator)
                    .font(Font(skin.resolvedFont(ofSize: 7)))
                    .foregroundColor(textColor)
                    .frame(width: CGFloat(indicatorWidth), height: 10, alignment: .leading)
                    .position(x: 8 + CGFloat(indicatorWidth) / 2, y: 8)
            }
            Text(trackTitle.uppercased())
                .lineLimit(1)
                .truncationMode(.tail)
                .font(Font(skin.resolvedFont(ofSize: 7)))
                .foregroundColor(textColor)
                .frame(width: CGFloat(titleWidth), height: 10, alignment: .leading)
                .position(x: 8 + CGFloat(indicatorWidth) + CGFloat(titleWidth) / 2, y: 8)
            PlaylistDragArea(cursor: skin.cursor(named: "PTBAR.CUR"), onEnded: onDragEnded, onDoubleClick: onToggleShade)
                .frame(width: max(1, layout.width - 30), height: 14)
                .position(x: (layout.width - 30) / 2, y: 7)
            PlaylistWindowShadeResizeArea(cursor: skin.cursor(named: "PWSIZE.CUR") ?? .resizeLeftRight, onResize: onShadeResize)
                .frame(width: 9, height: 9)
                .position(x: layout.width - 24.5, y: 7.5)
            playlistTitleButton(close: false, x: layout.width - 15.5, action: onToggleShade)
            playlistTitleButton(close: true, x: layout.width - 6.5, action: onClose)
        }
        .frame(width: layout.width, height: 14)
    }

    let onClose: () -> Void
    let onToggleShade: () -> Void
    let onDragEnded: () -> Void
    let onResize: (CGFloat, CGFloat) -> Void
    let onShadeResize: (CGFloat) -> Void

    private func playlistTitleButton(close: Bool, x: CGFloat, action: @escaping () -> Void) -> some View {
        SkinTitleControlHotspot(
            normalImage: skin.playlistTitleControlImage(windowShade: shade.isEnabled, close: close, pressed: false),
            pressedImage: skin.playlistTitleControlImage(windowShade: shade.isEnabled, close: close, pressed: true),
            action: action
        )
        .frame(width: 9, height: 9)
        .position(x: x, y: 7)
    }

    private var playlistMenuButtons: [PlaylistMenuButtonDefinition] {
        [
            PlaylistMenuButtonDefinition(
                index: 0,
                centerX: 25,
                titles: ["Add Files…", "Add Folder…", "Add URL…"],
                pressedImage: skin.playlistMenuButtonPressedImage(index: 0)
            ),
            PlaylistMenuButtonDefinition(
                index: 1,
                centerX: 54,
                titles: ["Remove Selected", "Crop", "Clear Playlist", "Remove with Error", "Move Selected Files to Trash…"],
                shortcuts: [
                    "Remove Selected": .delete,
                    "Remove with Error": .optionDelete
                ],
                separatorsBefore: ["Move Selected Files to Trash…"],
                pressedImage: skin.playlistMenuButtonPressedImage(index: 1)
            ),
            PlaylistMenuButtonDefinition(
                index: 2,
                centerX: 83,
                titles: ["Select All", "Select by rating", "Select None", "Invert Selection"],
                shortcuts: ["Select All": .commandA],
                pressedImage: skin.playlistMenuButtonPressedImage(index: 2)
            ),
            PlaylistMenuButtonDefinition(
                index: 3,
                centerX: 112,
                titles: [
                    "Automatic rating",
                    "File Info", "Edit metadata", "Reveal in Finder",
                    "Sort by title", "Sort by artist/album/track number",
                    "Sort by file name", "Sort by path + file name", "Reverse",
                    "Rebuild titles on selection"
                ],
                shortcuts: [
                    "Edit metadata": .shiftE,
                    "Rebuild titles on selection": .commandOptionE
                ],
                separatorsBefore: ["File Info", "Sort by title", "Rebuild titles on selection"],
                pressedImage: skin.playlistMenuButtonPressedImage(index: 3)
            ),
            PlaylistMenuButtonDefinition(
                index: 4,
                centerX: layout.width - 33,
                titles: ["New Playlist", "Load Playlist…", "Save Playlist As…", "Rename Playlist"],
                shortcuts: [
                    "New Playlist": .commandN,
                    "Load Playlist…": .commandO,
                    "Save Playlist As…": .commandShiftS
                ],
                pressedImage: skin.playlistMenuButtonPressedImage(index: 4)
            )
        ]
    }

    private var playlistBottomControls: some View {
        ZStack(alignment: .topLeading) {
            PlaylistMenuHotspot(buttons: playlistMenuButtons, playlist: playlist)
                .frame(width: layout.width, height: 18)
                .position(x: layout.width / 2, y: layout.height - 21)

            PlaylistStatusField(skin: skin, playback: playback, manager: manager, playlist: playlist)
                .frame(width: 90, height: 8, alignment: .leading)
                .position(x: layout.width - 98, y: layout.height - 25)

            playlistTransportStrip
            playlistTimeDisplay
        }
    }

    private var playbackIndicator: String {
        guard manager.activePlaylistID == playlist.id else { return "" }
        if playback.isPlaying { return "▶" }
        if playback.isPaused { return "⏸" }
        return "■"
    }

    private var playlistEntries: some View {
        let colors = skin.playlistColors()
        let entryHeight = playlistEntryHeight
        return ScrollViewReader { proxy in
            ScrollView {
                playlistRows(entryHeight: entryHeight)
                    .background(
                        PlaylistViewportObserver { offset in
                            manager.visibleRangeChanged(
                                for: playlist,
                                firstEntry: Int(max(0, (offset / entryHeight).rounded(.down))),
                                visibleCount: visiblePlaylistEntryCount
                            )
                        }
                        .frame(width: 1, height: 1)
                        .allowsHitTesting(false)
                    )
            }
            .coordinateSpace(name: "playlistEntries")
            .background(playlistColor(colors.background))
            // Classic draw_pe_vslide draws its 8 px lane at width−15…width−7.
            // The native scroller is wider, but its trailing edge must still
            // meet x = width−7; otherwise an empty black strip appears between
            // the thumb and the skin's right rail.
            .frame(width: max(1, layout.width - 19), height: max(1, layout.height - 58))
            .position(x: 12 + max(1, layout.width - 19) / 2, y: 20 + max(1, layout.height - 58) / 2)
            .onChange(of: manager.playbackRevealRevision) { _ in
                guard manager.activePlaylistID == playlist.id,
                      let id = manager.playingEntryID,
                      playlist.entries.contains(where: { $0.id == id }) else { return }
                // Do not use PlaylistModel.scrollPosition here. It is a
                // coalesced, scheduler-oriented value and can lag behind the
                // native scroll view during a fast/manual jump (for example,
                // when changing from row 41 to row 19). Wait for that layout
                // pass to finish, then perform one centred scroll so there is
                // no visible top-then-centre jump.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
            .onChange(of: manager.keyboardSelectionReveal) { request in
                guard let request, request.playlistID == playlist.id else { return }
                DispatchQueue.main.async {
                    proxy.scrollTo(request.entryID, anchor: request.alignToBottom ? .bottom : .top)
                }
            }
            .onAppear {
                let position = min(max(0, playlist.scrollPosition), max(0, playlist.entries.count - 1))
                guard playlist.entries.indices.contains(position) else { return }
                DispatchQueue.main.async { proxy.scrollTo(playlist.entries[position].id, anchor: .top) }
            }
            .onPreferenceChange(PlaylistScrollOffsetKey.self) { offset in
                manager.visibleRangeChanged(
                    for: playlist,
                    firstEntry: Int(max(0, (-offset / entryHeight).rounded(.down))),
                    visibleCount: visiblePlaylistEntryCount
                )
            }
            .onChange(of: entryHeight) { _ in
                let position = min(max(0, playlist.scrollPosition), max(0, playlist.entries.count - 1))
                manager.visibleRangeChanged(
                    for: playlist,
                    firstEntry: position,
                    visibleCount: visiblePlaylistEntryCount
                )
                guard playlist.entries.indices.contains(position) else { return }
                let entryID = playlist.entries[position].id
                DispatchQueue.main.async { proxy.scrollTo(entryID, anchor: .top) }
            }
        }
    }

    private func playlistRows(entryHeight: CGFloat) -> some View {
        let colors = skin.playlistColors()
        let dropIndicatorColor = playlistColor(colors.normalText)
        return LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(playlist.entries.enumerated()), id: \.element.id) { index, entry in
                playlistRow(
                    index: index,
                    entry: entry,
                    entryHeight: entryHeight,
                    colors: colors,
                    dropIndicatorColor: dropIndicatorColor
                )
            }
        }
        // Invalidate cached lazy row sizes when either font choice or font
        // scale changes the line height, including rows currently offscreen.
        .id(entryHeight)
        // Discard stale row hosts after insertion/removal as well.
        .id(playlist.structureRevision)
        // All rows have the same height; use their exact extent instead of
        // LazyVStack's estimate so scrolling cannot reveal a trailing gap.
        .frame(maxWidth: .infinity)
        .frame(height: max(1, layout.height - 58, CGFloat(playlist.entries.count) * entryHeight), alignment: .topLeading)
        .overlay(
            Group {
                if playlist.entries.isEmpty, dropInsertionIndex == 0 {
                    Rectangle()
                        .fill(dropIndicatorColor)
                        .frame(maxWidth: .infinity)
                        .frame(height: 1)
                }
            },
            alignment: .top
        )
        .overlay(
            Group {
                if !playlist.entries.isEmpty, dropInsertionIndex == playlist.entries.count {
                    Rectangle()
                        .fill(dropIndicatorColor)
                        .frame(maxWidth: .infinity)
                        .frame(height: 1)
                        .offset(y: CGFloat(playlist.entries.count) * entryHeight)
                }
            },
            alignment: .top
        )
        .background(GeometryReader { geometry in
            Color.clear.preference(
                key: PlaylistScrollOffsetKey.self,
                value: geometry.frame(in: .named("playlistEntries")).minY
            )
        })
        .background(
            PlaylistDropBackground(
                manager: manager,
                playlist: playlist,
                entryHeight: entryHeight,
                insertionIndex: $dropInsertionIndex
            )
        )
    }

    private func playlistRow(
        index: Int,
        entry: PlaylistEntry,
        entryHeight: CGFloat,
        colors: WinampSkinStore.PlaylistColors,
        dropIndicatorColor: Color
    ) -> some View {
        let isSelected = playlist.selectedIDs.contains(entry.id)
        let rowLabel = entry.hasPlaybackError ? "!" : String(index + 1)
        return ZStack {
            let isPlayingEntry = entry.id == manager.playingEntryID && manager.activePlaylistID == playlist.id
            PlaylistEntryContent(
                entry: entry,
                rowLabel: rowLabel,
                entryHeight: entryHeight,
                font: Font(skin.resolvedFont(ofSize: CGFloat(8 * fontScale.factor))),
                foregroundColor: playlistColor(isPlayingEntry ? colors.currentText : colors.normalText),
                backgroundColor: playlistColor(isSelected ? colors.selectedBackground : colors.background),
                cueTagTextColor: playlistColor(colors.background),
                cueTagFont: Font(skin.resolvedFont(ofSize: CGFloat(5 * fontScale.factor))),
                showsRating: ratingPreferences.showsStars,
                ratingFont: Font(skin.resolvedFont(ofSize: CGFloat(8 * fontScale.factor)))
            )

            PlaylistRowInteractionArea(
                manager: manager,
                playlist: playlist,
                entry: entry,
                index: index,
                insertionIndex: $dropInsertionIndex
            )
                .frame(maxWidth: .infinity, minHeight: entryHeight)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: entryHeight)
        .overlay(
            Group {
                if dropInsertionIndex == index {
                    Rectangle()
                        .fill(dropIndicatorColor)
                        .frame(maxWidth: .infinity)
                        .frame(height: 1)
                }
            },
            alignment: .top
        )
        .id(entry.id)
    }

    /// Leave the original 13-pixel row untouched at 100%; larger text gains
    /// matching line height so the glyphs never overlap or get clipped.
    private var playlistEntryHeight: CGFloat {
        let rowFontHeight = skin.resolvedFont(ofSize: CGFloat(8 * fontScale.factor)).boundingRectForFont.height
        let ratingFontHeight = skin.resolvedFont(ofSize: CGFloat(8 * fontScale.factor)).boundingRectForFont.height
        let fontHeight = max(rowFontHeight, ratingFontHeight)
        return max(13, ceil(fontHeight + 3))
    }

    private var visiblePlaylistEntryCount: Int {
        max(1, Int(ceil(max(1, layout.height - 58) / playlistEntryHeight)))
    }

    private func playlistColor(_ color: NSColor) -> Color {
        let rgb = color.usingColorSpace(.deviceRGB) ?? color
        return Color(red: Double(rgb.redComponent), green: Double(rgb.greenComponent), blue: Double(rgb.blueComponent))
    }

    private var playlistTransportStrip: some View {
        ZStack(alignment: .topLeading) {
            playlistTransportButton(index: 0, x: 3.5, width: 7)
            playlistTransportButton(index: 1, x: 12, width: 10)
            playlistTransportButton(index: 2, x: 22, width: 10)
            playlistTransportButton(index: 3, x: 31.5, width: 9)
            playlistTransportButton(index: 4, x: 40.5, width: 9)
            playlistTransportButton(index: 5, x: 49, width: 8)
        }
        .frame(width: 53, height: 7)
        .position(x: layout.width - 117.5, y: layout.height - 11.5)
    }

    private func playlistTransportButton(index: Int, x: CGFloat, width: CGFloat) -> some View {
        PlaylistTransportHotspot(index: index)
            .frame(width: width, height: 7)
            .position(x: x, y: 3.5)
    }

    private var playlistTimeDisplay: some View {
        let wholeSeconds = max(0, Int(playlist.totalDuration.rounded(.down)))
        let image = skin.playlistTimeImage(
            totalSeconds: wholeSeconds,
            isRemaining: false
        )
        return Group {
            if let image {
                Image(nsImage: image).interpolation(.none)
            } else {
                Color.clear
            }
        }
            // Exact original placement: (width - 86, height - 15), 32×6 px.
            .frame(width: 32, height: 6, alignment: .leading)
            .position(x: layout.width - 70, y: layout.height - 12)
    }

    private func formattedTime(_ seconds: TimeInterval) -> String {
        let value = max(0, Int(seconds.rounded(.down)))
        return String(format: "%02d:%02d", min(99, value / 60), value % 60)
    }

    private func formattedLongTime(_ seconds: TimeInterval) -> String {
        let value = max(0, Int(seconds.rounded(.down)))
        return String(format: "%02d:%02d:%02d", value / 3600, (value / 60) % 60, value % 60)
    }

}

/// Observes only the entry represented by this row. Metadata completion can
/// therefore reveal title and duration one file at a time without rebuilding
/// the complete LazyVStack or waiting for another playlist-level mutation.
private struct PlaylistEntryContent: View {
    @ObservedObject var entry: PlaylistEntry
    let rowLabel: String
    let entryHeight: CGFloat
    let font: Font
    let foregroundColor: Color
    let backgroundColor: Color
    let cueTagTextColor: Color
    let cueTagFont: Font
    let showsRating: Bool
    let ratingFont: Font

    var body: some View {
        let durationText = entry.url.isFileURL
            ? entry.duration.map(Self.formattedTime) ?? "--:--"
            : "◉"
        HStack(alignment: .center, spacing: 3) {
            if entry.isCue {
                Text(verbatim: "\(rowLabel).").fixedSize()
                Text("CUE")
                    .font(cueTagFont)
                    .foregroundColor(cueTagTextColor)
                    .padding(.horizontal, 1)
                    .background(RoundedRectangle(cornerRadius: 1).fill(foregroundColor))
                    .fixedSize()
                Text(verbatim: entry.title).lineLimit(1)
            } else {
                Text(verbatim: "\(rowLabel). \(entry.title)").lineLimit(1)
            }
            Spacer(minLength: 2)
            if showsRating, entry.rating > 0 {
                Text(String(repeating: "★", count: TrackRating.stars(for: entry.rating)))
                    .font(ratingFont)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minHeight: entryHeight, alignment: .center)
                    .offset(y: -1)
            }
            Text(verbatim: durationText)
        }
        .font(font)
        .foregroundColor(foregroundColor)
        .padding(.horizontal, 2)
        .frame(maxWidth: .infinity, minHeight: entryHeight, alignment: .leading)
        .background(backgroundColor)
        .contentShape(Rectangle())
    }

    private static func formattedTime(_ seconds: TimeInterval) -> String {
        let value = max(0, Int(seconds.rounded(.down)))
        return String(format: "%02d:%02d", min(99, value / 60), value % 60)
    }
}

private struct PlaylistScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// SwiftUI's geometry preference does not consistently update for every
/// AppKit-backed scroll gesture. Observe the enclosing NSScrollView's clip
/// view instead, so metadata prioritization always receives the actual first
/// visible row.
private struct PlaylistViewportObserver: NSViewRepresentable {
    let onOffsetChanged: (CGFloat) -> Void

    func makeNSView(context: Context) -> PlaylistViewportObserverNSView {
        let view = PlaylistViewportObserverNSView()
        view.onOffsetChanged = onOffsetChanged
        return view
    }

    func updateNSView(_ nsView: PlaylistViewportObserverNSView, context: Context) {
        nsView.onOffsetChanged = onOffsetChanged
        nsView.startObservingScrollView()
    }

    static func dismantleNSView(_ nsView: PlaylistViewportObserverNSView, coordinator: ()) {
        nsView.stopObservingScrollView()
    }
}

private final class PlaylistViewportObserverNSView: NSView {
    var onOffsetChanged: ((CGFloat) -> Void)?

    private weak var observedScrollView: NSScrollView?
    private var boundsObserver: NSObjectProtocol?

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        startObservingScrollView()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        DispatchQueue.main.async { [weak self] in self?.startObservingScrollView() }
    }

    func startObservingScrollView() {
        guard let scrollView = enclosingScrollView() else { return }
        guard observedScrollView !== scrollView else {
            publishOffset()
            return
        }

        stopObservingScrollView()
        observedScrollView = scrollView
        let clipView = scrollView.contentView
        clipView.postsBoundsChangedNotifications = true
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            self?.publishOffset()
        }
        publishOffset()
    }

    func stopObservingScrollView() {
        if let boundsObserver {
            NotificationCenter.default.removeObserver(boundsObserver)
            self.boundsObserver = nil
        }
        observedScrollView = nil
    }

    private func enclosingScrollView() -> NSScrollView? {
        var view = superview
        while let candidate = view {
            if let scrollView = candidate as? NSScrollView { return scrollView }
            view = candidate.superview
        }
        return nil
    }

    private func publishOffset() {
        guard let scrollView = observedScrollView,
              let documentView = scrollView.documentView else { return }
        let clipBounds = scrollView.contentView.bounds
        let offset = documentView.isFlipped
            ? clipBounds.minY
            : documentView.bounds.maxY - clipBounds.maxY
        onOffsetChanged?(max(0, offset))
    }

    deinit { stopObservingScrollView() }
}

/// Receives a drop in the unoccupied part of the playlist, including an empty
/// playlist and the area below the final row.
private struct PlaylistDropBackground: NSViewRepresentable {
    let manager: PlaylistManager
    let playlist: PlaylistModel
    let entryHeight: CGFloat
    @Binding var insertionIndex: Int?

    func makeNSView(context: Context) -> PlaylistDropTargetNSView {
        let view = PlaylistDropTargetNSView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ nsView: PlaylistDropTargetNSView, context: Context) {
        nsView.manager = manager
        nsView.playlist = playlist
        nsView.insertionIndex = { insertionIndex = $0 }
        nsView.indexForLocation = { location, bounds in
            guard entryHeight > 0 else { return 0 }
            // AppKit coordinates start at the bottom, unlike the SwiftUI list.
            let fromTop = max(0, bounds.height - location.y)
            let row = Int(fromTop / entryHeight)
            return min(playlist.entries.count, max(0, row))
        }
    }
}

/// The playlist lives in a borderless AppKit window. Its rows own both the
/// mouse gesture and the drop target so the complete transfer stays inside
/// AppKit instead of crossing SwiftUI's unreliable drag bridge here.
private struct PlaylistRowInteractionArea: NSViewRepresentable {
    let manager: PlaylistManager
    let playlist: PlaylistModel
    let entry: PlaylistEntry
    let index: Int
    @Binding var insertionIndex: Int?

    func makeNSView(context: Context) -> PlaylistRowInteractionNSView {
        let view = PlaylistRowInteractionNSView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ nsView: PlaylistRowInteractionNSView, context: Context) {
        nsView.manager = manager
        nsView.playlist = playlist
        nsView.entry = entry
        nsView.insertionIndex = { insertionIndex = $0 }
        nsView.indexForLocation = { location, bounds in
            // AppKit's y axis points upward: upper half is before this row,
            // lower half is after it.
            index + (location.y < bounds.height / 2 ? 1 : 0)
        }
    }
}

private class PlaylistDropTargetNSView: NSView {
    weak var manager: PlaylistManager?
    weak var playlist: PlaylistModel?
    var insertionIndex: ((Int?) -> Void)?
    var indexForLocation: ((NSPoint, NSRect) -> Int)?

    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([
            NSPasteboard.PasteboardType(PlaylistDragTransfer.typeIdentifier),
            .fileURL
        ])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes([
            NSPasteboard.PasteboardType(PlaylistDragTransfer.typeIdentifier),
            .fileURL
        ])
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let operation = dropOperation(for: sender)
        guard operation != [] else {
            insertionIndex?(nil)
            return []
        }
        insertionIndex?(dropIndex(for: sender))
        return operation
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        insertionIndex?(nil)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { insertionIndex?(nil) }
        guard let manager, let playlist, playlist.sortingProgress == nil else { return false }
        let pasteboard = sender.draggingPasteboard
        let index = dropIndex(for: sender)
        if let data = pasteboard.data(forType: NSPasteboard.PasteboardType(PlaylistDragTransfer.typeIdentifier)),
           let payload = try? JSONDecoder().decode(PlaylistDragPayload.self, from: data) {
            return manager.moveDraggedEntries(payload, to: playlist, at: index)
        }
        let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
        guard !urls.isEmpty else { return false }
        let audioURLs = urls.filter { PlaylistManager.supportedExtensions.contains($0.pathExtension.lowercased()) }
        manager.addFiles(audioURLs, to: playlist, at: index)
        let nextIndex = index + audioURLs.count
        for url in urls where !audioURLs.contains(url) {
            if ["m3u", "m3u8"].contains(url.pathExtension.lowercased()) {
                AppDelegate.shared?.openPlaylistURL(url)
                continue
            }
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                manager.addFolder(url, to: playlist, at: nextIndex)
            }
        }
        return true
    }

    private func dropOperation(for sender: NSDraggingInfo) -> NSDragOperation {
        guard let playlist, playlist.sortingProgress == nil else { return [] }
        let pasteboard = sender.draggingPasteboard
        if let data = pasteboard.data(forType: NSPasteboard.PasteboardType(PlaylistDragTransfer.typeIdentifier)),
           let payload = try? JSONDecoder().decode(PlaylistDragPayload.self, from: data) {
            return payload.entryIDs.isEmpty ? [] : .move
        }
        // Dropping from Finder only creates playlist entries; it must never
        // ask Finder to remove or relocate the original filesystem objects.
        return pasteboard.availableType(from: [.fileURL]) != nil ? .copy : []
    }

    private func dropIndex(for sender: NSDraggingInfo) -> Int {
        let point = convert(sender.draggingLocation, from: nil)
        return indexForLocation?(point, bounds) ?? 0
    }
}

private final class PlaylistRowInteractionNSView: PlaylistDropTargetNSView, NSDraggingSource {
    weak var entry: PlaylistEntry?

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let manager, let playlist, let entry else { return nil }
        // A context click on an unselected row establishes that row as the
        // selection. Clicking an already selected row preserves a multi-
        // selection for Remove/Crop/Rate operations.
        if !playlist.selectedIDs.contains(entry.id) {
            manager.selectEntry(entry, in: playlist, extending: false, toggling: false)
            AppDelegate.shared?.selectInfoTarget(entry)
        }
        let target = PlaylistContextMenuTarget(manager: manager, playlist: playlist, entry: entry)
        let menu = NSMenu()
        menu.addItem(contextItem("Play item", action: #selector(PlaylistContextMenuTarget.playItem(_:)), target: target))
        menu.addItem(contextItem("Remove item(s)", action: #selector(PlaylistContextMenuTarget.removeItems(_:)), target: target))
        menu.addItem(contextItem("Crop files", action: #selector(PlaylistContextMenuTarget.cropFiles(_:)), target: target))
        menu.addItem(.separator())
        let edit = contextItem("Edit metadata", action: #selector(PlaylistContextMenuTarget.editMetadata(_:)), target: target)
        edit.keyEquivalent = "e"
        edit.keyEquivalentModifierMask = [.shift]
        edit.isEnabled = hasExactlyOneSelectedEntry(in: playlist)
            && playlist.selectedIDs.contains(entry.id)
            && entry.url.isFileURL
            && !entry.url.path.isEmpty
        menu.addItem(edit)
        let viewInfo = contextItem("View file info", action: #selector(PlaylistContextMenuTarget.viewInfo(_:)), target: target)
        viewInfo.isEnabled = playlist.selectedIDs.count <= 1
            && AppDelegate.shared?.fileInfoTarget(for: playlist) != nil
        menu.addItem(viewInfo)

        let rate = NSMenuItem(title: "Rate items", action: nil, keyEquivalent: "")
        let rateMenu = NSMenu(title: "Rate items")
        PlaylistRatingMenu.titles.forEach {
            let item = contextItem($0, action: #selector(PlaylistContextMenuTarget.rateItems(_:)), target: target)
            if let shortcut = PlaylistRatingMenu.shortcut(for: $0) {
                item.keyEquivalent = shortcut.key
                item.keyEquivalentModifierMask = shortcut.modifiers
            }
            rateMenu.addItem(item)
        }
        rate.submenu = rateMenu
        let selectedEntries = playlist.entries.filter { playlist.selectedIDs.contains($0.id) }
        rate.isEnabled = !selectedEntries.isEmpty
            && selectedEntries.allSatisfy { $0.url.isFileURL && !$0.url.path.isEmpty }
        menu.addItem(rate)
        menu.addItem(.separator())
        let moveUp = contextItem("Move Up", action: #selector(PlaylistContextMenuTarget.moveUp(_:)), target: target)
        moveUp.keyEquivalent = PlaylistMenuShortcut.optionUp.keyEquivalent
        moveUp.keyEquivalentModifierMask = PlaylistMenuShortcut.optionUp.modifierFlags
        moveUp.isEnabled = manager.canMoveSelectedEntries(in: playlist, by: -1)
        menu.addItem(moveUp)
        let moveDown = contextItem("Move Down", action: #selector(PlaylistContextMenuTarget.moveDown(_:)), target: target)
        moveDown.keyEquivalent = PlaylistMenuShortcut.optionDown.keyEquivalent
        moveDown.keyEquivalentModifierMask = PlaylistMenuShortcut.optionDown.modifierFlags
        moveDown.isEnabled = manager.canMoveSelectedEntries(in: playlist, by: 1)
        menu.addItem(moveDown)
        let reveal = contextItem("Reveal in Finder", action: #selector(PlaylistContextMenuTarget.revealInFinder(_:)), target: target)
        reveal.isEnabled = entry.url.isFileURL && !entry.url.path.isEmpty
        menu.addItem(reveal)
        if playlist.sortingProgress != nil {
            menu.items.forEach { $0.isEnabled = false }
            rate.isEnabled = false
        }
        return menu
    }

    private func contextItem(_ title: String, action: Selector, target: PlaylistContextMenuTarget) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = target
        // Keep the short-lived target alive while the menu is being shown.
        item.representedObject = target
        return item
    }

    override func mouseDown(with event: NSEvent) {
        guard let manager, let playlist, let entry else { return }
        let modifiers = event.modifierFlags
        let retainsSelectionForDrag = event.clickCount == 1
            && modifiers.intersection([.shift, .command]).isEmpty
            && playlist.selectedIDs.contains(entry.id)
            && playlist.selectedIDs.count > 1
        if !retainsSelectionForDrag {
            manager.selectEntry(
                entry,
                in: playlist,
                extending: modifiers.contains(.shift),
                toggling: modifiers.contains(.command)
            )
        }
        AppDelegate.shared?.selectInfoTarget(entry)
        if event.clickCount == 2 {
            AppDelegate.shared?.playPlaylistEntryFromSelection(entry, in: playlist)
            return
        }

        guard let payload = manager.dragPayload(for: entry, in: playlist),
              let data = try? JSONEncoder().encode(payload),
              let window else { return }
        let start = event.locationInWindow
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp {
                if retainsSelectionForDrag {
                    manager.selectEntry(entry, in: playlist, extending: false, toggling: false)
                }
                return
            }
            let point = next.locationInWindow
            let distance = hypot(point.x - start.x, point.y - start.y)
            guard distance >= 3 else { continue }

            let pasteboardItem = NSPasteboardItem()
            pasteboardItem.setData(
                data,
                forType: NSPasteboard.PasteboardType(PlaylistDragTransfer.typeIdentifier)
            )
            let draggingItem = NSDraggingItem(pasteboardWriter: pasteboardItem)
            draggingItem.setDraggingFrame(
                NSRect(origin: bounds.origin, size: dragImageSize),
                contents: dragImage(trackCount: payload.entryIDs.count, sampleURL: entry.url)
            )
            beginDraggingSession(with: [draggingItem], event: event, source: self)
            return
        }
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    private var dragImageSize: NSSize { NSSize(width: 44, height: 44) }

    /// Mirrors Finder's visual language: a file icon with a circular count
    /// badge for a multi-item drag, rather than a playlist-specific label.
    private func dragImage(trackCount: Int, sampleURL: URL) -> NSImage {
        let size = dragImageSize
        let image = NSImage(size: size)
        image.lockFocus()
        let icon = NSWorkspace.shared.icon(forFile: sampleURL.path)
        icon.size = NSSize(width: 36, height: 36)
        icon.draw(in: NSRect(x: 1, y: 5, width: 36, height: 36))
        if trackCount > 1 {
            let badgeRect = NSRect(x: 25, y: 0, width: 19, height: 19)
            NSColor.controlAccentColor.setFill()
            NSBezierPath(ovalIn: badgeRect).fill()
            let text = String(trackCount)
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.boldSystemFont(ofSize: 10),
                .foregroundColor: NSColor.white
            ]
            let textSize = (text as NSString).size(withAttributes: attributes)
            (text as NSString).draw(
                at: NSPoint(x: badgeRect.midX - textSize.width / 2, y: badgeRect.midY - textSize.height / 2),
                withAttributes: attributes
            )
        }
        image.unlockFocus()
        return image
    }
}

private func hasExactlyOneSelectedEntry(in playlist: PlaylistModel) -> Bool {
    guard playlist.selectedIDs.count == 1,
          let selectedID = playlist.selectedIDs.first else { return false }
    return playlist.entries.contains { $0.id == selectedID }
}

private final class PlaylistContextMenuTarget: NSObject {
    let manager: PlaylistManager
    let playlist: PlaylistModel
    let entry: PlaylistEntry

    init(manager: PlaylistManager, playlist: PlaylistModel, entry: PlaylistEntry) {
        self.manager = manager; self.playlist = playlist; self.entry = entry
    }

    @objc func playItem(_ sender: NSMenuItem) {
        AppDelegate.shared?.playPlaylistEntryFromSelection(entry, in: playlist)
    }

    @objc func removeItems(_ sender: NSMenuItem) { manager.removeSelected(from: playlist) }
    @objc func cropFiles(_ sender: NSMenuItem) { manager.cropToSelection(playlist) }
    @objc func editMetadata(_ sender: NSMenuItem) {
        AppDelegate.shared?.showTagEditor(for: playlist, entry: entry)
    }
    @objc func viewInfo(_ sender: NSMenuItem) { AppDelegate.shared?.showFileInfo(for: playlist) }
    @objc func moveUp(_ sender: NSMenuItem) { manager.moveSelectedEntries(in: playlist, by: -1) }
    @objc func moveDown(_ sender: NSMenuItem) { manager.moveSelectedEntries(in: playlist, by: 1) }
    @objc func rateItems(_ sender: NSMenuItem) {
        let stars = PlaylistRatingMenu.titles.firstIndex(of: sender.title).map { 5 - $0 } ?? 0
        AppDelegate.shared?.setManualRating(stars: stars, for: playlist)
    }
    @objc func revealInFinder(_ sender: NSMenuItem) { AppDelegate.shared?.revealInFinder(url: entry.url) }
}

/// AppKit receives the original mouse-down event, which is required to open a
/// native popup menu. SwiftUI Button actions occur too late (on mouse-up).
private struct PlaylistMenuButtonDefinition {
    let index: Int
    let centerX: CGFloat
    let titles: [String]
    let shortcuts: [String: PlaylistMenuShortcut]
    let separatorsBefore: Set<String>
    let pressedImage: NSImage?

    init(index: Int,
         centerX: CGFloat,
         titles: [String],
         shortcuts: [String: PlaylistMenuShortcut] = [:],
         separatorsBefore: Set<String> = [],
         pressedImage: NSImage?) {
        self.index = index
        self.centerX = centerX
        self.titles = titles
        self.shortcuts = shortcuts
        self.separatorsBefore = separatorsBefore
        self.pressedImage = pressedImage
    }

    var hitRect: NSRect {
        NSRect(x: centerX - 11, y: 0, width: 22, height: 18)
    }
}

private struct PlaylistMenuHotspot: NSViewRepresentable {
    let buttons: [PlaylistMenuButtonDefinition]
    let playlist: PlaylistModel

    func makeNSView(context: Context) -> PlaylistMenuHotspotNSView {
        let view = PlaylistMenuHotspotNSView()
        view.buttons = buttons
        view.playlist = playlist
        return view
    }

    func updateNSView(_ nsView: PlaylistMenuHotspotNSView, context: Context) {
        nsView.buttons = buttons
        nsView.playlist = playlist
    }
}

private struct PlaylistMenuShortcut {
    let keyEquivalent: String
    let modifierFlags: NSEvent.ModifierFlags

    private static func menuKey(_ keyCode: Int) -> String {
        UnicodeScalar(keyCode).map(String.init) ?? ""
    }

    static let delete = Self(keyEquivalent: "\u{8}", modifierFlags: [])
    static let optionDelete = Self(keyEquivalent: "\u{8}", modifierFlags: [.option])
    static let optionUp = Self(keyEquivalent: menuKey(NSUpArrowFunctionKey), modifierFlags: [.option])
    static let optionDown = Self(keyEquivalent: menuKey(NSDownArrowFunctionKey), modifierFlags: [.option])
    static let commandA = Self(keyEquivalent: "a", modifierFlags: [.command])
    static let commandN = Self(keyEquivalent: "n", modifierFlags: [.command])
    static let commandO = Self(keyEquivalent: "o", modifierFlags: [.command])
    static let commandShiftS = Self(keyEquivalent: "s", modifierFlags: [.command, .shift])
    static let shiftE = Self(keyEquivalent: "e", modifierFlags: [.shift])
    static let commandOptionE = Self(keyEquivalent: "e", modifierFlags: [.command, .option])
}

private final class PlaylistMenuHotspotNSView: NSView {
    var buttons: [PlaylistMenuButtonDefinition] = [] { didSet { needsDisplay = true } }
    var playlist: PlaylistModel?
    private var pressedButtonIndex: Int? { didSet { needsDisplay = true } }
    private var pressGeneration = 0

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let pressedButtonIndex,
              let button = buttons.first(where: { $0.index == pressedButtonIndex }),
              let pressedImage = button.pressedImage else { return }
        pressedImage.draw(in: button.hitRect, from: .zero, operation: .copy, fraction: 1)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        buttons.contains(where: { $0.hitRect.contains(point) }) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let button = buttons.first(where: { $0.hitRect.contains(point) }),
              !button.titles.isEmpty else { return }

        pressGeneration += 1
        let generation = pressGeneration
        pressedButtonIndex = button.index
        displayIfNeeded()

        let menu = makeMenu(for: button)
        PopupMenuCoordinator.shared.present(menu, in: self, at: point) { [weak self] in
            guard let self, self.pressGeneration == generation else { return }
            self.pressedButtonIndex = nil
        }
    }

    private func makeMenu(for button: PlaylistMenuButtonDefinition) -> NSMenu {
        let menu = NSMenu()
        for title in button.titles {
            if button.separatorsBefore.contains(title) { menu.addItem(.separator()) }
            if title == "Select by rating" {
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                let submenu = NSMenu(title: title)
                for ratingTitle in PlaylistRatingMenu.titles {
                    let ratingItem = NSMenuItem(title: ratingTitle,
                                                action: #selector(selectRatingMenuItem(_:)),
                                                keyEquivalent: "")
                    ratingItem.target = self
                    if let index = PlaylistRatingMenu.titles.firstIndex(of: ratingTitle) {
                        ratingItem.representedObject = NSNumber(value: 5 - index)
                    }
                    submenu.addItem(ratingItem)
                }
                item.submenu = submenu
                item.target = self
                if playlist?.sortingProgress != nil { item.isEnabled = false }
                menu.addItem(item)
                continue
            }
            let shortcut = button.shortcuts[title]
            let item = NSMenuItem(
                title: title,
                action: #selector(selectMenuItem(_:)),
                keyEquivalent: shortcut?.keyEquivalent ?? ""
            )
            item.keyEquivalentModifierMask = shortcut?.modifierFlags ?? []
            item.target = self
            if title == "Automatic rating" {
                item.state = playlist?.automaticRatingEnabled == true ? .on : .off
            }
            if let playlist {
                if playlist.sortingProgress != nil {
                    item.isEnabled = false
                } else if title == "Move Selected Files to Trash…" {
                    item.isEnabled = !playlist.selectedIDs.isEmpty
                        && AppDelegate.shared?.isRemovingPlaylistFiles == false
                } else if title == "Automatic rating" {
                    if let appDelegate = AppDelegate.shared {
                        item.isEnabled = appDelegate.canUseAutomaticRating(for: playlist)
                    }
                } else if title == "File Info" {
                    if let appDelegate = AppDelegate.shared {
                        item.isEnabled = appDelegate.fileInfoTarget(for: playlist) != nil
                    }
                } else if title == "Edit metadata" {
                    let selectedEntry = playlist.entries.first { playlist.selectedIDs.contains($0.id) }
                    item.isEnabled = hasExactlyOneSelectedEntry(in: playlist)
                        && selectedEntry?.url.isFileURL == true
                        && selectedEntry?.url.path.isEmpty == false
                } else if title == "Reveal in Finder" {
                    if let appDelegate = AppDelegate.shared {
                        item.isEnabled = appDelegate.revealInFinderTarget(for: playlist) != nil
                    }
                } else if title == "Rebuild titles on selection" {
                    if let appDelegate = AppDelegate.shared {
                        item.isEnabled = appDelegate.canRebuildTitles(for: playlist)
                    }
                } else if let option = PlaylistManager.SortOption(menuTitle: title) {
                    if let appDelegate = AppDelegate.shared {
                        item.isEnabled = appDelegate.canSort(playlist, by: option)
                    }
                }
            }
            menu.addItem(item)
        }
        return menu
    }

    @objc private func selectRatingMenuItem(_ sender: NSMenuItem) {
        guard let playlist,
              let value = sender.representedObject as? NSNumber else { return }
        AppDelegate.shared?.selectPlaylistEntriesByRating(value.intValue, in: playlist)
    }

    @objc private func selectMenuItem(_ sender: NSMenuItem) {
        switch sender.title {
        case "Add Files…": AppDelegate.shared?.addFilesToActivePlaylist()
        case "Add URL…": AppDelegate.shared?.addURLToActivePlaylist()
        case "Automatic rating":
            if let playlist { AppDelegate.shared?.toggleAutomaticRating(for: playlist) }
        case "Add Folder…": AppDelegate.shared?.addFolderToActivePlaylist()
        case "Remove Selected": AppDelegate.shared?.removeSelectedFromActivePlaylist()
        case "Move Selected Files to Trash…":
            if let playlist { AppDelegate.shared?.moveSelectedFilesToTrash(in: playlist) }
        case "Remove with Error": AppDelegate.shared?.removePlaybackErrorEntriesFromActivePlaylist()
        case "Clear Playlist": AppDelegate.shared?.clearActivePlaylist()
        case "Crop": AppDelegate.shared?.cropActivePlaylist()
        case "Select All": AppDelegate.shared?.selectAllInActivePlaylist()
        case "Select None": AppDelegate.shared?.selectNoneInActivePlaylist()
        case "Invert Selection": AppDelegate.shared?.invertSelectionInActivePlaylist()
        case "File Info":
            if let playlist { AppDelegate.shared?.showFileInfo(for: playlist) }
        case "Edit metadata":
            if let playlist,
               hasExactlyOneSelectedEntry(in: playlist),
               let entry = playlist.entries.first(where: { playlist.selectedIDs.contains($0.id) }) {
                AppDelegate.shared?.showTagEditor(for: playlist, entry: entry)
            }
        case "Reveal in Finder":
            if let playlist { AppDelegate.shared?.revealInFinder(for: playlist) }
        case "Rebuild titles on selection":
            if let playlist { AppDelegate.shared?.rebuildTitles(for: playlist) }
        case "New Playlist": AppDelegate.shared?.newPlaylist(nil)
        case "Load Playlist…": AppDelegate.shared?.openDocument(nil)
        case "Save Playlist As…": AppDelegate.shared?.savePlaylistAs(nil)
        case "Rename Playlist": AppDelegate.shared?.renameActivePlaylist()
        default:
            if let option = PlaylistManager.SortOption(menuTitle: sender.title),
               let playlist {
                AppDelegate.shared?.sort(playlist, by: option)
            }
        }
    }
}

private struct PlaylistTransportHotspot: NSViewRepresentable {
    let index: Int

    func makeNSView(context: Context) -> PlaylistTransportHotspotNSView {
        let view = PlaylistTransportHotspotNSView()
        view.index = index
        return view
    }

    func updateNSView(_ nsView: PlaylistTransportHotspotNSView, context: Context) {
        nsView.index = index
    }
}

private final class PlaylistTransportHotspotNSView: NSView {
    var index = 0
    private var isPressed = false { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard isPressed else { return }
        // Classic PLEDIT has no separate pressed frames for these 7 px controls.
        // A recessed overlay preserves the skin artwork while the mouse is held.
        NSColor.black.withAlphaComponent(0.48).setFill()
        NSBezierPath(rect: bounds).fill()
        NSColor.white.withAlphaComponent(0.20).setStroke()
        let edge = NSBezierPath()
        edge.move(to: NSPoint(x: 0.5, y: 0.5))
        edge.line(to: NSPoint(x: bounds.width - 0.5, y: 0.5))
        edge.stroke()
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        displayIfNeeded()
        var activate = false
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp {
                activate = bounds.contains(convert(next.locationInWindow, from: nil))
                break
            }
        }
        isPressed = false
        if activate { AppDelegate.shared?.playlistTransportAction(index) }
    }
}

private struct PlaylistDragArea: NSViewRepresentable {
    let cursor: NSCursor?
    let onEnded: () -> Void
    let onDoubleClick: () -> Void
    func makeNSView(context: Context) -> PlaylistDragNSView {
        let view = PlaylistDragNSView()
        view.dragCursor = cursor
        view.onEnded = onEnded; view.onDoubleClick = onDoubleClick
        return view
    }
    func updateNSView(_ nsView: PlaylistDragNSView, context: Context) {
        nsView.dragCursor = cursor
        nsView.onEnded = onEnded; nsView.onDoubleClick = onDoubleClick
        nsView.refreshCursorIfInside()
        nsView.window?.invalidateCursorRects(for: nsView)
    }
}

/// Shows an explicit wait cursor while a newly opened playlist is still being
/// parsed on the background queue.  It covers only an empty list, where there
/// are no rows to interact with, so AppKit can reliably own the cursor rect.
private struct PlaylistLoadingCursorArea: NSViewRepresentable {
    let isLoading: Bool

    func makeNSView(context: Context) -> PlaylistLoadingCursorNSView {
        let view = PlaylistLoadingCursorNSView()
        view.isLoading = isLoading
        return view
    }

    func updateNSView(_ nsView: PlaylistLoadingCursorNSView, context: Context) {
        guard nsView.isLoading != isLoading else { return }
        nsView.isLoading = isLoading
        nsView.window?.invalidateCursorRects(for: nsView)
    }
}

private final class PlaylistLoadingCursorNSView: NSView {
    var isLoading = false
    private var trackingArea: NSTrackingArea?

    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateTrackingAreas()
        window?.invalidateCursorRects(for: self)
    }

    override func updateTrackingAreas() {
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func draw(_ dirtyRect: NSRect) {
        // Explicitly transparent: SwiftUI otherwise composites a bare NSView
        // as an opaque black rectangle in this layered window.
        NSGraphicsContext.current?.compositingOperation = .copy
        NSColor.clear.setFill()
        dirtyRect.fill()
        NSGraphicsContext.current?.compositingOperation = .sourceOver
    }

    override func resetCursorRects() {
        guard isLoading else { return }
        addCursorRect(bounds, cursor: SkinCursors.wait)
    }

    override func cursorUpdate(with event: NSEvent) {
        guard AppDelegate.shared?.isSkinCursorHandlingEnabled != false else { return }
        if isLoading { SkinCursors.wait.set() }
        else { NSCursor.arrow.set() }
    }

    override func mouseEntered(with event: NSEvent) {
        guard AppDelegate.shared?.isSkinCursorHandlingEnabled != false else { return }
        if isLoading { SkinCursors.wait.set() }
    }

    override func mouseExited(with event: NSEvent) {
        guard AppDelegate.shared?.isSkinCursorHandlingEnabled != false else { return }
        NSCursor.arrow.set()
    }

}

private final class PlaylistDragNSView: SkinnedTitleDragNSView {
    var onEnded: (() -> Void)?
    var onDoubleClick: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }
        guard let window else { return }
        let origin = window.frame.origin
        let start = NSEvent.mouseLocation
        while let event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if event.type == .leftMouseUp { break }
            let point = NSEvent.mouseLocation
            window.setFrameOrigin(NSPoint(x: origin.x + point.x - start.x, y: origin.y + point.y - start.y))
            AppDelegate.shared?.magnetWindowWhileDragging(window)
        }
        onEnded?()
    }
}

private struct PlaylistResizeArea: NSViewRepresentable {
    let cursor: NSCursor?
    let onResize: (CGFloat, CGFloat) -> Void
    func makeNSView(context: Context) -> PlaylistResizeNSView {
        let view = PlaylistResizeNSView()
        view.resizeCursor = cursor
        view.onResize = onResize
        return view
    }
    func updateNSView(_ nsView: PlaylistResizeNSView, context: Context) {
        nsView.resizeCursor = cursor
        nsView.onResize = onResize
        nsView.window?.invalidateCursorRects(for: nsView)
    }
}

private final class PlaylistResizeNSView: NSView {
    var resizeCursor: NSCursor?
    var onResize: ((CGFloat, CGFloat) -> Void)?
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: resizeCursor ?? SkinCursors.resizeNorthwestSoutheast)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let initialFrame = window.frame
        let start = NSEvent.mouseLocation
        while let event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if event.type == .leftMouseUp { break }
            let point = NSEvent.mouseLocation
            let scale = CGFloat(AppDelegate.shared?.currentInterfaceScale ?? 1)
            let logicalWidth = (initialFrame.width + point.x - start.x) / scale
            // AppKit grows a bottom-right drag downward by lowering the origin.
            let logicalHeight = (initialFrame.height - (point.y - start.y)) / scale
            onResize?(logicalWidth, logicalHeight)
        }
    }
}

/// The compact Playlist Editor has a dedicated horizontal-only resize grip at
/// x = width−29…width−20. Classic skins may supply `PWSIZE.CUR` for it.
private struct PlaylistWindowShadeResizeArea: NSViewRepresentable {
    let cursor: NSCursor
    let onResize: (CGFloat) -> Void

    func makeNSView(context: Context) -> PlaylistWindowShadeResizeNSView {
        let view = PlaylistWindowShadeResizeNSView()
        view.resizeCursor = cursor
        view.onResize = onResize
        return view
    }

    func updateNSView(_ nsView: PlaylistWindowShadeResizeNSView, context: Context) {
        nsView.resizeCursor = cursor
        nsView.onResize = onResize
        nsView.window?.invalidateCursorRects(for: nsView)
    }
}

private final class PlaylistWindowShadeResizeNSView: NSView {
    var resizeCursor: NSCursor = .resizeLeftRight
    var onResize: ((CGFloat) -> Void)?

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: resizeCursor)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let initialFrame = window.frame
        let start = NSEvent.mouseLocation
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp { break }
            let point = NSEvent.mouseLocation
            let scale = CGFloat(AppDelegate.shared?.currentInterfaceScale ?? 1)
            let logicalWidth = (initialFrame.width + point.x - start.x) / scale
            onResize?(logicalWidth)
        }
    }
}

private struct EqualizerPresetMenuHotspot: NSViewRepresentable {
    let isPressed: Binding<Bool>
    let makeMenu: () -> NSMenu

    func makeNSView(context: Context) -> EqualizerPresetMenuHotspotNSView {
        let view = EqualizerPresetMenuHotspotNSView()
        view.onPressed = { isPressed in self.isPressed.wrappedValue = isPressed }
        view.makeMenu = makeMenu
        return view
    }

    func updateNSView(_ nsView: EqualizerPresetMenuHotspotNSView, context: Context) {
        nsView.onPressed = { isPressed in self.isPressed.wrappedValue = isPressed }
        nsView.makeMenu = makeMenu
    }
}

private final class EqualizerPresetMenuHotspotNSView: NSView {
    var onPressed: ((Bool) -> Void)?
    var makeMenu: (() -> NSMenu)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        onPressed?(true)
        guard let makeMenu else {
            onPressed?(false)
            return
        }
        let menu = makeMenu()
        let location = convert(event.locationInWindow, from: nil)
        PopupMenuCoordinator.shared.present(menu, in: self, at: location) { [weak self] in
            self?.onPressed?(false)
        }
    }
}

private struct EqualizerView: View {
    @ObservedObject private var skin = WinampSkinStore.shared
    @ObservedObject var interfaceScale: InterfaceScale
    @ObservedObject var focus: EqualizerFocusState
    @ObservedObject var shade: EqualizerShadeState
    @ObservedObject var playback: PlaybackController
    @ObservedObject var equalizer: EqualizerController
    @State private var activeSlider: Int?
    @State private var pressedEqualizerButton: Int?
    @State private var isPresetPressed = false

    var body: some View {
        Group {
            if shade.isEnabled {
                ZStack {
                    equalizerTitleBar(windowShade: true)
                    equalizerWindowShadeVolume
                    equalizerWindowShadeBalance
                }
                .frame(width: 275, height: 14)
            } else {
                ZStack(alignment: .topLeading) {
                    if let image = skin.equalizerBaseImage() {
                        Image(nsImage: image).interpolation(.none)
                    } else {
                        Color.black
                    }
                    equalizerTitleBar(windowShade: false)
                    equalizerGraph
                    equalizerToggleButtons
                    presetButton
                    quickButton(y: 37, value: 0)
                    quickButton(y: 69, value: 0.5)
                    quickButton(y: 96, value: 1)
                    equalizerSlider(index: 0, x: 21, db: equalizer.preamp)
                    ForEach(0..<10, id: \.self) { index in
                        equalizerSlider(index: index + 1, x: 78 + CGFloat(index * 18), db: equalizer.bands[index])
                    }
                }
                .frame(width: 275, height: 116)
            }
        }
        .scaleEffect(CGFloat(interfaceScale.factor), anchor: .topLeading)
        .frame(width: 275 * CGFloat(interfaceScale.factor), height: (shade.isEnabled ? 14 : 116) * CGFloat(interfaceScale.factor), alignment: .topLeading)
    }

    private func equalizerTitleBar(windowShade: Bool) -> some View {
        ZStack {
            if let title = windowShade
                ? skin.equalizerWindowShadeTitleImage(isActive: focus.isKey)
                : skin.equalizerTitleBarImage(isActive: focus.isKey) {
                Image(nsImage: title).interpolation(.none)
            }
            EqualizerDragArea(cursor: skin.cursor(named: "EQTITLE.CUR"))
                .frame(width: 245, height: 14).position(x: 126.5, y: 7)
            equalizerTitleButton(.windowShade, x: 257.5, windowShade: windowShade) { AppDelegate.shared?.toggleEqualizerWindowShade(nil) }
            equalizerTitleButton(.close, x: 268.5, windowShade: windowShade) { AppDelegate.shared?.hideEqualizer(nil) }
        }
        .frame(width: 275, height: 14)
        .position(x: 137.5, y: 7)
    }

    private func equalizerTitleButton(
        _ control: WinampSkinStore.EqualizerTitleControl,
        x: CGFloat,
        windowShade: Bool,
        action: @escaping () -> Void
    ) -> some View {
        SkinTitleControlHotspot(
            normalImage: skin.equalizerTitleControlImage(control, windowShade: windowShade, pressed: false),
            pressedImage: skin.equalizerTitleControlImage(control, windowShade: windowShade, pressed: true),
            action: action
        )
            .frame(width: 9, height: 9)
            .position(x: x, y: 7.5)
    }

    private var equalizerWindowShadeVolume: some View {
        ZStack {
            if let image = skin.equalizerWindowShadeThumb(isVolume: true, value: playback.volume) {
                Image(nsImage: image).interpolation(.none)
                    .position(x: 1.5 + CGFloat(playback.volume) * 94, y: 4.5)
            }
            Color.clear
                .frame(width: 101, height: 9)
                .contentShape(Rectangle())
                .highPriorityGesture(DragGesture(minimumDistance: 0)
                    .onChanged { value in playback.volume = min(1, max(0, Double(value.location.x / 96))) }
                    .onEnded { value in playback.volume = min(1, max(0, Double(value.location.x / 96))) })
        }
        .frame(width: 101, height: 9)
        .position(x: 111.5, y: 7.5)
    }

    private var equalizerWindowShadeBalance: some View {
        ZStack {
            let normalized = (playback.balance + 1) / 2
            if let image = skin.equalizerWindowShadeThumb(isVolume: false, value: normalized) {
                Image(nsImage: image).interpolation(.none)
                    .position(x: 2.5 + CGFloat(normalized) * 39, y: 4.5)
            }
            Color.clear
                .frame(width: 43, height: 9)
                .contentShape(Rectangle())
                .highPriorityGesture(DragGesture(minimumDistance: 0)
                    .onChanged { value in setWindowShadeBalance(value.location.x) }
                    .onEnded { value in setWindowShadeBalance(value.location.x) })
        }
        .frame(width: 43, height: 9)
        .position(x: 184.5, y: 7.5)
    }

    private func setWindowShadeBalance(_ location: CGFloat) {
        let balance = min(1, max(-1, Double(location / 42) * 2 - 1))
        playback.balance = abs(balance) <= 0.12 ? 0 : balance
    }

    private var equalizerGraph: some View {
        ZStack {
            EqualizerCurveShape(values: equalizer.bands.map(normalized))
                .stroke(Color(red: 1, green: 0.72, blue: 0.12), lineWidth: 1)
            Path { path in
                let y = (1 - CGFloat(normalized(equalizer.preamp))) * 18 + 0.5
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: 113, y: y))
            }
            .stroke(Color(red: 0.95, green: 0.92, blue: 0.35), lineWidth: 1)
        }
        .frame(width: 113, height: 19)
        .clipped()
        .position(x: 142.5, y: 26.5)
    }

    private var equalizerToggleButtons: some View {
        Group {
            if let image = skin.equalizerOnAutoImage(
                on: equalizer.isEnabled,
                auto: equalizer.isAdaptiveEnabled,
                onPressed: pressedEqualizerButton == 0,
                autoPressed: pressedEqualizerButton == 1
            ) {
                Image(nsImage: image).interpolation(.none)
            } else {
                Color.clear
            }
        }
        .frame(width: 58, height: 12)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { value in
                pressedEqualizerButton = value.location.x < 25 ? 0 : 1
            }
            .onEnded { value in
                let pressed = pressedEqualizerButton
                pressedEqualizerButton = nil
                guard pressed == (value.location.x < 25 ? 0 : 1) else { return }
                if pressed == 0 { equalizer.isEnabled.toggle() }
                else {
                    equalizer.isAdaptiveEnabled.toggle()
                    if !equalizer.isAdaptiveEnabled { equalizer.disableAdaptiveCorrection() }
                }
            })
        .position(x: 43, y: 24)
    }

    private var presetButton: some View {
        ZStack {
            if let image = skin.equalizerPresetsImage(pressed: isPresetPressed) {
                Image(nsImage: image).interpolation(.none)
            } else {
                Color.clear
            }
            EqualizerPresetMenuHotspot(isPressed: $isPresetPressed, makeMenu: makePresetMenu)
        }
        .frame(width: 44, height: 12)
        .contentShape(Rectangle())
        .position(x: 239, y: 24)
    }

    private func quickButton(y: CGFloat, value: Double) -> some View {
        Button(action: { equalizer.setAllBands((value - 0.5) * 40) }) { Color.clear.frame(width: 25, height: 10) }
            .buttonStyle(PlainButtonStyle())
            .position(x: 54.5, y: y)
    }

    private func equalizerSlider(index: Int, x: CGFloat, db: Double) -> some View {
        Group {
            if let image = skin.equalizerSliderImage(
                position: Int((normalized(db) * 63).rounded()),
                pressed: activeSlider == index
            ) {
                Image(nsImage: image).interpolation(.none)
            } else {
                Color.clear
            }
        }
            .frame(width: 14, height: 63)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { gesture in
                    activeSlider = index
                    let newDB = (1 - Double(gesture.location.y / 63)) * 40 - 20
                    if index == 0 { equalizer.setPreamp(newDB) }
                    else { equalizer.setBand(index - 1, db: newDB) }
                }
                .onEnded { _ in activeSlider = nil })
            .position(x: x + 7, y: 69.5)
    }

    private func normalized(_ db: Double) -> Double { min(1, max(0, (db + 20) / 40)) }

    private func makePresetMenu() -> NSMenu {
        let menu = NSMenu()
        var factoryPresets = EqualizerController.factoryPresets
        if let flatIndex = factoryPresets.firstIndex(where: { $0.name == "Flat" }) {
            let flat = factoryPresets.remove(at: flatIndex)
            factoryPresets.insert(flat, at: 0)
        }
        for preset in factoryPresets {
            let item = NSMenuItem(title: preset.name, action: #selector(EqualizerPresetMenuTarget.loadPreset(_:)), keyEquivalent: "")
            item.target = EqualizerPresetMenuTarget.shared
            item.representedObject = PresetSelection(equalizer: equalizer, preset: preset)
            item.state = preset.name == equalizer.selectedPresetName ? .on : .off
            menu.addItem(item)
        }
        if !equalizer.userPresets.isEmpty {
            menu.addItem(.separator())
            for preset in equalizer.userPresets {
                let item = NSMenuItem(title: "User: \(preset.name)", action: #selector(EqualizerPresetMenuTarget.loadPreset(_:)), keyEquivalent: "")
                item.target = EqualizerPresetMenuTarget.shared
                item.representedObject = PresetSelection(equalizer: equalizer, preset: preset)
                menu.addItem(item)
            }
        }
        menu.addItem(.separator())
        let save = NSMenuItem(title: "Save current preset…", action: #selector(EqualizerPresetMenuTarget.savePreset(_:)), keyEquivalent: "")
        save.target = EqualizerPresetMenuTarget.shared
        save.representedObject = equalizer
        menu.addItem(save)
        if !equalizer.userPresets.isEmpty {
            let deleteMenu = NSMenu(title: "Delete user preset")
            for preset in equalizer.userPresets {
                let item = NSMenuItem(title: preset.name, action: #selector(EqualizerPresetMenuTarget.deletePreset(_:)), keyEquivalent: "")
                item.target = EqualizerPresetMenuTarget.shared
                item.representedObject = PresetSelection(equalizer: equalizer, preset: preset)
                deleteMenu.addItem(item)
            }
            let delete = NSMenuItem(title: "Delete user preset", action: nil, keyEquivalent: "")
            delete.submenu = deleteMenu
            menu.addItem(delete)
        }
        let reset = NSMenuItem(title: "Reset", action: #selector(EqualizerPresetMenuTarget.reset(_:)), keyEquivalent: "")
        reset.target = EqualizerPresetMenuTarget.shared
        reset.representedObject = equalizer
        menu.addItem(reset)
        return menu
    }
}

private final class PresetSelection: NSObject {
    let equalizer: EqualizerController
    let preset: EqualizerPreset
    init(equalizer: EqualizerController, preset: EqualizerPreset) { self.equalizer = equalizer; self.preset = preset }
}

private final class EqualizerPresetMenuTarget: NSObject {
    static let shared = EqualizerPresetMenuTarget()
    @objc func loadPreset(_ sender: NSMenuItem) { (sender.representedObject as? PresetSelection).map { $0.equalizer.load($0.preset) } }
    @objc func reset(_ sender: NSMenuItem) { (sender.representedObject as? EqualizerController)?.reset() }
    @objc func deletePreset(_ sender: NSMenuItem) {
        guard let selection = sender.representedObject as? PresetSelection else { return }
        selection.equalizer.deleteUserPreset(named: selection.preset.name)
    }
    @objc func savePreset(_ sender: NSMenuItem) {
        guard let equalizer = sender.representedObject as? EqualizerController else { return }
        let alert = NSAlert()
        alert.messageText = "Save equalizer preset"
        alert.informativeText = "The preset stores Preamp and all 10 EQ bands."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: equalizer.selectedPresetName)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        if alert.runModal() == .alertFirstButtonReturn { equalizer.saveCurrentPreset(named: field.stringValue) }
    }
}

private struct EqualizerDragArea: NSViewRepresentable {
    let cursor: NSCursor?
    func makeNSView(context: Context) -> EqualizerDragNSView {
        let view = EqualizerDragNSView()
        view.dragCursor = cursor
        return view
    }
    func updateNSView(_ nsView: EqualizerDragNSView, context: Context) {
        nsView.dragCursor = cursor
        nsView.refreshCursorIfInside()
        nsView.window?.invalidateCursorRects(for: nsView)
    }
}

private struct EqualizerTitleButtonStyle: ButtonStyle {
    let normalImage: NSImage?
    let pressedImage: NSImage?

    func makeBody(configuration: Configuration) -> some View {
        Group {
            if let image = configuration.isPressed ? pressedImage : normalImage {
                Image(nsImage: image).interpolation(.none)
            } else {
                Color.clear
            }
        }
        .frame(width: 9, height: 9)
        .contentShape(Rectangle())
    }
}

private final class EqualizerDragNSView: SkinnedTitleDragNSView {

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            AppDelegate.shared?.toggleEqualizerWindowShade(nil)
            return
        }
        guard let window else { return }
        let origin = window.frame.origin
        let start = NSEvent.mouseLocation
        while let event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if event.type == .leftMouseUp { break }
            let point = NSEvent.mouseLocation
            window.setFrameOrigin(NSPoint(x: origin.x + point.x - start.x, y: origin.y + point.y - start.y))
            AppDelegate.shared?.magnetWindowWhileDragging(window)
        }
        AppDelegate.shared?.equalizerDragEnded()
    }
}

private struct EqualizerCurveShape: Shape {
    let values: [Double]

    func path(in rect: CGRect) -> Path {
        guard !values.isEmpty else { return Path() }
        var path = Path()
        for index in values.indices {
            let x = rect.minX + CGFloat(index) * rect.width / CGFloat(max(1, values.count - 1))
            let y = rect.minY + (1 - CGFloat(min(1, max(0, values[index])))) * max(0, rect.height - 1)
            let point = CGPoint(x: x, y: y)
            if index == values.startIndex {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        return path
    }
}
