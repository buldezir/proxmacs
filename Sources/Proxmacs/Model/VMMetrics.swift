#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// One averaged sample of a VM's resource use.
struct VMSample: Sendable {
    var time: Date
    /// Share of the VM's virtual CPUs in use, 0…1.
    var cpu: Double
    /// Host memory of the VM process (physical footprint): all the guest memory it has written, counted in full
    /// whether it is in RAM or compressed (or swapped) by macOS.
    var memory: Double
    /// The part of `memory` in the host's RAM. Idle guest memory compresses well, so this can be far less.
    var memoryResident: Double
    /// Memory in use inside the guest (MemTotal − MemAvailable) and its total, from the guest agent.
    var guestUsed: Double?
    var guestTotal: Double?
    /// Bytes per second.
    var diskRead: Double
    var diskWrite: Double
    var netIn: Double?
    var netOut: Double?
}

enum MetricsRange: String, CaseIterable {
    case hour, day, week

    /// Seconds per point and points kept.
    var step: TimeInterval { switch self { case .hour: 10; case .day: 60; case .week: 1800 } }
    var capacity: Int { switch self { case .hour: 360; case .day: 1440; case .week: 336 } }
}

/// Per-VM resource history, sampled every 10 s while VMs run. The guest's CPU, memory and disk I/O are
/// measured on its Virtualization.framework process on the host (found by the disk image it has open);
/// network traffic and guest memory come from /proc inside the guest, through the guest agent.
@MainActor
final class VMMetrics {
    private struct Counters {
        var time: Date
        var cpu: UInt64
        var diskRead: UInt64
        var diskWrite: UInt64
        var netIn: UInt64?
        var netOut: UInt64?
    }

    private final class Series {
        var points: [VMSample] = []
        var bucket: Int?
        var pending: [VMSample] = []
    }

    private var pids: [String: pid_t] = [:]
    private var previous: [String: Counters] = [:]
    private var series: [String: [MetricsRange: Series]] = [:]
    private var agentBackoff: [String: Date] = [:]
    private(set) var latest: [String: VMSample] = [:]
    private(set) var started: [String: Date] = [:]

    /// Time until just after the next hour-chart bucket starts. Sampling then puts one sample in every
    /// bucket; a fixed interval drifts by the time each round takes and leaves gaps in the chart.
    static var untilNextSample: Duration {
        let step = MetricsRange.hour.step
        return .milliseconds(Int((step - Date().timeIntervalSince1970.truncatingRemainder(dividingBy: step) + 0.5) * 1000))
    }

    func sample(running: [VMItem], tart: Engine) async {
        let names = Set(running.map(\.name))
        for gone in Set(previous.keys).subtracting(names) {
            previous[gone] = nil
            latest[gone] = nil
            started[gone] = nil
        }
        if running.contains(where: { pids[$0.name].map { !Self.isVMProcess($0) } ?? true }) {
            pids = Self.vmProcesses()
        }

        // Guest counters for all VMs at once.
        let guests = await withTaskGroup(of: (String, GuestCounters?).self) { group in
            for item in running where (agentBackoff[item.name] ?? .distantPast) < Date() {
                let (name, os) = (item.name, item.os)
                group.addTask { (name, await Self.guestCounters(name, os: os, tart: tart)) }
            }
            var result: [String: GuestCounters] = [:]
            for await (name, counters) in group {
                if let counters { result[name] = counters } else { agentBackoff[name] = Date().addingTimeInterval(60) }
            }
            return result
        }

        let now = Date()
        for item in running {
            guard let pid = pids[item.name], let usage = Self.usage(pid) else { continue }
            started[item.name] = usage.started
            let guest = guests[item.name]
            let current = Counters(time: now, cpu: usage.cpuNanos, diskRead: usage.diskRead, diskWrite: usage.diskWrite,
                                   netIn: guest?.netIn, netOut: guest?.netOut)
            defer { previous[item.name] = current }
            guard let last = previous[item.name] else { continue }
            let seconds = now.timeIntervalSince(last.time)
            guard seconds > 0 else { continue }
            func rate(_ a: UInt64, _ b: UInt64) -> Double { a >= b ? Double(a - b) / seconds : 0 }
            let cpus = Double(max(item.cpus ?? 1, 1))
            var netIn: Double?, netOut: Double?
            if let a = current.netIn, let b = last.netIn, let c = current.netOut, let d = last.netOut {
                netIn = rate(a, b)
                netOut = rate(c, d)
            }
            let sample = VMSample(
                time: now, cpu: min(rate(current.cpu, last.cpu) / 1e9 / cpus, 1), memory: Double(usage.footprint),
                memoryResident: Double(min(usage.resident, usage.footprint)),
                guestUsed: guest.map { Double($0.memUsed) }, guestTotal: guest.map { Double($0.memTotal) },
                diskRead: rate(current.diskRead, last.diskRead), diskWrite: rate(current.diskWrite, last.diskWrite),
                netIn: netIn, netOut: netOut)
            latest[item.name] = sample
            record(item.name, sample)
        }
    }

