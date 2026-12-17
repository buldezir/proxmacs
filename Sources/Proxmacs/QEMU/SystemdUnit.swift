#if os(Linux)
import Foundation
import Glibc

/// Each VM runs under its own systemd user unit (`dev.proxmacs.vm.<name>.service`), as it runs under a LaunchAgent
/// on macOS: VMs outlive Proxmacs, and a VM that starts on boot is wanted by the user manager's default target.
/// The unit runs `proxmacs cli run-vm <name>` (see VMRunner), which owns the serial console and supervises QEMU.
///
/// The user manager starts at boot only for users with lingering on (`loginctl enable-linger`); otherwise it starts,
/// and with it those VMs, when the user logs in.
enum SystemdUnit {
    static func label(_ vm: String) -> String { "dev.proxmacs.vm.\(vm)" }
    static func unit(_ vm: String) -> String { label(vm) + ".service" }
    static func fileURL(_ vm: String) -> URL { Paths.launchAgents.appending(path: unit(vm)) }
    /// What `systemctl --user enable` makes.
    static func wantsLink(_ vm: String) -> URL { Paths.launchAgents.appending(path: "default.target.wants/\(unit(vm))") }

    /// Whether the user manager, and so VMs that start on boot, start without a login.
    static var lingering: Bool {
        FileManager.default.fileExists(atPath: "/var/lib/systemd/linger/\(NSUserName())")
    }

    /// Writes the unit (only when it changed) and wants it at boot if the VM starts on boot. No systemctl call:
    /// `start` reloads the manager, and a boot reads the files afresh.
    static func write(tart _: Engine, meta: VMMeta) throws {
        let url = fileURL(meta.name)
        let text = unitText(meta)
        try FileManager.default.createDirectory(at: Paths.launchAgents, withIntermediateDirectories: true)
        if (try? String(contentsOf: url, encoding: .utf8)) != text {
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        let link = wantsLink(meta.name)
        let linked = (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != nil
        if meta.autostart && !linked {
            try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        } else if !meta.autostart && linked {
            try FileManager.default.removeItem(at: link)
        }
    }

    static func unitText(_ meta: VMMeta) -> String {
        var environment: [String] = []
        for key in [Paths.vmStorageVariable, "PROXMACS_SUPPORT_DIR"] {
            if let value = ProcessInfo.processInfo.environment[key], !value.isEmpty { environment.append("\(key)=\(value)") }
        }
        let log = escape(Paths.runLog(meta.name).path)
        var lines = [
            "# Written by Proxmacs: changes are overwritten.",
            "[Unit]",
            "Description=Proxmacs VM \(meta.name)",
            "",
            "[Service]",
            "Type=simple",
            "ExecStart=\(quote(selfExecutable)) cli run-vm \(meta.name)",
        ]
        lines += environment.map { "Environment=\(quote($0))" }
        lines += [
            "StandardOutput=append:\(log)",
            "StandardError=append:\(log)",
            // The runner asks the guest to shut down on SIGTERM (QEMU.shutDown); systemd kills what's left after this.
            "KillMode=mixed",
            "TimeoutStopSec=90",
            "",
            "[Install]",
            "WantedBy=default.target",
        ]
        return lines.joined(separator: "\n") + "\n"
    }

    /// systemd expands `%` specifiers everywhere and splits ExecStart and Environment at spaces outside quotes.
    private static func escape(_ text: String) -> String { text.replacingOccurrences(of: "%", with: "%%") }
    private static func quote(_ text: String) -> String {
        "\"" + escape(text).replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func isLoaded(_ vm: String) async -> Bool {
        (try? await systemctl(["is-active", "--quiet", unit(vm)]))?.succeeded ?? false
    }

    /// Starts the VM's runner. Call only while the VM is stopped.
    static func start(_ vm: String) async throws {
        // The runner would find the same, but only its log would say so: systemd reports a started unit either way.
        if let meta = VMMeta.load(vm), let engine = Engine.locate() { try engine.checkStart(meta: meta, os: GuestOS.of(vm)) }
        try? Data().write(to: Paths.runLog(vm))
        try? Data().write(to: manualStartMarker(vm))
        try await check(["daemon-reload"])
        // A runner still winding down from the last run would make `start` do nothing.
        await unload(vm)
        try await check(["start", unit(vm)])
    }

    /// Stops the runner, which shuts the guest down first.
    static func unload(_ vm: String) async {
        _ = try? await systemctl(["stop", unit(vm)])
    }

    static func remove(_ vm: String) async {
        await unload(vm)
        try? FileManager.default.removeItem(at: wantsLink(vm))
        try? FileManager.default.removeItem(at: fileURL(vm))
        _ = try? await systemctl(["daemon-reload"])
        _ = try? await systemctl(["reset-failed", unit(vm)])
    }

    private static let systemctlPath = ["/usr/bin/systemctl", "/bin/systemctl"].first { FileManager.default.isExecutableFile(atPath: $0) } ?? "systemctl"

    private static func systemctl(_ arguments: [String]) async throws -> CommandResult {
        // A shell without a login session (sudo -u, cron) lacks the variable that leads to the user manager.
        var environment = ProcessInfo.processInfo.environment
        if environment["XDG_RUNTIME_DIR"] == nil { environment["XDG_RUNTIME_DIR"] = "/run/user/\(getuid())" }
        return try await Shell.run(systemctlPath, ["--user"] + arguments, timeout: 120, environment: environment)
    }

    private static func check(_ arguments: [String]) async throws {
        let result = try await systemctl(arguments)
        guard result.succeeded else {
            let detail = (result.stderr.isEmpty ? result.stdout : result.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.contains("Failed to connect to") || detail.contains("No medium found") {
                throw ProxmacsError("Can't reach your systemd user manager (systemctl --user): \(detail). Log in to this host, or run `loginctl enable-linger`.")
            }
            throw ProxmacsError("systemctl --user \(arguments.joined(separator: " ")) failed: \(detail)")
        }
    }
}
#endif
