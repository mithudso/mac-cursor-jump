import AppKit
import Carbon
import OSLog

let log = Logger(subsystem: "io.mithudso.MacCursorJump", category: "handoff")

enum Side: String {
    case m5, m3
    var action: JumpAction { self == .m3 ? .m3 : .m5 }
    var destination: Side { self == .m5 ? .m3 : .m5 }
    var direction: CGFloat { self == .m5 ? -1 : 1 }
    var edge: String { self == .m5 ? "left" : "right" }
}

// Two pointer commands and a non-moving check use the existing SSH connection.
// A short-lived file in the logged-in user's private cache lets the SSH
// command notify the GUI copy without launching a second hotkey process.
enum PeerAction: String {
    case expect, stage, check

    func arguments(for peer: Side, sent: Int64, ipv4: Bool) -> [String]? {
        guard peer.destination.canRelay, let alias = Layout.local?.peerAlias else { return nil }
        var args = ["-nT", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes",
                    "-oConnectTimeout=3", "-oForwardAgent=no", "-oClearAllForwardings=yes"]
        if ipv4 { args.insert("-4", at: 0) }
        // A dedicated profile avoids opening unrelated includes in the user's general config.
        if Layout.local?.useLocalSSHConfig == true {
            let file = Layout.sshConfig
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
                  attrs[.type] as? FileAttributeType == .typeRegular,
                  (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                  let mode = attrs[.posixPermissions] as? NSNumber, mode.intValue & 0o022 == 0 else { return nil }
            args += ["-F", file.path]
        }
        if let host = Layout.local?.peerHost { args += ["-oHostName=" + host] }
        let stamp = self == .check ? "" : " \(sent)"
        return args + [alias,
            "exec \"$HOME/Applications/Mac Cursor Jump.app/Contents/MacOS/MacCursorJump\" --peer \(peer.rawValue) \(rawValue)\(stamp)"]
    }
}

let mailbox = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Caches/io.mithudso.MacCursorJump", isDirectory: true)
let request = mailbox.appendingPathComponent("request")

enum LocalCommand: String {
    case m3, m5, settings, install, remove, status, check, report, permission
    static func read(_ text: String, at now: TimeInterval) -> LocalCommand? {
        let fields = text.split(separator: " ")
        guard fields.count == 2, let stamp = Double(fields[0]), stamp <= now, now - stamp < 2 else { return nil }
        return LocalCommand(rawValue: String(fields[1]))
    }
}
let localRequest = mailbox.appendingPathComponent("local")
let peerQueue = DispatchQueue(label: "io.mithudso.MacCursorJump.peer")
private var peerEpoch = 0
private var runningPeer: Process?

// Launch and cancellation are serialized on the main thread. Only the wait runs off-main.
func cancelPeer() {
    peerEpoch += 1
    if let runningPeer, runningPeer.isRunning { runningPeer.terminate() }
    runningPeer = nil
}

func requestPeer(_ peer: Side, _ action: PeerAction) {
    guard !CursorSettings.shared.stopped, CursorSettings.shared.relay, peer.destination.canRelay else { return }
    if action == .check, runningPeer != nil {
        (NSApp.delegate as? Jump)?.peerStatus = "Transfer in progress. Check again shortly."
        return
    }
    let epoch = peerEpoch
    let sent = PeerIntent.wallTime
    let ipv4 = CursorSettings.shared.preferIPv4
    peerQueue.async {
        sendPeer(peer, action, epoch, sent, ipv4)
    }
}

private func sendPeer(_ peer: Side, _ action: PeerAction, _ epoch: Int, _ sent: Int64, _ ipv4: Bool) {
    func finish(_ message: String, summary: String? = nil) {
        DispatchQueue.main.async {
            guard epoch == peerEpoch else { return }
            runningPeer = nil
            guard let app = NSApp.delegate as? Jump else { return }
            app.peerStatus = message
            if let summary {
                app.peerLayoutProblem = app.side.peerSeamWarning(summary)
                if app.peerLayoutProblem == nil { app.peerStatus = "Helper reachable · crossing heights match" }
                else { app.peerStatus = "Check display arrangement" }
                log.notice("Peer geometry matched \(app.peerLayoutProblem == nil)")
            }
            if action == .stage && message != "OK" { app.cancelHandoff() }
            app.updateInputStatus()
        }
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
    guard let args = action.arguments(for: peer, sent: sent, ipv4: ipv4) else {
        finish("Check the local SSH profile")
        return
    }
    process.arguments = args
    process.standardInput = FileHandle.nullDevice
    let errors = Pipe()
    process.standardOutput = errors
    process.standardError = errors
    do {
        let launched = try DispatchQueue.main.sync { () -> Bool in
            guard epoch == peerEpoch, !CursorSettings.shared.stopped, CursorSettings.shared.relay else { return false }
            if action != .check, Double(PeerIntent.wallTime - sent) / 1000 >= PeerIntent.lifetime {
                finish("Transfer expired")
                return false
            }
            try process.run()
            runningPeer = process
            return true
        }
        guard launched else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + (action == .check ? 10 : PeerIntent.lifetime)) {
            if process.isRunning { process.terminate() }
        }
        // Do not copy login messages, addresses or file names into the logs.
        var tail = Data()
        let input = errors.fileHandleForReading
        while true {
            let chunk = input.availableData
            if chunk.isEmpty { break }
            tail.append(chunk)
            if tail.count > 8192 { tail = Data(tail.suffix(8192)) }
        }
        let diagnostic = String(decoding: tail, as: UTF8.self).lowercased()
        process.waitUntilExit()
        let reason: String
        if process.terminationStatus == 0 { reason = "OK" }
        else if process.terminationReason == .uncaughtSignal { reason = "Peer request timed out" }
        else if diagnostic.contains("no route to host") || diagnostic.contains("network is unreachable") ||
                    diagnostic.contains("operation not permitted") { reason = "Check Local Network access" }
        else if diagnostic.contains("permission denied") { reason = "SSH access unavailable" }
        else if diagnostic.contains("host key") { reason = "Unverified SSH host" }
        else if diagnostic.contains("could not resolve") { reason = "Peer name unavailable" }
        else if process.terminationStatus == 75 { reason = "Transfer expired. Check the clocks and connection." }
        else if process.terminationStatus == 69 { reason = "Peer helper inactive" }
        else { reason = "Peer unavailable" }
        log.notice("Peer \(action.rawValue, privacy: .public) status \(process.terminationStatus) \(reason, privacy: .public)")
        if action == .check, process.terminationStatus == 0 {
            let prefix = "mcj-edge "
            let line = diagnostic.split(separator: "\n").last { $0.hasPrefix(prefix) }
            finish(reason, summary: line.map { String($0.dropFirst(prefix.count)) } ?? "")
        } else { finish(reason) }
    } catch {
        finish("Could not start peer request")
    }
}

func cursor() -> CGPoint? { CGEvent(source: nil)?.location }

func dragging() -> Bool {
    (0...4).contains {
        guard let button = CGMouseButton(rawValue: UInt32($0)) else { return false }
        return CGEventSource.buttonState(.combinedSessionState, button: button)
    }
}

func validLayout(_ side: Side) -> Bool {
    side.layoutWarning == nil
}

@discardableResult
func centerHere(_ frame: CGRect = CGDisplayBounds(CGMainDisplayID())) -> Bool {
    guard !dragging(), !frame.isEmpty else { return false }
    let target = CGPoint(x: floor(frame.midX), y: floor(frame.midY))
    guard CGWarpMouseCursorPosition(target) == .success, let actual = cursor(),
          abs(actual.x - target.x) < 2, abs(actual.y - target.y) < 2 else { return false }
    log.notice("Display center verified")
    return true
}

// MacBook keyboards translate Fn-left/right to Home/End. Accept both
// representations of the synthesized Fn flag. Never register ordinary arrows.
let signature: UInt32 = 0x4D434A50
final class Jump: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let side: Side
    var item: NSStatusItem!
    var keys: [Chord: (token: UInt32, ref: EventHotKeyRef)] = [:]
    var nextToken: UInt32 = 1000
    var handler: EventHandlerRef?
    let settings: CursorSettings
    let preferences = SettingsWindow()
    let borders = ScreenBorders()
    let locator = Locator()
    let activity = PointerActivity()
    var termination: DispatchSourceSignal?
    var inactive = false
    var peerStatus = "" { didSet { preferences.update(status: peerStatus) } }
    var lastMonitor: (step: Int, time: TimeInterval)?
    var gestureBusy = false
    var enabledKeys: [Shortcut] { settings.map.shortcuts.filter { $0.action.enabled(settings) } }
    var activeKeys: [Shortcut] { settings.map.shortcuts.filter { keys[$0.chord] != nil } }
    var inbox: DispatchSourceFileSystemObject?
    var handoff = Handoff()
    var liveHidden: Bool?
    var pointerKnown = false
    var keyboardSide: Side?
    var visibilitySequence = 0
    var handoffNotice = ""
    var inputStatus = InputStatus()
    var lastIconStatus: InputStatus?
    var layoutProblem: String?
    var peerLayoutProblem: String?
    var edgeWarning = ""
    var displayFrames: [CGRect] = []
    var valid = false
    var awake = true
    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    var authorized: Bool { CGPreflightPostEventAccess() }

