import Foundation

/// What a VM's service (a LaunchAgent on macOS, a systemd user unit on Linux) and its runner share.
extension VMService {
    /// Written by `start`, so the runner can tell a start from the UI from a start at login (or boot).
    static func manualStartMarker(_ vm: String) -> URL { Paths.vmDir(vm).appending(path: "manual-start") }

    /// Written by `Engine.stop`, so the runner can tell a stop from Proxmacs from a crash.
    static func stopMarker(_ vm: String) -> URL { Paths.vmDir(vm).appending(path: "stop-requested") }

    /// This binary (menubar app or CLI build), which provides `cli run-vm`.
    static var selfExecutable: String {
        Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments[0]
    }
}
