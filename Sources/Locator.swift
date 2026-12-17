import AppKit
import Carbon

private final class Beacon: NSView {
    override func draw(_ dirtyRect: NSRect) {
        for inset in [12.0, 64.0] {
            let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: inset, dy: inset))
            for (color, width) in [(NSColor.black, 20.0), (.white, 14.0), (.systemOrange, 9.0)] {
                color.setStroke()
                circle.lineWidth = width
                circle.stroke()
            }
        }
    }
}

final class Locator {
    private(set) var panel: NSPanel?

    func flash(at point: CGPoint) {
        panel?.orderOut(nil)
        let frame = NSRect(x: point.x - 110, y: CGDisplayBounds(CGMainDisplayID()).height - point.y - 110,
                           width: 220, height: 220)
        let window = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .canJoinAllApplications]
        window.contentView = Beacon(frame: NSRect(origin: .zero, size: frame.size))
        panel = window
        window.orderFrontRegardless()
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 1
                window.animator().alphaValue = 0
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self, weak window] in
            guard let self, self.panel === window else { return }
            window?.orderOut(nil)
            self.panel = nil
        }
    }
}

extension Jump {
    @objc func locate() {
        guard awake, !dragging(), let point = cursor(),
              let display = Display.current.first(where: { $0.bounds.contains(point) }) else { return }
        generation += 1
        expectUntil = 0
        lastEdgeJump = -.infinity
        routing = Routing()
        cooldown = now + 0.5
        if centerHere(display.bounds), let actual = cursor() { locator.flash(at: actual) }
    }

    @objc func toggleSharing() {
        if settings.stopped {
            settings.stopped = false
            peerStatus = ""
            if awake { observeActivity() }
            return
        }
        settings.stopped = true
        cancelPeer()
        preferences.endTest(crossed: false)
        activity.stop()
        setInactive(false)
        routing = Routing()
        lastEdgeJump = -.infinity
        peerStatus = "App sharing stopped. Press ⌃⌥⌘Delete to disconnect all devices."
        guard authorized,
              let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Delete), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Delete), keyDown: false)
        else { return }
        for event in [down, up] {
            event.flags = [.maskControl, .maskAlternate, .maskCommand]
            event.post(tap: .cghidEventTap)
        }
        peerStatus = "App sharing stopped. Disconnect requested for all devices. Verify in Displays."
    }
}
