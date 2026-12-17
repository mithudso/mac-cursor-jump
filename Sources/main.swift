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

    func matchesArrival(_ point: CGPoint, prior: CGPoint) -> Bool {
        // A handoff jumps to the edge, whereas a manual approach typically
        // moves through the nearby pixels. Allow slight drift for a nudge.
        let inward = (entrance.x - point.x) * direction
        return inward >= -1 && inward <= 48 && abs(point.y - entrance.y) <= 14 &&
            (abs(prior.x - point.x) > 190 || abs(prior.y - point.y) > 60)
    }
    func settling(_ current: CGPoint, from arrived: CGPoint) -> Bool {
        // Permit a horizontal push to finish. Do not pull a retreating
        // pointer back, or interfere with a new movement away from the seam.
        let inward = (arrived.x - current.x) * direction
        return inward >= -3 && inward <= 140 && abs(current.y - arrived.y) <= 32
    }
}

// Two pointer commands and a non-moving check use the existing SSH connection.
// A short-lived file in the logged-in user's private cache lets the SSH
// command notify the GUI copy without launching a second hotkey process.
enum PeerAction: String {
    case expect, stage, check

    func arguments(for peer: Side) -> [String]? {
        guard peer.destination.canRelay, let alias = Layout.local?.peerAlias else { return nil }
        var args = ["-nT", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes",
                    "-oConnectTimeout=3", "-oForwardAgent=no", "-oClearAllForwardings=yes"]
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
        return args + [alias,
            "exec \"$HOME/Applications/Mac Cursor Jump.app/Contents/MacOS/MacCursorJump\" --peer \(peer.rawValue) \(rawValue)"]
    }
    static func read(_ text: String, at now: TimeInterval) -> PeerAction? {
        let fields = text.split(separator: " ")
        guard fields.count == 2, let stamp = Double(fields[0]), stamp <= now,
              now - stamp < 2 else { return nil }
        return PeerAction(rawValue: String(fields[1]))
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
    let epoch = peerEpoch
    let sent = ProcessInfo.processInfo.systemUptime
    peerQueue.async {
        guard action == .check || ProcessInfo.processInfo.systemUptime - sent < 3 else { return }
        sendPeer(peer, action, epoch)
    }
}

private func sendPeer(_ peer: Side, _ action: PeerAction, _ epoch: Int) {
    func finish(_ message: String) {
        DispatchQueue.main.async {
            guard epoch == peerEpoch else { return }
            runningPeer = nil
            (NSApp.delegate as? Jump)?.peerStatus = message
        }
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
    guard let args = action.arguments(for: peer) else {
        finish("Check the local SSH profile")
        return
    }
    process.arguments = args
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    let errors = Pipe()
    process.standardError = errors
    do {
        let launched = try DispatchQueue.main.sync { () -> Bool in
            guard epoch == peerEpoch, !CursorSettings.shared.stopped, CursorSettings.shared.relay else { return false }
            try process.run()
            runningPeer = process
            return true
        }
        guard launched else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + (action == .check ? 30 : 5)) {
            if process.isRunning { process.terminate() }
        }
        // Do not copy login messages, addresses or file names into the logs.
        let diagnostic = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).lowercased()
        process.waitUntilExit()
        let reason: String
        if process.terminationStatus == 0 { reason = "OK" }
        else if diagnostic.contains("no route to host") || diagnostic.contains("network is unreachable") ||
                    diagnostic.contains("operation not permitted") { reason = "Check Local Network access" }
        else if diagnostic.contains("permission denied") { reason = "SSH access unavailable" }
        else if diagnostic.contains("host key") { reason = "Unverified SSH host" }
        else if diagnostic.contains("could not resolve") { reason = "Peer name unavailable" }
        else if process.terminationStatus == 69 { reason = "Peer helper inactive" }
        else { reason = "Peer unavailable" }
        log.notice("Peer \(action.rawValue, privacy: .public) status \(process.terminationStatus) \(reason, privacy: .public)")
        finish(reason)
    } catch {
        finish("Could not start peer request")
    }
}

struct Routing {
    enum Action: Equatable { case leave, bringBack, center, ignore }
    var lastTarget: Side?
    var previousTime: TimeInterval = -.infinity
    var outgoing = false

    mutating func choose(here: Side, target: Side, at time: TimeInterval,
                         position: CGPoint) -> Action {
        if target == lastTarget && time - previousTime < 0.35 { return .ignore }
        previousTime = time
        lastTarget = target
        if target != here { return .leave }
        // Universal Control keeps the hidden pointer at the shared edge.
        // A local hotkey following a departure needs to stage the other Mac.
        if outgoing || here.atSeam(position, width: 1) { return .bringBack }
        return .center
    }
}

