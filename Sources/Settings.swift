import AppKit
import SwiftUI

enum PointerPermission {
    static var pane: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        if version.majorVersion >= 27 {
            return version.majorVersion > 27 || version.minorVersion >= 4
                ? "System & App Protection Override" : "Device Control and Data Access"
        }
        return "Accessibility"
    }
    static var instructions: String {
        "In Privacy & Security → \(pane), turn on Mac Cursor Jump. If it’s missing, add the installed app. This gives the app broad control. You can also keep using a nudge."
    }

    static func open(_ launch: (URL) -> Bool) -> Bool {
        for pane in ["com.apple.preference.security?Privacy_Accessibility",
                     "com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility",
                     "com.apple.settings.PrivacySecurity.extension"] {
            if let url = URL(string: "x-apple.systempreferences:" + pane), launch(url) { return true }
        }
        return false
    }

    static func test() {
        var urls = [URL]()
        let opened = open { urls.append($0); return urls.count == 2 }
        // Older Foundation treats these deep links as opaque URLs without a query.
        let expected = ["x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
                        "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility",
                        "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension"]
        precondition(opened && urls.map(\.absoluteString) == Array(expected.prefix(2)))
        urls.removeAll()
        let rejected = open { urls.append($0); return false }
        precondition(!rejected && urls.map(\.absoluteString) == expected)
        print("Pointer permission links and fallback passed")
    }
}

/// Each Mac keeps its own preferences. No peer addresses are stored here.
final class CursorSettings: ObservableObject {
    static let shared = CursorSettings()
    private let defaults: UserDefaults
    var onChange: (() -> Void)?

    @Published private(set) var map: ShortcutMap
    @Published var leftTap: String { didSet { defaults.set(leftTap, forKey: "leftTap") } }
    @Published var rightTap: String { didSet { defaults.set(rightTap, forKey: "rightTap") } }

    func store(_ newMap: ShortcutMap) {
        defaults.set(try? JSONEncoder().encode(newMap), forKey: "shortcuts.v1")
        map = newMap
    }

    @Published var sticky: Bool { didSet { save("sticky", sticky, oldValue) } }
    @Published var preferIPv4: Bool { didSet { save("preferIPv4", preferIPv4, oldValue) } }
    @Published var stopped: Bool { didSet { save("stopped", stopped, oldValue) } }
    @Published var findKeyEnabled: Bool { didSet { save("findKeyEnabled", findKeyEnabled, oldValue) } }
    @Published var switchKeys: Bool { didSet { save("switchKeys", switchKeys, oldValue) } }
    @Published var monitorKeys: Bool { didSet { save("monitorKeys", monitorKeys, oldValue) } }
    @Published var gestures: Bool { didSet { save("gestures", gestures, oldValue) } }
    @Published var borders: Bool { didSet { save("borders", borders, oldValue) } }
    @Published var automatic: Bool { didSet { save("automatic", automatic, oldValue) } }
    @Published var relay: Bool { didSet { save("relay", relay, oldValue) } }
    @Published var reverseOrder: Bool { didSet { save("reverseOrder", reverseOrder, oldValue) } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: "shortcuts.v1"),
           let saved = try? JSONDecoder().decode(ShortcutMap.self, from: data), saved.problem == nil {
            map = saved
        } else { map = ShortcutMap() }
        leftTap = defaults.string(forKey: "leftTap") ?? "m3"
        rightTap = defaults.string(forKey: "rightTap") ?? "m5"
        sticky = defaults.object(forKey: "sticky") as? Bool ?? true
        preferIPv4 = defaults.object(forKey: "preferIPv4") as? Bool ?? (Layout.local?.peerHost?.hasSuffix(".local") == true)
        stopped = defaults.bool(forKey: "stopped")
        findKeyEnabled = defaults.object(forKey: "findKeyEnabled") as? Bool ?? true
        switchKeys = defaults.object(forKey: "switchKeys") as? Bool ?? true
        monitorKeys = defaults.object(forKey: "monitorKeys") as? Bool ?? true
        gestures = defaults.object(forKey: "gestures") as? Bool ?? true
        borders = defaults.object(forKey: "borders") as? Bool ?? true
        automatic = defaults.object(forKey: "automatic") as? Bool ?? true
        relay = defaults.bool(forKey: "relay")
        reverseOrder = defaults.bool(forKey: "reverseOrder")
    }

    private func save(_ key: String, _ value: Bool, _ previous: Bool) {
        guard value != previous else { return }
        defaults.set(value, forKey: key)
        onChange?()
    }
}

private final class SettingsContext: ObservableObject {
    @Published var tab = 0
    @Published var role = ""
    @Published var peer = ""
    @Published var status = ""
    @Published var displays: [String] = []
    @Published var canPost = false
    @Published var requested = false
    @Published var canRelay = false
    @Published var input = InputStatus()
    @Published var handoff = "Not tested"
    var toggleSharing: () -> Void = {}
    var checkPeer: () -> Void = {}
    var setupGestures: () -> Void = {}
    var requestPermission: () -> Void = {}
    var previewBorder: () -> Void = {}
}

