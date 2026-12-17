import Foundation

/// Universal Control publishes visibility changes when a pointer crosses Macs.
/// Keep only the visibility bit. No log text is saved or forwarded to the app.
final class PointerActivity {
    private static let predicate = """
        process == "UniversalControl" AND category == "pointer" AND \
        (eventMessage BEGINSWITH "Show cursor" OR eventMessage BEGINSWITH "Hide cursor")
        """

    private struct Record: Decodable {
        let processImagePath: String
        let category: String
        let eventMessage: String
    }

    // Structured output avoids locale, timestamp and process-ID assumptions.
    private static func inactive(_ line: Data) -> Bool? {
        guard let row = try? JSONDecoder().decode(Record.self, from: line),
              row.processImagePath.hasSuffix("/UniversalControl"),
              row.category == "pointer" else { return nil }
        if row.eventMessage.hasPrefix("Hide cursor") { return true }
        if row.eventMessage.hasPrefix("Show cursor") { return false }
        return nil
    }

    private var callback: ((Bool, Bool) -> Void)?
    private var stream: Process?
    private var history: Process?
    private var retry: DispatchWorkItem?
    private var failures = 0

    func start(_ onInactive: @escaping (Bool, Bool) -> Void) {
        precondition(Thread.isMainThread)
        stop()
        callback = onInactive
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
        stream = launch(live: true)
        if stream == nil { scheduleRetry() }

        // Subscribe first. The first live update invalidates even a queued
        // history result, including one from an earlier start/stop cycle.
        discardHistory()
        history = launch(live: false)
    }

    private func scheduleRetry() {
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
        task.arguments = args + ["--style", "ndjson", "--predicate", Self.predicate]
        task.standardInput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        task.standardOutput = pipe
        do { try task.run() } catch { return nil }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let input = pipe.fileHandleForReading
            var pending = Data()
            var last: Bool?
            while true {
                let bytes = input.availableData
                guard !bytes.isEmpty else { break }
                pending.append(bytes)
                while let newline = pending.firstIndex(of: 10) {
                    let line = pending[..<newline]
                    pending = pending[pending.index(after: newline)...]
                    guard let value = Self.inactive(line) else { continue }
                    if live {
                        DispatchQueue.main.async { [weak self] in
                            self?.received(value, from: task)
                        }
                    } else {
                        last = value
                    }
                }
                if pending.count > 65536 { pending.removeAll() }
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
                    if let sample { self.callback?(sample, false) }
                }
            }
        }
        return task
    }

    private func received(_ value: Bool, from task: Process) {
        guard stream === task else { return }
        discardHistory()
        failures = 0
        callback?(value, true)
    }

    static func test() {
        func parse(_ message: String, process: String = "UniversalControl",
                   category: String = "pointer") -> Bool? {
            let line = """
            {"processImagePath":"/test/\(process)","category":"\(category)","eventMessage":"\(message)"}
            """
            return inactive(Data(line.utf8))
        }
        precondition(parse("Hide cursor 12") == true)
        precondition(parse("Show cursor") == false)
        precondition(parse("Show cursor", process: "Other") == nil)
        precondition(parse("Hide cursor", category: "Other") == nil)
        precondition(parse("Ignored Show cursor") == nil)
        precondition(inactive(Data("invalid".utf8)) == nil)

        let monitor = PointerActivity()
        let live = Process()
        monitor.stream = live
        monitor.history = Process()
        var events = [Bool]()
        monitor.callback = { hidden, live in precondition(live); events.append(hidden) }
        monitor.received(true, from: live)
        precondition(monitor.history == nil && events == [true])
        monitor.stop()
        monitor.received(false, from: live)
        precondition(events == [true])
        print("Universal Control cursor events and stale update checks passed")
    }
}
