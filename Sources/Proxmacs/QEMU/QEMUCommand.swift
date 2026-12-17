#if os(Linux)
import CShims
import Foundation
import Glibc

/// How a VM's network card reaches the network.
enum QEMUNetwork: Equatable {
    /// A Linux bridge, joined through qemu-bridge-helper (setuid, so QEMU needs no privileges). NAT is libvirt's
    /// `virbr0`, which hands out addresses the host can reach; bridged is a bridge holding a LAN port (`br0`).
    case bridge(String, helper: String)
    /// QEMU's user-mode network: NAT without any host setup, but the host can't reach the guest's address.
    case user
}

/// A host folder for a VM, served by its own virtiofsd.
struct QEMUShare: Equatable {
    var tag: String
    var path: String
    var readOnly: Bool
    var socket: URL
}

extension QEMU {
    static let bridgeHelpers = ["/usr/libexec/qemu-bridge-helper", "/usr/lib/qemu/qemu-bridge-helper", "/usr/local/libexec/qemu-bridge-helper"]
    static let virtiofsdPaths = ["/usr/libexec/virtiofsd", "/usr/lib/qemu/virtiofsd", "/usr/bin/virtiofsd", "/usr/local/libexec/virtiofsd"]
    /// libvirt's default network, the NAT network.
    static let natBridge = "virbr0"
    /// virtio-fs tags are at most 36 bytes.
    static let maxShareTag = 36

    static func isBridge(_ interface: String) -> Bool {
        !interface.contains("/") && FileManager.default.fileExists(atPath: "/sys/class/net/\(interface)/bridge")
    }

    static func network(_ mode: NetworkMode) throws -> QEMUNetwork {
        let helper = bridgeHelpers.first { FileManager.default.isExecutableFile(atPath: $0) }
        switch mode {
        case .nat:
            guard isBridge(natBridge), let helper, bridgeAllowed(natBridge) else { return .user }
            return .bridge(natBridge, helper: helper)
        case .bridged(let interface):
            guard isBridge(interface) else {
                throw ProxmacsError("\(interface) is not a Linux bridge. Bridged networking joins a bridge that holds your LAN port, such as br0: create one (for example with nmcli), then choose it.")
            }
            guard let helper else { throw ProxmacsError("qemu-bridge-helper is not installed (it comes with QEMU)") }
            guard bridgeAllowed(interface) else {
                throw ProxmacsError("QEMU may not join \(interface): add the line `allow \(interface)` to /etc/qemu/bridge.conf")
            }
            return .bridge(interface, helper: helper)
        }
    }

