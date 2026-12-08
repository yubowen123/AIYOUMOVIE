import AppKit
import QuartzCore

/// Connected agents' cursors while they're between edits: each waits where it last worked, with its
/// name, bobbing gently, and fades away after a while without a call.
@MainActor
final class AgentPresence {
    static let shared = AgentPresence()

    private struct Parked {
        let cursor = CALayer()
        let tag = CALayer()
        let text = CATextLayer()
        let pulse = CALayer()
        var at: CGPoint
        var since: Double
        let scope: ObjectIdentifier?
    }

    private struct Cue {
        let id: UUID
        let key: String
        let scope: ObjectIdentifier
        let label: String
        let from: CGPoint
        let to: CGPoint
        let started: CFTimeInterval
        let travel: CFTimeInterval
        let result: CheckedContinuation<Void, Error>
    }

    private var window: NSWindow?
    private weak var host: NSWindow?
    private let root = CALayer()
    private var parked: [String: Parked] = [:]
    private var timer: Timer?
    private var cue: Cue?
    /// How long a cursor waits for its agent's next call.
    static let linger = 12.0

    /// Leaves an agent's cursor at a point (overlay coordinates: from the window's top-left).
    func park(_ name: String, label: String? = nil, color: NSColor, at point: CGPoint, in host: NSWindow,
              model: EditorModel? = nil, style: MovieCursorStyle = .arrow) {
        attach(to: host)
        var cursor = parked[name] ?? makeParked(color, scale: host.backingScaleFactor, scope: model.map(ObjectIdentifier.init))
        cursor.cursor.contents = MagicShow.cursorImage(color, scale: host.backingScaleFactor, style: style)
        cursor.cursor.anchorPoint = MagicShow.cursorHotspot(style)
        setLabel(label ?? name, on: cursor)
        cursor.at = point
        cursor.since = CACurrentMediaTime()
        parked[name] = cursor
        tick()
        startClock()
    }

