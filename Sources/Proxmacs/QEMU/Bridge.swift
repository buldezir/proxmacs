#if os(Linux)
import Foundation
import Glibc

/// Puts a wired port on a new Linux bridge with NetworkManager, so that VMs can be bridged (`proxmacs bridge-add`, as
/// root). The bridge takes over the port's address settings and its MAC address, so DHCP gives the host the same
/// address. NetworkManager checkpoints the port first and restores it by itself unless the change is confirmed in
/// time: a host that the change cut off from the network comes back on its own, even if Proxmacs is gone.
enum BridgeSetup {
    /// Seconds to confirm the bridge in, once it is up.
    static let window = 60
    /// Seconds NetworkManager waits before it undoes a change that never came up.
    private static let applyTimeout = 180

    struct Candidate: Sendable {
        var device: String
        var connection: String
        var addresses: [String]
    }

    /// A bridge that is up and waits to be kept.
    struct Pending: Codable, Sendable {
        var checkpoint: String
        var bridge: String
        var device: String
        var addresses: [String]
        var seconds: Int
    }

    static let nmcli = ["/usr/bin/nmcli", "/bin/nmcli"].first { FileManager.default.isExecutableFile(atPath: $0) }
    static let busctl = ["/usr/bin/busctl", "/bin/busctl"].first { FileManager.default.isExecutableFile(atPath: $0) }
    static let sudo = "/usr/bin/sudo"

    // MARK: - What anyone can ask

    /// Why this host's bridges can't be set up here, or nil.
    static func unsupportedReason() async -> String? {
        let manual = "set up a bridge with your distribution's tools (see docs/linux.md)"
        guard let nmcli, busctl != nil else { return "This host's network isn't managed by NetworkManager: \(manual)." }
        let running = try? await Shell.check(nmcli, ["-t", "-f", "RUNNING", "general"])
        guard running?.trimmingCharacters(in: .whitespacesAndNewlines) == "running" else {
            return "NetworkManager isn't running: \(manual)."
        }
        return nil
    }

    /// Wired ports that NetworkManager has connected, and that no bridge or bond holds yet.
    static func candidates() async -> [Candidate] {
        guard let nmcli, let status = try? await Shell.check(nmcli, ["-t", "-f", "DEVICE,TYPE,STATE,CONNECTION", "device", "status"]) else {
            return []
        }
        var result: [Candidate] = []
        for line in status.split(separator: "\n") {
            let fields = terseFields(String(line))
            guard fields.count == 4, fields[1] == "ethernet", fields[2] == "connected", !hasMaster(fields[0]) else { continue }
            let addresses = (try? await Shell.check(nmcli, ["-g", "IP4.ADDRESS", "device", "show", fields[0]])) ?? ""
            result.append(Candidate(device: fields[0], connection: fields[3], addresses: listValue(addresses)))
        }
        return result
    }

    /// A bridge name that isn't taken: br0, br1, …
    static func suggestedName() -> String {
        (0..<100).lazy.map { "br\($0)" }.first { !FileManager.default.fileExists(atPath: "/sys/class/net/\($0)") } ?? "br0"
    }

    /// Whether this user may run `bridge-add` as root without a password (`install.sh` allows it), as the web UI must.
    static func canRunAsRoot(device: String, bridge: String) async -> Bool {
        if getuid() == 0 { return true }
        let result = try? await Shell.run(sudo, ["-n", "-l"] + command(device: device, bridge: bridge), timeout: 10)
        return result?.succeeded == true
    }

    /// The command the web UI runs as root; the user can run it themselves, without `--confirm-later`.
    static func command(device: String, bridge: String) -> [String] {
        [VMService.selfExecutable, "bridge-add", device, "--name", bridge, "--confirm-later"]
    }

    // MARK: - As root

