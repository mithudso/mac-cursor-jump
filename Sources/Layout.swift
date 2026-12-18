import AppKit

/// Optional per-Mac calibration. Coordinates are Quartz points, not backing pixels.
/// A missing file uses the primary screen. Reject stale or malformed calibration.
struct Layout: Codable {
    let role: String
    let primary: CGRect
    let screen: CGRect
    let exitY: CGFloat
    let arrivalY: CGFloat
    let minY: CGFloat
    let maxY: CGFloat
    var peerAlias: String?
    var peerHost: String?
    var useLocalSSHConfig: Bool?
    var enableRelay: Bool?

    static let path = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Mac Cursor Jump/layout.json")
    static let sshConfig = path.deletingLastPathComponent().appendingPathComponent("ssh_config")
    static let calibrated = !CommandLine.arguments.contains("--test") &&
        FileManager.default.fileExists(atPath: path.path)
    static let local: Layout? = {
        guard calibrated, let data = try? Data(contentsOf: path) else { return nil }
        return try? JSONDecoder().decode(Layout.self, from: data)
    }()

    static func fallback(_ side: Side) -> Layout {
        let frame = CommandLine.arguments.contains("--test")
            ? CGRect(x: 0, y: 0, width: 1440, height: 900)
            : CGDisplayBounds(CGMainDisplayID())
        // Complementary heights avoid mistaking an outbound warp for an arrival.
        let offset = side.direction * frame.height * 0.06
        return Layout(role: side.rawValue, primary: frame, screen: frame, exitY: frame.midY - offset,
                      arrivalY: frame.midY + offset, minY: frame.minY, maxY: frame.maxY)
    }

    static func safeName(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 253, !value.hasPrefix("-") else { return false }
        return value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
            (97...122).contains($0) || [45, 46, 95].contains($0) }
    }

    var validPeer: Bool {
        guard let alias = peerAlias, Self.safeName(alias) else { return false }
        return peerHost.map(Self.safeName) ?? true
    }

    // macOS gives each Mac a different coordinate origin. Compare distances
    // from the top of the overlap, keeping screen names and origins private.
    var seamSummary: String {
        [maxY - minY, exitY - minY, arrivalY - minY].map {
            String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), Double($0))
        }.joined(separator: " ")
    }

    func peerSeamWarning(_ summary: String) -> String? {
        let invalid = "Cannot verify the shared edge. Check the app version and calibration on both Macs."
        guard summary.utf8.count <= 128 else { return invalid }
        let line = summary.last == "\n" || summary.last == "\r\n" ? summary.dropLast() : summary[...]
        let fields = line.split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count == 3, fields.allSatisfy({ field in
            field.utf8.allSatisfy { (48...57).contains($0) || $0 == 46 }
        }), let span = Double(fields[0]), let exit = Double(fields[1]), let arrival = Double(fields[2]),
            span.isFinite, exit >= 0, exit < span, arrival >= 0, arrival < span,
            abs(exit - arrival) > 14 else { return invalid }
        guard abs(span - Double(maxY - minY)) <= 2 else {
            return "The shared ranges differ in height. Match the overlap on both Macs in Displays and calibration."
        }
        guard abs(exit - Double(arrivalY - minY)) <= 2, abs(arrival - Double(exitY - minY)) <= 2 else {
            return "The crossing heights differ. Match each exit to the other Mac’s arrival from the top of the shared edge."
        }
        return nil
    }

    // Only describe what Quartz can verify locally. Universal Control's remote
    // arrangement and acceptance of a transfer are separate observations.
    func warning(_ side: Side, primary current: CGRect, others: [CGRect]) -> String? {
        guard role == side.rawValue else {
            return "Use the display calibration for \(side.rawValue.uppercased()) and restart the app."
        }
        guard primary == current, !current.isEmpty else {
            return "The primary display changed. Restore it in Displays or update the calibration."
        }
        guard !screen.isEmpty, screen.width > 12, screen == current || others.contains(screen) else {
            return "The crossing display is missing or resized. Check its position and resolution in Displays."
        }
        guard screen.minY <= minY, minY < maxY, maxY <= screen.maxY,
              minY <= exitY, exitY < maxY, minY <= arrivalY, arrivalY < maxY else {
            return "Set both crossing heights inside the shared vertical range on the crossing display."
        }
        guard abs(exitY - arrivalY) > 14 else {
            return "Separate the exit and arrival heights by more than 14 points."
        }
        // Cover the full half-open interval and the entire eight-point push.
        // A local display between the two calibrated heights can steal input.
        let outside = CGRect(x: side.direction < 0 ? screen.minX - 8 : screen.maxX,
                             y: minY, width: 8, height: maxY - minY)
        if ([current] + others).contains(where: { !outside.intersection($0).isEmpty }) {
            return "A local display blocks the \(side.edge) edge. Adjust Displays → Arrange or narrow the shared range."
        }
        return nil
    }
}

extension Side {
    var layout: Layout { Layout.local ?? .fallback(self) }
    var seamSummary: String { layout.seamSummary }
    func peerSeamWarning(_ summary: String) -> String? { layout.peerSeamWarning(summary) }
    var canRelay: Bool { Layout.local?.role == rawValue && Layout.local?.validPeer == true }
    var edgeX: CGFloat { direction < 0 ? layout.screen.minX : layout.screen.maxX - 1 }
    var exitPoint: CGPoint { CGPoint(x: edgeX, y: layout.exitY) }
    var entrance: CGPoint { CGPoint(x: edgeX, y: layout.arrivalY) }
    var waitingPoint: CGPoint { CGPoint(x: edgeX - 2 * direction, y: layout.exitY) }

