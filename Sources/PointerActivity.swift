import Foundation
import Darwin

/// Only typed state leaves the parser. The monitor never captures input events.
enum ActivityEvent: Equatable {
    case visibility(hidden: Bool, live: Bool)
    case localActivity
    case keyboardLocal(Bool)
    case keyboardUnknown
    case collision
    case targetEdge(String)
    case unavailable
}

final class PointerActivity {
    private static let visibility = """
        category == "pointer" AND (eventMessage BEGINSWITH "Show cursor" OR eventMessage BEGINSWITH "Hide cursor")
        """
    private static let predicate = """
        (\(visibility)) OR (category == "agent" AND eventMessage == "Local user activity reported") OR \
        (category == "SYNC" AND eventMessage ENDSWITH "Target Reply: Reject (Incoming Link Collision)") OR \
        (category == "EVNT" AND (eventMessage == "resetting event controller focus" OR \
        eventMessage CONTAINS "Target Ready: edge=" OR eventMessage CONTAINS "/EVNT: TargetReady " OR \
        eventMessage CONTAINS "/EVNT: FocusMove " OR eventMessage BEGINSWITH "=== Move Target to IDS " OR \
        eventMessage BEGINSWITH "local button click, processing keyfocus change " OR \
        eventMessage ENDSWITH "=== REJECTED ==="))
        """

    private struct Record: Decodable {
        let processImagePath: String
        let category: String
        let eventMessage: String
        let machTimestamp: UInt64
    }

    // The log timestamp is in Mach ticks, not nanoseconds on Apple Silicon.
    private static let tickSeconds: Double = {
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        return Double(base.numer) / Double(base.denom) / 1e9
    }()

    private struct Parser {
        var clickTime: TimeInterval?
        // Ephemeral hashes only. A keyboard move must match the inbound pointer target.
        var inbound: (peer: Int, time: TimeInterval)?
        var pointerTarget: Int?
        var rejectedAt: TimeInterval = -.infinity

        mutating func clearFocus() {
            clickTime = nil
            pointerTarget = nil
            inbound = nil
        }

        var latest: TimeInterval = 0

        mutating func read(_ line: Data, live: Bool) -> (ActivityEvent, TimeInterval)? {
            guard line.count <= 65536,
                  let row = try? JSONDecoder().decode(Record.self, from: line),
                  row.processImagePath.hasSuffix("/UniversalControl"), row.machTimestamp > 0 else { return nil }
            let time = Double(row.machTimestamp) * tickSeconds
            guard time >= latest else { return nil }
            latest = time
            let message = row.eventMessage
            if row.category == "pointer" {
                let action = message.split(separator: " ", maxSplits: 2)
                guard action.count >= 2, action[1] == "cursor", ["Hide", "Show"].contains(action[0]) else { return nil }
                return (.visibility(hidden: action[0] == "Hide", live: live), time)
            }
            guard live else { return nil }
            switch row.category {
            case "agent" where message == "Local user activity reported":
                clearFocus()
                return (.localActivity, time)
            case "SYNC" where message.hasSuffix("Target Reply: Reject (Incoming Link Collision)"):
                clearFocus()
                rejectedAt = time
                return (.collision, time)
            case "EVNT":
                guard let event = focusEvent(message, at: time) else { return nil }
                return (event, time)
            default: return nil
            }
        }

