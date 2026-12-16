import AppKit
import Carbon
import CryptoKit
import Foundation

/// BetterTouchTool's native "1 Finger Fix" gestures (one finger rests, the other taps).
/// https://docs.folivora.ai/docs/json/trigger-definitions/
/// https://docs.folivora.ai/docs/actions/action-definitions/
/// https://docs.folivora.ai/docs/scripting/apple-script/
final class TipTap {
    private typealias Record = [String: Any]
    private enum Mode { case install, status, uninstall }
    private enum Failure: Error { case unavailable, permission, timeout, invalidReply, verification }
    private static let queue = DispatchQueue(label: "MacCursorJump.TipTap")

    private struct Gesture {
        let id: Int
        let device: String
        let target: String
        var side: String { target == "m3" ? "Left" : "Right" }
        var title: String { "TipTap \(side) (1 Finger Fix)" }
        var label: String { (device == mouse ? "mouse " : "trackpad ") + side.lowercased() }
        var key: String { "installedTipTap.\(id)" }
        var command: String {
            #""$HOME/Applications/Mac Cursor Jump.app/Contents/MacOS/MacCursorJump" --gesture "# + target
        }
        var definition: Record {
            [
                "BTTTriggerClass": device, "BTTTriggerType": id,
                "BTTTriggerTypeDescriptionReadOnly": title,
                "BTTEnabled": 1, "BTTEnabled2": 1, "BTTRequiredModifierKeys": 0,
                "BTTActionsToExecute": [["BTTPredefinedActionType": 137, "BTTTerminalCommand": command]]
            ]
        }

        // Device-specific trackpad assignments also conflict with an all-trackpads binding.
        func overlaps(_ row: Record) -> Bool {
            guard let type = row["BTTTriggerClass"] as? String else { return true }
            return type == device || (device == pad && type.hasPrefix("BTTTriggerTypeTouchpad"))
        }

        func matches(_ row: Record) -> Bool {
            guard row["BTTTriggerClass"] as? String == device,
                  row["BTTTriggerType"] as? Int == id,
                  let uuid = row["BTTUUID"] as? String, UUID(uuidString: uuid) != nil,
                  let actions = row["BTTActionsToExecute"] as? [Record], actions.count == 1,
                  actions[0]["BTTPredefinedActionType"] as? Int == 137,
                  actions[0]["BTTTerminalCommand"] as? String == command else { return false }
            if let native = row["BTTTriggerTypeDescriptionReadOnly"] as? String, native != title {
                return false
            }
            return (row["BTTRequiredModifierKeys"] as? Int ?? 0) == 0 && [row, actions[0]].allSatisfy {
                ($0["BTTEnabled"] as? Int ?? 1) == 1 && ($0["BTTEnabled2"] as? Int ?? 1) == 1
            }
        }
    }

    private static let mouse = "BTTTriggerTypeMagicMouse"
    private static let pad = "BTTTriggerTypeTouchpadAll"
    private static let gestures = [
        Gesture(id: 16, device: mouse, target: "m3"), Gesture(id: 17, device: mouse, target: "m5"),
        Gesture(id: 113, device: pad, target: "m3"), Gesture(id: 114, device: pad, target: "m5")
    ]

    static func install(completion: @escaping (String) -> Void) { run(.install, completion) }
    static func status(completion: @escaping (String) -> Void) { run(.status, completion) }
    static func uninstall(completion: @escaping (String) -> Void) { run(.uninstall, completion) }

    private static let permissionMessage = "Allow Mac Cursor Jump to control BetterTouchTool in Privacy & Security → Automation."

