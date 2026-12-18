import AppKit

// Wall time crosses machines only in the request. All in-process deadlines use uptime.
struct PeerIntent: Equatable {
    let action: PeerAction
    let sent: Int64
    static let lifetime = 1.25
    static var wallTime: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    var message: String { "\(sent) \(action.rawValue)" }

    static func read(_ text: String, wall: Int64) -> PeerIntent? {
        let fields = text.split(separator: " ")
        guard fields.count == 2, let sent = Int64(fields[0]), sent > 0,
              let action = PeerAction(rawValue: String(fields[1])), action != .check,
              sent <= wall + 50, sent > wall - Int64(lifetime * 1000) else { return nil }
        return PeerIntent(action: action, sent: sent)
    }
}

// A pointer near an edge is not evidence of a transfer. Join a single request
// with a fresh hide -> show transition. SSH and the log stream can arrive in
// either order. Any newer action, collision or local takeover cancels the join.
struct Handoff {
    enum Route { case center, depart, bringBack, stay, ignore }

    struct Arrival {
        let time: TimeInterval
        let sampled: TimeInterval
        let point: CGPoint
    }

    var selected: Side?
    private var lastKey: (Side, TimeInterval)?
    private(set) var cutoff: Int64 = 0
    private(set) var lastIntent: TimeInterval = -.infinity
    private(set) var pending: TimeInterval?
    private(set) var arrival: Arrival?
    private(set) var generation = 0
    static let window: TimeInterval = 2.5
    static let settle: TimeInterval = 0.16
    static let maxLag: TimeInterval = 0.65

    mutating func cancel(wall: Int64) {
        cutoff = max(cutoff, wall)
        pending = nil
        arrival = nil
        generation &+= 1
    }

    mutating func choose(here: Side, target: Side, pointer: Side?, sticky: Bool,
                         now: TimeInterval, wall: Int64) -> Route {
        if let (previous, time) = lastKey, previous == target, now - time < 0.35 { return .ignore }
        lastKey = (target, now)
        lastIntent = now
        let repeated = sticky && selected == target && (pointer == target || (pointer == nil && target == here))
        cancel(wall: wall)
        selected = target
        if repeated { return .stay }
        if target != here { return pointer == target ? .stay : .depart }
        if pointer == here.destination {
            pending = now
            return .bringBack
        }
        return .center
    }

    mutating func receive(_ intent: PeerIntent, here: Side, pointer: Side?, sticky: Bool,
                          now: TimeInterval, wall: Int64) -> Bool {
        guard intent.sent > cutoff, PeerIntent.read(intent.message, wall: wall) == intent else { return false }
        // A delayed stage must never pull a hidden or unknown pointer away.
        if intent.action == .stage && pointer != here { return false }
        let sent = now - max(0, Double(wall - intent.sent) / 1000)
        let target = intent.action == .expect ? here : here.destination
        // Keep a local selection stable while simultaneous requests settle.
        if sticky, let selected, selected != target, let (_, time) = lastKey, sent - time < 0.5 {
            return false
        }
        lastIntent = sent
        let shown = arrival
        cancel(wall: intent.sent)
        selected = target
        if intent.action == .expect {
            pending = sent
            if let shown, shown.time >= sent, now - shown.time <= Self.maxLag { arrival = shown }
        }
        return true
    }

    mutating func shown(at time: TimeInterval, point: CGPoint, here: Side, now: TimeInterval) {
        arrival = nil
        if let pending, time - pending >= Self.window { self.pending = nil }
        guard time <= now, now - time <= Self.maxLag,
              here.atEntrance(point), pending.map({ time >= $0 && time - $0 < Self.window }) ?? true else { return }
        arrival = Arrival(time: time, sampled: now, point: point)
    }

    func ready(at now: TimeInterval, point: CGPoint, here: Side) -> Bool {
        guard let pending, let arrival, selected == here, arrival.time >= pending,
              now - pending < Self.window, now - arrival.time >= Self.settle,
              now - arrival.time <= Self.maxLag, here.atEntrance(point) else { return false }
        return abs(point.x - arrival.point.x) <= 3 && abs(point.y - arrival.point.y) <= 3
    }
}

extension Side {
    var name: String { rawValue.uppercased() }

