#if os(Linux)
import Foundation
import Glibc

/// qemu-guest-agent, over the VM's virtio-serial channel (`org.qemu.guest_agent.0`): runs commands in the guest,
/// freezes its filesystems for backups and reports its addresses. Cloud-init installs it on the first boot.
///
/// Each call opens its own connection and resynchronises first (`guest-sync-delimited`), so a reply left over from
/// an earlier client that gave up can't be taken for this one's. QEMU serves one client at a time; calls for one VM
/// are queued (QEMUSocket.run), and another process's call waits its turn.
enum GuestAgent {
    /// A running agent answers the sync at once. One that doesn't answer in this time isn't there (not installed
    /// yet, or the guest still booting), and the caller hears so quickly rather than at its own timeout.
    static let syncTimeout: TimeInterval = 2
    /// For a backup's freeze and thaw, which wait longer: a busy guest, or another process holding QEMU's one
    /// connection to the agent for a moment, shouldn't cost the backup its consistency or leave the guest frozen.
    static let patientSyncTimeout: TimeInterval = 10

    /// VMs whose agent didn't answer recently, and when to ask again: polling every few seconds shouldn't queue
    /// up two-second waits on a guest that has no agent.
    private static let quiet = LockedDictionary<String, Date>()
    private static let quietPeriod: TimeInterval = 10

    struct Unreachable: LocalizedError {
        var vm: String
        var errorDescription: String? { "The guest agent in \(vm) did not answer (is qemu-guest-agent running in the guest?)" }
    }

    /// Runs the commands in order on one connection and returns their `return` values. `polling` calls give up at
    /// once for a while after the agent didn't answer; the others (freeze, thaw) always ask, and wait
    /// `patientSyncTimeout` for it. Throws `Unreachable` only when no command was sent.
    static func execute(_ vm: String, _ requests: [QEMURequest], timeout: TimeInterval, polling: Bool = true) async throws -> [QEMUValue] {
        if polling, let until = quiet.withLock({ $0[vm] }), until > Date() { throw Unreachable(vm: vm) }
        let path = QEMU.socket(vm, "qga")
        do {
            let values = try await QEMUSocket.run("qga." + vm) {
                let socket = try QEMUSocket(path: path)
                try sync(socket, vm: vm, timeout: polling ? syncTimeout : patientSyncTimeout)
                let deadline = Date().addingTimeInterval(timeout)
                return try requests.map { request in
                    try socket.send(request.json)
                    return try reply(socket, deadline: deadline)
                }
            }
            quiet.withLock { $0[vm] = nil }
            return values
        } catch let error as Unreachable {
            quiet.withLock { $0[vm] = Date().addingTimeInterval(quietPeriod) }
            throw error
        }
    }

    static func execute(_ vm: String, _ command: String, arguments: [String: Any]? = nil, timeout: TimeInterval = 10,
                        polling: Bool = true) async throws -> Any? {
        try await execute(vm, [QEMURequest(command: command, arguments: arguments)], timeout: timeout, polling: polling).first?.value
    }

    /// A 0xFF first resets the agent's parser, should an earlier client have left half a command in it.
    private static func sync(_ socket: QEMUSocket, vm: String, timeout: TimeInterval) throws {
        let id = Int.random(in: 1..<Int(Int32.max))
        let deadline = Date().addingTimeInterval(timeout)
        do {
            try socket.send(["execute": "guest-sync-delimited", "arguments": ["id": id]], prefix: [0xFF])
            try socket.skipThroughDelimiter(deadline: deadline)
            while true {
                let message = try socket.receive(deadline: deadline)
                if (message["return"] as? Int) == id { return }
            }
        } catch is QEMUSocket.Failure {
            throw Unreachable(vm: vm)
        }
    }

    private static func reply(_ socket: QEMUSocket, deadline: Date) throws -> QEMUValue {
        let message = try socket.receive(deadline: deadline)
        if let error = message["error"] as? [String: Any] {
            throw QEMUSocket.Failure("the guest agent refused: \(error["desc"] as? String ?? "unknown error")")
        }
        return QEMUValue(value: message["return"])
    }

    /// Runs `argv` in the guest (as root) and waits for it, as `tart exec` does: its exit status and output.
    static func exec(_ vm: String, _ argv: [String], timeout: TimeInterval) async throws -> CommandResult {
        guard let path = argv.first else { throw ProxmacsError("No command") }
        let started = Date()
        let arguments: [String: Any] = ["path": path, "arg": Array(argv.dropFirst()), "capture-output": true]
        guard let pid = (try await execute(vm, "guest-exec", arguments: arguments, timeout: timeout) as? [String: Any])?["pid"] as? Int else {
            throw ProxmacsError("The guest agent in \(vm) didn't start \(path)")
        }
        // The agent keeps the command's output until its status is read with this pid, which only this caller has.
        while true {
            let remaining = timeout - Date().timeIntervalSince(started)
            guard remaining > 0 else { throw ProxmacsError("\(path) didn't finish in \(vm) within \(Int(timeout)) s") }
            // Not as a poll, which gives up at once for a while after any call found the agent silent: the agent
            // took this command, and returns its output only to this pid. One that is busy (freezing the guest
            // for a backup) is asked again.
            let status: [String: Any]?
            do {
                status = try await execute(vm, "guest-exec-status", arguments: ["pid": pid], timeout: remaining, polling: false) as? [String: Any]
            } catch is Unreachable {
                continue
            }
            if status?["exited"] as? Bool == true {
                func text(_ key: String) -> String {
                    (status?[key] as? String).flatMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
                }
                // A signal ends it as a shell reports one: 128 + its number.
                let code = (status?["exitcode"] as? Int) ?? (status?["signal"] as? Int).map { 128 + $0 } ?? -1
                return CommandResult(status: Int32(code), stdout: text("out-data"), stderr: text("err-data"))
            }
            try await Task.sleep(for: .milliseconds(remaining > 5 ? 100 : 25))
        }
    }
}
#endif
