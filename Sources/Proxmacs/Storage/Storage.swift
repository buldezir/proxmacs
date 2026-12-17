import Foundation

/// What can be relocated: VM disks (Tart's home directory) and local backups.
enum StorageKind: String, Codable, CaseIterable, Sendable {
    case vms, backups

    var label: String { self == .vms ? "VM storage" : "Backup storage" }
    /// For "Move …" titles.
    var noun: String { self == .vms ? "VM storage" : "backups" }
}

/// Custom locations; nil = the default on the internal disk. Stored in the data directory, which
/// always stays on the internal disk.
struct StorageSettings: Codable, Equatable {
    var vms: String?
    var backups: String?

    subscript(kind: StorageKind) -> String? {
        get { kind == .vms ? vms : backups }
        set { if kind == .vms { vms = newValue } else { backups = newValue } }
    }
}

/// A storage location as shown to the user.
struct StorageInfo {
    var kind: StorageKind
    var path: String
    var isDefault: Bool
    /// False when a custom location's drive is disconnected (its marker file is missing).
    var available: Bool
    var volume: VolumeInfo?
}

struct VolumeInfo {
    var path: String
    var name: String
    var fileSystem: String
    var isInternal: Bool
    var ejectable: Bool
    var freeBytes: Int64
    var totalBytes: Int64

    var isAPFS: Bool { fileSystem == "apfs" }

    /// Whether VM disks and backups can live here: sparse files and instant clones (APFS), or on Linux sparse files
    /// at least (instant clones on Btrfs, XFS and bcachefs; full sparse copies on ext4).
    var isSupported: Bool {
        #if os(Linux)
        Self.linuxFileSystems.contains(fileSystem)
        #else
        isAPFS
        #endif
    }

    static let linuxFileSystems: Set<String> = ["btrfs", "xfs", "bcachefs", "ext4", "ext3", "f2fs", "zfs"]
}

/// Custom storage locations live on external drives that can be disconnected. Each one carries a
/// marker file; without it the location counts as unavailable and nothing is read from or written
/// to it, so a missing drive never leads to VMs or backups being created on the internal disk under
/// /Volumes, or to Proxmacs treating the VMs as gone.
enum Storage {
    static let file = Paths.support.appending(path: "storage.json")
    static let markerName = ".proxmacs-storage"

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached = StorageSettings()
    nonisolated(unsafe) private static var cachedStamp: Date?? = .none

    /// Re-read when the file changes, so the menubar app, `cli serve` and VM runners agree.
    static var settings: StorageSettings {
        lock.withLock {
            let stamp = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
            if cachedStamp != .some(stamp) {
                cached = (try? JSONDecoder().decode(StorageSettings.self, from: Data(contentsOf: file))) ?? StorageSettings()
                cachedStamp = .some(stamp)
            }
            return cached
        }
    }

    static func save(_ settings: StorageSettings) throws {
        try FileManager.default.createDirectory(at: Paths.support, withIntermediateDirectories: true)
        try JSONEncoder.proxmacs.encode(settings).write(to: file, options: .atomic)
        lock.withLock { cachedStamp = .none }
    }

    /// `TART_HOME` (Linux: `PROXMACS_VM_STORAGE`) in the environment wins over the setting (development and testing).
    static var tartHomeOverridden: Bool {
        !(ProcessInfo.processInfo.environment[Paths.vmStorageVariable] ?? "").isEmpty
    }

    static func custom(_ kind: StorageKind) -> String? {
        if kind == .vms && tartHomeOverridden { return nil }
        return settings[kind]
    }

    static func url(_ kind: StorageKind) -> URL {
        switch kind {
        case .vms: Paths.tartHome
        case .backups: Paths.backups
        }
    }

    static func marker(in directory: URL) -> URL { directory.appending(path: markerName) }

    static func isAvailable(_ kind: StorageKind) -> Bool {
        guard let path = custom(kind) else { return true }
        return FileManager.default.fileExists(atPath: marker(in: URL(fileURLWithPath: path, isDirectory: true)).path)
    }

