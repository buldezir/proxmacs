#if os(Linux)
import CShims
#endif
import Foundation

/// Per-VM supervisor run by the VM's service (`Proxmacs cli run-vm <name>`): a LaunchAgent on macOS, a systemd
/// user unit on Linux.
///
/// Tart's own `--serial` pty is unusable for later attachment: Tart closes the slave side right
/// away, so the master hangs up before anyone connects. Instead we own the pty (keeping both
/// ends open), hand the slave to `tart run --serial-path` (Linux: QEMU's virtio console), and relay the master
/// to clients over a Unix socket (`vms/<name>/console.sock`), keeping a scrollback in `console.log`.
enum VMRunner {
    /// Unix socket paths are limited to 104 bytes, so sockets live in a short per-user directory
    /// rather than next to the VM's data.
    static func socketPath(_ vm: String) -> URL {
        // Someone else owns the short directory: fall back to the (longer) per-user temporary directory.
        Paths.runtimeDirectory()?.appending(path: "\(vm).sock")
            ?? FileManager.default.temporaryDirectory.appending(path: "proxmacs-\(vm).sock")
    }
    static func consoleLog(_ vm: String) -> URL { Paths.vmDir(vm).appending(path: "console.log") }
    private static let maxLogSize = 1 << 20

    static func run(_ vm: String) throws -> Never {
        guard var meta = VMMeta.load(vm) else { throw ProxmacsError("No VM named \(vm)") }
        guard let tart = Engine.locate() else { throw ProxmacsError(Engine.missingMessage) }
        do { try waitForStorage() } catch {
            recordStartFailure(vm, error)
            throw error
        }
        let manual = FileManager.default.fileExists(atPath: VMService.manualStartMarker(vm).path)
        try? FileManager.default.removeItem(at: VMService.manualStartMarker(vm))
        if !manual, let delay = startDelay(before: meta), delay > 0 {
            print("proxmacs: start order: waiting \(delay) s")
            Thread.sleep(forTimeInterval: TimeInterval(delay))
        }
        #if os(Linux)
        if !manual { QEMU.waitForBridge(meta.network) }
        #endif
        let os = GuestOS.of(vm)

        // 1. Our own pty; raw mode on the VM side so nothing is echoed or translated.
        var master: Int32 = -1, slave: Int32 = -1
        #if os(Linux)
        var name = [CChar](repeating: 0, count: 1024)
        guard cshims_openpty(&master, &slave, &name) == 0 else { throw ProxmacsError("openpty failed") }
        let slavePath = String(cBuffer: name)
        #else
        var name = [CChar](repeating: 0, count: 1024)
        guard openpty(&master, &slave, &name, nil, nil) == 0 else { throw ProxmacsError("openpty failed") }
        let slavePath = String(cBuffer: name)
        #endif
        var attrs = termios()
        tcgetattr(slave, &attrs)
        cfmakeraw(&attrs)
        tcsetattr(slave, TCSANOW, &attrs)

        // 2. Console fan-out: master → log + clients; clients → master.
        let hub = ConsoleHub(master: master, log: consoleLog(vm))
        try hub.listen(on: socketPath(vm))

        // Forward launchd's SIGTERM (bootout) / SIGINT to tart so the guest shuts down cleanly. QEMU would quit
        // at once on a signal: the guest is asked to shut down instead (systemd's stop, or the host shutting down).
        #if os(Linux)
        let stop = StopRequest(marker: VMService.stopMarker(vm)) { pid, _ in QEMU.shutDown(vm, pid: pid) }
        #else
        let stop = StopRequest(marker: VMService.stopMarker(vm)) { pid, sig in kill(pid, sig) }
        #endif
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            source.setEventHandler { stop.request(sig) }
            source.resume()
            hub.retain(source as AnyObject)
        }

