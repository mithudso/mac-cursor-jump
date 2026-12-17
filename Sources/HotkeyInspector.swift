import Carbon
import SwiftUI

enum HotkeyInspector {
    // This reads tap metadata only. No events are captured.
    static func observers() -> String {
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else { return "Unavailable" }
        var taps = Array(repeating: CGEventTapInformation(), count: Int(count))
        let capacity = count
        guard CGGetEventTapList(capacity, &taps, &count) == .success else { return "Unavailable" }
        let names = taps.prefix(Int(count)).compactMap { tap -> String? in
            guard tap.enabled, tap.eventsOfInterest & (1 << CGEventType.keyDown.rawValue) != 0 else { return nil }
            return NSRunningApplication(processIdentifier: tap.tappingProcess)?.localizedName ?? "PID \(tap.tappingProcess)"
        }
        return names.isEmpty ? "None visible" : Set(names).sorted().joined(separator: ", ")
    }

    static func check(code: Int, modifiers: UInt32, registered: [Shortcut]) -> String {
        let chord = Chord(code, modifiers).normalized
        if let key = registered.first(where: { $0.chord.normalized == chord }) {
            return "Mac Cursor Jump · " + key.action.title
        }
        for variant in chord.variants {
            if let reason = conflict(variant) { return reason }
        }
        return "No registered conflict found"
    }

    static func conflict(_ chord: Chord) -> String? {
        let code = chord.code
        let modifiers = chord.modifiers
        var result: Unmanaged<CFArray>?
        let status = CopySymbolicHotKeys(&result)
        let system = result?.takeRetainedValue() as? [[String: NSNumber]]
        guard status == noErr, system != nil else { return "Cannot verify system shortcuts." }
        if system?.contains(where: {
            $0["kHISymbolicHotKeyEnabled"]?.boolValue == true &&
            $0["kHISymbolicHotKeyCode"]?.intValue == code &&
            $0["kHISymbolicHotKeyModifiers"]?.uint32Value == modifiers
        }) == true { return "macOS · See System Settings → Keyboard → Keyboard Shortcuts" }

        var ref: EventHotKeyRef?
        let error = RegisterEventHotKey(UInt32(code), modifiers, EventHotKeyID(signature: signature, id: 100),
                                        GetApplicationEventTarget(), 0, &ref)
        if error == OSStatus(eventHotKeyExistsErr) { return "Already registered · macOS does not identify the owner" }
        guard error == noErr, let ref else { return "Unable to test registration (\(error))" }
        guard UnregisterEventHotKey(ref) == noErr else { return "Could not release test shortcut. Restart the app." }
        return nil
    }
}

enum KeyCatalog {
    static let functionKeys = [122,120,99,118,96,97,98,100,101,109,103,111,105,107,113,106,64,79,80,90]
    static let keys: [(String, Int)] = [
        ("Home / Fn ←", kVK_Home), ("End / Fn →", kVK_End),
        ("Page Up / Fn ↑", kVK_PageUp), ("Page Down / Fn ↓", kVK_PageDown),
        ("←", kVK_LeftArrow), ("→", kVK_RightArrow), ("↑", kVK_UpArrow), ("↓", kVK_DownArrow),
        ("Space", kVK_Space), ("Tab", kVK_Tab), ("Return", kVK_Return), ("Delete", kVK_Delete),
        ("Escape", kVK_Escape)
    ] + zip("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-=[];',./`\\", [
        0,11,8,2,14,3,5,4,34,38,40,37,46,45,31,35,12,15,1,17,32,9,13,7,16,6,
        29,18,19,20,21,23,22,26,28,25,27,24,33,30,41,39,43,47,44,50,42
    ]).map { (String($0), $1) } + functionKeys
        .enumerated().map { ("F\($0.offset + 1)", $0.element) }

}

struct HotkeyView: View {
    @ObservedObject var settings: CursorSettings
    @State private var action = JumpAction.find
    @State private var draft = ShortcutMap().bindings[.find]!
    @State private var answer = ""
    @State private var resetting = false
    @State private var observers = ""

    private func modifier(_ name: String, _ value: Int) -> some View {
        let bit = UInt32(value)
        return Toggle(name, isOn: Binding(get: { draft.modifiers & bit != 0 }, set: { enabled in
            draft = Chord(draft.code, enabled ? draft.modifiers | bit : draft.modifiers & ~bit)
            clearResult()
        }))
    }

    private func clearResult() {
        answer = ""
        observers = ""
    }

    private func loadAction() {
        draft = settings.map.bindings[action] ?? ShortcutMap().bindings[action] ?? Chord(kVK_F1)
        clearResult()
    }

    private func save(_ map: ShortcutMap) {
        guard let app = NSApp.delegate as? Jump else { return }
        observers = ""
        if map == settings.map {
            app.registerKeys()
            answer = "Assignments unchanged."
        } else if let problem = app.apply(map) {
            answer = problem
        } else {
            loadAction()
            answer = action.enabled(settings) ? "Saved on this Mac." : "Saved. This action is currently switched off."
        }
    }

    private func assign(_ chord: Chord?) {
        var next = settings.map
        next.bindings[action] = chord?.normalized
        save(next)
    }

    var body: some View {
        Form {
            Section {
                Picker("Action", selection: $action) {
                    ForEach(JumpAction.allCases, id: \.self) { item in
                        Text(item.title).tag(item)
                    }
                }
                LabeledContent("Current shortcut", value: settings.map.label(action))
                Picker("Key (US layout)", selection: Binding(get: { draft.code }, set: {
                    draft = Chord($0, draft.modifiers)
                    clearResult()
                })) {
                    ForEach(KeyCatalog.keys, id: \.1) { key in Text(key.0).tag(key.1) }
                }
                HStack {
                    modifier("⌃", controlKey).accessibilityLabel("Control").help("Control")
                    modifier("⌥", optionKey).accessibilityLabel("Option").help("Option")
                    modifier("⇧", shiftKey).accessibilityLabel("Shift").help("Shift")
                    modifier("⌘", cmdKey).accessibilityLabel("Command").help("Command")
                    modifier("Fn", kEventKeyModifierFnMask).help("Function")
                }.toggleStyle(.button)
                HStack {
                    Button("Assign " + draft.normalized.label) { assign(draft) }
                        .buttonStyle(.borderedProminent)
                    Button("Clear") { assign(nil) }.disabled(settings.map.bindings[action] == nil)
                    Button("Default") { assign(ShortcutMap().bindings[action]) }
                }
                if !answer.isEmpty {
                    Text(answer).fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("Global shortcuts on this Mac")
            } footer: {
                Text("Use Control, Option or Command with typing keys. Home, End and Page keys also match Fn arrows.")
            }
            Section {
                Button("Find Hotkey Listener") {
                    guard let app = NSApp.delegate as? Jump else { return }
                    observers = HotkeyInspector.observers()
                    answer = HotkeyInspector.check(code: draft.code, modifiers: draft.modifiers, registered: app.activeKeys)
                }
                if !observers.isEmpty {
                    Text("Keyboard event observers (specific shortcuts unknown) · " + observers)
                        .font(.callout).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Checks registered global shortcuts without pressing the keys. App menus and passive listeners can still use the same keys.")
            }
            Section {
                Button("Restore All Keyboard Defaults…") { resetting = true }
                    .confirmationDialog("Replace all keyboard assignments on this Mac?", isPresented: $resetting) {
                        Button("Restore Defaults", role: .destructive) { save(ShortcutMap()) }
                    }
            }
        }
        .onAppear { loadAction() }
        .onChange(of: action) { loadAction() }
    }
}
