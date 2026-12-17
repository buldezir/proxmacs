#if os(Linux)
import Foundation

/// The UEFI firmware VMs boot from (EDK2's arm64 build, AAVMF), found through the firmware
/// descriptors that distributions install for QEMU (docs/interop/firmware.json), so no paths are hard-coded.
struct Firmware: Equatable {
    /// Read-only code, the first pflash device.
    var code: URL
    /// Each VM's NVRAM (nvram.bin) starts as a copy of this.
    var varsTemplate: URL

    static let descriptorDirectories = ["/etc/qemu/firmware", "/usr/share/qemu/firmware"]

    /// The plain UEFI build for arm64's `virt` machine: raw split flash, without Secure Boot (cloud images'
    /// shims are signed, but enrolled keys would refuse a user's own kernel) and without SMM, which needs a
    /// matching machine setting.
    static func find() -> Firmware? {
        let files = descriptorDirectories.flatMap { dir in
            ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".json") }
                .map { URL(fileURLWithPath: dir).appending(path: $0) }
        }
        // Lower numbers are preferred; a file in /etc overrides one of the same name in /usr/share.
        var byName: [String: URL] = [:]
        for file in files where byName[file.lastPathComponent] == nil { byName[file.lastPathComponent] = file }
        for name in byName.keys.sorted() {
            guard let data = try? Data(contentsOf: byName[name]!),
                  let firmware = parse(data),
                  FileManager.default.fileExists(atPath: firmware.code.path),
                  FileManager.default.fileExists(atPath: firmware.varsTemplate.path) else { continue }
            return firmware
        }
        return fallback()
    }

    static func parse(_ data: Data) -> Firmware? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["interface-types"] as? [String])?.contains("uefi") == true,
              let mapping = json["mapping"] as? [String: Any], mapping["device"] as? String == "flash",
              (mapping["mode"] as? String ?? "split") == "split",
              let executable = mapping["executable"] as? [String: Any], executable["format"] as? String == "raw",
              let template = mapping["nvram-template"] as? [String: Any], template["format"] as? String == "raw",
              let code = executable["filename"] as? String, let vars = template["filename"] as? String else { return nil }
        let targets = json["targets"] as? [[String: Any]] ?? []
        guard targets.contains(where: { target in
            target["architecture"] as? String == "aarch64"
                && (target["machines"] as? [String] ?? []).contains { $0.hasPrefix("virt") }
        }) else { return nil }
        let features = Set(json["features"] as? [String] ?? [])
        guard features.isDisjoint(with: ["secure-boot", "enrolled-keys", "requires-smm"]) else { return nil }
        return Firmware(code: URL(fileURLWithPath: code), varsTemplate: URL(fileURLWithPath: vars))
    }

    /// Debian's and Ubuntu's paths, for an install without descriptors.
    private static func fallback() -> Firmware? {
        let (code, vars) = ("/usr/share/AAVMF/AAVMF_CODE.fd", "/usr/share/AAVMF/AAVMF_VARS.fd")
        guard FileManager.default.fileExists(atPath: code), FileManager.default.fileExists(atPath: vars) else { return nil }
        return Firmware(code: URL(fileURLWithPath: code), varsTemplate: URL(fileURLWithPath: vars))
    }
}
#endif