    func atEntrance(_ point: CGPoint) -> Bool {
        let inward = (entrance.x - point.x) * direction
        return inward >= -1 && inward <= 64 && abs(point.y - entrance.y) <= 32 &&
            point.y >= layout.minY && point.y < layout.maxY
    }
}

struct InputStatus: Equatable {
    var pointer = "Unknown"
    var keyboard = "Unknown"
    var destination = "None"
    var warning = ""
    var layout = ""
    var edge = ""
}

extension Jump {
    var livePointer: Side? { liveHidden.map { $0 ? side.destination : side } }
    var pointerSide: Side? { pointerKnown ? (inactive ? side.destination : side) : nil }

    func updateInputStatus() {
        var value = InputStatus()
        if !settings.stopped {
            value.pointer = pointerSide?.name ?? "Unknown"
            value.keyboard = keyboardSide?.name ?? "Unknown"
            value.destination = settings.sticky ? handoff.selected?.name ?? "None" : "Off"
            value.layout = layoutProblem ?? peerLayoutProblem ?? ""
            value.edge = edgeWarning
            if let pointerSide, let keyboardSide, pointerSide != keyboardSide {
                value.warning = "Keyboard and pointer differ. Click the window on \(pointerSide.name) before typing."
            } else if settings.sticky, let selected = handoff.selected, let pointerSide, selected != pointerSide {
                value.warning = "Pointer is on \(pointerSide.name). Select \(selected.name) again to return."
            }
            if !handoffNotice.isEmpty {
                value.warning = [handoffNotice, value.warning].filter { !$0.isEmpty }.joined(separator: " ")
            }
        }
        inputStatus = value
        preferences.update(input: value)
        if item != nil, inputStatus != lastIconStatus {
            let split = pointerSide != nil && keyboardSide != nil && pointerSide != keyboardSide
            let icon = split ? "keyboard.badge.ellipsis" : "rectangle.2.swap"
            if let image = NSImage(systemSymbolName: icon, accessibilityDescription: split ?
                                   "Mac Cursor Jump · Keyboard and pointer differ" : "Mac Cursor Jump") {
                item?.button?.image = image
            }
            lastIconStatus = value
        }
        item?.button?.toolTip = settings.stopped ? "Mac Cursor Jump · Sharing stopped" :
            "Pointer \(value.pointer) · Keyboard \(value.keyboard)\n" +
            [value.layout, value.edge, value.warning].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func cancelHandoff(clearSelection: Bool = false) {
        handoff.cancel(wall: PeerIntent.wallTime)
        if clearSelection { handoff.selected = nil }
        cancelPeer()
        if peerStatus == "Checking…" { peerStatus = "Check cancelled" }
    }

    func allowLocalAction() -> Bool {
        if !settings.stopped, liveHidden == true {
            cancelHandoff()
            handoffNotice = "Pointer on \(side.destination.name). Choose Move to \(side.name) for local controls."
            updateInputStatus()
            return false
        }
        localAction()
        return true
    }

    func localAction() {
        cancelHandoff()
        handoff.selected = settings.stopped ? nil : side
        handoffNotice = ""
        updateInputStatus()
    }

    @objc func releaseDestination() {
        cancelHandoff(clearSelection: true)
        handoffNotice = ""
        updateInputStatus()
    }

    static var monitorWarning: String { "Input status unavailable. Automatic centering paused." }

    func observeActivity() {
        guard !settings.stopped else { return }
        activity.start { [weak self] event, time in
            guard let self, self.awake, !self.settings.stopped else { return }
            self.handle(event, at: time)
        }
    }

    func handle(_ event: ActivityEvent, at time: TimeInterval) {
        switch event {
        case let .visibility(hidden, live):
            visibilitySequence &+= 1
            let sequence = visibilitySequence
            let previous = pointerSide
            let wasHidden = liveHidden ?? (pointerKnown ? inactive : false)
            liveHidden = live ? hidden : nil
            // Never flash the border for transient hides during a rejected transfer.
            DispatchQueue.main.asyncAfter(deadline: .now() + (live ? Handoff.settle : 0)) { [weak self] in
                guard let self, self.visibilitySequence == sequence, self.awake, !self.settings.stopped else { return }
                self.pointerKnown = true
                self.setInactive(hidden)
                if live, previous != self.pointerSide {
                    self.preferences.endTest(crossed: true)
                    if self.handoff.selected == self.pointerSide { self.handoffNotice = "" }
                }
                self.updateInputStatus()
            }
            guard live else { return }
            if handoffNotice == Self.monitorWarning { handoffNotice = "" }
            if hidden {
                // Invalidate any outstanding automatic centering without killing
                // the in-flight expect message for the actual destination.
                if time >= handoff.lastIntent { handoff.cancel(wall: PeerIntent.wallTime) }
            } else if wasHidden, let point = cursor(), !dragging() {
                handoff.shown(at: time, point: point, here: side, now: now)
                scheduleArrival()
            }
        case .localActivity:
            if time >= handoff.lastIntent { cancelHandoff() }
            keyboardSide = nil
        case let .keyboardLocal(local):
            keyboardSide = local ? side : side.destination
        case .keyboardUnknown:
            keyboardSide = nil
        case .collision:
            keyboardSide = nil
            guard time >= handoff.lastIntent else { updateInputStatus(); return }
            cancelHandoff()
            handoffNotice = "Universal Control rejected a handoff. Check the arrangement in Displays."
        case let .targetEdge(edge):
            edgeWarning = edge == side.edge ? "" :
                "Universal Control reported the \(edge) edge. Check the \(side.edge) edge of \(side.name) in Displays."
        case .unavailable:
            resetInput()
            handoffNotice = Self.monitorWarning
        }
        updateInputStatus()
    }

    func resetInput() {
        visibilitySequence &+= 1
        cancelHandoff(clearSelection: true)
        keyboardSide = nil
        liveHidden = nil
        pointerKnown = false
        setInactive(false)
        updateInputStatus()
    }

    func setInactive(_ hidden: Bool) {
        inactive = hidden
        borders.setInactive(awake && settings.borders && hidden)
        log.notice("Inactive \(hidden) outlined displays \(self.borders.visibleCount)")
    }

    // Event age is sufficient. Do not install a keyboard monitor or read keystrokes.
    static func inputSince(_ time: TimeInterval) -> Bool {
        let age = ProcessInfo.processInfo.systemUptime - time
        return [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
                .leftMouseDragged, .rightMouseDragged, .otherMouseDragged].contains {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) < age
        }
    }

