#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

#if os(Linux) && !arch(arm64)
#error("Proxmacs runs on Apple Silicon: on Linux it builds for arm64 only")
#endif

// Proxmacs runs VMs with Tart on macOS and with QEMU/KVM on Linux. Code that works on both refers to the engine,
// and to the service that keeps a VM's runner alive, by these names.
#if os(macOS)
/// The `tart` binary.
typealias Engine = Tart
/// Each VM's runner is a launchd LaunchAgent.
typealias VMService = LaunchAgent
#else
/// QEMU/KVM, driven by Proxmacs itself.
typealias Engine = QEMU
/// Each VM's runner is a systemd user unit.
typealias VMService = SystemdUnit
#endif

enum HostPlatform {
    #if os(macOS)
    static let name = "macOS"
    /// How messages name the machine VMs run on.
    static let machine = "this Mac"
    #else
    static let name = "Linux"
    static let machine = "this host"
    #endif

    /// "macOS 26.2 (Build …)", or the distribution's name ("Fedora Linux 44").
    static let osVersion: String = {
        #if os(Linux)
        let release = (try? String(contentsOfFile: "/etc/os-release", encoding: .utf8)) ?? ""
        let pretty = release.split(separator: "\n").first { $0.hasPrefix("PRETTY_NAME=") }
            .map { $0.dropFirst("PRETTY_NAME=".count).trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
        return pretty ?? ProcessInfo.processInfo.operatingSystemVersionString
        #else
        return ProcessInfo.processInfo.operatingSystemVersionString
        #endif
    }()

    /// This build's version: the app's on macOS; on Linux the release's, which scripts/build-linux.sh writes next to
    /// the web UI ("0.1" for a build from source, as on macOS).
    static let version: String = {
        #if os(Linux)
        let file = Paths.resources?.appending(path: "VERSION")
        return file.flatMap { try? String(contentsOf: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0.1"
        #else
        return Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        #endif
    }()
}

/// The C calls that types with a method of the same name (`close()`, `listen(on:)`) can't reach by their bare name.
enum POSIX {
    @discardableResult
    static func close(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        Darwin.close(fd)
        #else
        Glibc.close(fd)
        #endif
    }

    static func listen(_ fd: Int32, _ backlog: Int32) -> Int32 {
        #if canImport(Darwin)
        Darwin.listen(fd, backlog)
        #else
        Glibc.listen(fd, backlog)
        #endif
    }

    static func connect(_ fd: Int32, _ address: UnsafePointer<sockaddr>, _ length: socklen_t) -> Int32 {
        #if canImport(Darwin)
        Darwin.connect(fd, address, length)
        #else
        Glibc.connect(fd, address, length)
        #endif
    }

    /// A write to a socket whose peer has gone fails with EPIPE instead of raising SIGPIPE. Linux has no
    /// SO_NOSIGPIPE: Proxmacs ignores SIGPIPE there for the whole process (Entry.main).
    static func noSIGPIPE(_ fd: Int32) {
        #if canImport(Darwin)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
    }

    /// A Unix socket address for `path`, or nil if the path is too long for one.
    static func unixAddress(_ path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in bytes.withUnsafeBytes { raw.copyMemory(from: $0) } }
        return addr
    }

    /// Connects a stream socket to the Unix socket at `path`; the descriptor, or nil with errno set.
    static func connectUnix(_ path: String) -> Int32? {
        guard var addr = unixAddress(path) else {
            errno = ENAMETOOLONG
            return nil
        }
        #if canImport(Darwin)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else { return nil }
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            let saved = errno
            close(fd)
            errno = saved
            return nil
        }
        noSIGPIPE(fd)
        return fd
    }
}

#if os(Linux)
/// lseek(2)'s whences for sparse files, which Glibc's Swift module leaves out (they need _GNU_SOURCE).
let SEEK_DATA: Int32 = 3
let SEEK_HOLE: Int32 = 4
#endif

/// A value handed to a `@Sendable` closure that only it touches afterwards (Linux's Dispatch sources aren't
/// Sendable).
struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
}

/// Bytes from the system's cryptographically secure generator.
func secureRandomBytes(_ count: Int) -> [UInt8] {
    var generator = SystemRandomNumberGenerator()
    return (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
}
