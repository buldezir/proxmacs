import XCTest
@testable import Proxmacs

#if os(Linux)
final class QEMUCommandTests: XCTestCase {
    private let firmware = Firmware(code: URL(fileURLWithPath: "/fw/CODE.fd"), varsTemplate: URL(fileURLWithPath: "/fw/VARS.fd"))
    private let config: [String: Any] = ["cpuCount": 4, "memorySize": 8 * 1024 * 1024 * 1024, "macAddress": "52:54:00:12:34:56"]

    private func value(after flag: String, in args: [String], containing text: String) -> String? {
        args.indices.filter { args[$0] == flag && $0 + 1 < args.count }.map { args[$0 + 1] }.first { text.isEmpty || $0.contains(text) }
    }

    func testArguments() {
        var meta = VMMeta(name: "web,1", network: .nat, autostart: false)
        meta.disks = [ExtraDisk(file: "disk1.img")]
        let args = QEMU.arguments(meta: meta, config: config, firmware: firmware, network: .bridge("virbr0", helper: "/usr/libexec/qemu-bridge-helper"),
                                  seed: URL(fileURLWithPath: "/data/vms/web,1/seed.iso"), serialPath: "/dev/pts/3")
        XCTAssertEqual(value(after: "-name", in: args, containing: "web"), "web,1", "the name finds the VM's process")
        XCTAssertEqual(value(after: "-machine", in: args, containing: "virt"), "virt,gic-version=3")
        XCTAssertEqual(value(after: "-smp", in: args, containing: ""), "4")
        XCTAssertEqual(value(after: "-m", in: args, containing: ""), "8192M")
        XCTAssertEqual(value(after: "-drive", in: args, containing: "unit=0"), "if=pflash,format=raw,unit=0,readonly=on,file=/fw/CODE.fd")
        // The root disk boots, extra disks follow, the seed comes last and read-only; commas in paths are doubled.
        let drives = args.indices.filter { args[$0] == "-drive" }.map { args[$0 + 1] }
        XCTAssertTrue(drives[2].hasPrefix("if=none,id=disk0,") && drives[2].hasSuffix("/vms/web,,1/disk.img"), drives[2])
        XCTAssertTrue(drives[3].hasSuffix("/vms/web,,1/disk1.img"))
        XCTAssertEqual(drives[4], "if=none,id=seed,format=raw,readonly=on,file=/data/vms/web,,1/seed.iso")
        XCTAssertTrue(args.contains("virtio-blk-pci,drive=disk0,bootindex=1"))
        XCTAssertEqual(value(after: "-netdev", in: args, containing: "bridge"), "bridge,id=net0,br=virbr0,helper=/usr/libexec/qemu-bridge-helper")
        XCTAssertTrue(args.contains("virtio-net-pci,netdev=net0,mac=52:54:00:12:34:56,romfile="), "no iPXE ROM to need")
        XCTAssertEqual(value(after: "-chardev", in: args, containing: "console0"), "serial,id=console0,path=/dev/pts/3")
        XCTAssertTrue(args.contains("virtserialport,bus=vser0.0,chardev=qga0,name=org.qemu.guest_agent.0"))
        XCTAssertTrue(args.contains("ramfb"), "a framebuffer kernels without GPU drivers keep drawing on")
        XCTAssertTrue(args.contains("virtio-keyboard-pci"))
        XCTAssertTrue(value(after: "-vnc", in: args, containing: "unix:")?.hasSuffix("/web,,1.vnc") == true)
        XCTAssertTrue(args.contains("panic=exit-failure"))
        XCTAssertNil(value(after: "-object", in: args, containing: "memfd"), "guest memory is shared only for virtiofs")
    }

    func testSharesNestedAndUserNetwork() {
        var meta = VMMeta(name: "dev", network: .nat, autostart: false)
        meta.shares = [SharedFolder(name: "docs", path: "/home/me/My Docs", readOnly: true)]
        meta.nested = true
        let args = QEMU.arguments(meta: meta, config: config, firmware: firmware, network: .user, seed: nil, serialPath: "/dev/pts/3")
        XCTAssertEqual(value(after: "-machine", in: args, containing: "virt"), "virt,gic-version=3,virtualization=on,memory-backend=mem")
        XCTAssertEqual(value(after: "-object", in: args, containing: "memfd"), "memory-backend-memfd,id=mem,size=8192M,share=on")
        XCTAssertEqual(value(after: "-device", in: args, containing: "vhost-user-fs"), "vhost-user-fs-pci,chardev=fs0,tag=docs")
        XCTAssertEqual(value(after: "-netdev", in: args, containing: "user"), "user,id=net0")
        XCTAssertNil(value(after: "-drive", in: args, containing: "seed"))
    }