extension Side {
    func atSeam(_ point: CGPoint, width: CGFloat) -> Bool {
        let inward = (exitPoint.x - point.x) * direction
        return inward >= -16 && inward <= width && point.y >= layout.minY && point.y <= layout.maxY
    }
    func expectedArrival(_ point: CGPoint, prior: CGPoint) -> Bool {
        guard atSeam(point, width: 110) else { return false }
        let movement = (prior.x - point.x) * direction
        return abs(movement) > 5 || abs(point.y - prior.y) > 6 || movement > 0.5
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
    let primary = CGMainDisplayID()
    let others = NSScreen.screens.compactMap { screen -> CGRect? in
        guard let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              n.uint32Value != primary else { return nil }
        return CGDisplayBounds(n.uint32Value)
    }
    return side.valid(CGDisplayBounds(primary), others)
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
    var timer: Timer?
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
    var generation = 0
    var expectUntil: TimeInterval = 0
    var lastEdgeJump: TimeInterval = -.infinity
    var routing = Routing()
    var lastPosition: CGPoint?
    var cooldown: TimeInterval = 0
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
            if !self.settings.relay { cancelPeer() }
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
        timer = Timer.scheduledTimer(withTimeInterval: 0.025, repeats: true) { [weak self] _ in self?.sample() }
        timer?.tolerance = 0.004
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

    func observeActivity() {
        guard !settings.stopped else { return }
        activity.start { [weak self] hidden, live in
            guard let self, self.awake else { return }
            if live { self.preferences.endTest(crossed: true) }
            self.setInactive(hidden)
        }
    }

    func setInactive(_ hidden: Bool) {
        inactive = hidden
        if !hidden { routing.outgoing = false }
        borders.setInactive(awake && settings.borders && hidden)
        log.notice("Inactive \(hidden) outlined displays \(self.borders.visibleCount)")
    }

    @objc func sleeping() {
        generation += 1
        awake = false
        lastPosition = nil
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
        generation += 1
        expectUntil = 0
        valid = !settings.stopped && validLayout(side)
        lastPosition = cursor()
        cooldown = now + 0.5
        preferences.update(displays: Display.current.map(\.name))
        preferences.update(canPost: authorized)
        borders.setInactive(awake && settings.borders && inactive)
        borders.refresh()
        report()
    }
    func report() {
        let state = "role=\(side.rawValue) shortcuts=\(activeKeys.map(\.id).sorted()) layout=\(valid) automatic=\(authorized) stopped=\(settings.stopped) relay=\(!settings.stopped && settings.relay && side.canRelay) inactive=\(inactive) outlines=\(borders.visibleCount) displays=\(Display.current.count)"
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
    @objc func testConnection() {
        showSettings()
        preferences.selectConnection()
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
        generation += 1
        expectUntil = 0
        if centerHere() { routing.outgoing = false }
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
            guard !self.settings.stopped, self.side.canRelay, self.settings.relay, let action = PeerAction.read(body, at: self.now), self.awake,
                  self.valid, validLayout(self.side), !dragging() else { return }
            log.notice("Received peer \(action.rawValue, privacy: .public)")
            switch action {
            case .check: break
            case .expect: self.arm()
            case .stage: self.stage()
            }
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

    func arm() {
        generation += 1
        expectUntil = now + 12
        cooldown = 0
        // The user may have crossed while SSH was connecting.
        if now - lastEdgeJump < 1.4, let current = cursor(),
           side.atSeam(current, width: 210), !dragging() {
            expectUntil = 0
            if centerHere() { routing.outgoing = false; cooldown = now + 0.5 }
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
        generation += 1
        expectUntil = 0
        lastEdgeJump = -.infinity
        cooldown = now + 0.35
        routing = Routing()
        if centerHere(display.bounds) { log.notice("Monitor step \(step) verified") }
    }

    func selectMac(_ target: Side) {
        guard !settings.stopped, awake, !dragging(), let point = cursor() else { return }
        if inactive { routing.outgoing = true }
        let action = routing.choose(here: side, target: target, at: now, position: point)
        guard action != .ignore else { return }
        log.notice("Destination \(target.rawValue, privacy: .public)")
        switch action {
        case .leave: jump()
        case .center: center()
        case .bringBack:
            guard valid, validLayout(side) else { return }
            guard settings.relay && side.canRelay else { center(); return }
            log.notice("Keyboard stayed here, requesting the return from the peer")
            // The hidden pointer can still be on the edge of the last
            // departure. Only a fresh arrival should trigger centering.
            lastEdgeJump = -.infinity
            arm()
            requestPeer(side.destination, .stage)
        case .ignore: break
        }
    }

    @objc func jump() {
        guard awake, valid, validLayout(side), !dragging() else { return }
        requestPeer(side.destination, .expect)
        stage()
    }

    func stage() {
        guard awake, valid, validLayout(side), !dragging() else { return }
        generation += 1
        let currentGeneration = generation
        routing.outgoing = true
        expectUntil = 0
        lastEdgeJump = -.infinity
        cooldown = now + 0.5
        let p = side.exitPoint
        let sign = side.direction
        guard settings.automatic, authorized, let source = CGEventSource(stateID: .hidSystemState) else {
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
                guard let self, currentGeneration == self.generation, self.awake, self.valid,
                      !dragging(), let current = cursor(),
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

    func sample() {
        guard !settings.stopped, awake, let point = cursor() else { return }
        samplePosition(point)
    }

    func samplePosition(_ point: CGPoint) {
        // Universal Control can reposition its hidden cursor well inside a display.
        // Only visibility events may change which Mac has the border.
        defer { lastPosition = point }
        guard let prior = lastPosition, now >= cooldown, point != prior else { return }
        guard valid else { return }
        let arrived = side.expectedArrival(point, prior: prior)
        if arrived && (abs(prior.x - point.x) > 180 || abs(prior.y - point.y) > 60) {
            lastEdgeJump = now
        }
        if routing.outgoing && !side.atSeam(point, width: 150) &&
           abs(point.x-prior.x) + abs(point.y-prior.y) > 0.1 {
            routing.outgoing = false
        }
        let armed = now < expectUntil
        guard (armed && arrived) || side.matchesArrival(point, prior: prior), !dragging() else { return }
        let currentGeneration = generation
        cooldown = now + 0.15
        DispatchQueue.main.asyncAfter(deadline: .now()+0.035) { [weak self] in
            guard let self, currentGeneration == self.generation, self.valid, self.awake,
                  let p = cursor(), !dragging(),
                  self.side.settling(p, from: point) || (armed && self.side.atSeam(p, width: 220)) else { return }
            if centerHere() {
                self.routing.outgoing = false
                self.expectUntil = 0
                self.cooldown = self.now + 0.5
            }
        }
    }

    func applicationWillTerminate(_ note: Notification) {
        preferences.endTest(crossed: false)
        activity.stop()
        cancelPeer()
        termination?.cancel()
        inbox?.cancel()
        timer?.invalidate()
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
        let center = CGPoint(x: main.midX, y: main.midY)
        precondition(side.matchesArrival(side.entrance, prior: center))
        precondition(!side.matchesArrival(side.exitPoint, prior: center))
        precondition(!side.matchesArrival(side.waitingPoint, prior: center))
        precondition(!side.matchesArrival(side.entrance, prior: side.entrance))
        precondition(!side.matchesArrival(center, prior: side.entrance))
        let landing = CGPoint(x: side.entrance.x - 27 * side.direction, y: side.entrance.y + 4)
        let moving = CGPoint(x: landing.x - 100 * side.direction, y: landing.y + 15)
        precondition(side.matchesArrival(landing, prior: center))
        precondition(side.matchesArrival(landing, prior: side.exitPoint))
        precondition(!side.matchesArrival(landing, prior: moving))
        precondition(side.settling(moving, from: landing))
        precondition(!side.settling(side.entrance, from: landing))
        precondition(!side.settling(center, from: landing))
    }
    for here in [Side.m3, .m5] {
        let observer = Jump(side: here)
        observer.valid = true
        observer.inactive = true
        observer.lastPosition = here.exitPoint
        observer.samplePosition(CGPoint(x: main.midX, y: main.midY))
        precondition(observer.inactive, "Hidden pointer movement must preserve the inactive border")
        var route = Routing()
        let middle = CGPoint(x: main.midX, y: main.midY)
        precondition(route.choose(here: here, target: here, at: 0, position: middle) == .center)
        precondition(route.choose(here: here, target: here.destination, at: 1, position: middle) == .leave)
        precondition(route.choose(here: here, target: here.destination, at: 1.003, position: middle) == .ignore)
        route.outgoing = true
        precondition(route.choose(here: here, target: here, at: 10, position: here.exitPoint) == .bringBack)
        route.outgoing = false
        precondition(route.choose(here: here, target: here, at: 10.001, position: here.exitPoint) == .ignore)
        precondition(route.choose(here: here, target: here, at: 20, position: here.exitPoint) == .bringBack)
        precondition(!here.expectedArrival(here.exitPoint, prior: here.exitPoint))
        precondition(here.expectedArrival(here.entrance, prior: here.exitPoint))
        precondition(!here.expectedArrival(middle, prior: here.exitPoint))
    }
    precondition(PeerAction.read("50 stage", at: 51) == .stage)
    precondition(PeerAction.read("50 expect", at: 51) == .expect)
    precondition(PeerAction.read("50 stage", at: 60) == nil)
    precondition(PeerAction.read("50 invalid", at: 51) == nil)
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
        guard args.count == 4, args[2] == role, let action = PeerAction(rawValue: args[3]),
              !UserDefaults.standard.bool(forKey: "stopped"), side.canRelay, UserDefaults.standard.bool(forKey: "relay") else { exit(69) }
        file = request
        value = action.rawValue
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
    let message = "\(ProcessInfo.processInfo.systemUptime) \(value)"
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