/// The menu bar application owns one nonmodal settings window.
final class SettingsWindow {
    private let context = SettingsContext()
    private var window: NSWindow?

    func selectConnection() { context.tab = 3 }
    private var testID: UUID?

    func startTest() {
        let id = UUID()
        testID = id
        context.handoff = "Move the pointer across the shared edge within 20 seconds."
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, self.testID == id else { return }
            self.testID = nil
            self.context.handoff = "No crossing detected. Connection unconfirmed."
        }
    }

    func endTest(crossed: Bool) {
        guard testID != nil || !crossed else { return }
        testID = nil
        context.handoff = crossed ? "Live Universal Control cursor event detected." : "Not tested"
    }

    func update(input: InputStatus) {
        if input != context.input { context.input = input }
    }
    func update(status: String) { context.status = status }
    func update(displays: [String]) { context.displays = displays }
    func update(canPost: Bool) {
        context.canPost = canPost
        if canPost { context.requested = false }
    }
    func permissionRequested(opened: Bool) { context.requested = opened }

    func show(role: String, peer: String, status: String, displays: [String],
              canPost: Bool, canRelay: Bool, toggleSharing: @escaping () -> Void, checkPeer: @escaping () -> Void,
              setupGestures: @escaping () -> Void, requestPermission: @escaping () -> Void,
              previewBorder: @escaping () -> Void) {
        context.role = role.uppercased()
        context.peer = peer.uppercased()
        context.status = status
        context.displays = displays
        update(canPost: canPost)
        context.canRelay = canRelay
        context.toggleSharing = toggleSharing
        context.checkPeer = checkPeer
        context.setupGestures = setupGestures
        context.requestPermission = requestPermission
        context.previewBorder = previewBorder

        if window == nil {
            let view = SettingsContent(settings: .shared, context: context)
            let panel = PreferencesWindow(contentViewController: NSHostingController(rootView: view))
            panel.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            panel.isReleasedWhenClosed = false
            panel.title = "Mac Cursor Jump Settings"
            panel.contentMinSize = NSSize(width: 494, height: 400)
            panel.setContentSize(NSSize(width: 568, height: 536))
            panel.center()
            panel.setFrameAutosaveName("MacCursorJumpSettings")
            window = panel
        }
        NSApp.activate()
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
    }
}

// An accessory app may have no Edit or Window menu to supply these shortcuts.
private final class PreferencesWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) { performClose(sender) }
}

private struct SettingsContent: View {
    @ObservedObject var settings: CursorSettings
    @ObservedObject var context: SettingsContext

    var body: some View {
        TabView(selection: $context.tab) {
            controls.tag(0).tabItem { Label("Controls", systemImage: "keyboard") }
            displays.tag(1).tabItem { Label("Displays", systemImage: "display.2") }
            HotkeyView(settings: settings).tag(2).tabItem { Label("Hotkeys", systemImage: "command") }
            connection.tag(3).tabItem { Label("Connection", systemImage: "link") }
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .frame(minWidth: 494, idealWidth: 568, minHeight: 400, idealHeight: 536)
    }

    private var controls: some View {
        Form {
            Section {
                Toggle("Find pointer on current display   " + settings.map.label(.find), isOn: $settings.findKeyEnabled)
                Toggle("Switch Macs with shortcuts", isOn: $settings.switchKeys).disabled(settings.stopped)
                LabeledContent("Move to M3", value: settings.map.label(.m3))
                    .disabled(settings.stopped || !settings.switchKeys)
                LabeledContent("Move to M5", value: settings.map.label(.m5))
                    .disabled(settings.stopped || !settings.switchKeys)
            } header: {
                Text("Keyboard on \(context.role)")
            } footer: {
                Text("Change keyboard assignments in Hotkeys. Click a window on the destination Mac to type there.")
            }

            Section {
                Toggle("Use TipTap gestures", isOn: $settings.gestures).disabled(settings.stopped)
                gesture("TipTap left", $settings.leftTap)
                gesture("TipTap right", $settings.rightTap)
                Button("Set Up BetterTouchTool…", action: context.setupGestures)
                    .disabled(settings.stopped || !settings.gestures)
            } header: {
                Text("Magic Mouse and trackpad")
            } footer: {
                Text("Set up the gestures in BetterTouchTool on the Mac connected to your input device.")
            }
        }
    }

    private var orderedDisplays: [String] {
        guard settings.reverseOrder, let primary = context.displays.first else { return context.displays }
        return [primary] + context.displays.dropFirst().reversed()
    }

    private var displays: some View {
        Form {
            Section {
                Toggle("Cycle displays on this Mac", isOn: $settings.monitorKeys)
                Group {
                    LabeledContent("Next display", value: settings.map.label(.next))
                    LabeledContent("Previous display", value: settings.map.label(.previous))
                    Toggle("Reverse the cycle", isOn: $settings.reverseOrder)
                }
                .disabled(!settings.monitorKeys)
            } footer: {
                Text("The pointer lands in the center. Change shortcuts in Hotkeys.")
            }
            Section("Inactive Mac") {
                Toggle("Outline every display in red", isOn: $settings.borders)
                LabeledContent {
                    Button("Preview", action: context.previewBorder)
                } label: {
                    Label {
                        Text("One physical pixel")
                    } icon: {
                        Image(systemName: "rectangle").foregroundStyle(.red)
                    }
                }
            }
            Section {
                if orderedDisplays.isEmpty {
                    Text("No connected displays").foregroundStyle(.secondary)
                } else {
                    ForEach(Array(orderedDisplays.enumerated()), id: \.offset) { index, name in
                        HStack {
                            Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary)
                            Text(name)
                            Spacer()
                            if index == 0 { Text("Primary").foregroundStyle(.secondary) }
                        }
                    }
                }
            } header: {
                Text("Display order on \(context.role)")
            } footer: {
                Text("The cycle starts on the primary display, follows the screen arrangement and wraps around.")
            }
        }
    }