    func testFirmwareDescriptor() throws {
        let descriptor = """
        {"interface-types": ["uefi"], "features": [],
         "mapping": {"device": "flash", "mode": "split", "executable": {"filename": "/usr/share/edk2/aarch64/QEMU_EFI-silent-pflash.raw", "format": "raw"},
                     "nvram-template": {"filename": "/usr/share/edk2/aarch64/vars-template-pflash.raw", "format": "raw"}},
         "targets": [{"architecture": "aarch64", "machines": ["virt-*"]}]}
        """
        let firmware = try XCTUnwrap(Firmware.parse(Data(descriptor.utf8)))
        XCTAssertEqual(firmware.code.path, "/usr/share/edk2/aarch64/QEMU_EFI-silent-pflash.raw")
        let x86 = descriptor.replacingOccurrences(of: #"{"architecture": "aarch64", "machines": ["virt-*"]}"#,
                                                  with: #"{"architecture": "x86_64", "machines": ["pc-q35-*"]}"#)
        XCTAssertNil(Firmware.parse(Data(x86.utf8)), "another architecture's firmware")
        let secureBoot = descriptor.replacingOccurrences(of: #""features": []"#, with: #""features": ["secure-boot", "enrolled-keys"]"#)
        XCTAssertNil(Firmware.parse(Data(secureBoot.utf8)), "enrolled keys would refuse a user's own kernel")
        let qcow2 = descriptor.replacingOccurrences(of: #""format": "raw"}"#, with: #""format": "qcow2"}"#)
        XCTAssertNil(Firmware.parse(Data(qcow2.utf8)))
    }

    func testAddressesByMAC() throws {
        let mac = try XCTUnwrap(TartConfig.macBytes("52:54:00:aa:bb:0c"))
        let arp = """
        IP address       HW type     Flags       HW address            Mask     Device
        192.168.122.7    0x1         0x0         52:54:00:aa:bb:0c     *        virbr0
        192.168.20.40    0x1         0x2         52:54:00:aa:bb:c      *        br0
        """
        XCTAssertEqual(QEMU.arpAddress(mac: mac, table: arp), "192.168.20.40", "incomplete entries don't count; MACs compare as bytes")

        let leases = FileManager.default.temporaryDirectory.appending(path: "leases-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: leases, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: leases) }
        try Data("""
        [{"ip-address": "192.168.122.10", "mac-address": "52:54:00:aa:bb:0c", "expiry-time": 100},
         {"ip-address": "192.168.122.11", "mac-address": "52:54:00:AA:BB:0C", "expiry-time": 200},
         {"ip-address": "192.168.122.12", "mac-address": "52:54:00:00:00:01", "expiry-time": 300}]
        """.utf8).write(to: leases.appending(path: "virbr0.status"))
        XCTAssertEqual(QEMU.leaseAddress(mac: mac, directory: leases), "192.168.122.11", "the newest lease")

        let interfaces: [[String: Any]] = [
            ["name": "lo", "hardware-address": "00:00:00:00:00:00", "ip-addresses": [["ip-address-type": "ipv4", "ip-address": "127.0.0.1"]]],
            ["name": "enp0s1", "hardware-address": "52:54:00:aa:bb:0c",
             "ip-addresses": [["ip-address-type": "ipv6", "ip-address": "fe80::1"], ["ip-address-type": "ipv4", "ip-address": "192.168.122.11"]]],
        ]
        XCTAssertEqual(QEMU.agentAddress(interfaces, mac: mac), "192.168.122.11")
    }

    func testBridgeConfig() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "bridge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try "allow br1\n".write(to: dir.appending(path: "extra.conf"), atomically: true, encoding: .utf8)
        try "allow virbr0\ninclude \(dir.path)/extra.conf\n".write(to: dir.appending(path: "bridge.conf"), atomically: true, encoding: .utf8)
        let config = dir.appending(path: "bridge.conf")
        XCTAssertTrue(QEMU.bridgeAllowed("virbr0", config: config))
        XCTAssertTrue(QEMU.bridgeAllowed("br1", config: config))
        XCTAssertFalse(QEMU.bridgeAllowed("br0", config: config))
        XCTAssertTrue(QEMU.bridgeAllowed("br0", config: dir.appending(path: "missing.conf")), "unreadable: the helper decides")
    }

    func testCrashReasons() {
        XCTAssertNil(QEMU.crashReason(output: "qemu-system-aarch64: terminating on signal 15 from pid 1\n", status: 0, signaled: false))
        XCTAssertEqual(QEMU.crashReason(output: "qemu-system-aarch64: warning: x\nqemu-system-aarch64: -netdev bridge,id=net0: bridge helper failed\n",
                                        status: 1, signaled: false), "-netdev bridge,id=net0: bridge helper failed")
        XCTAssertEqual(QEMU.crashReason(output: "", status: 1, signaled: false), "QEMU stopped with status 1, as on a guest kernel panic")
        XCTAssertEqual(QEMU.crashReason(output: "", status: 9, signaled: true), "QEMU was killed by signal 9")
        XCTAssertEqual(VMRunner.startRetryReason(failure: "Failed to get \"write\" lock", ranFor: 1, retries: 0), "its previous run hadn't ended yet")
    }

    func testUnit() {
        var meta = VMMeta(name: "web1", network: .nat, autostart: true)
        meta.autostart = true
        let unit = SystemdUnit.unitText(meta)
        XCTAssertTrue(unit.contains("\nExecStart=\"\(VMService.selfExecutable)\" cli run-vm web1\n"), unit)
        XCTAssertTrue(unit.contains("KillMode=mixed"))
        XCTAssertTrue(unit.contains("WantedBy=default.target"))
        XCTAssertTrue(unit.contains("StandardOutput=append:\(Paths.runLog("web1").path)"))
        XCTAssertEqual(SystemdUnit.unit("web1"), "dev.proxmacs.vm.web1.service")
    }
}

final class LinuxHostTests: XCTestCase {
    func testMemoryFromMeminfo() throws {
        let meminfo = """
        MemTotal:       16000000 kB
        MemFree:         2000000 kB
        MemAvailable:   10000000 kB
        Buffers:          100000 kB
        Cached:          5000000 kB
        SwapTotal:       8000000 kB
        SwapFree:        7000000 kB
        AnonPages:       4000000 kB
        Shmem:           1000000 kB
        KernelStack:       20000 kB
        PageTables:        30000 kB
        SReclaimable:     400000 kB
        SUnreclaim:       150000 kB
        Zswap:                 0 kB
        HugePages_Total:       0
        """
        let memory = try XCTUnwrap(HostStats.memory(meminfo: meminfo, compressed: 512 * 1024, pressure: 1))
        XCTAssertEqual(memory.total, 16_000_000 * 1024)
        XCTAssertEqual(memory.used, 6_000_000 * 1024)
        XCTAssertEqual(memory.app, 5_000_000 * 1024, "anonymous and shared memory")
        XCTAssertEqual(memory.wired, 200_000 * 1024)
        XCTAssertEqual(memory.compressed, 512 * 1024)
        XCTAssertEqual(memory.cached, 4_500_000 * 1024, "file cache, without shared memory")
        XCTAssertEqual(memory.swapUsed, 1_000_000 * 1024)
    }

    func testPressureLevels() {
        XCTAssertEqual(HostStats.pressureLevel("some avg10=0.00 avg60=0.00 avg300=0.00 total=0\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n"), 1)
        XCTAssertEqual(HostStats.pressureLevel("some avg10=12.50 avg60=3.00 avg300=1.00 total=5\nfull avg10=1.00 avg60=0.00 avg300=0.00 total=1\n"), 2)
        XCTAssertEqual(HostStats.pressureLevel("some avg10=60.00 avg60=3.00 avg300=1.00 total=5\nfull avg10=25.00 avg60=0.00 avg300=0.00 total=1\n"), 4)
    }

    func testProcessUsage() throws {
        // The command name may hold spaces and parentheses.
        let stat = "4242 (qemu-system-aar) x) S 1 4242 4242 0 -1 4194560 100 0 0 0 250 50 0 0 20 0 12 0 1000 0 0 18446744073709551615"
        let status = "Name:\tqemu\nVmRSS:\t  2048 kB\nVmSwap:\t  1024 kB\n"
        let io = "rchar: 1\nwchar: 2\nread_bytes: 4096\nwrite_bytes: 8192\n"
        let usage = try XCTUnwrap(VMMetrics.parseUsage(stat: stat, status: status, io: io, ticksPerSecond: 100, bootTime: 1_700_000_000))
        XCTAssertEqual(usage.cpuNanos, 3_000_000_000)
        XCTAssertEqual(usage.resident, 2048 * 1024)
        XCTAssertEqual(usage.footprint, 3072 * 1024)
        XCTAssertEqual(usage.diskRead, 4096)
        XCTAssertEqual(usage.diskWrite, 8192)
        XCTAssertEqual(usage.started, Date(timeIntervalSince1970: 1_700_000_010))

        // Some 2,300 days of CPU time: the ticks times a billion no longer fit 64 bits.
        let busy = "4242 (qemu) S 1 4242 4242 0 -1 4194560 100 0 0 0 15000000000 5000000000 0 0 20 0 12 0 1000 0 0 0"
        XCTAssertEqual(VMMetrics.parseUsage(stat: busy, status: status, io: io, ticksPerSecond: 100, bootTime: 0)?.cpuNanos, 200_000_000_000_000_000)
    }

    func testMountsAndSMB() throws {
        let mountinfo = """
        22 1 0:21 / / rw,relatime shared:1 - btrfs /dev/nvme0n1p6 rw,subvol=/root
        60 22 0:50 / /mnt/My\\040Backups rw,relatime shared:30 - xfs /dev/sdb1 rw
        61 22 0:51 / /mnt/nas rw,relatime shared:31 - cifs //NAS.local/Backups rw,vers=3.1.1
        62 22 0:52 / /media/usb ro,relatime shared:32 - vfat /dev/sdc1 ro
        """
        let mounts = Storage.mounts(mountinfo)
        XCTAssertEqual(mounts.count, 4)
        XCTAssertEqual(mounts[1], Storage.Mount(mountPoint: "/mnt/My Backups", fileSystem: "xfs", source: "/dev/sdb1", readOnly: false))
        XCTAssertTrue(mounts[3].readOnly)

        // A systemd automount leaves its autofs trigger under the filesystem it mounted on the same directory.
        let stacked = Storage.mounts("""
        22 1 0:21 / / rw,relatime shared:1 - btrfs /dev/nvme0n1p6 rw
        70 22 0:60 / /mnt/data rw,relatime shared:40 - autofs systemd-1 rw,fd=64,direct
        71 70 8:17 / /mnt/data rw,relatime shared:41 - ext4 /dev/sdb1 rw
        """)
        XCTAssertEqual(Storage.mount(holding: "/mnt/data/Proxmacs/VMs", in: stacked)?.fileSystem, "ext4")
        XCTAssertEqual(Storage.mount(holding: "/mnt/data", in: stacked)?.source, "/dev/sdb1")
        XCTAssertEqual(Storage.mount(holding: "/mnt/database", in: stacked)?.fileSystem, "btrfs")

        let location = try SMBLocation(parsing: "smb://me@nas.local/backups/proxmacs")
        let none = URL(fileURLWithPath: "/nonexistent")
        XCTAssertEqual(SMBMount.existingMount(location, mounts: mounts, gvfs: none)?.path, "/mnt/nas")
        XCTAssertNil(SMBMount.existingMount(try SMBLocation(parsing: "smb://nas.local/other"), mounts: mounts, gvfs: none))

        let gvfs = FileManager.default.temporaryDirectory.appending(path: "gvfs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: gvfs.appending(path: "smb-share:server=nas.local,share=other,user=me"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: gvfs) }
        XCTAssertEqual(SMBMount.existingMount(try SMBLocation(parsing: "smb://nas.local/other"), mounts: [], gvfs: gvfs)?.lastPathComponent,
                       "smb-share:server=nas.local,share=other,user=me")
    }

    func testDefaultRoute() {
        let table = """
        Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT
        virbr0\t007AA8C0\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0
        br0\t00000000\t0114A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0
        """
        XCTAssertEqual(NetworkInterfaces.defaultRoute(table: table), "br0")
    }

    func testBridgesThatReachTheLAN() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "sysnet-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func make(_ path: String) throws { try FileManager.default.createDirectory(at: root.appending(path: path), withIntermediateDirectories: true) }
        // br0 holds a network card and a VM's tap; br1 a bond of two cards; br2 a VLAN on a card.
        for path in ["br0/bridge", "br0/brif/end0", "br0/brif/tap0", "end0/device", "tap0",
                     "br1/bridge", "br1/brif/bond0", "bond0/lower_eth1", "bond0/lower_eth2", "eth1/device", "eth2/device",
                     "br2/bridge", "br2/brif/end0.100", "end0.100/lower_end0",
                     // Docker's bridge with a container, LXD's without one, libvirt's NAT bridge, and a second network of its.
                     "docker0/bridge", "docker0/brif/veth1a2b", "veth1a2b",
                     "lxdbr0/bridge", "lxdbr0/brif",
                     "virbr0/bridge", "virbr0/brif/end0",
                     "virbr1/bridge", "virbr1/brif/vnet3", "vnet3"] {
            try make(path)
        }
        let bridges = await NetworkInterfaces.list(root: root.path)
        XCTAssertEqual(bridges.map(\.device), ["br0", "br1", "br2"])
        XCTAssertEqual(bridges.first?.name, "Bridge br0 (end0, tap0)")
        XCTAssertFalse(NetworkInterfaces.isHardware("veth1a2b", root: root.path))
        XCTAssertTrue(NetworkInterfaces.isHardware("bond0", root: root.path))
    }

    func testWaitsForTheBridgeAtBoot() {
        final class Calls: @unchecked Sendable { var count = 0 }
        // Bridged: the bridge appears while the runner waits.
        let calls = Calls()
        var started = Date()
        QEMU.waitForBridge(.bridged(interface: "br0"), timeout: 10, sockets: []) { _ in
            calls.count += 1
            return calls.count > 3
        }
        XCTAssertGreaterThan(calls.count, 3)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        // One that never does is waited for no longer than the timeout.
        started = Date()
        QEMU.waitForBridge(.bridged(interface: "br9"), timeout: 1, sockets: []) { _ in false }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 1)
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        // NAT on a host without libvirt: there is no virbr0 to wait for.
        started = Date()
        QEMU.waitForBridge(.nat, timeout: 10, sockets: ["/nonexistent/libvirt-sock-ro"]) { _ in false }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }

    /// A PBS server that is down, and one that takes the connection and says nothing, are errors, not a crash
    /// (NIO's check for a promise nobody answered) or an endless wait.
    func testPBSRequestFailsCleanly() async throws {
        let listener = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, length) == 0 && getsockname(listener, $0, &length) == 0 }
        }
        XCTAssertTrue(bound)
        let port = Int(UInt16(bigEndian: address.sin_port))
        var rest = PBSRest(settings: PBSSettings(host: "127.0.0.1", port: port, datastore: "store", authId: "backup@pbs!test"), secret: "secret")
        rest.timeout = 2