        mutating func focusEvent(_ message: String, at time: TimeInterval) -> ActivityEvent? {
            if message.hasSuffix("=== REJECTED ===") {
                clearFocus()
                rejectedAt = time
                return .collision
            }
            if message == "resetting event controller focus" {
                clearFocus()
                return .keyboardUnknown
            }
            if message.hasPrefix("IDS P2P "), let marker = message.range(of: ": Target Ready: edge="),
               let end = message[marker.upperBound...].firstIndex(of: ",") {
                let edge = String(message[marker.upperBound..<end])
                return ["top", "bottom", "left", "right"].contains(edge) ? .targetEdge(edge) : nil
            }
            // A pointer-only transfer leaves keyboard ownership unchanged. A local
            // key-focus click must also have a matching keyboard move to count.
            if message.hasPrefix("local button click, processing keyfocus change "), message.hasSuffix(" cmd=false") {
                clickTime = time
                return nil
            }
            let prefix = "=== Move Target to IDS "
            if message.hasPrefix(prefix) {
                let id = message.dropFirst(prefix.count).prefix(while: { $0 != "," })
                guard id.count == 8, id.allSatisfy(\.isHexDigit) else { return .keyboardUnknown }
                if message.hasSuffix("keyboard false, pointing true ===") {
                    defer { inbound = nil }
                    if let inbound, time - inbound.time <= 0.15, inbound.peer != id.hashValue {
                        pointerTarget = id.hashValue
                    } else { pointerTarget = nil }
                    return nil
                }
                defer { clickTime = nil }
                guard let clickTime, (0...0.15).contains(time - clickTime), pointerTarget == id.hashValue,
                      message.hasSuffix("keyboard true, pointing false ===") else { return .keyboardUnknown }
                return .keyboardLocal(true)
            }
            // Match the reported keyboard destination against the sender within
            // this one record. Never store device IDs or infer the other endpoint.
            guard message.hasPrefix("P2P "), let slash = message.firstIndex(of: "/") else { return nil }
            let peer = message.dropFirst(4).prefix(upTo: slash)
            guard peer.count == 8, peer.allSatisfy(\.isHexDigit) else { return nil }
            if message.contains("/EVNT: FocusMove "), message.contains(" keyFocus=true ") {
                return message.contains(" device=\(peer) ") ? .keyboardLocal(false) : .keyboardUnknown
            }
            if message.contains("/EVNT: TargetReady "), message.contains(" keyboard=") {
                guard time - rejectedAt > 0.15 else { return .keyboardUnknown }
                inbound = (peer.hashValue, time)
                return message.hasSuffix(" keyboard=\(peer)") ? .keyboardLocal(false) : .keyboardUnknown
            }
            return nil
        }
    }

    private var callback: ((ActivityEvent, TimeInterval) -> Void)?
    private var stream: Process?
    private var history: Process?
    private var retry: DispatchWorkItem?
    private var failures = 0

    func start(_ onEvent: @escaping (ActivityEvent, TimeInterval) -> Void) {
        precondition(Thread.isMainThread)
        stop()
        callback = onEvent
        connect()
    }

    func stop() {
        precondition(Thread.isMainThread)
        callback = nil
        retry?.cancel()
        retry = nil
        failures = 0
        if let stream, stream.isRunning { stream.terminate() }
        stream = nil
        discardHistory()
    }

    deinit {
        retry?.cancel()
        if let stream, stream.isRunning { stream.terminate() }
        discardHistory()
    }

    private func discardHistory() {
        if let history, history.isRunning { history.terminate() }
        history = nil
    }

    private func connect() {
        guard callback != nil else { return }
        retry = nil
        discardHistory()
        stream = launch(live: true)
        if stream == nil { scheduleRetry(); return }
        // History updates the border only, until the first streamed visibility.
        history = launch(live: false)
    }

