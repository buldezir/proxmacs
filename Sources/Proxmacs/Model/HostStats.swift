#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// Host memory figures, computed the way Activity Monitor does
/// ("Memory Used" = app memory + wired + compressed). On Linux, from /proc/meminfo (see `HostStats.memory`).
struct HostMemory: Hashable {
    var total: UInt64
    var used: UInt64
    var app: UInt64
    var wired: UInt64
    var compressed: UInt64
    /// File-backed and purgeable memory the system can reclaim.
    var cached: UInt64
    var free: UInt64
    var swapUsed: UInt64
    var swapTotal: UInt64
    /// 1 = normal, 2 = warning, 4 = critical (kern.memorystatus_vm_pressure_level; Linux: from PSI).
    var pressure: Int

    var pressureLabel: String {
        switch pressure {
        case 4: "critical"
        case 2: "warning"
        default: "normal"
        }
    }
}

enum HostStats {
    #if os(macOS)
    static func memory() -> HostMemory? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }

        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        let page = UInt64(pageSize)
        let app = UInt64(stats.internal_page_count &- stats.purgeable_count) * page
        let wired = UInt64(stats.wire_count) * page
        let compressed = UInt64(stats.compressor_page_count) * page
        let cached = UInt64(stats.external_page_count &+ stats.purgeable_count) * page
        let free = UInt64(stats.free_count &- min(stats.speculative_count, stats.free_count)) * page

        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) != 0 { swap = xsw_usage() }

        var pressure: Int32 = 1
        var pressureSize = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &pressureSize, nil, 0) != 0 { pressure = 1 }

        return HostMemory(total: ProcessInfo.processInfo.physicalMemory, used: app + wired + compressed,
                          app: app, wired: wired, compressed: compressed, cached: cached, free: free,
                          swapUsed: swap.xsu_used, swapTotal: swap.xsu_total, pressure: Int(pressure))
    }

    /// Nested virtualization needs Apple M3 or later.
    static let supportsNestedVirtualization: Bool = {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var buffer = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0)
        let brand = String(cBuffer: buffer)
        guard let range = brand.range(of: #"Apple M[0-9]+"#, options: .regularExpression),
              let generation = Int(brand[range].dropFirst("Apple M".count)) else { return false }
        return generation >= 3
    }()
    #else
    static func memory() -> HostMemory? {
        guard let meminfo = try? String(contentsOfFile: "/proc/meminfo", encoding: .utf8) else { return nil }
        let pressure = (try? String(contentsOfFile: "/proc/pressure/memory", encoding: .utf8)).map(pressureLevel) ?? 1
        return memory(meminfo: meminfo, compressed: zramBytes(), pressure: pressure)
    }

    /// "Used" is what the kernel can't hand out without reclaiming (MemTotal − MemAvailable). App memory is
    /// anonymous memory and shared memory (a VM with shared folders keeps its RAM in a shared memfd); wired is the
    /// kernel's own unreclaimable memory; compressed is zram's and zswap's pools; cached is reclaimable file cache.
    static func memory(meminfo: String, compressed zram: UInt64, pressure: Int) -> HostMemory? {
        var info: [String: UInt64] = [:]
        for line in meminfo.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let fields = line[line.index(after: colon)...].split(separator: " ")
            guard let value = fields.first.flatMap({ UInt64($0) }) else { continue }
            info[String(line[..<colon])] = fields.count > 1 && fields[1] == "kB" ? value * 1024 : value
        }
        guard let total = info["MemTotal"], let available = info["MemAvailable"] else { return nil }
        let value = { (key: String) in info[key] ?? 0 }
        let shmem = value("Shmem")
        let cached = value("Buffers") + value("Cached") + value("SReclaimable")
        return HostMemory(total: total, used: total - min(available, total),
                          app: value("AnonPages") + shmem,
                          wired: value("SUnreclaim") + value("KernelStack") + value("PageTables") + value("SecPageTables"),
                          compressed: zram + value("Zswap"),
                          cached: cached - min(shmem, cached), free: value("MemFree"),
                          swapUsed: value("SwapTotal") - min(value("SwapFree"), value("SwapTotal")), swapTotal: value("SwapTotal"),
                          pressure: pressure)
    }

    /// Memory zram devices (compressed swap in RAM, Fedora's default) take: mm_stat's third field.
    private static func zramBytes() -> UInt64 {
        let devices = ((try? FileManager.default.contentsOfDirectory(atPath: "/sys/block")) ?? []).filter { $0.hasPrefix("zram") }
        return devices.reduce(0) { total, device in
            let stat = (try? String(contentsOfFile: "/sys/block/\(device)/mm_stat", encoding: .utf8)) ?? ""
            let fields = stat.split(whereSeparator: \.isWhitespace)
            return total + (fields.count > 2 ? UInt64(fields[2]) ?? 0 : 0)
        }
    }

    /// Pressure stall information: the share of the last 10 s that tasks waited for memory. Some tasks waiting
    /// is a warning; all of them waiting (`full`) for long is critical.
    static func pressureLevel(_ psi: String) -> Int {
        func average(_ kind: String) -> Double {
            let line = psi.split(separator: "\n").first { $0.hasPrefix(kind + " ") }
            let field = line?.split(separator: " ").first { $0.hasPrefix("avg10=") }
            return field.flatMap { Double($0.dropFirst(6)) } ?? 0
        }
        if average("full") >= 10 { return 4 }
        if average("some") >= 10 || average("full") >= 2 { return 2 }
        return 1
    }

    static var supportsNestedVirtualization: Bool { QEMU.supportsNestedVirtualization }
    #endif

    static func loadAverage() -> [Double] {
        var loads = [Double](repeating: 0, count: 3)
        return getloadavg(&loads, 3) == 3 ? loads : []
    }
}