    func history(_ vm: String, range: MetricsRange) -> [VMSample] {
        guard let s = series[vm]?[range] else { return [] }
        return s.points + (s.pending.isEmpty ? [] : [Self.average(s.pending, at: s.pending.last!.time)])
    }

    func forget(_ vm: String) {
        series[vm] = nil
        previous[vm] = nil
        latest[vm] = nil
    }

    private func record(_ vm: String, _ sample: VMSample) {
        for range in MetricsRange.allCases {
            let s = series[vm, default: [:]][range] ?? Series()
            series[vm, default: [:]][range] = s
            let bucket = Int(sample.time.timeIntervalSince1970 / range.step)
            if let current = s.bucket, current != bucket, !s.pending.isEmpty {
                s.points.append(Self.average(s.pending, at: Date(timeIntervalSince1970: TimeInterval(current + 1) * range.step)))
                if s.points.count > range.capacity { s.points.removeFirst(s.points.count - range.capacity) }
                s.pending = []
            }
            s.bucket = bucket
            s.pending.append(sample)
        }
    }

    private static func average(_ samples: [VMSample], at time: Date) -> VMSample {
        func mean(_ values: [Double]) -> Double { values.reduce(0, +) / Double(max(values.count, 1)) }
        func optional(_ values: [Double?]) -> Double? {
            let present = values.compactMap { $0 }
            return present.isEmpty ? nil : mean(present)
        }
        return VMSample(time: time, cpu: mean(samples.map(\.cpu)), memory: mean(samples.map(\.memory)),
                        memoryResident: mean(samples.map(\.memoryResident)),
                        guestUsed: optional(samples.map(\.guestUsed)), guestTotal: optional(samples.map(\.guestTotal)),
                        diskRead: mean(samples.map(\.diskRead)), diskWrite: mean(samples.map(\.diskWrite)),
                        netIn: optional(samples.map(\.netIn)), netOut: optional(samples.map(\.netOut)))
    }

    // MARK: - Host processes

    struct ProcessUsage: Equatable {
        var cpuNanos: UInt64
        var footprint: UInt64
        var resident: UInt64
        var diskRead: UInt64
        var diskWrite: UInt64
        var started: Date
    }

    #if os(macOS)
    private static let vzProcess = "com.apple.Virtualization.VirtualMachine"