    private func scheduleRetry() {
        discardHistory()
        callback?(.unavailable, ProcessInfo.processInfo.systemUptime)
        guard callback != nil, failures < 6 else { return }
        let delay = 1 << failures
        failures += 1
        let work = DispatchWorkItem { [weak self] in self?.connect() }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay), execute: work)
    }

    private func launch(live: Bool) -> Process? {
        let task = Process()
        let pipe = Pipe()
        let started = ProcessInfo.processInfo.systemUptime
        let seconds = min(6 * 3600, Int(started))
        guard live || seconds > 0 else { return nil }
        task.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        let args = live ? ["stream"] : ["show", "--last", "\(seconds)s"]
        let filter = live ? Self.predicate : Self.visibility
        task.arguments = args + ["--style", "ndjson", "--predicate", "process == \"UniversalControl\" AND (\(filter))"]
        task.standardInput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        task.standardOutput = pipe
        do { try task.run() } catch { return nil }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let input = pipe.fileHandleForReading
            var pending = Data()
            var skipping = false
            var parser = Parser()
            var last: (ActivityEvent, TimeInterval)?
            while true {
                let bytes = input.availableData
                guard !bytes.isEmpty else { break }
                pending.append(bytes)
                while let newline = pending.firstIndex(of: 10) {
                    let line = pending[..<newline]
                    pending = pending[pending.index(after: newline)...]
                    if skipping { skipping = false; continue }
                    guard let (value, time) = parser.read(line, live: live) else { continue }
                    if live {
                        DispatchQueue.main.async { [weak self] in
                            self?.received(value, time: time, started: started, from: task)
                        }
                    } else {
                        last = (value, time)
                    }
                }
                if pending.count > 65536 { pending.removeAll(); skipping = true }
            }
            task.waitUntilExit()
            let sample = task.terminationStatus == 0 ? last : nil
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.stream === task {
                    self.stream = nil
                    if ProcessInfo.processInfo.systemUptime - started > 60 { self.failures = 0 }
                    self.scheduleRetry()
                } else if self.history === task {
                    self.history = nil
                    if let sample { self.callback?(sample.0, sample.1) }
                }
            }
        }
        return task
    }

    private func received(_ value: ActivityEvent, time: TimeInterval, started: TimeInterval, from task: Process) {
        let now = ProcessInfo.processInfo.systemUptime
        guard stream === task, time >= started, time <= now else { return }
        failures = 0
        if case let .visibility(hidden, _) = value {
            discardHistory()
            callback?(.visibility(hidden: hidden, live: now - time <= 1), time)
        } else if now - time <= 1 {
            callback?(value, time)
        }
    }

    static func test() {
        var parser = Parser()
        func parse(_ message: String, process: String = "UniversalControl",
                   category: String = "pointer", live: Bool = true, ticks: UInt64 = 10) -> ActivityEvent? {
            let line = """
            {"processImagePath":"/test/\(process)","category":"\(category)","eventMessage":"\(message)","machTimestamp":\(ticks)}
            """
            return parser.read(Data(line.utf8), live: live)?.0
        }
        let hidden = ActivityEvent.visibility(hidden: true, live: true)
        precondition(parse("Hide cursor 12") == hidden)
        precondition(parse("Show cursor") == .visibility(hidden: false, live: true))
        precondition(parse("Show cursor", live: false) == .visibility(hidden: false, live: false))
        precondition(parse("Hide cursor", ticks: 9) == nil)
        precondition(parse("Show cursor", process: "Other") == nil)
        precondition(parse("Hide cursor", category: "Other") == nil)
        precondition(parse("Show cursors") == nil && parse("Ignored Show cursor") == nil)
        precondition(parser.read(Data("invalid".utf8), live: true) == nil)
        precondition(parse("Local user activity reported", category: "agent") == .localActivity)
        precondition(parse("Local user activity reported", category: "agent", live: false) == nil)
        precondition(parse("IDS A: Target Reply: Reject (Incoming Link Collision)", category: "SYNC") == .collision)
        precondition(parse("IDS P2P A/B: Target Ready: edge=top, offset=0", category: "EVNT") == .targetEdge("top"))
        precondition(parse("IDS P2P A/B: Target Ready: edge=other, offset=0", category: "EVNT") == nil)
        let prefix = "P2P 123456AB/1234/EVNT: "
        precondition(parse(prefix + "FocusMove pointer=true keyFocus=false device=123456AB source=0", category: "EVNT") == nil)
        precondition(parse(prefix + "FocusMove pointer=false keyFocus=true device=123456AB source=0", category: "EVNT") == .keyboardLocal(false))
        precondition(parse(prefix + "TargetReady drag=none, keyboard=ABCD1234", category: "EVNT") == .keyboardUnknown)
        precondition(parse("resetting event controller focus", category: "EVNT") == .keyboardUnknown)
        let move = "=== Move Target to IDS 123456AB, keyboard true, pointing false ==="
        precondition(parse(move, category: "EVNT") == .keyboardUnknown)
        precondition(parse("local button click, processing keyfocus change button=1 cmd=false", category: "EVNT") == nil)
        precondition(parse(move, category: "EVNT") == .keyboardUnknown)
        let later = UInt64(2 / tickSeconds)
        precondition(parse(prefix + "TargetReady drag=none, keyboard=123456AB", category: "EVNT", ticks: later) == .keyboardLocal(false))
        precondition(parse("=== Move Target to IDS ABCD1234, keyboard false, pointing true ===", category: "EVNT", ticks: later) == nil)
        precondition(parse("local button click, processing keyfocus change button=1 cmd=false", category: "EVNT", ticks: later) == nil)
        precondition(parse("=== Move Target to IDS ABCD1234, keyboard true, pointing false ===", category: "EVNT", ticks: later) == .keyboardLocal(true))
        precondition(parse("IDS 123456AB: === REJECTED ===", category: "EVNT", ticks: later) == .collision)

        let monitor = PointerActivity()
        let live = Process()
        monitor.stream = live
        monitor.history = Process()
        var events = [ActivityEvent]()
        monitor.callback = { value, _ in events.append(value) }
        let now = ProcessInfo.processInfo.systemUptime
        monitor.received(hidden, time: now, started: now, from: live)
        precondition(monitor.history == nil && events == [hidden])
        monitor.received(.localActivity, time: now - 2, started: now - 3, from: live)
        monitor.received(hidden, time: now - 1, started: now, from: live)
        monitor.received(hidden, time: now + 60, started: now, from: live)
        precondition(events == [hidden])
        monitor.stop()
        monitor.received(hidden, time: now, started: now, from: live)
        precondition(events == [hidden])
        print("Universal Control visibility, focus, collision, edge and freshness checks passed")
    }
}