    /// Whether /etc/qemu/bridge.conf (and the files it includes) lets qemu-bridge-helper join `bridge`. True if it
    /// can't be read: the helper itself then says why it refused, in the run log.
    static func bridgeAllowed(_ bridge: String, config: URL = URL(fileURLWithPath: "/etc/qemu/bridge.conf"), depth: Int = 0) -> Bool {
        guard depth < 5, let text = try? String(contentsOf: config, encoding: .utf8) else { return depth == 0 }
        var allowed = false
        for line in text.split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2 else { continue }
            switch fields[0] {
            case "allow" where fields[1] == "all" || fields[1] == bridge: allowed = true
            case "deny" where fields[1] == "all" || fields[1] == bridge: allowed = false
            case "include": if bridgeAllowed(bridge, config: URL(fileURLWithPath: String(fields[1])), depth: depth + 1) { allowed = true }
            default: break
            }
        }
        return allowed
    }

    static func shares(_ meta: VMMeta) -> [QEMUShare] {
        meta.shares.enumerated().map { index, share in
            QEMUShare(tag: share.name, path: share.path, readOnly: share.readOnly, socket: socket(meta.name, "fs\(index).sock"))
        }
    }

    /// The virtiofsd for each shared folder, started by the runner before QEMU (unprivileged: files the guest
    /// creates belong to the host user).
    static func shareDaemons(_ meta: VMMeta) throws -> [(executable: String, arguments: [String], socket: URL)] {
        let shares = shares(meta)
        guard !shares.isEmpty else { return [] }
        var candidates = virtiofsdPaths
        if let envPath = ProcessInfo.processInfo.environment["PATH"] { candidates += envPath.split(separator: ":").map { "\($0)/virtiofsd" } }
        guard let virtiofsd = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw ProxmacsError("Shared folders need virtiofsd (Fedora: sudo dnf install virtiofsd; Debian and Ubuntu: sudo apt install virtiofsd)")
        }
        return shares.map { share in
            var arguments = ["--socket-path=\(share.socket.path)", "--shared-dir=\(share.path)", "--sandbox=none", "--cache=auto"]
            if share.readOnly { arguments.append("--readonly") }
            return (virtiofsd, arguments, share.socket)
        }
    }

    /// Nested virtualization: KVM's EL2 support (Apple M3 or later, with `kvm-arm.mode=nested`).
    static let supportsNestedVirtualization: Bool = {
        let kvm = open("/dev/kvm", O_RDWR | O_CLOEXEC)
        guard kvm >= 0 else { return false }
        defer { close(kvm) }
        return cshims_kvm_check_extension(kvm, 240 /* KVM_CAP_ARM_EL2 */) > 0
    }()

    /// QEMU's `-drive file=…` and similar options take a comma as a separator: a path doubles them.
    static func optionValue(_ path: String) -> String { path.replacingOccurrences(of: ",", with: ",,") }

    /// What keeps the VM from starting, as an error its user can act on. `start` checks before the VM's unit
    /// starts, where the error reaches whoever asked; the runner checks again, for a start at boot.
    func checkStart(meta: VMMeta, os: GuestOS?) throws {
        guard Firmware.find() != nil else { throw Self.missingFirmware }
        guard TartConfig.read(TartConfig.url(meta.name)) != nil else { throw ProxmacsError("No VM named \(meta.name)") }
        if os == .darwin { throw ProxmacsError("\(meta.name) is a macOS VM, which runs only on a Mac") }
        if meta.nested, !Self.supportsNestedVirtualization {
            throw ProxmacsError("This host's KVM has no nested virtualization: turn it off for \(meta.name)")
        }
        for share in meta.shares where share.name.utf8.count > Self.maxShareTag {
            throw ProxmacsError("Share names can have at most \(Self.maxShareTag) characters here: rename \(share.name)")
        }
        for file in meta.disks.map(\.file) + ["disk.img"] where !FileManager.default.fileExists(atPath: Paths.tartVMDir(meta.name).appending(path: file).path) {
            throw ProxmacsError("\(meta.name) has no disk \(file)")
        }
        _ = try Self.network(meta.network)
        _ = try Self.shareDaemons(meta)
    }

    /// The `qemu-system-*` command VMRunner supervises. Also makes the VM's NVRAM fit this firmware: a VM restored
    /// from a macOS host's backup carries Tart's, which QEMU can't use (the boot entries are found again).
    func runCommand(meta: VMMeta, os: GuestOS?, serialPath: String) throws -> (executable: String, arguments: [String]) {
        try checkStart(meta: meta, os: os)
        guard let firmware = Firmware.find() else { throw Self.missingFirmware }
        guard let config = TartConfig.read(TartConfig.url(meta.name)) else { throw ProxmacsError("No VM named \(meta.name)") }
        let nvram = Paths.tartVMDir(meta.name).appending(path: "nvram.bin")
        if FileCopy.size(of: nvram) != FileCopy.size(of: firmware.varsTemplate) {
            try? FileManager.default.removeItem(at: nvram)
            try FileCopy.copy(firmware.varsTemplate, to: nvram)
        }
        let network = try Self.network(meta.network)
        if network == .user {
            print("proxmacs: \(Self.natBridge) isn't there, or QEMU may not join it: \(meta.name) gets QEMU's user-mode network, where this host can't reach it")
        }
        let seed = Paths.seedISO(meta.name)
        let arguments = Self.arguments(
            meta: meta, config: config, firmware: firmware, network: network,
            seed: FileManager.default.fileExists(atPath: seed.path) ? seed : nil, serialPath: serialPath)
        return (path, arguments)
    }

    /// libvirt's sockets, which systemd listens on: a connection starts the daemon, and with it the networks set
    /// to start by themselves (virbr0).
    static let libvirtSockets = ["/run/libvirt/virtnetworkd-sock-ro", "/run/libvirt/libvirt-sock-ro"]

    /// At boot a VM's unit can start before its bridge is there: NetworkManager is still bringing br0 up, or
    /// nothing has woken libvirt yet, whose daemon Fedora starts only when something connects to it. The VM would
    /// then not start, or come up on the user-mode network for good. Wakes libvirt for a NAT VM, and gives the
    /// bridge a while. A host without libvirt has no NAT bridge to wait for.
    static func waitForBridge(_ mode: NetworkMode, timeout: TimeInterval = 60, sockets: [String] = libvirtSockets,
                              exists: (String) -> Bool = isBridge) {
        let bridge: String
        switch mode {
        case .nat:
            guard !exists(natBridge) else { return }
            let woken = sockets.compactMap { POSIX.connectUnix($0) }
            defer { woken.forEach { POSIX.close($0) } }
            guard !woken.isEmpty else { return }
            bridge = natBridge
        case .bridged(let interface): bridge = interface
        }
        guard !exists(bridge) else { return }
        print("proxmacs: waiting for the bridge \(bridge)…")
        let deadline = Date().addingTimeInterval(timeout)
        while !exists(bridge), Date() < deadline { Thread.sleep(forTimeInterval: 0.5) }
        if !exists(bridge) { print("proxmacs: \(bridge) didn't appear within \(Int(timeout)) s") }
    }

    /// The command line itself, from settings already checked (tested without a host to run it on).
    static func arguments(meta: VMMeta, config: [String: Any], firmware: Firmware, network: QEMUNetwork, seed: URL?,
                          serialPath: String) -> [String] {
        let name = meta.name
        let dir = Paths.tartVMDir(name)
        let cpus = max((config["cpuCount"] as? NSNumber)?.intValue ?? 2, 1)
        let memoryMB = max(Int(((config["memorySize"] as? NSNumber)?.int64Value ?? 4 << 30) >> 20), 256)
        let mac = config["macAddress"] as? String ?? randomMAC()
        let shares = shares(meta)

        var machine = "virt,gic-version=3"
        if meta.nested { machine += ",virtualization=on" }
        // virtiofsd reads and writes guest memory directly: it has to be shared.
        if !shares.isEmpty { machine += ",memory-backend=mem" }

        var args = [
            "-name", name, "-nodefaults", "-no-user-config",
            "-machine", machine, "-accel", "kvm", "-cpu", "host",
            "-smp", String(cpus), "-m", "\(memoryMB)M",
        ]
        if !shares.isEmpty {
            args += ["-object", "memory-backend-memfd,id=mem,size=\(memoryMB)M,share=on"]
        }
        args += [
            "-drive", "if=pflash,format=raw,unit=0,readonly=on,file=\(optionValue(firmware.code.path))",
            "-drive", "if=pflash,format=raw,unit=1,file=\(optionValue(dir.appending(path: "nvram.bin").path))",
        ]
        // Root disk first, extra disks in order (/dev/vdb, …), the seed last, as on macOS. Discards from the guest
        // punch holes, which keeps the images sparse.
        let disks = ["disk.img"] + meta.disks.map(\.file)
        for (index, file) in disks.enumerated() {
            args += ["-drive", "if=none,id=disk\(index),format=raw,discard=unmap,detect-zeroes=unmap,file=\(optionValue(dir.appending(path: file).path))",
                     "-device", "virtio-blk-pci,drive=disk\(index)" + (index == 0 ? ",bootindex=1" : "")]
        }
        if let seed {
            args += ["-drive", "if=none,id=seed,format=raw,readonly=on,file=\(optionValue(seed.path))", "-device", "virtio-blk-pci,drive=seed"]
        }
        switch network {
        case .bridge(let bridge, let helper): args += ["-netdev", "bridge,id=net0,br=\(bridge),helper=\(helper)"]
        case .user: args += ["-netdev", "user,id=net0"]
        }
        // No option ROM: VMs never boot from the network, the firmware has its own virtio-net driver, and a minimal
        // Debian install has no iPXE ROMs (QEMU then refuses to start).
        args += ["-device", "virtio-net-pci,netdev=net0,mac=\(mac),romfile="]
        // The serial console is a virtio console (hvc0, where systemd starts a getty by itself), as under Tart.
        // The guest agent's channel shares its bus.
        args += [
            "-device", "virtio-serial-pci,id=vser0",
            "-chardev", "serial,id=console0,path=\(optionValue(serialPath))",
            "-device", "virtconsole,bus=vser0.0,chardev=console0",
            "-chardev", "socket,id=qga0,path=\(optionValue(socket(name, "qga").path)),server=on,wait=off",
            "-device", "virtserialport,bus=vser0.0,chardev=qga0,name=org.qemu.guest_agent.0",
        ]
        // The screen, for the web UI's Display tab: firmware, boot messages and the guest's console. A
        // framebuffer in guest RAM that QEMU shows as it is (ramfb), which the kernel keeps drawing on through the
        // firmware's (efifb, simpledrm): cloud kernels have no GPU drivers. USB input for the firmware and GRUB,
        // virtio input for kernels without USB (Debian's cloud kernels).
        args += [
            "-device", "ramfb",
            "-device", "qemu-xhci,id=usb", "-device", "usb-kbd,bus=usb.0", "-device", "usb-tablet,bus=usb.0",
            "-device", "virtio-keyboard-pci", "-device", "virtio-tablet-pci",
            "-vnc", "unix:\(optionValue(socket(name, "vnc").path))",
        ]
        for (index, share) in shares.enumerated() {
            args += ["-chardev", "socket,id=fs\(index),path=\(optionValue(share.socket.path))",
                     "-device", "vhost-user-fs-pci,chardev=fs\(index),tag=\(share.tag)"]
        }
        // Freed guest pages go back to the host. A guest kernel panic ends QEMU with an error, so the runner
        // takes it for a crash.
        args += [
            "-device", "virtio-rng-pci",
            "-device", "virtio-balloon-pci,free-page-reporting=on",
            "-device", "pvpanic-pci", "-action", "panic=exit-failure",
            "-qmp", "unix:\(optionValue(socket(name, "qmp").path)),server=on,wait=off",
            "-pidfile", socket(name, "pid").path,
        ]
        return args
    }

    /// Why QEMU ended, from the end of its output, or nil if it ended because the guest shut down or Proxmacs
    /// stopped it (exit status 0).
    static func crashReason(output: String, status: Int32, signaled: Bool) -> String? {
        if signaled { return "QEMU was killed by signal \(status)" }
        guard status != 0 else { return nil }
        // QEMU's errors: "qemu-system-aarch64: -netdev bridge,…: bridge helper failed". A guest kernel panic ends
        // it with status 1 and says nothing.
        let errors = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("qemu-system-") || $0.hasPrefix("qemu-kvm") }
            .map { $0.replacingOccurrences(of: #"^qemu-(system-[a-z0-9_]+|kvm): "#, with: "", options: .regularExpression) }
            .filter { !$0.hasPrefix("warning:") }
        return errors.last ?? (status == 1 ? "QEMU stopped with status 1, as on a guest kernel panic" : "QEMU exited with status \(status)")
    }

    /// Asks the guest to shut down when the service stops the runner (a stop from systemd, or the host shutting
    /// down), turning it off if it hasn't within `grace` seconds. The service's own timeout is longer.
    static func shutDown(_ vm: String, pid: pid_t, grace: TimeInterval = 60) {
        Task.detached {
            if (try? await QMP.execute(vm, "system_powerdown")) != nil {
                let deadline = Date().addingTimeInterval(grace)
                while Date() < deadline, kill(pid, 0) == 0 { try? await Task.sleep(for: .milliseconds(250)) }
            }
            if kill(pid, 0) == 0 {
                if (try? await QMP.execute(vm, "quit", timeout: 5)) == nil { kill(pid, SIGTERM) }
            }
        }
    }
}
#endif
