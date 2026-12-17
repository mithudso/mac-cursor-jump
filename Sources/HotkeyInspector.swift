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

    static func check(code: Int, modifiers: UInt32, registered: Set<UInt32>) -> String {
        if let key = shortcuts.first(where: {
            registered.contains($0.id) && $0.code == code && $0.modifiers == modifiers
        }) {
            if key.id == findKey.id { return "Mac Cursor Jump · Find Pointer" }
            if let side = key.destination { return "Mac Cursor Jump · " + side.rawValue.uppercased() }
            return "Mac Cursor Jump · " + (key.step > 0 ? "Next display" : "Previous display")
        }
        var result: Unmanaged<CFArray>?
        let status = CopySymbolicHotKeys(&result)
        let system = result?.takeRetainedValue() as? [[String: NSNumber]]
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
        return status == noErr && system != nil ? "No registered conflict found" : "Registration available · system shortcuts unknown"
    }
}

struct HotkeyView: View {
    private static let keys: [(String, Int)] = [
        ("Home / Fn ←", kVK_Home), ("End / Fn →", kVK_End),
        ("Page Up / Fn ↑", kVK_PageUp), ("Page Down / Fn ↓", kVK_PageDown),
        ("←", kVK_LeftArrow), ("→", kVK_RightArrow), ("↑", kVK_UpArrow), ("↓", kVK_DownArrow),
        ("Space", kVK_Space), ("Tab", kVK_Tab), ("Return", kVK_Return), ("Delete", kVK_Delete),
        ("Escape", kVK_Escape)
    ] + zip("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-=[];',./`\\", [
        0,11,8,2,14,3,5,4,34,38,40,37,46,45,31,35,12,15,1,17,32,9,13,7,16,6,
        29,18,19,20,21,23,22,26,28,25,27,24,33,30,41,39,43,47,44,50,42
    ]).map { (String($0), $1) } + [122,120,99,118,96,97,98,100,101,109,103,111,105,107,113,106,64,79,80,90]
        .enumerated().map { ("F\($0.offset + 1)", $0.element) }

    @State private var code = kVK_ANSI_M
    @State private var modifiers = findKey.modifiers
    @State private var observers = ""
    @State private var answer = ""

    private func modifier(_ name: String, _ value: Int) -> some View {
        let bit = UInt32(value)
        return Toggle(name, isOn: Binding(get: { modifiers & bit != 0 }, set: { enabled in
            modifiers = enabled ? modifiers | bit : modifiers & ~bit
        }))
    }

    var body: some View {
        Form {
            Section("Check a shortcut") {
                Picker("Key (US layout)", selection: $code) {
                    ForEach(Self.keys, id: \.1) { key in Text(key.0).tag(key.1) }
                }
                modifier("Control ⌃", controlKey)
                modifier("Option ⌥", optionKey)
                modifier("Command ⌘", cmdKey)
                modifier("Shift ⇧", shiftKey)
                modifier("Function (Fn)", kEventKeyModifierFnMask)
                Button("Find Hotkey Listener") {
                    guard let app = NSApp.delegate as? Jump else { return }
                    observers = HotkeyInspector.observers()
                    answer = HotkeyInspector.check(code: code, modifiers: modifiers, registered: Set(app.keys.keys))
                }
            }
            Section {
                Text(answer.isEmpty ? "Select a combination to check." : answer)
                    .fixedSize(horizontal: false, vertical: true)
                if !answer.isEmpty {
                    Text("Keyboard event observers (specific shortcuts unknown) · " + observers)
                        .font(.callout).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Checks registered global shortcuts without pressing the keys. App menus and passive listeners can still use the same keys.")
            }
        }
        .onChange(of: code) { answer = "" }
        .onChange(of: modifiers) { answer = "" }
    }
}