    func scheduleArrival() {
        guard let arrival = handoff.arrival, handoff.pending != nil else { return }
        let token = handoff.generation
        DispatchQueue.main.asyncAfter(deadline: .now() + Handoff.settle + 0.01) { [weak self] in
            guard let self, self.handoff.generation == token else { return }
            defer { self.handoff.cancel(wall: PeerIntent.wallTime) }
            guard self.awake, self.valid, !self.settings.stopped, self.livePointer == self.side,
                  self.peerLayoutProblem == nil, validLayout(self.side), !dragging(),
                  !Self.inputSince(arrival.time),
                  CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved) >= self.now - arrival.sampled,
                  let point = cursor(),
                  self.handoff.ready(at: self.now, point: point, here: self.side) else { return }
            if centerHere() { log.notice("Confirmed requested arrival") }
        }
    }

    func receive(_ intent: PeerIntent) {
        let wall = PeerIntent.wallTime
        let sent = now - max(0, Double(wall - intent.sent) / 1000)
        if intent.action == .stage {
            guard !Self.inputSince(sent),
                  CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved) >= now - sent
            else { return }
        }
        guard handoff.receive(intent, here: side, pointer: livePointer, sticky: settings.sticky,
                              now: now, wall: wall) else { return }
        cancelPeer()
        if peerStatus == "Checking…" { peerStatus = "Check cancelled" }
        handoffNotice = ""
        updateInputStatus()
        log.notice("Received peer \(intent.action.rawValue, privacy: .public)")
        switch intent.action {
        case .check: break
        case .expect: scheduleArrival()
        case .stage: stage()
        }
    }
}

