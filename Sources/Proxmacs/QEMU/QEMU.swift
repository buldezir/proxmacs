#if os(Linux)
import CShims
import Foundation
import Glibc

/// Runs VMs with QEMU/KVM: Proxmacs's engine on Linux, in Tart's place.
///
/// A VM is a directory in Tart's layout (`<VM storage>/vms/<name>/` with config.json, disk.img and nvram.bin;
/// config.json keeps Tart's keys), so backups, clones, offsite pushes and the code around them are the same on
/// both platforms, and a backup can move between them. VMRunner supervises the `qemu-system-*` process as it does
/// `tart run`; its control sockets, pid file and display are in the user's runtime directory (`QEMU.socket`).
struct QEMU: Sendable {
    let path: String

    static let displayName = "QEMU"
    static let productName = "QEMU"

    static let missingMessage = "QEMU is not installed (Fedora: sudo dnf install qemu-kvm edk2-aarch64; Debian and Ubuntu: sudo apt install qemu-system-arm qemu-efi-aarch64)"

    static func locate() -> QEMU? {
        let binary = "qemu-system-aarch64"
        var candidates = ["/usr/bin/\(binary)", "/usr/local/bin/\(binary)"]
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            candidates += envPath.split(separator: ":").map { "\($0)/\(binary)" }
        }
        // RHEL and its rebuilds ship only this one.
        candidates.append("/usr/libexec/qemu-kvm")
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }.map(QEMU.init)
    }

    static var environment: [String: String] { ProcessInfo.processInfo.environment }

    func version() async -> String? {
        // "QEMU emulator version 10.2.2 (qemu-10.2.2-1.fc44)"
        guard let out = try? await Shell.check(path, ["--version"]),
              let line = out.split(separator: "\n").first else { return nil }
        return line.firstMatch(of: /version ([0-9][^ ]*)/).map { String($0.1) } ?? String(line)
    }

    // MARK: - Running VMs

    /// One of a running VM's sockets (`qmp`, `qga`, `vnc`), its pid file (`pid`), or a share's socket (`fs0.sock`).
    static func socket(_ vm: String, _ kind: String) -> URL {
        // Never the temporary directory, which every user shares on Linux.
        (Paths.runtimeDirectory() ?? Paths.support.appending(path: "run", directoryHint: .isDirectory)).appending(path: "\(vm).\(kind)")
    }

    /// The VM's QEMU process, while it runs.
    static func pid(_ vm: String) -> pid_t? {
        guard let text = try? String(contentsOf: socket(vm, "pid"), encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return nil }
        // The pid file outlives a QEMU that was killed, and the pid may be someone else's by now. A zombie (exited,
        // not yet reaped by its runner) has an empty command line.
        guard let cmdline = try? Data(contentsOf: URL(fileURLWithPath: "/proc/\(pid)/cmdline")) else { return nil }
        let args = cmdline.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        guard let index = args.firstIndex(of: "-name"), index + 1 < args.count, args[index + 1] == vm else { return nil }
        return pid
    }

    func list() async throws -> [TartVM] {
        try Storage.require(.vms)
        let dir = Paths.tartHome.appending(path: "vms", directoryHint: .isDirectory)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.sorted().filter { FileManager.default.fileExists(atPath: TartConfig.url($0).path) }.map { name in
            let running = Self.pid(name) != nil
            return TartVM(name: name, state: running ? "running" : "stopped", running: running, source: "local")
        }
    }

    /// The guest's IPv4 address: from its agent, the DHCP leases of libvirt's networks (NAT on virbr0), or the
    /// host's ARP table (bridged), each matched by the VM's MAC address.
    func ip(_ name: String, resolver: IPResolver) async -> String? {
        guard let mac = (TartConfig.read(TartConfig.url(name))?["macAddress"] as? String).flatMap(TartConfig.macBytes) else { return nil }
        switch resolver {
        case .dhcp: return Self.leaseAddress(mac: mac) ?? Self.arpAddress(mac: mac)
        case .arp: return Self.arpAddress(mac: mac)
        case .agent:
            guard let interfaces = try? await GuestAgent.execute(name, "guest-network-get-interfaces") as? [[String: Any]] else { return nil }
            return Self.agentAddress(interfaces, mac: mac)
        }
    }

    static func agentAddress(_ interfaces: [[String: Any]], mac: [UInt8]) -> String? {
        let card = interfaces.first { ($0["hardware-address"] as? String).flatMap(TartConfig.macBytes) == mac }
        return (card?["ip-addresses"] as? [[String: Any]] ?? [])
            .first { $0["ip-address-type"] as? String == "ipv4" && !($0["ip-address"] as? String ?? "127.").hasPrefix("127.") }?["ip-address"] as? String
    }

    /// dnsmasq's lease files for libvirt networks: a JSON array of `{"ip-address", "mac-address", "expiry-time"}`.
    static func leaseAddress(mac: [UInt8], directory: URL = URL(fileURLWithPath: "/var/lib/libvirt/dnsmasq")) -> String? {
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { $0.hasSuffix(".status") }
        let leases = files.flatMap { file -> [[String: Any]] in
            guard let data = try? Data(contentsOf: directory.appending(path: file)) else { return [] }
            return (try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
        }
        return leases.filter { ($0["mac-address"] as? String).flatMap(TartConfig.macBytes) == mac }
            .max { ($0["expiry-time"] as? Int ?? 0) < ($1["expiry-time"] as? Int ?? 0) }?["ip-address"] as? String
    }

    /// /proc/net/arp: `IP address  HW type  Flags  HW address  Mask  Device`, complete entries flagged 0x2.
    static func arpAddress(mac: [UInt8], table: String? = nil) -> String? {
        let text = table ?? ((try? String(contentsOfFile: "/proc/net/arp", encoding: .utf8)) ?? "")
        for line in text.split(separator: "\n").dropFirst() {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 4, fields[2] != "0x0", TartConfig.macBytes(String(fields[3])) == mac else { continue }
            return String(fields[0])
        }
        return nil
    }

    // MARK: - VM files

    /// A new VM's directory: config.json, an empty sparse disk and fresh UEFI variables.
    func createLinux(_ name: String, diskSizeGB: Int) async throws {
        try Storage.require(.vms)
        guard let firmware = Firmware.find() else { throw Self.missingFirmware }
        let dir = Paths.tartVMDir(name)
        guard !FileManager.default.fileExists(atPath: dir.path) else { throw ProxmacsError("A VM named \(name) already exists") }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            let config: [String: Any] = [
                "version": 1, "os": "linux", "arch": "arm64",
                "cpuCountMin": 1, "cpuCount": 2, "memorySizeMin": 512 * 1024 * 1024, "memorySize": 4 * 1024 * 1024 * 1024,
                "macAddress": Self.randomMAC(),
            ]
            try Self.writeConfig(config, to: TartConfig.url(name))
            let disk = dir.appending(path: "disk.img")
            guard FileManager.default.createFile(atPath: disk.path, contents: nil) else { throw ProxmacsError("Cannot create \(disk.path)") }
            try Self.grow(disk, to: Int64(diskSizeGB) * 1_000_000_000)
            try FileCopy.copy(firmware.varsTemplate, to: dir.appending(path: "nvram.bin"))
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
    }

    func set(_ name: String, cpu: Int? = nil, memoryMB: Int? = nil, disk: URL? = nil, diskSizeGB: Int? = nil,
             randomMAC: Bool = false, randomSerial: Bool = false) async throws {
        try Storage.require(.vms)
        guard var config = TartConfig.read(TartConfig.url(name)) else { throw ProxmacsError("No VM named \(name)") }
        if let cpu { config["cpuCount"] = cpu }
        if let memoryMB { config["memorySize"] = Int64(memoryMB) * 1024 * 1024 }
        if randomMAC { config["macAddress"] = Self.randomMAC() }
        // `randomSerial` is a macOS guest's machine identifier: Linux hosts run no macOS guests.
        try Self.writeConfig(config, to: TartConfig.url(name))
        let image = Paths.tartVMDir(name).appending(path: "disk.img")
        if let disk {
            try await BackupManager.setDisk(name, from: disk)
        }
        if let diskSizeGB {
            let size = Int64(diskSizeGB) * 1_000_000_000
            guard size >= FileCopy.size(of: image) else { throw ProxmacsError("Disks can only grow") }
            try Self.grow(image, to: size)
        }
    }

    func delete(_ name: String) async throws {
        try Storage.require(.vms)
        try FileManager.default.removeItem(at: Paths.tartVMDir(name))
        for kind in ["qmp", "qga", "vnc", "pid"] { try? FileManager.default.removeItem(at: Self.socket(name, kind)) }
    }

    static func writeConfig(_ config: [String: Any], to url: URL) throws {
        try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
    }

    /// A sparse file grows by truncating it longer: the new part takes no space.
    private static func grow(_ url: URL, to size: Int64) throws {
        guard truncate(url.path, off_t(size)) == 0 else {
            throw ProxmacsError("Cannot resize \(url.path): \(String(cString: strerror(errno)))")
        }
    }

    /// QEMU's own prefix (52:54:00), locally administered and what libvirt gives its VMs.
    static func randomMAC() -> String {
        (["52", "54", "00"] + secureRandomBytes(3).map { String(format: "%02x", $0) }).joined(separator: ":")
    }

    static let missingFirmware = ProxmacsError("No UEFI firmware for QEMU (Fedora: sudo dnf install edk2-aarch64; Debian and Ubuntu: sudo apt install qemu-efi-aarch64)")

    // MARK: - Power

    /// Asks the guest to shut down (ACPI power button), turning it off after `timeout` seconds (0 = immediately).
    func stop(_ name: String, timeout: Int = 30) async throws {
        // As with Tart: without the marker, the runner would take QEMU's exit for a crash.
        let marker = VMService.stopMarker(name)
        try? Data().write(to: marker)
        guard let pid = Self.pid(name) else { return }
        if timeout > 0, (try? await QMP.execute(name, "system_powerdown")) != nil,
           await Self.waitForExit(name, pid: pid, seconds: TimeInterval(timeout)) {
            return
        }
        // Off at once, as when the power is cut; QEMU still flushes its disk writes. A QEMU that doesn't answer
        // gets a signal.
        if (try? await QMP.execute(name, "quit", timeout: 5)) == nil { kill(pid, SIGTERM) }
        if await Self.waitForExit(name, pid: pid, seconds: 10) { return }
        kill(pid, SIGKILL)
        if await Self.waitForExit(name, pid: pid, seconds: 5) { return }
        try? FileManager.default.removeItem(at: marker)
        throw ProxmacsError("\(name) did not stop")
    }

    private static func waitForExit(_ name: String, pid: pid_t, seconds: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if Self.pid(name) != pid { return true }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return Self.pid(name) != pid
    }

    // MARK: - Guest agent

    /// Runs a command in the guest through qemu-guest-agent.
    func exec(_ name: String, _ command: [String], timeout: TimeInterval = 30) async throws -> CommandResult {
        try Storage.require(.vms)
        return try await GuestAgent.exec(name, command, timeout: timeout)
    }

    /// The agent flushes every filesystem before it freezes it, which takes as long as the guest has unwritten data.
    static let freezeTimeout: TimeInterval = 300

    /// Freezes every guest filesystem (the agent syncs them first); returns whether they are frozen.
    func freezeFilesystem(_ name: String, timeout: TimeInterval = QEMU.freezeTimeout) async -> Bool {
        do {
            _ = try await GuestAgent.execute(name, "guest-fsfreeze-freeze", timeout: timeout, polling: false)
            return true
        } catch is GuestAgent.Unreachable {
            // No agent: nothing was asked to freeze.
            return false
        } catch {
            // The agent refused after freezing some filesystems, or is still freezing them: it answers nothing else
            // until it is done, and then every write in the guest would wait for a thaw that nobody sends.
            await Self.ensureThawed(name)
            return false
        }
    }

    func thawFilesystem(_ name: String) async -> Bool { await Self.thaw(name) }

    /// Thaws the guest's filesystems; true once the agent says that none is frozen.
    static func thaw(_ name: String) async -> Bool {
        let requests = [QEMURequest(command: "guest-fsfreeze-thaw"), QEMURequest(command: "guest-fsfreeze-status")]
        let replies = try? await GuestAgent.execute(name, requests, timeout: 15, polling: false)
        return replies?.last?.value as? String == "thawed"
    }

    /// Thaws a guest that may be frozen or still freezing, for as long as it takes the agent to answer again (a
    /// stopped VM has nothing to thaw).
    static func ensureThawed(_ name: String, within seconds: TimeInterval = 600) async {
        let deadline = Date().addingTimeInterval(seconds)
        while pid(name) != nil {
            if await thaw(name) { return }
            guard Date() < deadline else { break }
            try? await Task.sleep(for: .seconds(2))
        }
        if pid(name) != nil { log("\(name)'s guest agent didn't confirm that its filesystems are thawed") }
    }

    /// To stderr: a command's output may be parsed.
    private static func log(_ message: String) {
        FileHandle.standardError.write(Data("proxmacs: \(message)\n".utf8))
    }

    // MARK: - Pausing

    /// Names the process that paused the VM, so that a pause which outlived it (Proxmacs killed during a backup)
    /// can be told from one in progress: its pid and when it started, since a later process can get the same pid.
    static func pauseMarker(_ vm: String) -> URL { socket(vm, "paused") }

    /// When a process started, in clock ticks since boot: the 22nd field of /proc/<pid>/stat.
    static func startTime(of process: pid_t) -> UInt64? {
        guard let stat = try? String(contentsOfFile: "/proc/\(process)/stat", encoding: .utf8) else { return nil }
        return startTime(stat: stat)
    }

    static func startTime(stat: String) -> UInt64? {
        // The command name, in parentheses, may contain spaces: the fields start after its closing one.
        guard let close = stat.lastIndex(of: ")") else { return nil }
        let fields = stat[stat.index(after: close)...].split(separator: " ")
        return fields.count > 19 ? UInt64(fields[19]) : nil
    }

    /// Whether the process that wrote a pause marker (`<pid> <start time>`) still runs.
    static func pauseOwnerRuns(_ marker: String) -> Bool {
        let fields = marker.split(whereSeparator: \.isWhitespace)
        guard fields.count == 2, let owner = pid_t(fields[0]), let started = UInt64(fields[1]) else { return false }
        return startTime(of: owner) == started
    }

    /// Stops the guest's CPUs, after QEMU has written what the guest sent to its disks: their image files then hold
    /// a point in time and don't change until `resume`.
    func pause(_ name: String) async throws {
        try? Data("\(getpid()) \(Self.startTime(of: getpid()) ?? 0)".utf8).write(to: Self.pauseMarker(name))
        do {
            try await QMP.execute(name, "stop", timeout: 60)
        } catch {
            try? FileManager.default.removeItem(at: Self.pauseMarker(name))
            throw ProxmacsError("Cannot pause \(name) to copy its disks: \(error.localizedDescription)")
        }
    }

    /// Lets a paused guest run again, and sets its clock, which stood still meanwhile (with the agent; otherwise
    /// the guest's time synchronisation catches up). Throws if the VM runs but stays paused.
    func resume(_ name: String) async throws {
        defer { try? FileManager.default.removeItem(at: Self.pauseMarker(name)) }
        var failure: Error?
        for attempt in 0..<5 where Self.pid(name) != nil {
            do {
                try await QMP.execute(name, "cont")
                let now = Int64(Date().timeIntervalSince1970 * 1_000_000_000)
                _ = try? await GuestAgent.execute(name, "guest-set-time", arguments: ["time": now], timeout: 5, polling: false)
                return
            } catch {
                failure = error
                try? await Task.sleep(for: .seconds(Double(attempt + 1)))
            }
        }
        if let failure, Self.pid(name) != nil {
            throw ProxmacsError("\(name) is still paused (\(failure.localizedDescription)): stop it and start it again")
        }
    }

    /// VMs that a Proxmacs which is gone (the service restarted, or a command interrupted in a terminal) left
    /// paused in the middle of a backup, and maybe frozen. The service looks for them on every round of
    /// AppState's loop.
    static func resumeAbandoned() async {
        guard let engine = Engine.locate() else { return }
        for name in VMMeta.allNames() {
            let marker = pauseMarker(name)
            guard let text = try? String(contentsOf: marker, encoding: .utf8) else { continue }
            // Still at it, in this process or another.
            if pauseOwnerRuns(text) { continue }
            guard pid(name) != nil else {
                try? FileManager.default.removeItem(at: marker)
                continue
            }
            log("\(name) was left paused by a backup that didn't finish: resuming it")
            try? await engine.resume(name)
            await ensureThawed(name, within: 30)
        }
    }
}
#endif