    private static func run(_ mode: Mode, _ completion: @escaping (String) -> Void) {
        queue.async {
            let bundleID = "com.hegenberg.BetterTouchTool"
            guard !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty else {
                DispatchQueue.main.async { completion("Open BetterTouchTool, then try again.") }
                return
            }
            // First-run consent may take longer than the timeout for a scripting command.
            let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
            guard AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, true) == noErr else {
                DispatchQueue.main.async { completion(permissionMessage) }
                return
            }
            let defaults = UserDefaults.standard
            let result = apply(mode, send: send, receipt: defaults.string(forKey:)) { key, value in
                defaults.set(value, forKey: key)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    private static func enabled(_ row: Record) -> Bool {
        (row["BTTEnabled"] as? Int ?? 1) != 0 && (row["BTTEnabled2"] as? Int ?? 1) != 0
    }

    private static func apply(_ mode: Mode, send: (String, String) throws -> String,
                              receipt: (String) -> String?, save: (String, String?) -> Void) -> String {
        var untouched = [String]()
        var count = 0
        for gesture in gestures {
            func read() throws -> [Record] {
                let json = try send("list", String(gesture.id))
                guard let rows = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [Record],
                      rows.allSatisfy({ $0["BTTTriggerType"] as? Int == gesture.id }) else {
                    throw Failure.invalidReply
                }
                // An assignment with a required modifier does not consume the plain gesture.
                return rows.filter { gesture.overlaps($0) && ($0["BTTRequiredModifierKeys"] as? Int ?? 0) == 0 }
            }

            do {
                let all = try read()
                // BTT versions differ on whether the query includes disabled backups.
                let rows = all.filter(enabled)
                if rows.isEmpty && mode == .install {
                    let definition = try JSONSerialization.data(withJSONObject: gesture.definition)
                    let result = try send("add", String(decoding: definition, as: UTF8.self))
                    guard let created = UUID(uuidString: result) else { throw Failure.invalidReply }
                    let current = try read().filter(enabled)
                    guard current.count == 1, gesture.matches(current[0]),
                          let uuid = current[0]["BTTUUID"] as? String,
                          UUID(uuidString: uuid) == created else { throw Failure.verification }
                    save(gesture.key, try fingerprint(current[0]))
                    count += 1
                } else if rows.count == 1 && gesture.matches(rows[0]) {
                    if mode == .uninstall {
                        // The fingerprint includes the UUID returned at creation and all user edits.
                        // A synced copy without this Mac's receipt is left alone.
                        guard let uuid = rows[0]["BTTUUID"] as? String,
                              try fingerprint(rows[0]) == receipt(gesture.key) else {
                            untouched.append(gesture.label)
                            continue
                        }
                        _ = try send("delete", uuid)
                        guard try read().filter(enabled).isEmpty else { throw Failure.verification }
                        save(gesture.key, nil)
                    }
                    count += 1
                } else if !all.isEmpty {
                    untouched.append(gesture.label + " (\(rows.count) enabled)")
                }
            } catch Failure.permission {
                return permissionMessage
            } catch Failure.timeout {
                return "BetterTouchTool timed out. Check for an Automation prompt and try again."
            } catch Failure.unavailable {
                return "Open BetterTouchTool, then try again."
            } catch {
                return "Could not verify \(gesture.label) in BetterTouchTool. Check its assignments before retrying."
            }
        }
        let result = mode == .uninstall
            ? "Removed \(count) TipTap\(count == 1 ? "" : "s")."
            : "Verified \(count)/4 TipTaps."
        if untouched.isEmpty { return result }
        return result + " Preserved existing assignments for " + untouched.joined(separator: ", ") + "."
    }

    private static func fingerprint(_ row: Record) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: row, options: .sortedKeys)
        return Data(SHA256.hash(data: data)).base64EncodedString()
    }

    // Never interpolate a trigger, action or UUID into AppleScript source.
    private static let script = """
    on run argv
        set operationName to item 1 of argv
        set payload to item 2 of argv
        if application id "com.hegenberg.BetterTouchTool" is not running then return "unavailable"
        try
            with timeout of 10 seconds
                tell application id "com.hegenberg.BetterTouchTool"
                    if operationName is "list" then
                        return get_triggers trigger_id (payload as integer)
                    else if operationName is "add" then
                        return add_new_trigger payload
                    else if operationName is "delete" then
                        return delete_trigger payload
                    end if
                end tell
            end timeout
        on error errText number errCode
            return "error=" & errCode
        end try
    end run
    """