    private static func path(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cBuffer: buffer)
    }

    private static func isVMProcess(_ pid: pid_t) -> Bool {
        path(pid)?.hasSuffix("/" + vzProcess) == true
    }

    /// VM name → its Virtualization.framework process, matched by the open disk.img in Tart's VM directory.
    static func vmProcesses() -> [String: pid_t] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [:] }
        var all = [pid_t](repeating: 0, count: Int(count) + 32)
        let filled = proc_listallpids(&all, Int32(all.count * MemoryLayout<pid_t>.size))
        guard filled > 0 else { return [:] }
        let vmsDir = Paths.tartHome.appending(path: "vms").resolvingSymlinksInPath().path + "/"
        var result: [String: pid_t] = [:]
        for pid in all.prefix(Int(filled)) where pid > 0 && isVMProcess(pid) {
            for file in openFiles(pid) where file.hasSuffix("/disk.img") {
                let resolved = URL(fileURLWithPath: file).resolvingSymlinksInPath().path
                guard resolved.hasPrefix(vmsDir) else { continue }
                let parts = resolved.dropFirst(vmsDir.count).split(separator: "/")
                if parts.count == 2 { result[String(parts[0])] = pid }
            }
        }
        return result
    }

    private static func openFiles(_ pid: pid_t) -> [String] {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 8)
        let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        guard filled > 0 else { return [] }
        return fds.prefix(Int(filled) / stride).compactMap { fd in
            guard fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) else { return nil }
            var info = vnode_fdinfowithpath()
            let n = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, Int32(MemoryLayout<vnode_fdinfowithpath>.size))
            guard n == Int32(MemoryLayout<vnode_fdinfowithpath>.size) else { return nil }
            return withUnsafeBytes(of: info.pvip.vip_path) { raw in
                String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
            }
        }
    }

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    private static func usage(_ pid: pid_t) -> ProcessUsage? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        guard result == 0 else { return nil }
        var bsd = proc_bsdinfo()
        let n = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, Int32(MemoryLayout<proc_bsdinfo>.size))
        let started = n > 0 ? Date(timeIntervalSince1970: TimeInterval(bsd.pbi_start_tvsec)) : Date()
        // CPU times are in Mach absolute time units (not nanoseconds on Apple Silicon).
        let ticks = info.ri_user_time + info.ri_system_time
        let nanos = ticks * UInt64(timebase.numer) / UInt64(max(timebase.denom, 1))
        return ProcessUsage(cpuNanos: nanos, footprint: info.ri_phys_footprint, resident: info.ri_resident_size,
                            diskRead: info.ri_diskio_bytesread,
                            diskWrite: info.ri_diskio_byteswritten, started: started)
    }

    #else
    /// The VM's QEMU process, from its pid file.
    private static func isVMProcess(_ pid: pid_t) -> Bool {
        let cmdline = (try? Data(contentsOf: URL(fileURLWithPath: "/proc/\(pid)/cmdline"))) ?? Data()
        return String(decoding: cmdline.prefix(256), as: UTF8.self).contains("qemu")
    }

    static func vmProcesses() -> [String: pid_t] {
        Dictionary(uniqueKeysWithValues: VMMeta.allNames().compactMap { name in QEMU.pid(name).map { (name, $0) } })
    }

    private static let ticksPerSecond = UInt64(max(sysconf(Int32(_SC_CLK_TCK)), 1))

    /// The host's boot time, which /proc counts process start times from.
    private static let bootTime: TimeInterval = {
        let stat = (try? String(contentsOfFile: "/proc/stat", encoding: .utf8)) ?? ""
        let line = stat.split(separator: "\n").first { $0.hasPrefix("btime ") }
        return line.flatMap { TimeInterval($0.dropFirst(6)) } ?? 0
    }()

    private static func usage(_ pid: pid_t) -> ProcessUsage? {
        guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
              let status = try? String(contentsOfFile: "/proc/\(pid)/status", encoding: .utf8) else { return nil }
        let io = (try? String(contentsOfFile: "/proc/\(pid)/io", encoding: .utf8)) ?? ""
        return parseUsage(stat: stat, status: status, io: io, ticksPerSecond: ticksPerSecond, bootTime: bootTime)
    }

    /// From /proc/<pid>/stat (CPU ticks, start time), status (memory) and io (disk). Guest memory QEMU has written
    /// is resident or swapped: its footprint, as macOS counts it, is both.
    nonisolated static func parseUsage(stat: String, status: String, io: String, ticksPerSecond: UInt64, bootTime: TimeInterval) -> ProcessUsage? {
        // The command name, in parentheses, may contain spaces: the fields start after its closing one.
        guard let close = stat.lastIndex(of: ")") else { return nil }
        let fields = stat[stat.index(after: close)...].split(separator: " ")
        guard fields.count > 19, let user = UInt64(fields[11]), let system = UInt64(fields[12]), let start = UInt64(fields[19]) else { return nil }
        func kilobytes(_ key: String, in text: String) -> UInt64 {
            let line = text.split(separator: "\n").first { $0.hasPrefix(key + ":") }
            // "VmRSS:\t  123456 kB"
            return line.flatMap { UInt64($0.dropFirst(key.count + 1).split(whereSeparator: \.isWhitespace).first ?? "") } ?? 0
        }
        func bytes(_ key: String) -> UInt64 {
            let line = io.split(separator: "\n").first { $0.hasPrefix(key + ":") }
            return line.flatMap { UInt64($0.dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces)) } ?? 0
        }
        let resident = kilobytes("VmRSS", in: status) * 1024
        // Ticks times a billion passes 64 bits after some 2,100 days of CPU time (at 100 Hz), which a busy VM with
        // many CPUs reaches within a year: the product is kept in full.
        let hertz = max(ticksPerSecond, 1)
        let nanos = (user &+ system).multipliedFullWidth(by: 1_000_000_000)
        return ProcessUsage(cpuNanos: nanos.high < hertz ? hertz.dividingFullWidth(nanos).quotient : .max,
                            footprint: resident + kilobytes("VmSwap", in: status) * 1024, resident: resident,
                            diskRead: bytes("read_bytes"), diskWrite: bytes("write_bytes"),
                            started: Date(timeIntervalSince1970: bootTime + TimeInterval(start) / TimeInterval(max(ticksPerSecond, 1))))
    }
    #endif

    // MARK: - Guest

    struct GuestCounters: Sendable {
        var netIn: UInt64
        var netOut: UInt64
        var memTotal: UInt64
        var memUsed: UInt64
    }

    /// macOS has no /proc: memory comes from vm_stat, traffic from netstat's per-interface byte counts. Absolute
    /// paths, as in GuestInfo.macOSScript.
    nonisolated static let macOSGuestScript =
        "echo @mem; /usr/sbin/sysctl -n hw.memsize; /usr/bin/vm_stat; echo @net; /usr/sbin/netstat -ib -n"

    nonisolated private static func guestCounters(_ vm: String, os: GuestOS?, tart: Engine) async -> GuestCounters? {
        let macOS = os == .darwin
        let script = macOS ? macOSGuestScript : "cat /proc/net/dev /proc/meminfo"
        guard let result = try? await GuestShell.shared.run(vm, script, timeout: 5, tart: tart), result.succeeded else {
            return nil
        }
        return macOS ? parseMacOSGuest(result.stdout) : parseGuest(result.stdout)
    }

    /// Used memory is Activity Monitor's figure, as for the host (HostStats): app memory (anonymous pages that
    /// aren't purgeable), wired and compressed. Traffic is summed over the interfaces but loopback, as on Linux.
    nonisolated static func parseMacOSGuest(_ text: String) -> GuestCounters? {
        var total: UInt64?, pageSize: UInt64?
        var pages: [String: UInt64] = [:]
        var netIn: UInt64 = 0, netOut: UInt64 = 0
        var section = ""
        for line in text.split(separator: "\n") {
            if line == "@mem" || line == "@net" {
                section = String(line)
            } else if section == "@mem" {
                if total == nil, let bytes = UInt64(line.trimmingCharacters(in: .whitespaces)) {
                    total = bytes
                } else if let size = line.range(of: "page size of ") {
                    pageSize = UInt64(line[size.upperBound...].prefix(while: \.isNumber))
                } else if let colon = line.firstIndex(of: ":") {
                    // "Pages wired down:                              70053."
                    let value = line[line.index(after: colon)...].trimmingCharacters(in: CharacterSet.whitespaces.union(["."]))
                    if let count = UInt64(value) { pages[String(line[..<colon])] = count }
                }
            } else if section == "@net" {
                // One <Link#n> row per interface with its counters; the address rows repeat them. The columns end
                // in Ipkts Ierrs Ibytes Opkts Oerrs Obytes Coll, and an interface without a MAC has no Address.
                let fields = line.split(whereSeparator: \.isWhitespace)
                guard fields.count >= 10, fields[2].hasPrefix("<Link#"), fields[0].trimmingCharacters(in: ["*"]) != "lo0",
                      let received = UInt64(fields[fields.count - 5]), let sent = UInt64(fields[fields.count - 2]) else { continue }
                netIn += received
                netOut += sent
            }
        }
        guard let total, let pageSize, let anonymous = pages["Anonymous pages"], let wired = pages["Pages wired down"],
              let compressed = pages["Pages occupied by compressor"] else { return nil }
        let app = anonymous - min(pages["Pages purgeable"] ?? 0, anonymous)
        return GuestCounters(netIn: netIn, netOut: netOut, memTotal: total, memUsed: min((app + wired + compressed) * pageSize, total))
    }

    nonisolated static func parseGuest(_ text: String) -> GuestCounters? {
        var netIn: UInt64 = 0, netOut: UInt64 = 0
        var memory: [String: UInt64] = [:]
        for line in text.split(separator: "\n") {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces)
                let fields = line[line.index(after: colon)...].split(separator: " ")
                if line.hasSuffix("kB") || fields.count == 1 {
                    if let value = fields.first.flatMap({ UInt64($0) }) { memory[key] = value * (line.hasSuffix("kB") ? 1024 : 1) }
                } else if fields.count >= 9, key != "lo" {
                    netIn += UInt64(fields[0]) ?? 0
                    netOut += UInt64(fields[8]) ?? 0
                }
            }
        }
        guard let total = memory["MemTotal"], let available = memory["MemAvailable"] else { return nil }
        return GuestCounters(netIn: netIn, netOut: netOut, memTotal: total, memUsed: total - min(available, total))
    }
}