    private func warning(_ primary: CGRect, _ others: [CGRect]) -> String? {
        if Layout.calibrated && Layout.local == nil {
            return "The display calibration cannot be read. Repair it and restart the app."
        }
        return layout.warning(self, primary: primary, others: others)
    }

    var layoutWarning: String? {
        let displays = Display.current
        guard let main = displays.first, main.id == CGMainDisplayID() else {
            return "The primary display is unavailable. Check Displays → Arrange."
        }
        return warning(main.bounds, displays.dropFirst().map(\.bounds))
    }

    func valid(_ primary: CGRect, _ others: [CGRect]) -> Bool {
        warning(primary, others) == nil
    }
}

struct Display {
    let id: CGDirectDisplayID
    let name: String
    let bounds: CGRect

    static var current: [Display] {
        let all = NSScreen.screens.compactMap { screen -> Display? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            let bounds = CGDisplayBounds(number.uint32Value)
            guard !bounds.isEmpty else { return nil }
            return Display(id: number.uint32Value, name: screen.localizedName, bounds: bounds)
        }
        return sorted(all, main: CGMainDisplayID())
    }

    static func sorted(_ displays: [Display], main: CGDirectDisplayID) -> [Display] {
        displays.sorted { lhs, rhs in
            if (lhs.id == main) != (rhs.id == main) { return lhs.id == main }
            return (lhs.bounds.minX, lhs.bounds.minY, lhs.id) < (rhs.bounds.minX, rhs.bounds.minY, rhs.id)
        }
    }

    static func target(_ displays: [Display], from point: CGPoint, step: Int, reverse: Bool) -> Display? {
        guard !displays.isEmpty else { return nil }
        guard let index = displays.firstIndex(where: { $0.bounds.contains(point) }) else { return displays.first }
        return displays[(index + (reverse ? -step : step) + displays.count) % displays.count]
    }

    static func test() {
        let a = Display(id: 1, name: "Main", bounds: CGRect(x: 0, y: 0, width: 1440, height: 900))
        let b = Display(id: 2, name: "West", bounds: a.bounds.offsetBy(dx: -1440, dy: 0))
        let c = Display(id: 3, name: "North", bounds: a.bounds.offsetBy(dx: 0, dy: -900))
        let all = sorted([c, a, b], main: a.id)
        precondition(all.map(\.id) == [1, 2, 3])
        for (i, display) in all.enumerated() {
            for step in [1, -1] {
                for reverse in [false, true] {
                    let chosen = target(all, from: display.bounds.origin, step: step, reverse: reverse)
                    precondition(chosen?.id == all[(i + (reverse ? -step : step) + 3) % 3].id)
                }
            }
        }
        precondition(target([], from: .zero, step: 1, reverse: false) == nil)
        precondition(target([a], from: .zero, step: -1, reverse: false)?.id == a.id)
        precondition(Layout.safeName("example.local") && !Layout.safeName("-bad") && !Layout.safeName("a b"))
        for side in [Side.m3, .m5] {
            let above = c.bounds
            let calibration = Layout(role: side.rawValue, primary: a.bounds, screen: above,
                                     exitY: -650, arrivalY: -350, minY: -800, maxY: -200)
            let outsideX = side == .m3 ? above.maxX : above.minX - 100
            let between = CGRect(x: outsideX, y: -500, width: 100, height: 80)
            func issue(_ others: [CGRect]) -> String? {
                calibration.warning(side, primary: a.bounds, others: others)
            }
            precondition(issue([above]) == nil)
            precondition(issue([]) != nil)
            precondition(issue([above, between]) != nil)
            precondition(issue([above, between.offsetBy(dx: side.direction * 7, dy: 0)]) != nil)
            precondition(issue([above, between.offsetBy(dx: side.direction * 8, dy: 0)]) == nil)
            precondition(issue([above, between.offsetBy(dx: 0, dy: 300)]) == nil)
            precondition(calibration.warning(side.destination, primary: a.bounds, others: [above]) != nil)
            let invalid = Layout(role: side.rawValue, primary: a.bounds, screen: above,
                                 exitY: -650, arrivalY: -200, minY: -800, maxY: -200)
            precondition(invalid.warning(side, primary: a.bounds, others: [above]) != nil)
            let peer = Layout(role: side.destination.rawValue, primary: a.bounds, screen: a.bounds,
                              exitY: 550, arrivalY: 250, minY: 100, maxY: 700)
            precondition(peer.peerSeamWarning(calibration.seamSummary) == nil)
            precondition(calibration.peerSeamWarning(peer.seamSummary + "\n") == nil)
            precondition(calibration.peerSeamWarning("602 448 152\r\n") == nil)
            for mismatch in ["", "600 450 150\n\n", "600 450", "600 450 NaN", "600 450 150 extra",
                             "600 450 150\n600 450 150", "600 451 -1", "600 150 450", "600 453 150",
                             "603 450 150", "600 600 150", "600 455 450"] {
                precondition(calibration.peerSeamWarning(mismatch) != nil)
            }
        }
        print("Shared edge, calibration and local display obstruction checks passed")
    }
}
