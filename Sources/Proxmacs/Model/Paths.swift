import Foundation

/// Filesystem layout. Proxmacs owns everything under `support` (always on the internal disk) and
/// `backups`; the engine owns `tartHome` (Tart on macOS; on Linux Proxmacs's QEMU engine, which keeps the same
/// layout). VM storage and backups can be moved elsewhere (see Storage).
enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser

    /// `PROXMACS_SUPPORT_DIR` overrides the data directory (development/testing).
    static let support: URL = {
        if let custom = ProcessInfo.processInfo.environment["PROXMACS_SUPPORT_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        #if os(Linux)
        return xdg("XDG_DATA_HOME", default: ".local/share").appending(path: "proxmacs", directoryHint: .isDirectory)
        #else
        return home.appending(path: "Library/Application Support/Proxmacs", directoryHint: .isDirectory)
        #endif
    }()
    static let images = support.appending(path: "images", directoryHint: .isDirectory)
    static let vms = support.appending(path: "vms", directoryHint: .isDirectory)
    static let defaultBackups = support.appending(path: "backups", directoryHint: .isDirectory)
    static var backups: URL {
        Storage.custom(.backups).map { URL(fileURLWithPath: $0, isDirectory: true) } ?? defaultBackups
    }

    /// Where each VM's service is defined: launchd's LaunchAgents, or systemd's user units.
    #if os(Linux)
    static let launchAgents = xdg("XDG_CONFIG_HOME", default: ".config").appending(path: "systemd/user", directoryHint: .isDirectory)
    #else
    static let launchAgents = home.appending(path: "Library/LaunchAgents", directoryHint: .isDirectory)
    #endif

    /// The environment variable that overrides VM storage (development and testing).
    #if os(Linux)
    static let vmStorageVariable = "PROXMACS_VM_STORAGE"
    #else
    static let vmStorageVariable = "TART_HOME"
    #endif

    static var tartHome: URL {
        if let custom = ProcessInfo.processInfo.environment[vmStorageVariable], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        if let custom = Storage.custom(.vms) { return URL(fileURLWithPath: custom, isDirectory: true) }
        return defaultTartHome
    }
    #if os(Linux)
    static let defaultTartHome = support.appending(path: "vm-storage", directoryHint: .isDirectory)
    #else
    static let defaultTartHome = home.appending(path: ".tart", directoryHint: .isDirectory)
    #endif

    #if os(Linux)
    /// `$XDG_…` if set (and absolute), else `~/<fallback>`.
    private static func xdg(_ variable: String, default fallback: String) -> URL {
        if let value = ProcessInfo.processInfo.environment[variable], value.hasPrefix("/") {
            return URL(fileURLWithPath: value, isDirectory: true)
        }
        return home.appending(path: fallback, directoryHint: .isDirectory)
    }
    #endif

    /// A short, private directory for the sockets and pid files of running VMs (Unix socket paths are limited to
    /// 104 bytes on macOS, 108 on Linux). On Linux it is in the user's runtime directory, which nothing cleans up
    /// while the user's services run; /tmp is cleaned by age there. nil if it can't be made private.
    static func runtimeDirectory() -> URL? {
        var candidates: [URL] = []
        #if os(Linux)
        if let runtime = ProcessInfo.processInfo.environment["XDG_RUNTIME_DIR"], runtime.hasPrefix("/") {
            candidates.append(URL(fileURLWithPath: runtime, isDirectory: true).appending(path: "proxmacs", directoryHint: .isDirectory))
        }
        candidates.append(URL(fileURLWithPath: "/run/user/\(getuid())/proxmacs", isDirectory: true))
        #endif
        candidates.append(URL(fileURLWithPath: "/tmp/proxmacs-\(getuid())", isDirectory: true))
        #if os(Linux)
        // Should someone else have taken that name in /tmp, which everyone shares there.
        candidates.append(support.appending(path: "run", directoryHint: .isDirectory))
        #endif
        for dir in candidates {
            // The parent of /run/user/<uid>/proxmacs must exist already: it is the user's, made by systemd-logind.
            guard dir.path.hasPrefix("/tmp/") || FileManager.default.fileExists(atPath: dir.deletingLastPathComponent().path) else { continue }
            var st = stat()
            if lstat(dir.path, &st) != 0 {
                guard mkdir(dir.path, 0o700) == 0 || errno == EEXIST else { continue }
                guard lstat(dir.path, &st) == 0 else { continue }
            }
            // Someone else's: not safe to put sockets in. Nor is one that others can enter: QEMU's sockets control
            // the VM, and its guest agent's runs commands in the guest.
            guard st.st_uid == getuid(), (st.st_mode & S_IFMT) == S_IFDIR else { continue }
            if st.st_mode & 0o077 == 0 || chmod(dir.path, 0o700) == 0 { return dir }
        }
        return nil
    }

    /// Files that ship with Proxmacs (the web UI, the API reference): the app's Resources on macOS, and on Linux
    /// `<prefix>/share/proxmacs` beside the binary's `<prefix>/bin`.
    static var resources: URL? {
        #if os(Linux)
        URL(fileURLWithPath: VMService.selfExecutable).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().appending(path: "share/proxmacs", directoryHint: .isDirectory)
        #else
        Bundle.main.resourceURL
        #endif
    }

    static func vmDir(_ name: String) -> URL { vms.appending(path: name, directoryHint: .isDirectory) }
    static func metaFile(_ name: String) -> URL { vmDir(name).appending(path: "meta.json") }
    static func seedISO(_ name: String) -> URL { vmDir(name).appending(path: "seed.iso") }
    static func runLog(_ name: String) -> URL { vmDir(name).appending(path: "run.log") }

    static func backupsDir(_ name: String) -> URL { backups.appending(path: name, directoryHint: .isDirectory) }

    static func tartVMDir(_ name: String) -> URL {
        tartHome.appending(path: "vms/\(name)", directoryHint: .isDirectory)
    }

    static func ensure() {
        // Custom storage is never created here: its drive may be disconnected.
        var dirs = [support, images, vms, launchAgents]
        if Storage.custom(.backups) == nil { dirs.append(defaultBackups) }
        for dir in dirs {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}