        // 3. tart run, with the serial port on our pty; again if the VM crashes and starts on login.
        var restarts: [Date] = []
        var restarting: TaskRecord?
        var startRetries = 0
        var resettingIdentity = false
        var status: Int32 = 0
        while true {
            // A retry is the same boot: its provisioning is already prepared and being confirmed.
            var provisioning: String?
            if startRetries == 0 {
                if meta.seedPending {
                    // This boot picks up the rebuilt seed.
                    meta.seedPending = false
                    try? meta.save()
                }
                // macOS guests have no cloud-init, so there is nothing to provision or confirm.
                provisioning = os == .darwin ? nil : prepareProvisioning(vm, meta: &meta)
            }

            let process = Process()
            let output = TartOutput(process)
            stop.clearMarker()
            var helpers: [Helper] = []
            do {
                #if os(Linux)
                // QEMU and virtiofsd make their sockets with the mode this leaves: only this user may connect to
                // them (QMP controls the VM, the guest agent runs commands in the guest, virtiofsd serves a folder).
                let mask = umask(0o077)
                defer { umask(mask) }
                #endif
                let command = try tart.runCommand(meta: meta, os: os, serialPath: slavePath)
                process.executableURL = URL(fileURLWithPath: command.executable)
                process.arguments = command.arguments
                process.environment = Engine.environment
                #if os(Linux)
                helpers = try startShareDaemons(meta)
                #endif
                try process.run()
            } catch {
                stopHelpers(helpers)
                if var task = restarting {
                    task.finish(.error, "Could not start \(vm) again: \(error.localizedDescription)")
                    RunnerTasks.save(vm, task)
                } else {
                    recordStartFailure(vm, error)
                }
                throw error
            }
            let started = Date()
            stop.track(process)
            print("proxmacs: started \(Engine.displayName) (pid \(process.processIdentifier)), console on \(slavePath)")
            if var task = restarting {
                task.finish(.ok, task.message)
                RunnerTasks.save(vm, task)
                restarting = nil
            }
            if let provisioning {
                Task.detached { await confirmProvisioning(vm, instance: provisioning, tart: tart) }
            } else if os == .darwin, meta.newIdentity, !resettingIdentity {
                resettingIdentity = true
                Task.detached { await resetMacOSIdentity(vm, tart: tart) }
            }

            process.waitUntilExit()
            output.wait()
            stop.track(nil)
            stopHelpers(helpers)
            #if os(Linux)
            try? FileManager.default.removeItem(at: QEMU.socket(vm, "vnc"))   // QEMU removes its other sockets itself
            #endif
            status = process.terminationStatus
            print("proxmacs: \(Engine.displayName) exited with status \(status)")
            guard !stop.requested, let failure = output.failure() else { break }

            if let reason = startRetryReason(failure: failure, ranFor: Date().timeIntervalSince(started), retries: startRetries) {
                startRetries += 1
                print("proxmacs: \(vm) didn't start, maybe because \(reason): trying again in 2 s")
                for _ in 0..<8 where !stop.requested { Thread.sleep(forTimeInterval: 0.25) }
                if stop.requested { break }
                continue
            }
            startRetries = 0

            meta = VMMeta.load(vm) ?? meta
            restarts = restarts.filter { $0 > Date().addingTimeInterval(-3600) }
            var task = TaskRecord(id: UUID().uuidString.lowercased(), vm: vm, title: "Restart after crash")
            let crashed = "\(vm) crashed: \(failure.hasSuffix(".") ? String(failure.dropLast()) : failure)"
            let refusal: String? = if !meta.autostart {
                "Not restarted, since Start on login is off."
            } else if Date().timeIntervalSince(started) < 60 {
                "Not restarted, since it stopped within a minute of starting."
            } else if restarts.count >= 3 {
                "Not restarted, since it was restarted \(restarts.count) times in the last hour."
            } else {
                nil
            }
            if let refusal {
                task.title = "Crash"
                task.finish(.error, "\(crashed). \(refusal)")
                RunnerTasks.save(vm, task)
                print("proxmacs: \(crashed). \(refusal)")
                break
            }
            task.message = "\(crashed). Restarted it."
            RunnerTasks.save(vm, task)
            print("proxmacs: \(crashed). Restarting it in 5 s")
            // Give Virtualization.framework (or QEMU) time to clean up after the crashed VM; a stop still wins.
            for _ in 0..<20 where !stop.requested { Thread.sleep(forTimeInterval: 0.25) }
            if stop.requested {
                task.finish(.error, "\(crashed). Not restarted, since it was stopped.")
                RunnerTasks.save(vm, task)
                break
            }
            restarts.append(Date())
            restarting = task
        }
        unlink(socketPath(vm).path)
        _ = slave  // keep the slave open for the VM's whole lifetime
        exit(status)
    }

    /// The service started, so whoever started it heard of a success (and at boot nobody asked): the task log says
    /// why the VM isn't running after all.
    private static func recordStartFailure(_ vm: String, _ error: Error) {
        var task = TaskRecord(id: UUID().uuidString.lowercased(), vm: vm, title: "Start")
        task.finish(.error, "Could not start \(vm): \(error.localizedDescription)")
        RunnerTasks.save(vm, task)
    }

    #if os(Linux)
    /// A virtiofsd for each shared folder, serving its socket before QEMU connects to it.
    private static func startShareDaemons(_ meta: VMMeta) throws -> [Helper] {
        var started: [Helper] = []
        do {
            for daemon in try QEMU.shareDaemons(meta) {
                try? FileManager.default.removeItem(at: daemon.socket)
                let process = Process()
                process.executableURL = URL(fileURLWithPath: daemon.executable)
                process.arguments = daemon.arguments
                try process.run()
                started.append(Helper(process: process, socket: daemon.socket))
                let deadline = Date().addingTimeInterval(10)
                while !FileManager.default.fileExists(atPath: daemon.socket.path) {
                    guard process.isRunning, Date() < deadline else {
                        throw ProxmacsError("virtiofsd didn't start for \(daemon.arguments.first { $0.hasPrefix("--shared-dir=") }?.dropFirst(13) ?? "a shared folder")")
                    }
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
        } catch {
            stopHelpers(started)
            throw error
        }
        return started
    }
    #endif

    /// A process that serves the VM while it runs (virtiofsd, for a shared folder), and its socket.
    private struct Helper {
        let process: Process
        let socket: URL
    }

    /// Waits for the helpers to exit, so that systemd doesn't kill them as the runner stops, and removes the socket and
    /// pid file each leaves (virtiofsd's `<socket>.pid`).
    private static func stopHelpers(_ helpers: [Helper]) {
        for helper in helpers where helper.process.isRunning { helper.process.terminate() }
        for helper in helpers {
            let deadline = Date().addingTimeInterval(3)
            while helper.process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
            if helper.process.isRunning { kill(helper.process.processIdentifier, SIGKILL) }
            try? FileManager.default.removeItem(at: helper.socket)
            try? FileManager.default.removeItem(at: helper.socket.appendingPathExtension("pid"))
        }
    }

    /// Rebuilds the seed if the last boot from it didn't finish provisioning, and records this boot.
    /// Returns the instance-id to watch for, or nil when there is nothing to confirm.
    private static func prepareProvisioning(_ vm: String, meta: inout VMMeta) -> String? {
        guard var state = ProvisionState.load(vm) else {
            // A seed from before provisioning was tracked: the old behaviour.
            if meta.newIdentity {
                meta.newIdentity = false
                try? meta.save()
            }
            return nil
        }
        if state.needsRetry {
            print("proxmacs: provisioning didn't finish on the last boot: rebuilding the cloud-init seed")
            let config = meta.effectiveCloudInit, newIdentity = meta.newIdentity
            do {
                try blocking {
                    let agent = try await ImageStore.agentPackages { _, _ in }
                    try await CloudInitSeed.build(name: vm, config: config, agentPackages: agent, newIdentity: newIdentity)
                }
                let retries = state.retries + 1
                state = ProvisionState.load(vm) ?? state
                state.retries = retries
            } catch {
                print("proxmacs: cannot rebuild the seed: \(error.localizedDescription)")
            }
        }
        guard !state.done else { return nil }
        state.booted = true
        state.save(vm)
        return state.instance
    }

    /// A macOS clone's first boot: its own host name and new SSH host keys, which cloud-init does for a Linux clone.
    /// macOS has no cloud-init, so this goes through the guest agent as soon as that answers. Without passwordless
    /// sudo nothing changes, and the next start tries again.
    private static func resetMacOSIdentity(_ vm: String, tart: Engine) async {
        let deadline = Date().addingTimeInterval(30 * 60)
        while Date() < deadline {
            try? await Task.sleep(for: .seconds(10))
            // Not answering yet: the guest is still booting.
            guard let result = try? await GuestShell.shared.run(vm, macOSIdentityScript(hostName: vm), timeout: 60, tart: tart) else {
                continue
            }
            await GuestShell.shared.keep([])
            if result.succeeded {
                if var meta = VMMeta.load(vm), meta.newIdentity {
                    meta.newIdentity = false
                    try? meta.save()
                }
                print("proxmacs: gave \(vm) its own host name and new SSH host keys")
            } else {
                let output = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                print("proxmacs: couldn't give \(vm) its own host name and SSH host keys (status \(result.status)): \(output)")
            }
            return
        }
        await GuestShell.shared.keep([])
    }

    /// The host name is the VM's name, as cloud-init makes it for a Linux guest; validateNewVM keeps it to lowercase
    /// letters, digits and dashes. ssh-keygen -A creates the deleted host keys at once, not at the next connection.
    /// The guest shell discards stderr, so errors go to stdout for the run log.
    static func macOSIdentityScript(hostName: String) -> String {
        let sudo = "/usr/bin/sudo -n"
        let steps = [
            "\(sudo) /usr/sbin/scutil --set ComputerName '\(hostName)'",
            "\(sudo) /usr/sbin/scutil --set LocalHostName '\(hostName)'",
            "\(sudo) /usr/sbin/scutil --set HostName '\(hostName)'",
            "\(sudo) /bin/sh -c 'rm -f /etc/ssh/ssh_host_* && /usr/bin/ssh-keygen -A'",
        ]
        return "{ " + steps.joined(separator: " && ") + "; } 2>&1"
    }

    /// Polls the guest (through the agent) for the marker the provisioning script writes last.
    private static func confirmProvisioning(_ vm: String, instance: String, tart: Engine) async {
        let deadline = Date().addingTimeInterval(30 * 60)
        while Date() < deadline {
            try? await Task.sleep(for: .seconds(10))
            guard let result = try? await GuestShell.shared.run(vm, "cat \(CloudInitSeed.provisionedMarker)", timeout: 10, tart: tart),
                  result.succeeded, result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == instance else { continue }
            await GuestShell.shared.keep([])
            // The seed may have been rebuilt meanwhile (settings edited while running): that's a new instance.
            guard var state = ProvisionState.load(vm), state.instance == instance else { return }
            state.done = true
            state.save(vm)
            if var meta = VMMeta.load(vm), meta.newIdentity {
                meta.newIdentity = false
                try? meta.save()
            }
            print("proxmacs: provisioning finished")
            return
        }
        await GuestShell.shared.keep([])
    }

    /// Runs async work from this synchronous process (nothing in it needs the main actor).
    private static func blocking(_ work: @escaping @Sendable () async throws -> Void) throws {
        final class Outcome: @unchecked Sendable { var error: Error? }
        let outcome = Outcome()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do { try await work() } catch { outcome.error = error }
            done.signal()
        }
        done.wait()
        if let error = outcome.error { throw error }
    }

    /// At login every start-on-login VM is launched at once; each waits for the startup delays of the
    /// VMs ordered before it.
    static func startDelay(before meta: VMMeta) -> Int? {
        let ordered = VMMeta.allNames().compactMap(VMMeta.load).filter { $0.autostart && !$0.template }
            .sorted { ($0.startOrder ?? Int.max, $0.name) < ($1.startOrder ?? Int.max, $1.name) }
        guard let index = ordered.firstIndex(where: { $0.name == meta.name }) else { return nil }
        return ordered[..<index].filter { $0.startOrder != nil && $0.startOrder != meta.startOrder }
            .reduce(0) { $0 + max($1.startDelay, 0) }
    }

    /// At login an external drive may mount after the LaunchAgent starts: give it a few minutes.
    private static func waitForStorage(timeout: TimeInterval = 180) throws {
        guard !Storage.isAvailable(.vms) else { return }
        print("proxmacs: waiting for \(Storage.url(.vms).path)…")
        let deadline = Date().addingTimeInterval(timeout)
        while !Storage.isAvailable(.vms) {
            guard Date() < deadline else { throw Storage.unavailableError(.vms) }
            Thread.sleep(forTimeInterval: 2)
        }
    }
}