        // Bound but not listening: the connection is refused.
        do {
            _ = try await rest.get("/api2/json/version")
            XCTFail("a refused connection is an error")
        } catch {}

        // Listening, but never accepting or answering: the TLS handshake gets no reply.
        XCTAssertEqual(listen(listener, 4), 0)
        let started = Date()
        do {
            _ = try await rest.get("/api2/json/version")
            XCTFail("a server that says nothing is an error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("did not answer"), error.localizedDescription)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    /// RFC 7914's PBKDF2-HMAC-SHA256 vectors.
    func testPBKDF2() {
        func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
        XCTAssertEqual(hex(WebAuth.derive("password", salt: Array("salt".utf8), iterations: 1)),
                       "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b")
        XCTAssertEqual(hex(WebAuth.derive("password", salt: Array("salt".utf8), iterations: 4096)),
                       "c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a")
    }

    func testReflinkOrSparseCopy() throws {
        let dir = Paths.home.appending(path: ".cache/proxmacs-copy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appending(path: "disk.img")
        try Data(repeating: 7, count: 1 << 20).write(to: source)
        XCTAssertEqual(truncate(source.path, 64 << 20), 0)
        try FileCopy.copy(source, to: dir.appending(path: "copy.img"))
        XCTAssertEqual(FileCopy.size(of: dir.appending(path: "copy.img")), 64 << 20)
        XCTAssertLessThan(FileCopy.allocatedSize(of: dir.appending(path: "copy.img")), 8 << 20, "the hole stays a hole")
        XCTAssertEqual(try Data(contentsOf: dir.appending(path: "copy.img")).prefix(1 << 20), Data(repeating: 7, count: 1 << 20))
    }

    func testLLMsTxtNamesTheHost() {
        let guide = LLMsTxt.text.components(separatedBy: "## API reference")[0]
        XCTAssertFalse(guide.contains("the Mac"), "every mention of the Mac is replaced on Linux")
        XCTAssertTrue(guide.contains("a Linux host, with QEMU/KVM"))
        XCTAssertTrue(guide.contains("~/.local/share/proxmacs/web/cert.pem"))
        XCTAssertTrue(guide.contains("`proxmacs api-key-add <name>`"))
    }
}
/// A guest agent on the socket QEMU would serve for a VM: one client at a time and its commands in order, as slow
/// to answer as a test makes it.
private final class FakeAgent: @unchecked Sendable {
    let path: String
    private let listener: Int32
    private let lock = NSLock()
    private var state = (frozen: false, commands: [String](), syncDelay: TimeInterval(0), freezeDelay: TimeInterval(0))

    var frozen: Bool { lock.withLock { state.frozen } }
    var commands: [String] { lock.withLock { state.commands } }
    var syncDelay: TimeInterval {
        get { lock.withLock { state.syncDelay } }
        set { lock.withLock { state.syncDelay = newValue } }
    }
    var freezeDelay: TimeInterval {
        get { lock.withLock { state.freezeDelay } }
        set { lock.withLock { state.freezeDelay = newValue } }
    }

    init(vm: String) throws {
        path = QEMU.socket(vm, "qga").path
        unlink(path)
        var address = try XCTUnwrap(POSIX.unixAddress(path))
        listener = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(listener, 8) == 0 else { throw ProxmacsError("cannot listen on \(path)") }
        Thread.detachNewThread { [self] in serve() }
    }

    func stop() {
        shutdown(listener, Int32(SHUT_RDWR))
        close(listener)
        unlink(path)
    }

    private func serve() {
        while true {
            let client = accept(listener, nil, nil)
            guard client >= 0 else { return }
            var pending: [UInt8] = []
            var chunk = [UInt8](repeating: 0, count: 4096)
            while case let n = read(client, &chunk, chunk.count), n > 0 {
                pending += chunk[0..<n]
                while let newline = pending.firstIndex(of: 10) {
                    let line = pending[..<newline].filter { $0 != 0xFF }
                    pending.removeSubrange(...newline)
                    guard let message = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                          let command = message["execute"] as? String else { continue }
                    answer(command, message["arguments"] as? [String: Any], to: client)
                }
            }
            close(client)
        }
    }

    private func answer(_ command: String, _ arguments: [String: Any]?, to client: Int32) {
        lock.withLock { state.commands.append(command) }
        var reply: [UInt8] = []
        let value: Any
        switch command {
        case "guest-sync-delimited":
            Thread.sleep(forTimeInterval: syncDelay)
            reply = [0xFF]
            value = arguments?["id"] as? Int ?? 0
        case "guest-fsfreeze-freeze":
            Thread.sleep(forTimeInterval: freezeDelay)
            lock.withLock { state.frozen = true }
            value = 1
        case "guest-fsfreeze-thaw":
            lock.withLock { state.frozen = false }
            value = 1
        case "guest-fsfreeze-status":
            value = frozen ? "frozen" : "thawed"
        default:
            value = [String: Any]()
        }
        reply += (try? JSONSerialization.data(withJSONObject: ["return": value])) ?? Data()
        reply.append(10)
        // The client may have given up: no SIGPIPE for that.
        _ = send(client, reply, reply.count, Int32(MSG_NOSIGNAL))
    }
}

final class GuestAgentTests: XCTestCase {
    private let engine = QEMU(path: "/usr/bin/false")

    private func vmName() -> String { "t" + UUID().uuidString.prefix(8).lowercased() }

    /// A process that passes for the VM's QEMU (`QEMU.pid`), until the returned closure ends it.
    private func runningVM(_ vm: String) throws -> () -> Void {
        let process = Process()
        let input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "read line", "-name", vm]
        process.standardInput = input
        try process.run()
        try Data(String(process.processIdentifier).utf8).write(to: QEMU.socket(vm, "pid"))
        XCTAssertEqual(QEMU.pid(vm), process.processIdentifier)
        return {
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
            try? FileManager.default.removeItem(at: QEMU.socket(vm, "pid"))
        }
    }

    /// The agent answers nothing while it freezes. A freeze that Proxmacs stopped waiting for still happens: the
    /// guest has to be thawed once the agent answers again, or every write in it hangs.
    func testThawsAGuestWhoseFreezeTimedOut() async throws {
        let vm = vmName()
        let agent = try FakeAgent(vm: vm)
        defer { agent.stop() }
        let stopVM = try runningVM(vm)
        defer { stopVM() }

        agent.freezeDelay = 3
        let frozen = await engine.freezeFilesystem(vm, timeout: 1)
        XCTAssertFalse(frozen, "the freeze wasn't confirmed in time")
        XCTAssertFalse(agent.frozen, "and was undone once it had happened")
        XCTAssertEqual(agent.commands.suffix(2), ["guest-fsfreeze-thaw", "guest-fsfreeze-status"])
    }

    /// After a poll that the agent didn't answer, polls give up at once for a while. A backup's freeze and thaw
    /// still ask it, and wait longer.
    func testFreezeAsksAnAgentThatMissedAPoll() async throws {
        let vm = vmName()
        let agent = try FakeAgent(vm: vm)
        defer { agent.stop() }

        agent.syncDelay = 3
        do {
            _ = try await GuestAgent.execute(vm, "guest-ping")
            XCTFail("the agent was too slow for a poll")
        } catch is GuestAgent.Unreachable {}
        agent.syncDelay = 0
        let started = Date()
        do {
            _ = try await GuestAgent.execute(vm, "guest-ping")
            XCTFail("polls leave a silent agent alone for a while")
        } catch is GuestAgent.Unreachable {}
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)

        let frozen = await engine.freezeFilesystem(vm)
        XCTAssertTrue(frozen)
        XCTAssertTrue(agent.frozen)
        let thawed = await engine.thawFilesystem(vm)
        XCTAssertTrue(thawed)
        XCTAssertFalse(agent.frozen)
        _ = try await GuestAgent.execute(vm, "guest-ping")   // it answered: polls ask again
    }

    /// A pause marker names its process by pid and start time: another process that got the pid later isn't it.
    func testPauseMarkerNamesOneProcess() throws {
        XCTAssertEqual(QEMU.startTime(stat: "4242 (qemu-system-aar) x) S 1 4242 4242 0 -1 4194560 100 0 0 0 250 50 0 0 20 0 12 0 1000 0 0 0"), 1000)
        let mine = try XCTUnwrap(QEMU.startTime(of: getpid()))
        XCTAssertTrue(QEMU.pauseOwnerRuns("\(getpid()) \(mine)"))
        XCTAssertFalse(QEMU.pauseOwnerRuns("\(getpid()) \(mine + 1)"), "the pid is taken, but by a process that started at another time")
        XCTAssertFalse(QEMU.pauseOwnerRuns("\(getpid())"), "a marker without a start time proves nothing")
        XCTAssertFalse(QEMU.pauseOwnerRuns(""))
    }

    func testNothingToFreezeWithoutAnAgent() async throws {
        let frozen = await engine.freezeFilesystem(vmName())
        XCTAssertFalse(frozen)
    }
}

final class BridgeSetupTests: XCTestCase {
    func testTerseOutput() {
        let profile = BridgeSetup.terse("""
            ipv4.method:manual
            ipv4.addresses:192.168.1.5/24
            ipv6.addresses:fd00\\:\\:5/64
            802-3-ethernet.cloned-mac-address:D0\\:11\\:E5\\:E5\\:17\\:4E
            connection.zone:
            """)
        XCTAssertEqual(profile["ipv4.addresses"], "192.168.1.5/24")
        XCTAssertEqual(profile["ipv6.addresses"], "fd00::5/64")
        XCTAssertEqual(profile["802-3-ethernet.cloned-mac-address"], "D0:11:E5:E5:17:4E")
        XCTAssertEqual(profile["connection.zone"], "")
        XCTAssertEqual(BridgeSetup.terseFields("end0:ethernet:connected:Wired connection 1"), ["end0", "ethernet", "connected", "Wired connection 1"])
        XCTAssertEqual(BridgeSetup.terseFields("eth1:ethernet:connected:a\\:b"), ["eth1", "ethernet", "connected", "a:b"])
        XCTAssertEqual(BridgeSetup.listValue("192.168.1.5/24 | 10.0.0.2/8\n"), ["192.168.1.5/24", "10.0.0.2/8"])
        XCTAssertEqual(BridgeSetup.listValue("\n"), [])
        XCTAssertEqual(BridgeSetup.dhcpClientID("DHCP4.OPTION[1]:broadcast_address = 192.168.20.255\nDHCP4.OPTION[2]:dhcp_client_identifier = 01\\:52\\:54\\:00\\:12\\:34\\:56\n"),
                       "01:52:54:00:12:34:56")
        XCTAssertNil(BridgeSetup.dhcpClientID("DHCP4.OPTION[2]:dhcp_client_identifier = whatever"))
        XCTAssertNil(BridgeSetup.dhcpClientID(""))
    }

