import Carbon
import AppKit

enum JumpAction: String, CaseIterable, Codable {
    case m3, m5, next, previous, find, center, test, stop, settings

    var title: String {
        switch self {
        case .m3: return "Move to M3"
        case .m5: return "Move to M5"
        case .next: return "Next display"
        case .previous: return "Previous display"
        case .find: return "Find Pointer"
        case .center: return "Center on primary display"
        case .test: return "Test Connectivity"
        case .stop: return "Stop Sharing (all devices)"
        case .settings: return "Open Settings"
        }
    }

    var id: UInt32 {
        switch self {
        case .m3: return 1
        case .m5: return 2
        case .next: return 5
        case .previous: return 6
        case .find: return 9
        case .center: return 10
        case .test: return 11
        case .stop: return 12
        case .settings: return 13
        }
    }

    func enabled(_ settings: CursorSettings) -> Bool {
        switch self {
        case .m3, .m5: return settings.switchKeys && !settings.stopped
        case .next, .previous: return settings.monitorKeys
        case .find: return settings.findKeyEnabled
        case .test, .stop: return !settings.stopped
        case .center, .settings: return true
        }
    }
}

struct Chord: Codable, Hashable {
    let code: Int
    let modifiers: UInt32
    static let fn = UInt32(kEventKeyModifierFnMask)
    static let navigation = [kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown]
    static let flags = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘"),
                        (kEventKeyModifierFnMask, "fn ")]

    init(_ code: Int, _ modifiers: UInt32 = 0) {
        self.code = code
        self.modifiers = modifiers
    }

    // Fn arrows arrive as navigation keys, sometimes with the Fn bit still set.
    var normalized: Chord {
        let arrows = [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow]
        if modifiers & Self.fn != 0, let index = arrows.firstIndex(of: code) {
            return Chord(Self.navigation[index], modifiers & ~Self.fn)
        }
        return Self.navigation.contains(code) ? Chord(code, modifiers & ~Self.fn) : self
    }

    var variants: [Chord] {
        Self.navigation.contains(code) ? [self, Chord(code, modifiers | Self.fn)] : [self]
    }

    var label: String {
        let prefix = Self.flags.filter { modifiers & UInt32($0.0) != 0 }.map(\.1).joined()
        let name = KeyCatalog.keys.first { $0.1 == code }?.0 ?? "?"
        return prefix + name
    }

    var problem: String? {
        guard KeyCatalog.keys.contains(where: { $0.1 == code }),
              modifiers & ~Self.flags.reduce(UInt32(0), { $0 | UInt32($1.0) }) == 0,
              normalized == self else { return "Unsupported key combination." }
        if self == Chord(kVK_Delete, UInt32(controlKey | optionKey | cmdKey)) {
            return "Reserved for the Universal Control disconnect command."
        }
        if self == Chord(kVK_ANSI_W, UInt32(cmdKey)) || self == Chord(kVK_ANSI_Q, UInt32(cmdKey)) {
            return "Keep Command-W and Command-Q available for closing windows and quitting."
        }
        if !Self.navigation.contains(code), !KeyCatalog.functionKeys.contains(code),
           modifiers & UInt32(controlKey | optionKey | cmdKey) == 0 {
            return "Add Control, Option or Command to avoid intercepting normal typing."
        }
        return nil
    }
}

struct Shortcut: Equatable {
    let id: UInt32
    let action: JumpAction
    let chord: Chord
}

struct ShortcutMap: Codable, Equatable {
    var bindings: [JumpAction: Chord] = [
        .m3: Chord(kVK_Home), .m5: Chord(kVK_End),
        .next: Chord(kVK_PageUp), .previous: Chord(kVK_PageDown),
        .find: Chord(kVK_ANSI_M, UInt32(controlKey | optionKey | cmdKey))
    ]

    var problem: String? {
        var owners = [Chord: JumpAction]()
        for action in JumpAction.allCases {
            guard let chord = bindings[action] else { continue }
            if let problem = chord.problem { return problem }
            if let other = owners[chord] { return "Both \(other.title) and \(action.title) use \(chord.label). Clear one first." }
            owners[chord] = action
        }
        return nil
    }

    var shortcuts: [Shortcut] {
        JumpAction.allCases.flatMap { action -> [Shortcut] in
            guard let chord = bindings[action] else { return [] }
            return chord.variants.enumerated().map { index, variant in
                let aliasID = action.id <= 6 ? action.id + 2 : action.id + 20
                return Shortcut(id: index == 0 ? action.id : aliasID, action: action, chord: variant)
            }
        }
    }

    func label(_ action: JumpAction) -> String { bindings[action]?.label ?? "Unassigned" }
}