/// Whether launchd asked the runner to stop (bootout) or Proxmacs stopped the VM with `tart stop` (its marker), and
/// the `tart run` to pass a stop from launchd on to.
private final class StopRequest: @unchecked Sendable {
    private let lock = NSLock()
    private let marker: URL
    private let forward: @Sendable (pid_t, Int32) -> Void
    private var process: Process?
    private var stopping = false

    init(marker: URL, forward: @escaping @Sendable (pid_t, Int32) -> Void) {
        self.marker = marker
        self.forward = forward
    }

    var requested: Bool { lock.withLock { stopping } || FileManager.default.fileExists(atPath: marker.path) }

    /// Before each `tart run`: a marker from an earlier stop isn't about this run.
    func clearMarker() { try? FileManager.default.removeItem(at: marker) }

    func track(_ process: Process?) { lock.withLock { self.process = process } }

    func request(_ sig: Int32) {
        let pid = lock.withLock {
            stopping = true
            return process?.processIdentifier
        }
        if let pid { forward(pid, sig) }
    }
}

/// Passes `tart run`'s output on to the run log, keeping its end, which says why the VM stopped.
private final class TartOutput: @unchecked Sendable {
    private let process: Process
    private let lock = NSLock()
    private var tail = Data()
    private let done = DispatchGroup()

