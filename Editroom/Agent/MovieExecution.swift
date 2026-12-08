import AppKit
import Foundation
import WebKit

enum MovieCursorStyle: String, CaseIterable {
    case arrow, compact, target

    var title: String {
        switch self {
        case .arrow: MovieLanguage.text("彩色光标", "Color cursor")
        case .compact: MovieLanguage.text("精简光标", "Compact cursor")
        case .target: MovieLanguage.text("十字准星", "Crosshair")
        }
    }
}

struct MovieExecutionSettings {
    static let cursorKey = "movieExecutionCursor"
    static let limitKey = "movieExecutionConcurrency"
    static let speedKey = "movieExecutionSpeed"
    static let followKey = "movieExecutionFollow"
    static let defaultLimit = 6
    static let defaultSpeed = 2.0
    static let limits = 1...16
    static let speeds = [1.0, 1.5, 2.0, 5.0]

    let maxCursors: Int
    let speed: Double
    let cursorStyle: MovieCursorStyle
    let followTimeline: Bool

    static var current: Self {
        let defaults = UserDefaults.standard
        let limit = defaults.object(forKey: limitKey) == nil ? defaultLimit : defaults.integer(forKey: limitKey)
        let speed = defaults.object(forKey: speedKey) == nil ? defaultSpeed : defaults.double(forKey: speedKey)
        return Self(maxCursors: min(limits.upperBound, max(limits.lowerBound, limit)),
                    speed: speeds.contains(speed) ? speed : defaultSpeed,
                    cursorStyle: MovieCursorStyle(rawValue: defaults.string(forKey: cursorKey) ?? "") ?? .arrow,
                    followTimeline: defaults.object(forKey: followKey) == nil || defaults.bool(forKey: followKey))
    }
}

struct MovieExecutionProgress: Codable, Equatable {
    let completed: Int
    let total: Int
    let activities: [String]
}

/// Navigation can be shared with a running plan. Project-editing events remain exclusive.
@MainActor
enum MovieExecutionInput {
    static func allows(_ action: ShortcutAction) -> Bool {
        switch action {
        case .playPause, .stepBack, .stepForward, .previousEdit, .nextEdit, .goToStart, .goToEnd, .loop,
             .zoomIn, .zoomOut, .zoomToFit, .skimming, .audioScrubbing, .revealInMedia:
            return true
        default:
            return false
        }
    }

    static func isChatFocused(in window: NSWindow) -> Bool {
        guard let view = window.firstResponder as? NSView else { return false }
        return sequence(first: view, next: { $0.superview }).contains { $0 is WKWebView }
    }

    static func judge(_ event: NSEvent, model: EditorModel, window: NSWindow) -> MagicLock.Verdict {
        guard event.window === window else { return .pass }
        let point = event.locationInWindow
        func inside(_ key: String) -> Bool { MagicAnchors.rect(key, in: window)?.contains(point) == true }
        switch event.type {
        case .scrollWheel, .magnify, .smartMagnify:
            return .pass
        case .keyDown:
            if isChatFocused(in: window) { return .pass }
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if window.firstResponder is NSText, !mods.contains(.command) { return .pass }
            if event.keyCode == 53, mods.isEmpty { return .stop }
            if mods == .command, ["q", "h", "m"].contains(event.charactersIgnoringModifiers?.lowercased() ?? "") {
                return .pass
            }
            if let combo = KeyCombo(event: event), let action = ShortcutStore.shared.action(for: combo) {
                return allows(action) ? .pass : .blocked
            }
            return .blocked
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if inside("agentDrawer") { return .pass }
            guard event.type == .leftMouseDown else { return .blocked }
            let viewControls = ["agentButton", "movieExecutionSettings", "movieDrawerDivider",
                                "movieTimelineNavigation", "movieTimelineSplitter", "moviePreviewControls",
                                "movieViewSplitter", "movieTimelinePoints", "movieTimelineRows", "movieTimelineRange"]
            if viewControls.contains(where: inside) { return .pass }
            if let timeline = TimelineCanvas.current, timeline.window === window, timeline.movieIsRuler(point) {
                return .pass
            }
            // Window chrome still moves the window and exposes its native traffic lights.
            if let content = window.contentView, !content.convert(content.bounds, to: nil).contains(point) {
                return .pass
            }
            return .blocked
        default:
            return .blocked
        }
    }
}