    func testBridgeTakesOverThePortsSettings() {
        let profile = [
            "connection.zone": "", "connection.autoconnect-priority": "-999", "ipv4.method": "manual",
            "ipv4.addresses": "192.168.1.5/24", "ipv4.gateway": "192.168.1.1", "ipv4.dns": "1.1.1.1,9.9.9.9",
            "ipv4.route-metric": "-1", "ipv6.method": "auto", "ipv6.ip6-privacy": "-1", "802-3-ethernet.mtu": "auto",
        ]
        let arguments = BridgeSetup.bridgeArguments(bridge: "br0", mac: "02:00:00:aa:bb:cc", profile: profile, priority: 0)
        func value(_ setting: String) -> String? {
            arguments.firstIndex(of: setting).map { arguments[$0 + 1] }
        }
        XCTAssertEqual(Array(arguments.prefix(8)), ["connection", "add", "type", "bridge", "ifname", "br0", "con-name", "br0"])
        XCTAssertEqual(value("ethernet.cloned-mac-address"), "02:00:00:aa:bb:cc")
        XCTAssertEqual(value("bridge.stp"), "no")
        XCTAssertEqual(value("connection.autoconnect-slaves"), "yes")
        XCTAssertEqual(value("ipv4.method"), "manual")
        XCTAssertEqual(value("ipv4.addresses"), "192.168.1.5/24")
        XCTAssertEqual(value("ipv4.gateway"), "192.168.1.1")
        XCTAssertEqual(value("ipv4.dns"), "1.1.1.1,9.9.9.9")
        XCTAssertEqual(value("ipv6.ip6-privacy"), "-1")
        XCTAssertNil(value("connection.zone"), "an empty zone is the default zone")
        XCTAssertNil(value("ethernet.mtu"), "auto stays auto")
        XCTAssertFalse(arguments.contains("-999"), "the port's priority isn't the bridge's")
        let withMTU = BridgeSetup.bridgeArguments(bridge: "br0", mac: "x", profile: ["802-3-ethernet.mtu": "9000"], priority: 0)
        XCTAssertEqual(withMTU.firstIndex(of: "ethernet.mtu").map { withMTU[$0 + 1] }, "9000")

        XCTAssertEqual(BridgeSetup.portArguments(port: "br0-port-end0", device: "end0", bridge: "br0", priority: 0),
                       ["connection", "add", "type", "ethernet", "ifname", "end0", "con-name", "br0-port-end0", "master", "br0",
                        "slave-type", "bridge", "connection.autoconnect", "yes", "connection.autoconnect-priority", "0"])
    }