    init(side: Side, settings: CursorSettings = .shared) {
        self.side = side
        self.settings = settings
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var key = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                    EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size,
                                    nil, &key) == noErr, key.signature == signature,
                  let app = NSApp.delegate as? Jump,
                  let shortcut = app.activeKeys.first(where: { app.keys[$0.chord]?.token == key.id })
            else { return OSStatus(eventNotHandledErr) }
            app.performAction(shortcut.action)
            return noErr
        }, 1, &spec, nil, &handler)
        if status == noErr { registerKeys() }
        settings.onChange = { [weak self] in
            guard let self else { return }
            self.cancelHandoff(clearSelection: !self.settings.sticky || self.settings.stopped)
            if !self.settings.relay { self.peerLayoutProblem = nil; self.peerStatus = "" }
            if Set(self.enabledKeys.map(\.chord)) != Set(self.keys.keys) { self.registerKeys() }
            self.refresh()
        }
        signal(SIGTERM, SIG_IGN)
        let signalSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        signalSource.setEventHandler { NSApp.terminate(nil) }
        signalSource.resume()
        termination = signalSource
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "rectangle.2.swap", accessibilityDescription: "Mac Cursor Jump")
        if item.button?.image == nil { item.button?.title = "⇆" }
        item.button?.toolTip = "Mac Cursor Jump"
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        NotificationCenter.default.addObserver(self, selector: #selector(refresh),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            nc.addObserver(self, selector: #selector(sleeping), name: name, object: nil)
        }
        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            nc.addObserver(self, selector: #selector(waking), name: name, object: nil)
        }
        listenForPeer()
        refresh()
        observeActivity()
        if CommandLine.arguments.contains("--settings") { showSettings() }
        if CommandLine.arguments.contains("--request") && !authorized { ask() }
        if CommandLine.arguments.contains("--check-peer") { checkPeer() }
    }

    @discardableResult
    func registerKeys(_ requested: [Shortcut]? = nil, atomic: Bool = false) -> Bool {
        let desired = requested ?? enabledKeys
        let wanted = Set(desired.map(\.chord))
        var pending = [Chord: (token: UInt32, ref: EventHotKeyRef)]()
        for shortcut in desired where keys[shortcut.chord] == nil {
            nextToken &+= 1
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: signature, id: nextToken)
            let result = RegisterEventHotKey(UInt32(shortcut.chord.code), shortcut.chord.modifiers,
                                            id, GetApplicationEventTarget(), 0, &ref)
            if result == noErr, let ref { pending[shortcut.chord] = (nextToken, ref) }
            else {
                log.error("Hotkey registration failed: \(result)")
                if atomic {
                    for key in pending.values { UnregisterEventHotKey(key.ref) }
                    return false
                }
            }
        }
        for chord in Set(keys.keys).subtracting(wanted) {
            if let key = keys.removeValue(forKey: chord) { UnregisterEventHotKey(key.ref) }
        }
        keys.merge(pending) { _, new in new }
        return keys.count == desired.count
    }

    @objc func sleeping() {
        awake = false
        resetInput()
        preferences.endTest(crossed: false)
        activity.stop()
        borders.setInactive(false)
    }

    @objc func waking() {
        awake = true
        refresh()
        observeActivity()
    }

    @objc func refresh() {
        let displays = Display.current
        let frames = displays.map(\.bounds)
        let framesChanged = frames != displayFrames
        if framesChanged {
            cancelHandoff(clearSelection: true)
            displayFrames = frames
            edgeWarning = ""
            peerLayoutProblem = nil
        }
        layoutProblem = side.layoutWarning
        valid = !settings.stopped && layoutProblem == nil
        if !valid { cancelHandoff(clearSelection: true) }
        preferences.update(displays: displays.map(\.name))
        updateInputStatus()
        preferences.update(canPost: authorized)
        borders.setInactive(awake && settings.borders && inactive)
        if framesChanged { borders.refresh() }
        report()
    }
    func report() {
        let state = "role=\(side.rawValue) shortcuts=\(activeKeys.map(\.id).sorted()) layout=\(valid) automatic=\(authorized) stopped=\(settings.stopped) relay=\(!settings.stopped && settings.relay && side.canRelay) inactive=\(inactive) outlines=\(borders.visibleCount) displays=\(Display.current.count) sticky=\(settings.sticky) pointer=\(inputStatus.pointer) keyboard=\(inputStatus.keyboard) destination=\(inputStatus.destination)"
        log.notice("Ready \(state, privacy: .public)")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector? = nil) {
            let row = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            row.target = self
        }
        add("Mac Cursor Jump  ·  " + side.rawValue.uppercased())
        if settings.stopped { add("App sharing stopped") }
        else if !valid { add("Display arrangement changed") }
        if !settings.stopped {
            add("Pointer  " + inputStatus.pointer + "     Keyboard  " + inputStatus.keyboard)
            if settings.sticky && handoff.selected != nil {
                add("Release destination · " + inputStatus.destination, #selector(releaseDestination))
            }
            if !inputStatus.warning.isEmpty { add(inputStatus.warning) }
            if !inputStatus.layout.isEmpty || !inputStatus.edge.isEmpty {
                add("Check shared edge…", #selector(showConnection))
            }
        }
        if peerStatus == "OK" { add("Peer helper reachable at last request") }
        if peerStatus != "" && peerStatus != "OK" {
            add(peerStatus)
        }
        if keys.count != enabledKeys.count { add("Some shortcuts are unavailable") }
        if !settings.stopped && settings.automatic && !authorized {
            add("Nudge " + side.edge + " after the shortcut")
            add("Enable automatic crossing…", #selector(ask))
        }
        menu.addItem(.separator())
        if valid { add("Jump to " + side.destination.rawValue.uppercased() + shortcutHint(side.destination.action), #selector(jump)) }
        add("Find Pointer on Current Display" + shortcutHint(.find), #selector(locate))
        if !settings.stopped {
            add("Move to " + side.rawValue.uppercased() + shortcutHint(side.action), #selector(returnHere))
        }
        add("Center on this Mac" + shortcutHint(.center), #selector(center))
        add("Next display" + shortcutHint(.next), #selector(nextDisplay))
        add("Previous display" + shortcutHint(.previous), #selector(previousDisplay))
        if !settings.stopped { add("Test Connectivity…" + shortcutHint(.test), #selector(testConnection)) }
        add(settings.stopped ? "Resume App Sharing" : "Break Connection and Stop Sharing (All Devices)" + shortcutHint(.stop), #selector(toggleSharing))
        menu.addItem(.separator())
        add("Settings…" + shortcutHint(.settings), #selector(showSettings))
        add("Remove TipTaps from BetterTouchTool", #selector(removeGestures))
        menu.addItem(.separator())
        add("Quit Mac Cursor Jump", #selector(quit))
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return true
    }

    @objc func showSettings() {
        preferences.show(role: side.rawValue, peer: side.destination.rawValue, status: peerStatus,
                         displays: Display.current.map(\.name), canPost: authorized, canRelay: side.canRelay,
                         toggleSharing: { [weak self] in self?.toggleSharing() },
                         checkPeer: { [weak self] in self?.checkPeer() },
                         setupGestures: { [weak self] in self?.tipTap(.install, interactive: true) },
                         requestPermission: { [weak self] in self?.ask() },
                         previewBorder: { [weak self] in self?.borders.preview() })
    }

    @objc func removeGestures() { tipTap(.remove, interactive: true) }
    func tipTap(_ action: LocalCommand, interactive: Bool) {
        guard !gestureBusy else { return }
        gestureBusy = true
        let done: (String) -> Void = { [weak self] message in
            DispatchQueue.main.async {
                self?.gestureBusy = false
                log.notice("BetterTouchTool \(message, privacy: .public)")
                if interactive {
                    let alert = NSAlert()
                    alert.messageText = "BetterTouchTool"
                    alert.informativeText = message
                    alert.runModal()
                }
            }
        }
        switch action {
        case .install: TipTap.install(completion: done)
        case .remove: TipTap.uninstall(completion: done)
        default: TipTap.status(completion: done)
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        preferences.update(canPost: authorized)
    }

    @objc func ask() {
        if !authorized { _ = CGRequestPostEventAccess() }
        let granted = authorized
        preferences.update(canPost: granted)
        if !granted {
            // macOS can silently decline a repeated prompt. Always give the user
            // a route to the correct switch when the preflight is still false.
            let opened = PointerPermission.open { NSWorkspace.shared.open($0) }
            preferences.permissionRequested(opened: opened)
            log.notice("Pointer permission still needed. Opened privacy settings \(opened)")
            if !opened {
                let alert = NSAlert()
                alert.messageText = "Open System Settings to allow pointer control"
                alert.informativeText = PointerPermission.instructions
                alert.runModal()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.preferences.update(canPost: self.authorized)
        }
    }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func showConnection() {
        showSettings()
        preferences.selectConnection()
    }

    @objc func testConnection() {
        showConnection()
        checkPeer()
    }

    @objc func checkPeer() {
        guard !settings.stopped else { return }
        preferences.startTest()
        guard settings.relay && side.canRelay else {
            peerStatus = side.canRelay ? "SSH coordination off" : "SSH peer not configured"
            return
        }
        peerStatus = "Checking…"
        requestPeer(side.destination, .check)
    }
    @objc func returnHere() { selectMac(side) }
    @objc func center() {
        guard awake, !dragging() else { return }
        guard allowLocalAction() else { return }
        centerHere()
    }

    func listenForPeer() {
        do {
            try FileManager.default.createDirectory(at: mailbox, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { log.error("Cannot prepare local peer inbox"); return }
        let fd = open(mailbox.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return }
        let watch = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        watch.setCancelHandler { close(fd) }
        watch.setEventHandler { [weak self] in
            guard let self else { return }
            self.readCommand()
            guard let body = try? String(contentsOf: request, encoding: .utf8) else { return }
            try? FileManager.default.removeItem(at: request)
            guard !self.settings.stopped, self.side.canRelay, self.settings.relay,
                  let intent = PeerIntent.read(body, wall: PeerIntent.wallTime), self.awake,
                  self.valid, validLayout(self.side), !dragging() else { return }
            self.receive(intent)
        }
        inbox = watch
        watch.resume()
    }

    func readCommand() {
        guard let body = try? String(contentsOf: localRequest, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: localRequest)
        guard let command = LocalCommand.read(body, at: now), awake else { return }
        switch command {
        case .m3, .m5:
            if settings.gestures, !settings.stopped,
               let action = JumpAction(rawValue: command == .m3 ? settings.leftTap : settings.rightTap) {
                performAction(action)
            }
        case .settings: showSettings()
        case .permission: ask()
        case .check: checkPeer()
        case .report: report()
        case .install, .remove, .status: tipTap(command, interactive: false)
        }
    }

    @objc func nextDisplay() { cycle(1) }
    @objc func previousDisplay() { cycle(-1) }

    func cycle(_ step: Int) {
        guard awake, !dragging(), let point = cursor() else { return }
        if let lastMonitor, lastMonitor.step == step && now - lastMonitor.time < 0.10 { return }
        guard let display = Display.target(Display.current, from: point, step: step,
                                          reverse: settings.reverseOrder) else { return }
        lastMonitor = (step, now)
        guard allowLocalAction() else { return }
        if centerHere(display.bounds) { log.notice("Monitor step \(step) verified") }
    }

    func selectMac(_ target: Side) {
        guard !settings.stopped, awake, !dragging() else { return }
        let route = handoff.choose(here: side, target: target, pointer: livePointer,
                                   sticky: settings.sticky, now: now, wall: PeerIntent.wallTime)
        guard route != .ignore else { return }
        cancelPeer()
        if peerStatus == "Checking…" { peerStatus = "Check cancelled" }
        handoffNotice = ""
        defer { updateInputStatus() }
        log.notice("Destination \(target.rawValue, privacy: .public)")
        switch route {
        case .ignore, .stay: break
        case .center: centerHere()
        case .depart:
            guard valid, validLayout(side) else { return }
            requestPeer(side.destination, .expect)
            stage()
        case .bringBack:
            guard valid, validLayout(side), settings.relay && side.canRelay else {
                handoff.cancel(wall: PeerIntent.wallTime)
                handoffNotice = "Use the Mac holding the pointer to switch back."
                return
            }
            requestPeer(side.destination, .stage)
        }
    }

    @objc func jump() { selectMac(side.destination) }

    func stage() {
        guard awake, valid, validLayout(side), !dragging(), liveHidden != true else { return }
        let currentGeneration = handoff.generation
        let staged = now
        let p = side.exitPoint
        let sign = side.direction
        guard settings.automatic, authorized, peerLayoutProblem == nil, let source = CGEventSource(stateID: .hidSystemState) else {
            if CGWarpMouseCursorPosition(side.waitingPoint) == .success {
                log.notice("Staged at edge for manual crossing")
            }
            return
        }
        // A warp by itself does not ask Universal Control to transfer input.
        let near = CGPoint(x: p.x - 12 * sign, y: p.y)
        guard CGWarpMouseCursorPosition(near) == .success else { return }
        log.notice("Staged for automatic crossing")
        for i in 0..<2 {
            DispatchQueue.main.asyncAfter(deadline: .now()+0.08+Double(i)*0.024) { [weak self] in
                guard let self, currentGeneration == self.handoff.generation, self.awake, self.valid, self.liveHidden != true,
                      !Self.inputSince(staged), !dragging(), let current = cursor(),
                      abs(current.x - (i == 0 ? near.x : p.x)) < 2, abs(current.y - p.y) < 2 else { return }
                let location = CGPoint(x: p.x + sign * CGFloat(8*i), y: p.y)
                guard let motion = CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                                           mouseCursorPosition: location, mouseButton: .left) else { return }
                motion.setIntegerValueField(.mouseEventDeltaX, value: Int64(sign) * (i == 0 ? 12 : 8))
                motion.post(tap: .cghidEventTap)
                if i == 1 { log.notice("Posted outward pointer movement") }
            }
        }
    }

    func applicationWillTerminate(_ note: Notification) {
        preferences.endTest(crossed: false)
        activity.stop()
        cancelPeer()
        termination?.cancel()
        inbox?.cancel()
        for key in keys.values { UnregisterEventHotKey(key.ref) }
        if let handler { RemoveEventHandler(handler) }
    }
}

if CommandLine.arguments.contains("--test") {
    let suite = "MacCursorJump.test." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    let isolated = CursorSettings(defaults: defaults)
    let app = Jump(side: .m3, settings: isolated)
    precondition(app.enabledKeys.count == 9)
    isolated.stopped = true
    precondition(CursorSettings(defaults: defaults).stopped)
    precondition(app.enabledKeys.count == 5 && app.enabledKeys.allSatisfy { $0.action != .m3 && $0.action != .m5 })
    isolated.monitorKeys = false
    precondition(app.enabledKeys.map(\.id) == [JumpAction.find.id])
    isolated.findKeyEnabled = false
    precondition(app.enabledKeys.isEmpty)
    isolated.stopped = false
    precondition(app.enabledKeys.count == 4 && !CursorSettings(defaults: defaults).stopped)
    ShortcutMap.test(defaults: defaults)
    let shortcuts = ShortcutMap().shortcuts
    defaults.removePersistentDomain(forName: suite)
    precondition(HotkeyInspector.check(code: kVK_ANSI_M, modifiers: UInt32(controlKey | optionKey | cmdKey),
                                        registered: shortcuts).contains("Find Pointer"))
    print("Stop, resume, local shortcut independence and hotkey ownership passed")
    PointerPermission.test()
    Display.test()
    ScreenBorders.test()
    PointerActivity.test()
    TipTap.test()
    precondition(Set(shortcuts.map(\.id)).count == 9)
    for step in [1, -1] {
        let bindings = shortcuts.filter { $0.action == (step > 0 ? .next : .previous) }
        precondition(bindings.count == 2)
        precondition(bindings.allSatisfy { $0.chord.code == (step > 0 ? kVK_PageUp : kVK_PageDown) })
        precondition(Set(bindings.map(\.chord.modifiers)) == [0, UInt32(kEventKeyModifierFnMask)])
    }
    precondition(LocalCommand.read("10 m3", at: 10.5) == .m3)
    precondition(LocalCommand.read("10 m5", at: 12.5) == nil)
    precondition(LocalCommand.read("10 invalid", at: 10.5) == nil)
    for side in [Side.m3, .m5] {
        let bindings = shortcuts.filter { $0.action == side.action }
        precondition(bindings.allSatisfy { $0.chord.code == (side == .m3 ? kVK_Home : kVK_End) })
        precondition(Set(bindings.map(\.chord.modifiers)) == [0, UInt32(kEventKeyModifierFnMask)])
        precondition(side.destination != side)
    }
    let main = Side.m5.layout.primary
    let above = main.offsetBy(dx: 0, dy: -main.height)
    precondition(!Side.m5.valid(main, [main.offsetBy(dx: -main.width, dy: 0)]))
    for side in [Side.m5, .m3] {
        precondition(side.valid(main, [above]))
        precondition(!side.valid(above, []))
    }
    Handoff.test()
    print("Display, keyboard focus, routing and arrival tests passed")
    exit(0)
}
guard let role = Bundle.main.object(forInfoDictionaryKey: "CursorRole") as? String,
      let side = Side(rawValue: role) else { exit(64) }
if side.canRelay && Layout.local?.enableRelay == true {
    UserDefaults.standard.register(defaults: ["relay": true])
}
let args = CommandLine.arguments
if args.count > 1 && ["--peer", "--gesture", "--command"].contains(args[1]) {
    let value: String
    let file: URL
    if args[1] == "--peer" {
        guard (args.count == 4 || args.count == 5), args[2] == role, let action = PeerAction(rawValue: args[3]),
              !UserDefaults.standard.bool(forKey: "stopped"), side.canRelay, UserDefaults.standard.bool(forKey: "relay") else { exit(69) }
        file = request
        if action == .check {
            guard args.count == 4 else { exit(64) }
            value = action.rawValue
        } else {
            guard args.count == 5,
                  let intent = PeerIntent.read(args[4] + " " + action.rawValue, wall: PeerIntent.wallTime)
            else { exit(75) }
            value = intent.message
        }
    } else {
        guard args.count == 3, let command = LocalCommand(rawValue: args[2]),
              (args[1] == "--gesture") == (Side(rawValue: args[2]) != nil) else { exit(64) }
        file = localRequest
        value = command.rawValue
    }
    guard NSRunningApplication.runningApplications(withBundleIdentifier: "io.mithudso.MacCursorJump")
            .contains(where: { $0.processIdentifier != getpid() && $0.executableURL == Bundle.main.executableURL }),
          let metadata = try? mailbox.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
          metadata.isDirectory == true, metadata.isSymbolicLink == false else { exit(69) }
    if file == request && value == PeerAction.check.rawValue {
        print("MCJ-EDGE " + side.seamSummary)
        exit(0)
    }
    let message = file == request ? value : "\(ProcessInfo.processInfo.systemUptime) \(value)"
    do { try message.write(to: file, atomically: true, encoding: .utf8) }
    catch { exit(74) }
    exit(0)
}
if args.contains("--test-hotkeys") {
    _ = NSApplication.shared
    exit(ShortcutMap.liveTest(side: side) ? 0 : 70)
}
if args.contains("--test-locator") {
    _ = NSApplication.shared
    guard !dragging(), let origin = cursor(),
          let screen = Display.current.first(where: { $0.bounds.contains(origin) }) else { exit(69) }
    let app = Jump(side: side)
    app.locate()
    guard let panel = app.locator.panel, panel.isVisible, panel.ignoresMouseEvents,
          !panel.isKeyWindow, let point = cursor(),
          abs(point.x - screen.bounds.midX) < 2, abs(point.y - screen.bounds.midY) < 2,
          abs(panel.frame.midX - point.x) < 2,
          abs(panel.frame.midY + point.y - CGDisplayBounds(CGMainDisplayID()).height) < 2 else { exit(70) }
    RunLoop.main.run(until: Date().addingTimeInterval(1.2))
    if !dragging(), cursor() == point { _ = CGWarpMouseCursorPosition(origin) }
    guard !panel.isVisible, app.locator.panel == nil else { exit(71) }
    print("Current display center, click-through locator and dismissal passed")
    exit(0)
}
if args.contains("--test-borders") { ScreenBorders.liveTest(); exit(0) }
if args.contains("--test-displays") {
    // Exercise the actual local cycle without posting keys to the user's active application.
    _ = NSApplication.shared
    let displays = Display.current
    let probe = Jump(side: side)
    func idle() -> Bool {
        !dragging() && CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved) > 1.5
    }
    guard idle(), let start = cursor(),
          let index = displays.firstIndex(where: { $0.bounds.contains(start) }) else { exit(75) }
    let delta = probe.settings.reverseOrder ? -1 : 1
    var last = start
    for (step, i) in [(1, (index + delta + displays.count) % displays.count), (-1, index)] {
        guard !dragging(), last == cursor() else { exit(75) }
        let frame = displays[i].bounds
        probe.cycle(step)
        guard let actual = cursor(), abs(actual.x - floor(frame.midX)) < 2,
              abs(actual.y - floor(frame.midY)) < 2 else { exit(1) }
        last = actual
    }
    guard !dragging(), last == cursor(), CGWarpMouseCursorPosition(start) == .success,
          let restored = cursor(), abs(restored.x - start.x) < 2, abs(restored.y - start.y) < 2 else { exit(75) }
    print("Verified next and previous display centers and restored pointer")
    exit(0)
}
let app = NSApplication.shared
let delegate = Jump(side: side)
app.setActivationPolicy(.accessory)
app.delegate = delegate
app.run()