    /// Creates the bridge, moves `device` onto it and waits for it to get the address the port had. Undone by
    /// NetworkManager after `window` seconds unless `keep` is called.
    static func add(device: String, bridge: String, log: (String) -> Void) async throws -> Pending {
        guard getuid() == 0 else { throw ProxmacsError("This changes the host's network: run it as root (sudo \(CLI.command) bridge-add \(device))") }
        for name in [device, bridge] where !validName(name) {
            throw ProxmacsError("\(name) isn't an interface name (letters, digits, -, _ and ., up to 15)")
        }
        guard validBridgeName(bridge) else { throw ProxmacsError("A bridge can't be named \(bridge)") }
        if let reason = await unsupportedReason() { throw ProxmacsError(reason) }
        guard let nmcli else { throw ProxmacsError("nmcli not found") }
        guard !FileManager.default.fileExists(atPath: "/sys/class/net/\(bridge)") else { throw ProxmacsError("\(bridge) exists already") }
        guard !hasMaster(device) else { throw ProxmacsError("\(device) is already part of a bridge or bond") }

        let state = terse(try await Shell.check(nmcli, ["-t", "-f", "GENERAL.TYPE,GENERAL.STATE,GENERAL.CON-UUID", "device", "show", device]))
        guard ["ethernet", "veth"].contains(state["GENERAL.TYPE"]) else {
            throw ProxmacsError("\(device) isn't a wired port. Only those can be bridged: Wi-Fi drops frames from other MAC addresses")
        }
        guard state["GENERAL.STATE"]?.hasPrefix("100") == true, let uuid = state["GENERAL.CON-UUID"], !uuid.isEmpty else {
            throw ProxmacsError("\(device) isn't connected, so it has no settings for the bridge to take over")
        }
        let port = "\(bridge)-port-\(device)"
        let names = try await Shell.check(nmcli, ["-t", "-f", "NAME", "connection", "show"]).split(separator: "\n").map { unescape(String($0)) }
        for name in [bridge, port] where names.contains(name) {
            throw ProxmacsError("NetworkManager has a connection named \(name) already: delete it or choose another bridge name")
        }
        var profile = terse(try await Shell.check(nmcli, ["-t", "-f", copiedSettings.joined(separator: ","), "connection", "show", uuid]))
        // The client ID of the port's lease, so that the DHCP server sees the same client, whatever kind of ID it is.
        if profile["ipv4.dhcp-client-id"]?.isEmpty != false,
           let id = dhcpClientID((try? await Shell.check(nmcli, ["-t", "-f", "DHCP4", "device", "show", device])) ?? "") {
            profile["ipv4.dhcp-client-id"] = id
        }
        let mac = try String(contentsOfFile: "/sys/class/net/\(device)/address", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        // Above the port's own connection, so that the bridge's port wins when the host starts.
        let priority = max((Int(profile["connection.autoconnect-priority"] ?? "") ?? 0) + 1, 0)

        let devicePath = try objectPath(try await call("GetDeviceByIpIface", "s", device))
        log("Saving \(device)'s settings. NetworkManager puts them back unless the bridge is kept.")
        let checkpoint = try objectPath(try await call("CheckpointCreate", "aouu", "1", devicePath, String(applyTimeout), String(checkpointFlags)))
        do {
            log("Creating \(bridge) with \(device)'s address settings and MAC address \(mac)")
            try await Shell.check(nmcli, bridgeArguments(bridge: bridge, mac: mac, profile: profile, priority: priority))
            try await Shell.check(nmcli, portArguments(port: port, device: device, bridge: bridge, priority: priority))
            log("Moving \(device) onto \(bridge): the network drops for a few seconds")
            try await Shell.check(nmcli, ["--wait", "90", "connection", "up", "id", bridge], timeout: 120)
            let addresses = try await waitForAddress(bridge, ipv4: profile["ipv4.method"] != "disabled")
            _ = try await call("CheckpointAdjustRollbackTimeout", "ou", checkpoint, String(window))
            try record(checkpoint: checkpoint, bridge: bridge)
            return Pending(checkpoint: checkpoint, bridge: bridge, device: device, addresses: addresses, seconds: window)
        } catch {
            _ = try? await call("CheckpointRollback", "o", checkpoint)
            throw ProxmacsError("Couldn't bridge \(device), so its settings were put back: \(error.localizedDescription)")
        }
    }

    /// Keeps a bridge that `add` set up, and lets QEMU's bridge helper use it. Only that bridge, and only with its
    /// own checkpoint: sudo lets the web UI's user run this with any arguments.
    static func keep(checkpoint: String, bridge: String) async throws {
        guard getuid() == 0 else { throw ProxmacsError("Run it as root") }
        guard validCheckpoint(checkpoint), validBridgeName(bridge) else { throw ProxmacsError("Usage: bridge-confirm <checkpoint> <bridge>") }
        guard recordedBridge(for: checkpoint) == bridge else {
            throw ProxmacsError("\(bridge) isn't a bridge that bridge-add has just set up with that checkpoint")
        }
        do {
            _ = try await call("CheckpointDestroy", "o", checkpoint)
        } catch {
            throw ProxmacsError("Too late: NetworkManager has already put the old settings back (\(error.localizedDescription))")
        }
        forget(checkpoint: checkpoint)
        try allowInQEMU(bridge)
    }

    /// Puts the settings from before `add` back at once.
    static func undo(checkpoint: String) async throws {
        guard validCheckpoint(checkpoint) else { throw ProxmacsError("\(checkpoint) isn't a NetworkManager checkpoint") }
        forget(checkpoint: checkpoint)
        _ = try await call("CheckpointRollback", "o", checkpoint)
    }

    // MARK: - Which bridge a checkpoint is for

    /// Root's own note of the bridge each checkpoint of `add` is for, which `keep` goes by rather than by its
    /// arguments. Only root can write under /run.
    static let records = URL(fileURLWithPath: "/run/proxmacs-bridge", isDirectory: true)
    /// A checkpoint is gone once its time to confirm is over, and NetworkManager numbers them again from 1 when it
    /// restarts: a note older than this is about another checkpoint.
    static let recordLifetime = TimeInterval(window + 15)

    private static func recordFile(_ checkpoint: String, in directory: URL) -> URL {
        directory.appending(path: (checkpoint as NSString).lastPathComponent)
    }

    static func record(checkpoint: String, bridge: String, in directory: URL = records) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data(bridge.utf8).write(to: recordFile(checkpoint, in: directory), options: .atomic)
    }