    init(_ process: Process) {
        self.process = process
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        done.enter()
        Thread.detachNewThread { [self] in
            let reader = pipe.fileHandleForReading
            while case let data = reader.availableData, !data.isEmpty {
                FileHandle.standardOutput.write(data)
                lock.withLock { tail = (tail + data).suffix(8192) }
            }
            done.leave()
        }
    }

    /// Waits until tart's output has been read to its end.
    func wait() { done.wait() }

    /// Why the VM stopped, or nil if it was shut down or stopped (see `VMRunner.crashReason`).
    func failure() -> String? {
        let output = String(decoding: lock.withLock { tail }, as: UTF8.self)
        let signaled = process.terminationReason == .uncaughtSignal
        #if os(Linux)
        return QEMU.crashReason(output: output, status: process.terminationStatus, signaled: signaled)
        #else
        return VMRunner.crashReason(output: output, status: process.terminationStatus, signaled: signaled)
        #endif
    }
}

extension VMRunner {
    /// Why `tart run` ended, from the end of its output, or nil if the guest shut down or was stopped
    /// (`tart stop`, a bootout). Tart reports both with status 0, and a crashed VM too, but with an error.
    static func crashReason(output: String, status: Int32, signaled: Bool) -> String? {
        let lines = output.split(separator: "\n")
        for marker in ["stopped the virtual machine due to error: ", "has been disconnected with error: "] {
            if let line = lines.last(where: { $0.contains(marker) }) {
                let error = line[line.range(of: marker)!.upperBound...]
                // `Error Domain=VZErrorDomain Code=1 "The virtual machine stopped unexpectedly." UserInfo={…}`
                if let quoted = error.firstMatch(of: /"([^"]+)"/) { return String(quoted.1) }
                return String(error)
            }
        }
        if signaled { return "tart was killed by signal \(status)" }
        if status != 0 { return lines.last.map(String.init) ?? "tart exited with status \(status)" }
        return nil
    }

    static let maxStartRetries = 3

    /// Why `tart run` is worth running again after it failed to start the VM, or nil if it isn't. Both causes pass
    /// within seconds:
    /// - `tart list` reads the size of a stopped VM's disk image, and for a sparse ASIF image (macOS guests) that
    ///   locks the file for a moment. When Virtualization opens the disk then, it can't lock it and the VM fails to
    ///   start. Proxmacs's own refresh right after a start, its polling, or anyone's `tart list` can do that.
    /// - A VM started again at once (a Reset, or a reboot by stopping and starting) can find its old run not yet
    ///   ended: macOS still counts it against its limit of two macOS VMs, or it still holds the NVRAM (auxiliary
    ///   storage) locked.
    static func startRetryReason(failure: String, ranFor: TimeInterval, retries: Int) -> String? {
        guard ranFor < 15, retries < maxStartRetries else { return nil }
        if failure.contains("The virtual machine failed to start.") { return "its disk image was busy" }
        // QEMU: "Failed to get "write" lock" on a disk image the last run still holds.
        if failure.contains("The number of VMs exceeds the system limit") || failure.contains("Failed to lock auxiliary storage.")
            || failure.contains("Failed to get \"write\" lock") {
            return "its previous run hadn't ended yet"
        }
        return nil
    }
}