    private static func send(_ action: String, _ payload: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script, action, payload]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: timeout)
        defer { timeout.cancel() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure.unavailable }
        let response = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if response == "unavailable" { throw Failure.unavailable }
        if ["error=-1743", "error=-1744"].contains(response) { throw Failure.permission }
        if response == "error=-1712" { throw Failure.timeout }
        if response.hasPrefix("error=") { throw Failure.invalidReply }
        return response
    }

    /// Exercise real serialization, conflict handling and removal against an in-memory BTT.
    static func test() {
        var rows = [Int: Record]()
        var receipts = [String: String]()
        var writes = 0
        func mock(_ action: String, _ argument: String) throws -> String {
            switch action {
            case "list":
                let records = rows[Int(argument)!].map { [$0] } ?? []
                return String(decoding: try JSONSerialization.data(withJSONObject: records), as: UTF8.self)
            case "add":
                var row = try JSONSerialization.jsonObject(with: Data(argument.utf8)) as! Record
                let id = row["BTTTriggerType"] as! Int
                precondition(rows[id] == nil)
                let uuid = UUID().uuidString
                row["BTTUUID"] = uuid
                rows[id] = row
                writes += 1
                return uuid
            case "delete":
                let key = rows.first { $0.value["BTTUUID"] as? String == argument }!.key
                rows[key] = nil
                writes += 1
                return ""
            default: preconditionFailure("Unexpected operation")
            }
        }
        func perform(_ mode: Mode) -> String {
            apply(mode, send: mock, receipt: { receipts[$0] }) { receipts[$0] = $1 }
        }
        precondition(gestures.map(\.id) == [16, 17, 113, 114])
        precondition(gestures.map(\.target) == ["m3", "m5", "m3", "m5"])
        precondition(gestures[0].command == #""$HOME/Applications/Mac Cursor Jump.app/Contents/MacOS/MacCursorJump" --gesture m3"#)
        precondition(perform(.install) == "Verified 4/4 TipTaps.")
        precondition(perform(.install) == perform(.status) && writes == 4)
        let backup = apply(.status, send: { action, payload in
            if payload != "113" { return try mock(action, payload) }
            let active = rows[113]!
            var disabled = active
            disabled["BTTUUID"] = UUID().uuidString
            disabled["BTTEnabled"] = 0
            disabled["BTTEnabled2"] = 0
            disabled["BTTActionsToExecute"] = [["BTTPredefinedActionType": 1]]
            let data = try JSONSerialization.data(withJSONObject: [disabled, active])
            return String(decoding: data, as: UTF8.self)
        }, receipt: { _ in nil }, save: { _, _ in preconditionFailure("Status must be read only") })
        precondition(backup == "Verified 4/4 TipTaps.")
        var modified = rows[16]!
        modified["BTTActionsToExecute"] = [["BTTPredefinedActionType": 137, "BTTTerminalCommand": "echo modified"]]
        precondition(!gestures[0].matches(modified))
        modified = rows[16]!
        modified["BTTEnabled"] = 0
        precondition(!gestures[0].matches(modified))
        rows[16]?["BTTOrder"] = 7
        rows[113]?["BTTTriggerClass"] = "BTTTriggerTypeTouchpadBuiltIn"
        receipts[gestures[3].key] = nil
        precondition(perform(.install).contains("trackpad left") && writes == 4)
        precondition(perform(.uninstall).contains("Removed 1 TipTap.") && rows[17] == nil)
        precondition(writes == 5 && rows.count == 3)
        let broken = apply(.install, send: { action, _ in
            precondition(action == "list")
            return "invalid"
        }, receipt: { _ in nil }, save: { _, _ in preconditionFailure("Unexpected write") })
        precondition(broken.contains("Could not verify"))
    }
}
