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

    func matches(_ side: Side, primary current: CGRect, others: [CGRect]) -> Bool {
        guard role == side.rawValue, primary == current, !screen.isEmpty,
              screen == current || others.contains(screen),
              screen.minY <= minY, minY < maxY, maxY <= screen.maxY,
              minY <= exitY, exitY < maxY, minY <= arrivalY, arrivalY < maxY,
              abs(exitY - arrivalY) > 14 else { return false }
        let outside = side.direction < 0 ? screen.minX - 1 : screen.maxX
        return !([current] + others).contains {
            $0.contains(CGPoint(x: outside, y: exitY)) || $0.contains(CGPoint(x: outside, y: arrivalY))
        }
    }
}

extension Side {
    var layout: Layout { Layout.local ?? .fallback(self) }
    var canRelay: Bool { Layout.local?.role == rawValue && Layout.local?.validPeer == true }
    var edgeX: CGFloat { direction < 0 ? layout.screen.minX : layout.screen.maxX - 1 }
    var exitPoint: CGPoint { CGPoint(x: edgeX, y: layout.exitY) }
    var entrance: CGPoint { CGPoint(x: edgeX, y: layout.arrivalY) }
    var waitingPoint: CGPoint { CGPoint(x: edgeX - 2 * direction, y: layout.exitY) }

    func valid(_ primary: CGRect, _ others: [CGRect]) -> Bool {
        if Layout.calibrated && Layout.local == nil { return false }
        return layout.matches(self, primary: primary, others: others)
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
    }
}