    func testNamesAndCheckpoints() {
        for good in ["br0", "end0", "enp3s0", "br-lan", "eth0.10"] { XCTAssertTrue(BridgeSetup.validName(good), good) }
        for bad in ["", "-br0", "br 0", "br0;reboot", "averyveryverylongname", "../x"] { XCTAssertFalse(BridgeSetup.validName(bad), bad) }
        XCTAssertTrue(BridgeSetup.validCheckpoint("/org/freedesktop/NetworkManager/Checkpoint/12"))
        XCTAssertFalse(BridgeSetup.validCheckpoint("/org/freedesktop/NetworkManager/Devices/2"))
        XCTAssertFalse(BridgeSetup.validCheckpoint("/org/freedesktop/NetworkManager/Checkpoint/1 x"))
        XCTAssertEqual(try BridgeSetup.objectPath(#"{"type":"o","data":["/org/freedesktop/NetworkManager/Checkpoint/3"]}"#),
                       "/org/freedesktop/NetworkManager/Checkpoint/3")
        XCTAssertThrowsError(try BridgeSetup.objectPath("Call failed: Access denied"))
    }

    /// `bridge-confirm` is open to the web UI's user through sudo: it keeps only the bridge that `bridge-add` noted
    /// for the checkpoint, and never a name that bridge.conf reads as every bridge.
    func testConfirmKeepsOnlyTheBridgeOfItsCheckpoint() throws {
        XCTAssertTrue(BridgeSetup.validBridgeName("br0"))
        XCTAssertFalse(BridgeSetup.validBridgeName("all"))
        XCTAssertFalse(BridgeSetup.validBridgeName("ALL"))
        XCTAssertFalse(BridgeSetup.validBridgeName("default"))
        let config = FileManager.default.temporaryDirectory.appending(path: "bridge-\(UUID().uuidString).conf")
        defer { try? FileManager.default.removeItem(at: config) }
        XCTAssertThrowsError(try BridgeSetup.allowInQEMU("all", config: config))
        XCTAssertFalse(FileManager.default.fileExists(atPath: config.path))

        let records = FileManager.default.temporaryDirectory.appending(path: "bridge-records-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: records) }
        let checkpoint = "/org/freedesktop/NetworkManager/Checkpoint/7"
        XCTAssertNil(BridgeSetup.recordedBridge(for: checkpoint, in: records))
        try BridgeSetup.record(checkpoint: checkpoint, bridge: "br1", in: records)
        XCTAssertEqual(BridgeSetup.recordedBridge(for: checkpoint, in: records), "br1")
        XCTAssertNil(BridgeSetup.recordedBridge(for: "/org/freedesktop/NetworkManager/Checkpoint/8", in: records))
        XCTAssertNil(BridgeSetup.recordedBridge(for: "/org/freedesktop/NetworkManager/Checkpoint/../7", in: records))
        XCTAssertNil(BridgeSetup.recordedBridge(for: checkpoint, in: records, now: Date().addingTimeInterval(BridgeSetup.recordLifetime + 1)),
                     "the checkpoint is gone by then, and its number may be another's")
        BridgeSetup.forget(checkpoint: checkpoint, in: records)
        XCTAssertNil(BridgeSetup.recordedBridge(for: checkpoint, in: records))
    }

    /// The web UI keeps a bridge by itself only when its request arrived at one of the bridge's addresses.
    func testRequestsOverTheBridge() {
        let addresses = ["192.168.1.5/24", "fd00::5/64"]
        XCTAssertTrue(BridgeSetup.arrived(at: "192.168.1.5", over: addresses))
        XCTAssertTrue(BridgeSetup.arrived(at: "::ffff:192.168.1.5", over: addresses), "an IPv4 client of a server listening on ::")
        XCTAssertTrue(BridgeSetup.arrived(at: "FD00::5", over: addresses))
        XCTAssertFalse(BridgeSetup.arrived(at: "127.0.0.1", over: addresses))
        XCTAssertFalse(BridgeSetup.arrived(at: "192.168.1.50", over: addresses), "another interface's address")
        XCTAssertFalse(BridgeSetup.arrived(at: nil, over: addresses))
        XCTAssertFalse(BridgeSetup.arrived(at: "192.168.1.5", over: []))
        let job = BridgeJob.Status(phase: .confirm, device: "end0", bridge: "br0", message: nil, addresses: addresses, secondsLeft: 50)
        XCTAssertEqual(job.json(arrivedAt: "192.168.1.5")["overBridge"] as? Bool, true)
        XCTAssertEqual(job.json(arrivedAt: "127.0.0.1")["overBridge"] as? Bool, false)
        let done = BridgeJob.Status(phase: .done, device: "end0", bridge: "br0", message: nil, addresses: addresses, secondsLeft: nil)
        XCTAssertTrue(done.json(arrivedAt: "192.168.1.5")["overBridge"] is NSNull)
    }

    func testAllowsTheBridgeForQEMU() throws {
        XCTAssertEqual(BridgeSetup.allowing("br0", in: "allow virbr0"), "allow virbr0\nallow br0\n")
        XCTAssertEqual(BridgeSetup.allowing("br0", in: ""), "allow br0\n")
        let dir = Paths.home.appending(path: ".cache/proxmacs-bridge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = dir.appending(path: "qemu/bridge.conf")
        try BridgeSetup.allowInQEMU("br0", config: config)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), "allow br0\n")
        try BridgeSetup.allowInQEMU("br0", config: config)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), "allow br0\n", "allowed already: unchanged")
        try "allow all\n".write(to: config, atomically: true, encoding: .utf8)
        try BridgeSetup.allowInQEMU("br1", config: config)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), "allow all\n")
    }
}
#endif