    static func recordedBridge(for checkpoint: String, in directory: URL = records, now: Date = Date()) -> String? {
        let file = recordFile(checkpoint, in: directory)
        guard validCheckpoint(checkpoint),
              let written = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date,
              now.timeIntervalSince(written) < recordLifetime, now.timeIntervalSince(written) > -5,
              let bridge = try? String(contentsOf: file, encoding: .utf8), validBridgeName(bridge) else { return nil }
        return bridge
    }

    static func forget(checkpoint: String, in directory: URL = records) {
        try? FileManager.default.removeItem(at: recordFile(checkpoint, in: directory))
    }

    /// Adds `allow <bridge>` to /etc/qemu/bridge.conf unless it is allowed already.
    static func allowInQEMU(_ bridge: String, config: URL = URL(fileURLWithPath: "/etc/qemu/bridge.conf")) throws {
        guard validBridgeName(bridge) else { throw ProxmacsError("A bridge can't be named \(bridge)") }
        let exists = FileManager.default.fileExists(atPath: config.path)
        if exists, QEMU.bridgeAllowed(bridge, config: config) { return }
        let text = exists ? try String(contentsOf: config, encoding: .utf8) : ""
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try allowing(bridge, in: text).write(to: config, atomically: true, encoding: .utf8)
        chmod(config.path, 0o644)
    }

    // MARK: - nmcli and D-Bus

    /// The port connection's settings that the bridge takes over: addressing, DNS, routes and firewall zone.
    static let copiedSettings = [
        "connection.zone", "connection.autoconnect-priority",
        "ipv4.method", "ipv4.addresses", "ipv4.gateway", "ipv4.dns", "ipv4.dns-search", "ipv4.routes", "ipv4.route-metric",
        "ipv4.ignore-auto-dns", "ipv4.ignore-auto-routes", "ipv4.never-default", "ipv4.may-fail", "ipv4.dhcp-client-id",
        "ipv6.method", "ipv6.addresses", "ipv6.gateway", "ipv6.dns", "ipv6.dns-search", "ipv6.routes", "ipv6.route-metric",
        "ipv6.ignore-auto-dns", "ipv6.ignore-auto-routes", "ipv6.never-default", "ipv6.may-fail", "ipv6.addr-gen-mode",
        "ipv6.ip6-privacy", "802-3-ethernet.mtu",
    ]

    static func bridgeArguments(bridge: String, mac: String, profile: [String: String], priority: Int) -> [String] {
        var arguments = ["connection", "add", "type", "bridge", "ifname", bridge, "con-name", bridge,
                         "connection.autoconnect", "yes", "connection.autoconnect-slaves", "yes",
                         "connection.autoconnect-priority", String(priority),
                         // STP would hold the port for half a minute before it forwards; there is one port.
                         "bridge.stp", "no", "ethernet.cloned-mac-address", mac]
        for setting in copiedSettings where setting.hasPrefix("ipv4.") || setting.hasPrefix("ipv6.") || setting == "connection.zone" {
            guard let value = profile[setting], !value.isEmpty, value != "--" else { continue }
            arguments += [setting, value]
        }
        if let mtu = profile["802-3-ethernet.mtu"], let bytes = Int(mtu), bytes > 0 { arguments += ["ethernet.mtu", String(bytes)] }
        return arguments
    }