extension Handoff {
    static func test() {
        let request = PeerIntent(action: .expect, sent: 10_000)
        precondition(PeerIntent.read(request.message, wall: 10_300) == request)
        for invalid in ["10.0 stage", "10000 check", "10000 stage extra", "0 expect", "10100 stage", "8750 expect"] {
            precondition(PeerIntent.read(invalid, wall: 10_000) == nil)
        }
        for side in [Side.m3, .m5] {
            var route = Handoff()
            let p = side.entrance
            precondition(!side.atEntrance(side.exitPoint))
            precondition(route.choose(here: side, target: side.destination, pointer: side,
                                      sticky: true, now: 1, wall: 1000) == .depart)
            // Merely having staged a departure cannot trigger a remote return.
            precondition(route.choose(here: side, target: side, pointer: side,
                                      sticky: true, now: 2, wall: 2000) == .center)
            precondition(route.choose(here: side, target: side, pointer: side,
                                      sticky: true, now: 3, wall: 3000) == .stay)
            precondition(route.choose(here: side, target: side, pointer: side,
                                      sticky: false, now: 4, wall: 4000) == .center)
            precondition(route.choose(here: side, target: side, pointer: side.destination,
                                      sticky: true, now: 5, wall: 5000) == .bringBack)
            let old = PeerIntent(action: .stage, sent: 4800)
            precondition(!route.receive(old, here: side, pointer: side, sticky: true, now: 5.1, wall: 5100))
            let conflict = PeerIntent(action: .stage, sent: 5100)
            precondition(!route.receive(conflict, here: side, pointer: side, sticky: true, now: 5.2, wall: 5200))
            route.cancel(wall: 6000)
            route.shown(at: 7, point: p, here: side, now: 7.01)
            precondition(!route.ready(at: 7.2, point: p, here: side))
            for late in [false, true] {
                var state = Handoff()
                if late { state.shown(at: 10.2, point: p, here: side, now: 10.22) }
                precondition(state.receive(request, here: side, pointer: late ? side : side.destination,
                                           sticky: true, now: late ? 10.32 : 10.1, wall: late ? 10320 : 10100))
                precondition(!state.ready(at: 10.33, point: p, here: side))
                if !late { state.shown(at: 10.2, point: p, here: side, now: 10.22) }
                precondition(state.ready(at: 10.52, point: p, here: side))
                precondition(!state.ready(at: 10.52, point: CGPoint(x: p.x, y: p.y + 5), here: side))
                precondition(!state.ready(at: 11, point: p, here: side))
                precondition(!state.receive(request, here: side, pointer: side, sticky: true, now: 10.55, wall: 10550))
                state.cancel(wall: 10551)
                precondition(!state.ready(at: 10.56, point: p, here: side))
            }
            var stale = Handoff()
            stale.shown(at: 9.9, point: p, here: side, now: 10)
            precondition(stale.receive(request, here: side, pointer: side, sticky: true, now: 10.1, wall: 10100))
            precondition(!stale.ready(at: 10.28, point: p, here: side))
            stale.shown(at: 13, point: p, here: side, now: 13)
            precondition(!stale.ready(at: 13.2, point: p, here: side))
        }
        let suite = "MacCursorJump.handoff." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = CursorSettings(defaults: defaults)
        precondition(settings.sticky)
        settings.borders = false
        settings.sticky = false
        precondition(!CursorSettings(defaults: defaults).sticky)
        let app = Jump(side: .m3, settings: settings)
        app.pointerKnown = true
        app.handle(.keyboardLocal(false), at: app.now)
        precondition(app.inputStatus.pointer == "M3" && app.inputStatus.keyboard == "M5")
        precondition(!app.inputStatus.warning.isEmpty)
        app.handle(.targetEdge("top"), at: app.now)
        precondition(!app.inputStatus.edge.isEmpty)
        app.handle(.targetEdge("right"), at: app.now)
        precondition(app.inputStatus.edge.isEmpty)
        app.handle(.visibility(hidden: true, live: false), at: app.now)
        precondition(app.livePointer == nil)
        app.handle(.visibility(hidden: true, live: true), at: app.now)
        precondition(app.livePointer == .m5 && !app.inactive)
        let generation = app.handoff.generation
        app.handle(.collision, at: app.now)
        precondition(app.handoff.generation != generation && app.keyboardSide == nil)
        app.resetInput()
        precondition(app.pointerSide == nil && app.livePointer == nil)
        print("Sticky destination, reversed routing, stale peer requests and confirmed arrivals passed")
    }
}