    static func require(_ kind: StorageKind) throws {
        guard isAvailable(kind) else { throw unavailableError(kind) }
    }

    static func unavailableError(_ kind: StorageKind) -> ProxmacsError {
        ProxmacsError("\(kind.label) at \(url(kind).path) is not available. Connect the drive, or choose another location under Storage.")
    }

    static func info(_ kind: StorageKind) -> StorageInfo {
        let url = url(kind)
        let available = isAvailable(kind)
        return StorageInfo(kind: kind, path: url.path, isDefault: custom(kind) == nil, available: available,
                           volume: available ? volume(containing: url) : nil)
    }

    // MARK: Volumes

    #if os(Linux)
    /// A line of /proc/self/mountinfo.
    struct Mount: Equatable {
        var mountPoint: String
        var fileSystem: String
        var source: String
        var readOnly: Bool
    }

    /// `36 35 98:0 /mnt1 /mnt2 rw,noatime master:1 - ext3 /dev/root rw,errors=continue`: the mount point is the fifth
    /// field, the type and source follow the `-`. Spaces in paths are escaped as \040.
    static func mounts(_ text: String? = nil) -> [Mount] {
        let text = text ?? (try? String(contentsOfFile: "/proc/self/mountinfo", encoding: .utf8)) ?? ""
        func unescape(_ field: Substring) -> String {
            var result = ""
            var rest = field[...]
            while let slash = rest.firstIndex(of: "\\") {
                result += rest[..<slash]
                let code = rest[rest.index(after: slash)...].prefix(3)
                if code.count == 3, let value = UInt8(code, radix: 8) {
                    result.append(Character(UnicodeScalar(value)))
                    rest = rest[rest.index(slash, offsetBy: 4)...]
                } else {
                    result.append("\\")
                    rest = rest[rest.index(after: slash)...]
                }
            }
            return result + rest
        }
        return text.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: " ")
            guard fields.count > 9, let dash = fields.firstIndex(of: "-"), dash + 2 < fields.count else { return nil }
            return Mount(mountPoint: unescape(fields[4]), fileSystem: String(fields[dash + 1]), source: unescape(fields[dash + 2]),
                         readOnly: fields[5].split(separator: ",").contains("ro"))
        }
    }

    /// The mount that `path` is on: the deepest mount point above it, and the last mounted there. A systemd
    /// automount (`x-systemd.automount`) leaves its autofs trigger under the filesystem it mounted on the same
    /// directory.
    static func mount(holding path: String, in mounts: [Mount]) -> Mount? {
        mounts.reversed().filter { path == $0.mountPoint || $0.mountPoint == "/" || path.hasPrefix($0.mountPoint + "/") }
            .max { $0.mountPoint.count < $1.mountPoint.count }
    }

    /// The volume holding `url` (or its nearest existing ancestor).
    static func volume(containing url: URL) -> VolumeInfo? {
        var existing = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            existing.deleteLastPathComponent()
        }
        guard let mount = mount(holding: canonical(existing).path, in: mounts()) else { return nil }
        var fs = statvfs()
        guard statvfs(existing.path, &fs) == 0 else { return nil }
        let removable = isRemovable(mount.source)
        return VolumeInfo(
            path: mount.mountPoint,
            name: mount.mountPoint == "/" ? "System disk" : (mount.mountPoint as NSString).lastPathComponent,
            fileSystem: mount.fileSystem,
            isInternal: !removable,
            ejectable: removable,
            freeBytes: Int64(fs.f_bavail) * Int64(fs.f_frsize),
            totalBytes: Int64(fs.f_blocks) * Int64(fs.f_frsize)
        )
    }

    /// A USB or other removable disk: /sys says so for the disk, or the partition's disk, or its path goes through USB.
    private static func isRemovable(_ source: String) -> Bool {
        guard source.hasPrefix("/dev/") else { return false }
        let device = (URL(fileURLWithPath: source).resolvingSymlinksInPath().path as NSString).lastPathComponent
        let sysfs = URL(fileURLWithPath: "/sys/class/block/\(device)").resolvingSymlinksInPath()
        if sysfs.path.contains("/usb") { return true }
        for dir in [sysfs, sysfs.deletingLastPathComponent()] {
            if let value = try? String(contentsOf: dir.appending(path: "removable"), encoding: .utf8) {
                return value.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
            }
        }
        return false
    }

    /// Mounted, writable local disks other than the system's: what desktops mount under /media and /run/media, and
    /// what an administrator mounts under /mnt and /srv.
    static func externalVolumes() -> [VolumeInfo] {
        var seen: Set<String> = []
        return mounts().filter { mount in
            ["/media/", "/run/media/", "/mnt/", "/srv/"].contains { mount.mountPoint.hasPrefix($0) }
                && mount.source.hasPrefix("/dev/") && !mount.readOnly && seen.insert(mount.mountPoint).inserted
        }.compactMap { volume(containing: URL(fileURLWithPath: $0.mountPoint, isDirectory: true)) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    #else
    /// The volume holding `url` (or its nearest existing ancestor).
    static func volume(containing url: URL) -> VolumeInfo? {
        var existing = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            existing.deleteLastPathComponent()
        }
        var fs = statfs()
        guard statfs(existing.path, &fs) == 0 else { return nil }
        let mountPoint = withUnsafeBytes(of: fs.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let fileSystem = withUnsafeBytes(of: fs.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let keys: Set<URLResourceKey> = [.volumeLocalizedNameKey, .volumeIsInternalKey, .volumeIsEjectableKey,
                                         .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey, .volumeTotalCapacityKey]
        let values = try? existing.resourceValues(forKeys: keys)
        // The data volume of the startup disk is mounted at /System/Volumes/Data; show it as the startup disk.
        let shownPath = mountPoint == "/System/Volumes/Data" ? "/" : mountPoint
        return VolumeInfo(
            path: shownPath,
            name: values?.volumeLocalizedName ?? (shownPath as NSString).lastPathComponent,
            fileSystem: fileSystem,
            isInternal: values?.volumeIsInternal ?? false,
            ejectable: values?.volumeIsEjectable ?? false,
            // "Important usage" includes purgeable space but is 0 on some volumes (e.g. disk images).
            freeBytes: max(values?.volumeAvailableCapacityForImportantUsage ?? 0, Int64(values?.volumeAvailableCapacity ?? 0),
                           Int64(fs.f_bavail) * Int64(fs.f_bsize)),
            totalBytes: Int64(values?.volumeTotalCapacity ?? Int(Int64(fs.f_blocks) * Int64(fs.f_bsize)))
        )
    }

    /// Mounted, writable local volumes other than the startup disk: candidates for custom storage.
    static func externalVolumes() -> [VolumeInfo] {
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsLocalKey, .volumeIsReadOnlyKey],
                                                         options: []) ?? []
        return urls.compactMap { url -> VolumeInfo? in
            let values = try? url.resourceValues(forKeys: [.volumeIsLocalKey, .volumeIsReadOnlyKey])
            // Drives mount under /Volumes (system volumes live elsewhere; dot-names are e.g. Time Machine snapshots).
            guard values?.volumeIsLocal == true, values?.volumeIsReadOnly != true, url.path.hasPrefix("/Volumes/"),
                  !url.lastPathComponent.hasPrefix(".") else { return nil }
            return volume(containing: url)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    #endif

    // MARK: Choosing a location

    /// Absolute path with symlinks resolved as far as it exists (/tmp → /private/tmp), so paths compare reliably.
    static func canonical(_ url: URL) -> URL {
        var existing = URL(fileURLWithPath: url.path, isDirectory: true)
        var rest: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            rest.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let base = realpath(existing.path, &buffer) != nil ? String(cBuffer: buffer) : existing.path
        return rest.reduce(URL(fileURLWithPath: base, isDirectory: true)) { $0.appending(path: $1, directoryHint: .isDirectory) }
    }

    static func canonical(path: String) -> URL {
        canonical(URL(fileURLWithPath: (path.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath).standardizedFileURL)
    }

    /// Checks that `path` can hold `kind` and returns it normalized. The directory may not exist yet,
    /// be empty, or already be a Proxmacs storage of the same kind (e.g. reconnecting a drive).
    static func validate(_ path: String, for kind: StorageKind) throws -> URL {
        let expanded = (path.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
        #if os(Linux)
        let example = "/mnt/data/Proxmacs/\(kind == .vms ? "VMs" : "Backups")"
        #else
        let example = "/Volumes/External/Proxmacs/\(kind == .vms ? "VMs" : "Backups")"
        #endif
        guard expanded.hasPrefix("/") else { throw ProxmacsError("Enter an absolute path, e.g. \(example)") }
        let url = canonical(URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL)
        guard let volume = volume(containing: url) else { throw ProxmacsError("Cannot inspect \(url.path)") }
        guard url.path != volume.path, url.path != "/" else {
            throw ProxmacsError("Choose a folder on the drive, not the drive itself (e.g. \(volume.path == "/" ? "" : volume.path)/Proxmacs)")
        }
        guard volume.isSupported else {
            #if os(Linux)
            throw ProxmacsError("\(volume.name) is formatted as \(volume.fileSystem). VM disks and backups need a Linux filesystem with sparse files: Btrfs or XFS (instant clones), or ext4.")
            #else
            throw ProxmacsError("\(volume.name) is formatted as \(volume.fileSystem). VM disks and backups need APFS (sparse files and instant clones); reformat the drive as APFS in Disk Utility.")
            #endif
        }
        for other in StorageKind.allCases where other != kind {
            let otherPath = canonical(Storage.url(other)).path
            if url.path == otherPath || url.path.hasPrefix(otherPath + "/") || otherPath.hasPrefix(url.path + "/") {
                throw ProxmacsError("\(kind.label) and \(other.label) must be separate folders")
            }
        }
        if url.path.hasPrefix(canonical(Paths.support).path + "/") {
            throw ProxmacsError("Choose a folder outside the Proxmacs data directory (or use the default)")
        }

        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else { throw ProxmacsError("\(url.path) is a file") }
            if let existing = markerKind(url) {
                guard existing == kind else { throw ProxmacsError("\(url.path) holds Proxmacs \(existing.label.lowercased()), not \(kind.label.lowercased())") }
            } else {
                let ignored: Set<String> = [".DS_Store", ".localized"]
                let contents = try FileManager.default.contentsOfDirectory(atPath: url.path).filter { !ignored.contains($0) }
                guard contents.isEmpty else { throw ProxmacsError("\(url.path) is not empty. Choose an empty or new folder.") }
            }
        }
        #if os(Linux)
        // A disk mounted by the administrator belongs to root; the folder on it may be the user's.
        var parent = url
        while !FileManager.default.fileExists(atPath: parent.path), parent.path != "/" { parent.deleteLastPathComponent() }
        guard access(parent.path, W_OK) == 0 else { throw ProxmacsError("\(parent.path) is not writable") }
        #else
        guard access(volume.path == "/" ? Paths.home.path : volume.path, W_OK) == 0 else {
            throw ProxmacsError("\(volume.name) is not writable")
        }
        #endif
        return url
    }

    static func markerKind(_ directory: URL) -> StorageKind? {
        guard let data = try? Data(contentsOf: marker(in: directory)),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (json["kind"] as? String).flatMap(StorageKind.init)
    }

    /// Creates the directory and its marker.
    static func prepare(_ url: URL, for kind: StorageKind) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        if markerKind(url) == nil {
            let json: [String: Any] = ["kind": kind.rawValue, "created": Date().ISO8601Format(),
                                       "note": "Proxmacs \(kind.label.lowercased()). Do not delete this file."]
            try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]).write(to: marker(in: url))
        }
    }
}