extension Jump {
    func performAction(_ action: JumpAction) {
        guard awake else { return }
        switch action {
        case .m3: selectMac(.m3)
        case .m5: selectMac(.m5)
        case .find: locate()
        case .next: cycle(1)
        case .previous: cycle(-1)
        case .center: if !dragging() { center() }
        case .test: if !settings.stopped { testConnection() }
        case .stop: if !settings.stopped { toggleSharing() }
        case .settings: showSettings()
        }
    }

    func shortcutHint(_ action: JumpAction) -> String {
        guard activeKeys.contains(where: { $0.action == action }) else { return "" }
        return "    " + settings.map.label(action)
    }

    func apply(_ proposed: ShortcutMap) -> String? {
        if let problem = proposed.problem { return problem }
        let current = Set(activeKeys.map(\.chord))
        // An unrelated shortcut may already be unavailable at startup.
        // Let the user repair one assignment at a time.
        let previous = settings.map
        let candidates = proposed.shortcuts.filter {
            current.contains($0.chord) || previous.bindings[$0.action] != proposed.bindings[$0.action]
        }
        for key in candidates where !current.contains(key.chord) {
            if let reason = HotkeyInspector.conflict(key.chord) {
                return key.action.title + " · " + reason
            }
        }
        let desired = candidates.filter { $0.action.enabled(settings) }
        // Keep existing registrations live until every replacement succeeds.
        if !registerKeys(desired, atomic: true) {
            return "Could not register the new shortcuts. Previous assignments retained."
        }
        settings.store(proposed)
        report()
        return nil
    }
}

extension ShortcutMap {
    static func test(defaults: UserDefaults) {
        var map = ShortcutMap()
        precondition(map.problem == nil && map.shortcuts.count == 9)
        precondition(Chord(kVK_LeftArrow, Chord.fn).normalized == Chord(kVK_Home))
        precondition(Chord(kVK_ANSI_A).problem != nil && Chord(kVK_LeftArrow).problem != nil)
        precondition(Chord(kVK_Delete, UInt32(controlKey | optionKey | cmdKey)).problem != nil)
        map.bindings[.find] = Chord(kVK_Home)
        precondition(map.problem != nil)
        map.bindings[.find] = nil
        map.bindings[.next] = Chord(kVK_ANSI_X, UInt32(controlKey | optionKey))
        map.bindings[.test] = Chord(kVK_F12)
        map.bindings[.stop] = Chord(kVK_PageUp)
        precondition(map.problem == nil && Set(map.shortcuts.map(\.id)).count == map.shortcuts.count)
        precondition(map.shortcuts.first { $0.action == .next }?.chord.code == kVK_ANSI_X)
        let settings = CursorSettings(defaults: defaults)
        settings.store(map)
        settings.rightTap = "next"
        let restored = CursorSettings(defaults: defaults)
        precondition(restored.map == map && restored.rightTap == "next")
        precondition(HotkeyInspector.check(code: kVK_ANSI_X, modifiers: UInt32(controlKey | optionKey),
                                          registered: map.shortcuts).contains("Next display"))
        defaults.set(Data("invalid".utf8), forKey: "shortcuts.v1")
        precondition(CursorSettings(defaults: defaults).map == ShortcutMap())
        print("Shortcut validation, remapping, persistence and recovery passed")
    }
}

extension ShortcutMap {
    // Run in a separate process with disposable preferences, without posting any events.
    static func liveTest(side: Side) -> Bool {
        let suite = "MacCursorJump.live." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { return false }
        let settings = CursorSettings(defaults: defaults)
        let app = Jump(side: side, settings: settings)
        defer {
            app.registerKeys([])
            defaults.removePersistentDomain(forName: suite)
        }
        let flags = UInt32(controlKey | optionKey | cmdKey | shiftKey)
        let a = Chord(kVK_F17, flags), b = Chord(kVK_F18, flags)
        let start = ShortcutMap(bindings: [.next: a])
        let changed = ShortcutMap(bindings: [.next: b])
        let swapped = ShortcutMap(bindings: [.previous: b])
        let empty = ShortcutMap(bindings: [:])
        guard app.apply(start) == nil, app.keys[a] != nil,
              app.apply(changed) == nil, app.keys[a] == nil, let token = app.keys[b]?.token,
              app.apply(swapped) == nil, app.keys[b]?.token == token,
              app.activeKeys.first?.action == .previous,
              app.apply(ShortcutMap(bindings: [.find: b, .next: b])) != nil,
              settings.map == swapped, app.keys[b]?.token == token,
              CursorSettings(defaults: defaults).map == swapped,
              app.apply(empty) == nil, app.keys.isEmpty else { return false }
        print("Live registration, replacement, reassignment, conflict rejection and release passed")
        return true
    }
}