/// Owns the pty master: drains it continuously (so the guest never blocks), appends to the
/// scrollback log and broadcasts to connected socket clients.
final class ConsoleHub: @unchecked Sendable {
    private let master: Int32
    private let logURL: URL
    private let lock = NSLock()
    private var clients: Set<Int32> = []
    private var retained: [AnyObject] = []
    private var logHandle: FileHandle?

    init(master: Int32, log: URL) {
        self.master = master
        self.logURL = log
        FileManager.default.createFile(atPath: log.path, contents: nil)
        logHandle = try? FileHandle(forWritingTo: log)
        _ = try? logHandle?.seekToEnd()
        Thread.detachNewThread { self.pumpMaster() }
    }

    func retain(_ object: AnyObject) { lock.withLock { retained.append(object) } }

    func listen(on url: URL) throws {
        unlink(url.path)
        guard var addr = POSIX.unixAddress(url.path) else { throw ProxmacsError("socket path too long: \(url.path)") }
        #if os(Linux)
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #endif
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) } }
        guard bound == 0, POSIX.listen(fd, 8) == 0 else { throw ProxmacsError("cannot listen on \(url.path): \(String(cString: strerror(errno)))") }
        chmod(url.path, 0o600)
        Thread.detachNewThread { self.acceptLoop(fd) }
    }

    private func acceptLoop(_ listener: Int32) {
        while true {
            let client = accept(listener, nil, nil)
            if client < 0 { if errno == EINTR { continue } else { return } }
            POSIX.noSIGPIPE(client)
            lock.withLock { _ = clients.insert(client) }
            Thread.detachNewThread { self.pumpClient(client) }
        }
    }

    /// Client keystrokes → pty master.
    private func pumpClient(_ client: Int32) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(client, &buffer, buffer.count)
            if n <= 0 { break }
            writeAll(master, buffer, n)
        }
        lock.withLock { _ = clients.remove(client) }
        close(client)
    }

    /// Guest output → scrollback log + every client.
    private func pumpMaster() {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(master, &buffer, buffer.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return }
            let data = Data(buffer[0..<n])
            appendLog(data)
            let targets = lock.withLock { clients }
            for client in targets where !writeAll(client, buffer, n) {
                lock.withLock { _ = clients.remove(client) }
                shutdown(client, Int32(SHUT_RDWR))
            }
        }
    }

    private func appendLog(_ data: Data) {
        guard let logHandle else { return }
        logHandle.write(data)
        // Keep roughly the last 512 KiB once the log passes 1 MiB.
        if let size = try? logHandle.offset(), size > 1 << 20,
           let full = try? Data(contentsOf: logURL) {
            try? full.suffix(512 * 1024).write(to: logURL)
            _ = try? logHandle.seekToEnd()
        }
    }

    @discardableResult
    private func writeAll(_ fd: Int32, _ bytes: [UInt8], _ count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + offset, count - offset) }
            if n > 0 { offset += n } else if n < 0 && errno == EINTR { continue } else { return false }
        }
        return true
    }
}