extension HostStats {
    private nonisolated(unsafe) static var lastTicks: (busy: UInt64, total: UInt64)?

    #if os(Linux)
    /// Share of all host CPUs busy since the previous call (nil on the first), from /proc/stat's `cpu` line:
    /// user nice system idle iowait irq softirq steal (guest time is counted in user).
    static func cpuUsage() -> Double? {
        guard let stat = try? String(contentsOfFile: "/proc/stat", encoding: .utf8),
              let line = stat.split(separator: "\n").first(where: { $0.hasPrefix("cpu ") }) else { return nil }
        let ticks = line.split(separator: " ").dropFirst().compactMap { UInt64($0) }
        guard ticks.count >= 5 else { return nil }
        let idle = ticks[3] + ticks[4]
        let busy = ticks.prefix(8).reduce(0, +) - idle
        let now = (busy: busy, total: busy + idle)
        defer { lastTicks = now }
        guard let last = lastTicks, now.total > last.total else { return nil }
        return Double(now.busy - last.busy) / Double(now.total - last.total)
    }
    #else
    /// Share of all host CPUs busy since the previous call (nil on the first).
    static func cpuUsage() -> Double? {
        var load = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &load) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let user = UInt64(load.cpu_ticks.0), system = UInt64(load.cpu_ticks.1)
        let idle = UInt64(load.cpu_ticks.2), nice = UInt64(load.cpu_ticks.3)
        let now = (busy: user + system + nice, total: user + system + nice + idle)
        defer { lastTicks = now }
        guard let last = lastTicks, now.total > last.total else { return nil }
        return Double(now.busy - last.busy) / Double(now.total - last.total)
    }
    #endif
}