    private var inputSection: some View {
        Section {
            LabeledContent {
                Text(context.input.pointer)
            } label: {
                Label("Pointer", systemImage: "cursorarrow")
            }
            LabeledContent {
                Text(context.input.keyboard)
            } label: {
                Label("Keyboard", systemImage: "keyboard")
            }
            Toggle("Sticky destination", isOn: $settings.sticky)
                .help("Ignore repeat jumps on the selected Mac. Release it from the menu or choose another Mac.")
            if settings.sticky {
                LabeledContent("Selected Mac", value: context.input.destination)
            }
            if !context.input.warning.isEmpty {
                Label(context.input.warning, systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("Last reported by Universal Control")
        } footer: {
            Text("Sticky mode keeps repeat commands from recentering the pointer. Local input can still switch Macs. Click the destination window to move keyboard focus.")
        }
    }

    private var connection: some View {
        Form {
            Section {
                if !settings.stopped {
                    Button("Test Connectivity", action: context.checkPeer)
                    LabeledContent("Universal Control", value: context.handoff)
                }
                LabeledContent(settings.stopped ? "Sharing" : "SSH helper", value: context.status.isEmpty ? (settings.stopped ? "Stopped" : "Not checked") : context.status)
                Button(settings.stopped ? "Resume App Sharing" : "Break Connection and Stop Sharing",
                       action: context.toggleSharing)
                if !context.input.layout.isEmpty {
                    Label(context.input.layout, systemImage: "display.trianglebadge.exclamationmark")
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !context.input.edge.isEmpty {
                    Label(context.input.edge, systemImage: "exclamationmark.triangle")
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button("Open Displays Settings…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
            } header: {
                Text(settings.stopped ? "App sharing stopped" : "Connection to " + context.peer)
            } footer: {
                Text("Stop blocks app handoffs until resumed and requests disconnection of ALL Universal Control devices. To prevent macOS reconnecting, turn off pointer and keyboard sharing in Displays → Advanced.")
            }
            if !settings.stopped { inputSection }
            Section {
                Toggle("Cross the shared edge automatically", isOn: $settings.automatic).disabled(settings.stopped)
                LabeledContent("Pointer control", value: context.canPost ? "Allowed" : "Permission needed")
                if !context.canPost {
                    HStack {
                        Button(context.requested ? "Open Privacy Settings…" : "Request Pointer Control…",
                               action: context.requestPermission)
                        Button("Show App in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                        }
                    }
                    Text(PointerPermission.instructions)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if context.requested {
                        Label("Access is still off. If macOS asks you to quit and reopen the app, do so to apply the change.",
                              systemImage: "info.circle")
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } header: {
                Text("Universal Control")
            } footer: {
                Text("Keep the Macs linked through Universal Control. If the pointer stops at the edge, nudge left toward M3 or right toward M5.")
            }
            Section {
                Toggle("Coordinate with \(context.peer) over SSH", isOn: $settings.relay)
                    .disabled(settings.stopped || !context.canRelay)
                Toggle("Use IPv4 for coordination", isOn: $settings.preferIPv4)
                    .help("Avoid slow IPv6 connections to local peers. Turn off for IPv6-only networks.")
                    .disabled(settings.stopped || !settings.relay || !context.canRelay)
            } header: {
                Text("Between Macs")
            } footer: {
                if context.canRelay {
                    Text("This lets you switch back when keyboard focus stays behind. Allow Local Network access on both Macs.")
                } else {
                    Text("This Mac has no paired SSH configuration. Click a window on the Mac holding the pointer before switching back.")
                }
            }
        }
    }

    private func gesture(_ title: String, _ binding: Binding<String>) -> some View {
        Picker(title, selection: binding) {
            Text("Off").tag("")
            ForEach(JumpAction.allCases.filter { $0 != .stop }, id: \.self) { action in
                Text(action.title).tag(action.rawValue)
            }
        }
        .disabled(settings.stopped || !settings.gestures)
    }
}
