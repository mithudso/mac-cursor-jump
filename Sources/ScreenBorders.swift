import AppKit

// A one-point window is two pixels wide on Retina. Draw the outer pixel in
// backing coordinates inside each strip, without allocating a full-screen buffer.
private enum ScreenEdge: CaseIterable {
    case left, right, bottom, top

    func strip(in rect: CGRect, width: CGFloat) -> CGRect {
        let edge: CGRectEdge
        switch self {
        case .left: edge = .minXEdge
        case .right: edge = .maxXEdge
        case .bottom: edge = .minYEdge
        case .top: edge = .maxYEdge
        }
        return rect.divided(atDistance: width, from: edge).slice
    }
}

private final class BorderView: NSView {
    var edge: ScreenEdge = .left

    var redStrip: NSRect {
        convertFromBacking(edge.strip(in: convertToBacking(bounds), width: 1))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.clear(bounds)
        context.setShouldAntialias(false)
        context.setFillColor(NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1).cgColor)
        context.fill(redStrip)
    }
}

private final class BorderPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    // Use the display's complete frame, including the menu bar and Dock.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    init(screen: NSScreen, edge: ScreenEdge) {
        let frame = edge.strip(in: screen.frame, width: 2)
        let local = NSRect(origin: .zero, size: frame.size)
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        animationBehavior = .none
        isRestorable = false
        hidesOnDeactivate = false
        isExcludedFromWindowsMenu = true
        ignoresMouseEvents = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        sharingType = .none
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary,
                              .ignoresCycle, .canJoinAllApplications]
        let view = BorderView(frame: local)
        view.edge = edge
        contentView = view
        setFrame(frame, display: false)
    }
}

// The menu bar delegate owns this object and calls it on the main thread.
final class ScreenBorders {
    private var panels: [BorderPanel] = []
    private var inactive = false
    private var previewEnd: DispatchWorkItem?

    // Count displays, not the four independent panels that outline each one.
    var visibleCount: Int {
        panels.filter(\.isVisible).count / ScreenEdge.allCases.count
    }

    func setInactive(_ inactive: Bool) {
        precondition(Thread.isMainThread)
        guard self.inactive != inactive else { return }
        self.inactive = inactive
        reconcile()
    }

    func refresh() {
        precondition(Thread.isMainThread)
        dismiss()
        reconcile()
    }

    func preview() {
        precondition(Thread.isMainThread)
        previewEnd?.cancel()
        let end = DispatchWorkItem { [weak self] in
            self?.previewEnd = nil
            self?.reconcile()
        }
        previewEnd = end
        reconcile()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: end)
    }

    private func reconcile() {
        guard inactive || previewEnd != nil else { dismiss(); return }
        guard panels.isEmpty else { return }
        for screen in NSScreen.screens {
            for edge in ScreenEdge.allCases {
                let panel = BorderPanel(screen: screen, edge: edge)
                panels.append(panel)
                panel.orderFrontRegardless()
                panel.displayIfNeeded()
            }
        }
    }

    private func dismiss() {
        for panel in panels { panel.close() }
        panels.removeAll()
    }

    static func test() {
        // Mixed-density displays on either side of the primary, including
        // negative coordinates and odd logical dimensions.
        for scale: CGFloat in [1, 2] {
            let frame = CGRect(x: -1931, y: -851, width: 1931, height: 1081)
            let pixels = frame.applying(CGAffineTransform(scaleX: scale, y: scale))
            for edge in ScreenEdge.allCases {
                let panel = edge.strip(in: frame, width: 2)
                let backing = panel.applying(CGAffineTransform(scaleX: scale, y: scale))
                let line = edge.strip(in: backing, width: 1)
                precondition(panel.intersection(frame) == panel)
                precondition(line == edge.strip(in: pixels, width: 1))
                precondition(min(line.width, line.height) == 1)
            }
        }
        print("One-pixel border geometry passed at 1x and 2x")
    }

    // Invoked only by an explicit live check in a macOS desktop session.
    static func liveTest() {
        let app = NSApplication.shared
        let priorKey = app.keyWindow
        let screens = NSScreen.screens
        precondition(!screens.isEmpty)
        let borders = ScreenBorders()
        borders.setInactive(true)
        borders.refresh()
        precondition(borders.visibleCount == screens.count)
        for (index, screen) in screens.enumerated() {
            for (offset, edge) in ScreenEdge.allCases.enumerated() {
                let panel = borders.panels[index * ScreenEdge.allCases.count + offset]
                precondition(!panel.canBecomeKey && !panel.canBecomeMain && panel.ignoresMouseEvents)
                precondition(panel.backingScaleFactor == screen.backingScaleFactor)
                guard let view = panel.contentView as? BorderView else {
                    preconditionFailure("Missing border view")
                }
                let line = panel.convertToScreen(view.convert(view.redStrip, to: nil))
                precondition(line == edge.strip(in: screen.frame, width: 1 / screen.backingScaleFactor))
            }
        }
        borders.setInactive(false)
        precondition(borders.visibleCount == 0 && priorKey === app.keyWindow)
        print("Verified four click-through edges on \(screens.count) displays and removed them")
    }
}