    static func portArguments(port: String, device: String, bridge: String, priority: Int) -> [String] {
        ["connection", "add", "type", "ethernet", "ifname", device, "con-name", port, "master", bridge, "slave-type", "bridge",
         "connection.autoconnect", "yes", "connection.autoconnect-priority", String(priority)]
    }

    /// Rollback deletes the connections made after the checkpoint, which takes the bridge down with them. (The flag
    /// that disconnects new devices only goes with a checkpoint of every device, VMs' tap devices included.)
    private static let checkpointFlags = 2

    private static func call(_ method: String, _ signature: String, _ arguments: String...) async throws -> String {
        guard let busctl else { throw ProxmacsError("busctl not found") }
        return try await Shell.check(busctl, ["--json=short", "call", "org.freedesktop.NetworkManager", "/org/freedesktop/NetworkManager",
                                              "org.freedesktop.NetworkManager", method, signature] + arguments, timeout: 30)
    }

    /// The object path in busctl's JSON answer, such as `{"type":"o","data":["/org/freedesktop/NetworkManager/Checkpoint/1"]}`.
    static func objectPath(_ json: String) throws -> String {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let path = (object["data"] as? [Any])?.first as? String, path.hasPrefix("/org/freedesktop/NetworkManager/") else {
            throw ProxmacsError("Unexpected answer from NetworkManager: \(json.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return path
    }

    /// Waits for the bridge to get an address, as the port had one; the addresses it has.
    private static func waitForAddress(_ bridge: String, ipv4: Bool) async throws -> [String] {
        guard let nmcli else { return [] }
        let field = ipv4 ? "IP4.ADDRESS" : "IP6.ADDRESS"
        for _ in 0..<60 {
            let addresses = listValue((try? await Shell.check(nmcli, ["-g", field, "device", "show", bridge])) ?? "")
            if !addresses.isEmpty { return addresses }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw ProxmacsError("\(bridge) got no \(ipv4 ? "IPv4" : "IPv6") address in 30 s")
    }

    // MARK: - Parsing

    /// The client identifier in `nmcli -t -f DHCP4 device show` output, such as `01:02:00:00:aa:bb:cc`.
    static func dhcpClientID(_ output: String) -> String? {
        for line in output.split(separator: "\n") {
            let option = unescape(String(line))
            guard let range = option.range(of: "dhcp_client_identifier = ") else { continue }
            let id = option[range.upperBound...].trimmingCharacters(in: .whitespaces)
            return id.range(of: #"^[0-9a-fA-F]{2}(:[0-9a-fA-F]{2})+$"#, options: .regularExpression) != nil ? id : nil
        }
        return nil
    }

    static func validName(_ name: String) -> Bool {
        name.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.-]{0,14}$"#, options: .regularExpression) != nil
    }

    /// A name for a bridge: an interface name, but not `all`, which /etc/qemu/bridge.conf takes for every bridge
    /// (`allow all`), or `default`, which the kernel's settings keep for themselves.
    static func validBridgeName(_ name: String) -> Bool {
        validName(name) && !["all", "default"].contains(name.lowercased())
    }

    static func validCheckpoint(_ path: String) -> Bool {
        path.range(of: #"^/org/freedesktop/NetworkManager/Checkpoint/[0-9]+$"#, options: .regularExpression) != nil
    }

    private static func hasMaster(_ device: String) -> Bool {
        FileManager.default.fileExists(atPath: "/sys/class/net/\(device)/master")
    }

    /// `nmcli -t` output of named settings, `name:value` per line, with the values unescaped.
    static func terse(_ output: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in output.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            result[String(line[..<colon])] = unescape(String(line[line.index(after: colon)...]))
        }
        return result
    }

    /// One line of `nmcli -t` output for several fields: split at the colons that aren't escaped.
    static func terseFields(_ line: String) -> [String] {
        var fields = [""]
        var escaped = false
        for character in line {
            if escaped {
                fields[fields.count - 1].append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == ":" {
                fields.append("")
            } else {
                fields[fields.count - 1].append(character)
            }
        }
        return fields
    }

    static func unescape(_ value: String) -> String {
        terseFields(value).joined(separator: ":")
    }

    /// Whether a request that arrived at `local`, an address of this host, came in at one of a bridge's `addresses`
    /// (`192.168.1.5/24`, as nmcli prints them). Not so for one to 127.0.0.1, or to another interface's address.
    static func arrived(at local: String?, over addresses: [String]) -> Bool {
        func plain(_ address: String) -> String {
            // A server listening on :: sees IPv4 clients at ::ffff:192.168.1.5; a link-local address has its zone.
            var host = address.lowercased()
            if host.hasPrefix("::ffff:"), host.contains(".") { host.removeFirst("::ffff:".count) }
            return String(host.split(separator: "%")[0])
        }
        guard let local, !local.isEmpty else { return false }
        return addresses.contains { !$0.isEmpty && plain(String($0.split(separator: "/")[0])) == plain(local) }
    }

    /// `nmcli -g` prints several values of one field separated by ` | `.
    static func listValue(_ output: String) -> [String] {
        output.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: " | ").map(unescape).filter { !$0.isEmpty }
    }

    /// bridge.conf with an `allow` line for `bridge` added.
    static func allowing(_ bridge: String, in text: String) -> String {
        var lines = text
        if !lines.isEmpty, !lines.hasSuffix("\n") { lines += "\n" }
        return lines + "allow \(bridge)\n"
    }

    // MARK: - CLI

    /// `bridge-add <port> [--name br0] [--confirm-later]` and `bridge-confirm <checkpoint> <bridge>`, as root.
    static func cli(_ args: [String]) -> Never {
        Task {
            do {
                try await runCLI(args)
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
                exit(1)
            }
        }
        dispatchMain()
    }

    private static func runCLI(_ args: [String]) async throws {
        if args.first == "bridge-confirm" {
            guard args.count == 3 else { throw ProxmacsError("usage: \(CLI.command) bridge-confirm <checkpoint> <bridge>") }
            try await keep(checkpoint: args[1], bridge: args[2])
            print("Kept \(args[2]): VMs can use Bridged networking on it.")
            return
        }
        var rest = Array(args.dropFirst())
        var bridge = suggestedName()
        var confirmLater = false
        if let index = rest.firstIndex(of: "--name"), index + 1 < rest.count {
            bridge = rest[index + 1]
            rest.removeSubrange(index...(index + 1))
        }
        if let index = rest.firstIndex(of: "--confirm-later") {
            confirmLater = true
            rest.remove(at: index)
        }
        guard rest.count == 1, !rest[0].hasPrefix("-") else {
            throw ProxmacsError("usage: \(CLI.command) bridge-add <port> [--name br0]")
        }
        let pending = try await add(device: rest[0], bridge: bridge) { FileHandle.standardError.write(Data("\($0)\n".utf8)) }
        if confirmLater {
            // For the web UI, which confirms once the browser reaches Proxmacs again.
            print(String(decoding: try JSONEncoder().encode(pending), as: UTF8.self))
            return
        }
        let address = pending.addresses.isEmpty ? "" : " with \(pending.addresses.joined(separator: ", "))"
        print("\(bridge) is up\(address). Keep it? Type y and Enter within \(pending.seconds) s, or \(pending.device) goes back to its old settings: ", terminator: "")
        fflush(nil)
        if answer(within: pending.seconds - 2)?.lowercased().hasPrefix("y") == true {
            try await keep(checkpoint: pending.checkpoint, bridge: bridge)
            print("Kept \(bridge): VMs can use Bridged networking on it.")
        } else {
            try? await undo(checkpoint: pending.checkpoint)
            print("\nUndone: \(pending.device) is back on its old settings.")
        }
    }

    /// A line from the terminal, or nil if none comes in time (or the session that ran this is gone).
    private static func answer(within seconds: Int) -> String? {
        var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        guard poll(&descriptor, 1, Int32(max(seconds, 1) * 1000)) == 1 else { return nil }
        return readLine()
    }
}

/// The web UI's bridge setup: one at a time, run as root through sudo, and kept once a browser reaches Proxmacs
/// again over the new bridge. A page that reaches it another way (on the host itself, over Wi-Fi) proves nothing
/// about the bridge, so its user is asked.
actor BridgeJob {
    static let shared = BridgeJob()

    enum Phase: String { case applying, confirm, done, failed, undone }

    private var phase: Phase?
    private var device = ""
    private var bridge = ""
    private var message: String?
    private var pending: BridgeSetup.Pending?
    private var deadline: Date?
    private var keeping = false

    struct Status: Sendable {
        var phase: Phase
        var device: String
        var bridge: String
        var message: String?
        var addresses: [String]
        var secondsLeft: Int?

        /// For a request that arrived at the address `local` of this host.
        func json(arrivedAt local: String?) -> [String: Any] {
            ["phase": phase.rawValue, "device": device, "bridge": bridge, "message": message as Any? ?? NSNull(),
             "addresses": addresses, "secondsLeft": secondsLeft as Any? ?? NSNull(),
             "overBridge": phase == .confirm ? BridgeSetup.arrived(at: local, over: addresses) as Any : NSNull()]
        }
    }

    func status() -> Status? {
        phase.map { Status(phase: $0, device: device, bridge: bridge, message: message, addresses: pending?.addresses ?? [],
                           secondsLeft: deadline.map { max(0, Int($0.timeIntervalSinceNow.rounded())) }) }
    }

    func start(device: String, bridge: String) throws {
        if phase == .applying || phase == .confirm { throw ProxmacsError("A bridge is being set up already") }
        guard BridgeSetup.validName(device), BridgeSetup.validBridgeName(bridge) else { throw ProxmacsError("Not an interface name") }
        guard !FileManager.default.fileExists(atPath: "/sys/class/net/\(bridge)") else { throw ProxmacsError("\(bridge) exists already") }
        (phase, self.device, self.bridge, message, pending, deadline) = (.applying, device, bridge, nil, nil, nil)
        Task { await apply() }
    }

    private func apply() async {
        // Lets the answer to the request that started this out before the network drops.
        try? await Task.sleep(for: .milliseconds(500))
        do {
            let result = try await Shell.run(BridgeSetup.sudo, ["-n"] + BridgeSetup.command(device: device, bridge: bridge), timeout: 300)
            guard result.succeeded, let line = result.stdout.split(separator: "\n").last,
                  let pending = try? JSONDecoder().decode(BridgeSetup.Pending.self, from: Data(line.utf8)) else {
                throw ProxmacsError(Self.failure(result))
            }
            self.pending = pending
            deadline = Date().addingTimeInterval(TimeInterval(pending.seconds))
            phase = .confirm
            Task {
                try? await Task.sleep(for: .seconds(pending.seconds + 2))
                expire(pending.checkpoint)
            }
        } catch {
            phase = .failed
            message = error.localizedDescription
        }
    }

    /// The browser reached Proxmacs over the bridge, or its user said so: keep it.
    func confirm() async throws {
        guard phase == .confirm, let pending, !keeping else { return }
        keeping = true
        defer { keeping = false }
        let result = try await Shell.run(BridgeSetup.sudo, ["-n", VMService.selfExecutable, "bridge-confirm", pending.checkpoint, pending.bridge], timeout: 60)
        deadline = nil
        if result.succeeded {
            phase = .done
            let address = pending.addresses.first.map { " (\($0))" } ?? ""
            message = "\(pending.device) is on \(pending.bridge)\(address): VMs can use Bridged networking on it."
        } else {
            phase = .undone
            message = Self.failure(result)
        }
    }

    private func expire(_ checkpoint: String) {
        guard phase == .confirm, pending?.checkpoint == checkpoint, !keeping else { return }
        phase = .undone
        deadline = nil
        message = "Nothing confirmed \(bridge) in time, so NetworkManager put \(device)'s old settings back."
    }

    /// Waits for the job to end: its message, or its failure.
    func outcome() async throws -> String? {
        while phase == .applying || phase == .confirm { try await Task.sleep(for: .milliseconds(500)) }
        if phase == .done { return message }
        throw ProxmacsError(message ?? "The bridge wasn't set up")
    }

    /// What `bridge-add` said went wrong: its error line, or its exit status.
    private static func failure(_ result: CommandResult) -> String {
        if result.stderr.contains("a password is required") || result.stderr.contains("not allowed") {
            return "Proxmacs may not run bridge-add as root: reinstall it with install.sh, which allows that, or run it on the host"
        }
        let line = result.stderr.split(separator: "\n").last { $0.hasPrefix("error: ") }
        return line.map { String($0.dropFirst("error: ".count)) } ?? "bridge-add failed (\(result.status))"
    }
}
#endif