/// Client side of a VM console socket (used by the web UI bridge and `cli console`).
enum ConsoleClient {
    static func connect(_ vm: String) -> Int32? {
        POSIX.connectUnix(VMRunner.socketPath(vm).path)
    }

    /// Last `bytes` of the scrollback, so a new viewer sees recent output immediately.
    /// Terminal status queries (cursor position, device attributes) are stripped: a terminal
    /// replaying them would answer, and the answers would be typed into the guest.
    static func scrollback(_ vm: String, bytes: Int = 16 * 1024) -> Data {
        guard let data = try? Data(contentsOf: VMRunner.consoleLog(vm)) else { return Data() }
        var text = [UInt8](data.suffix(bytes))
        let queries: [[UInt8]] = ["\u{1B}[6n", "\u{1B}[5n", "\u{1B}[c", "\u{1B}[0c", "\u{1B}[>c", "\u{1B}[18t"].map { Array($0.utf8) }
        for query in queries {
            var result: [UInt8] = []
            result.reserveCapacity(text.count)
            var i = 0
            while i < text.count {
                if text[i] == 0x1B, i + query.count <= text.count, Array(text[i..<(i + query.count)]) == query {
                    i += query.count
                } else {
                    result.append(text[i])
                    i += 1
                }
            }
            text = result
        }
        return Data(text)
    }
}