    /// Moves a cursor toward a button and shows its click. The editor command is owned by the caller.
    func cue(_ key: String, label: String, action: String, color: NSColor, from: CGPoint, to: CGPoint,
             in host: NSWindow, model: EditorModel) async throws {
        try Task.checkCancellation()
        let scope = ObjectIdentifier(model)
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, Error>) in
                finishCue(cancelled: true)
                let start = take(key, in: host) ?? from
                park(key, label: "\(label) · \(action)", color: color, at: start, in: host, model: model,
                     style: MovieExecutionSettings.current.cursorStyle)
                let duration = min(0.48, max(0.25, hypot(to.x - start.x, to.y - start.y) / 1600))
                cue = Cue(id: id, key: key, scope: scope, label: label, from: start, to: to,
                          started: CACurrentMediaTime(), travel: duration, result: result)
            }
        } onCancel: {
            Task { @MainActor in
                if self.cue?.id == id { self.finishCue(cancelled: true) }
            }
        }
    }

    func cancelCue(for model: EditorModel) {
        guard cue?.scope == ObjectIdentifier(model) else { return }
        finishCue(cancelled: true)
    }

    private func finishCue(cancelled: Bool) {
        guard let cue else { return }
        self.cue = nil
        if cancelled {
            _ = take(cue.key)
            cue.result.resume(throwing: CancellationError())
        } else {
            if var cursor = parked[cue.key] {
                cursor.pulse.isHidden = true
                cursor.at = cue.to
                cursor.since = CACurrentMediaTime()
                setLabel(cue.label, on: cursor)
                parked[cue.key] = cursor
            }
            cue.result.resume()
        }
    }

    private func startClock() {
        guard timer == nil else { return }
        let clock = Timer(timeInterval: 1 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(clock, forMode: .common)
        timer = clock
    }

    /// Takes an agent's cursor back for its next edit and returns where it was in this window.
    func take(_ name: String, in window: NSWindow? = nil) -> CGPoint? {
        guard window == nil || host === window, let cursor = parked.removeValue(forKey: name) else { return nil }
        cursor.cursor.removeFromSuperlayer()
        cursor.pulse.removeFromSuperlayer()
        cursor.tag.removeFromSuperlayer()
        return cursor.at
    }

    func clear(for model: EditorModel) {
        let scope = ObjectIdentifier(model)
        let names = parked.compactMap { name, cursor in cursor.scope == scope ? name : nil }
        for name in names { _ = take(name) }
    }

    private func makeParked(_ color: NSColor, scale: CGFloat, scope: ObjectIdentifier?) -> Parked {
        let p = Parked(at: .zero, since: 0, scope: scope)
        p.cursor.contentsScale = scale
        p.cursor.bounds = CGRect(x: 0, y: 0, width: 18, height: 24)
        p.tag.backgroundColor = color.blended(withFraction: 0.18, of: .black)?.cgColor
        p.tag.cornerRadius = 4
        p.text.contentsScale = scale
        p.text.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        p.text.fontSize = 10
        p.text.foregroundColor = NSColor.white.cgColor
        p.text.alignmentMode = .center
        p.tag.addSublayer(p.text)
        p.pulse.borderWidth = 2
        p.pulse.borderColor = color.cgColor
        p.pulse.isHidden = true
        root.addSublayer(p.pulse)
        root.addSublayer(p.tag)
        root.addSublayer(p.cursor)
        return p
    }

    private func setLabel(_ label: String, on cursor: Parked) {
        cursor.text.string = label
        cursor.text.truncationMode = .end
        let width = min(240, ceil((label as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 10, weight: .semibold)]).width) + 12)
        cursor.tag.bounds = CGRect(x: 0, y: 0, width: width, height: 16)
        cursor.text.frame = CGRect(x: 0, y: 1.5, width: width, height: 14)
    }

    private func attach(to host: NSWindow) {
        if window != nil, self.host === host { return }
        finishCue(cancelled: true)
        for key in Array(parked.keys) { _ = take(key) }
        if let window {
            self.host?.removeChildWindow(window)
            window.orderOut(nil)
        }
        let w = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.isReleasedWhenClosed = false
        let view = PresenceView(frame: NSRect(origin: .zero, size: host.frame.size))
        view.wantsLayer = true
        view.layer?.addSublayer(root)
        root.frame = view.bounds
        root.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        w.contentView = view
        host.addChildWindow(w, ordered: .above)
        window = w
        self.host = host
    }

    private func tick() {
        guard let host, let window else {
            finishCue(cancelled: true)
            for key in Array(parked.keys) { _ = take(key) }
            timer?.invalidate()
            timer = nil
            self.window?.orderOut(nil)
            self.window = nil
            return
        }
        if window.frame != host.frame { window.setFrame(host.frame, display: false) }
        let now = CACurrentMediaTime()
        let active = parked.values.contains(where: { $0.scope != nil }) ? ObjectIdentifier(Workspace.shared.active) : nil
        if let cue, active != cue.scope { finishCue(cancelled: true) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (name, p) in parked {
            let age = now - p.since
            if (p.scope != nil && p.scope != active) || age > Self.linger + 0.5 {
                _ = take(name)
                continue
            }
            let fade = Float(max(0, min(1, (Self.linger + 0.5 - age) / 0.5)))
            let point: CGPoint
            if let cue, cue.key == name {
                let elapsed = now - cue.started
                let progress = min(1, elapsed / cue.travel)
                let u = MagicEase.inOut(progress)
                let arc = 16 * sin(.pi * u)
                point = CGPoint(x: cue.from.x + (cue.to.x - cue.from.x) * u,
                                y: cue.from.y + (cue.to.y - cue.from.y) * u - arc)
                let press = min(1, max(0, (elapsed - cue.travel) / 0.24))
                let size = 14 + 26 * press
                p.pulse.bounds = CGRect(x: 0, y: 0, width: size, height: size)
                p.pulse.position = cue.to
                p.pulse.cornerRadius = size / 2
                p.pulse.opacity = Float(1 - press)
                p.pulse.isHidden = progress < 1
                let scale = progress < 1 ? 1 : 1 - 0.15 * sin(.pi * press)
                p.cursor.transform = CATransform3DMakeScale(scale, scale, 1)
            } else {
                let bob = CGFloat(sin(now * 2.2 + Double(name.hashValue % 7))) * 2
                point = CGPoint(x: p.at.x, y: p.at.y + bob)
                p.cursor.transform = CATransform3DIdentity
            }
            p.cursor.position = point
            p.tag.position = CGPoint(x: min(point.x + 10 + p.tag.bounds.width / 2, window.frame.width - p.tag.bounds.width / 2 - 8),
                                     y: min(point.y + 26, window.frame.height - 13))
            p.cursor.opacity = fade
            p.tag.opacity = fade
        }
        if let cue, now - cue.started >= cue.travel + 0.24 { finishCue(cancelled: false) }
        CATransaction.commit()
        if parked.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }
}

private final class PresenceView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
