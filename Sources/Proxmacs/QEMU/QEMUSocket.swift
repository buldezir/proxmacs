#if os(Linux)
import Foundation
import Glibc

/// A JSON connection to one of a running VM's QEMU sockets: QMP (QEMU's own control channel) or the guest agent's
/// channel. Both carry one JSON object per message; the guest agent's also has 0xFF delimiters (see `GuestAgent`).
/// Blocking calls with a deadline: callers run them off the cooperative pool (`QEMUSocket.run`).
final class QEMUSocket {
    private let fd: Int32
    private var buffer: [UInt8] = []

    struct Failure: LocalizedError {
        var errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    init(path: URL) throws {
        guard let fd = POSIX.connectUnix(path.path) else {
            let code = errno
            throw Failure(code == ENOENT || code == ECONNREFUSED ? "not running" : "cannot connect to \(path.path): \(String(cString: strerror(code)))")
        }
        self.fd = fd
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    }

    deinit { POSIX.close(fd) }

    func send(_ object: [String: Any], prefix: [UInt8] = []) throws {
        var bytes = prefix
        bytes += try JSONSerialization.data(withJSONObject: object)
        bytes.append(UInt8(ascii: "\n"))
        try write(bytes, deadline: Date().addingTimeInterval(5))
    }

    private func write(_ bytes: [UInt8], deadline: Date) throws {
        var offset = 0
        while offset < bytes.count {
            let n = bytes.withUnsafeBytes { Glibc.write(fd, $0.baseAddress! + offset, bytes.count - offset) }
            if n > 0 {
                offset += n
            } else if n < 0 && (errno == EAGAIN || errno == EINTR) {
                try wait(for: Int16(POLLOUT), until: deadline)
            } else {
                throw Failure("the connection closed")
            }
        }
    }

    /// Drops what arrived so far up to and including the next 0xFF byte (the guest agent's delimiter).
    func skipThroughDelimiter(deadline: Date) throws {
        while true {
            if let index = buffer.firstIndex(of: 0xFF) {
                buffer.removeSubrange(...index)
                return
            }
            buffer.removeAll()
            try fill(deadline: deadline)
        }
    }

    /// The next JSON object. Lines that aren't one (a guest agent's stray output) are skipped.
    func receive(deadline: Date) throws -> [String: Any] {
        while true {
            while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = buffer[..<newline].filter { $0 != 0xFF }
                buffer.removeSubrange(...newline)
                if let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] { return object }
            }
            try fill(deadline: deadline)
        }
    }

    private func fill(deadline: Date) throws {
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n > 0 {
                buffer += chunk[0..<n]
                return
            }
            if n == 0 { throw Failure("the connection closed") }
            guard errno == EAGAIN || errno == EINTR else { throw Failure("read failed: \(String(cString: strerror(errno)))") }
            try wait(for: Int16(POLLIN), until: deadline)
        }
    }

    private func wait(for events: Int16, until deadline: Date) throws {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { throw Failure("no answer in time") }
        var pfd = pollfd(fd: fd, events: events, revents: 0)
        _ = poll(&pfd, 1, Int32(min(remaining * 1000, 60_000)) + 1)
    }

    /// Runs blocking socket work for `vm` on that VM's own serial queue, so that one process never has two
    /// connections to a VM's guest agent at once (QEMU serves one client at a time).
    static func run<T: Sendable>(_ vm: String, _ work: @escaping @Sendable () throws -> T) async throws -> T {
        let queue = queues.withLock { queues in
            if let queue = queues[vm] { return queue }
            let queue = DispatchQueue(label: "proxmacs.qemu.\(vm)")
            queues[vm] = queue
            return queue
        }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }

    private static let queues = LockedDictionary<String, DispatchQueue>()
}

/// A dictionary behind a lock, for state shared by every thread.
final class LockedDictionary<Key: Hashable, Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Key: Value] = [:]

    func withLock<T>(_ body: (inout [Key: Value]) -> T) -> T {
        lock.withLock { body(&storage) }
    }
}

/// QEMU's control channel: power buttons, reset, quit.
enum QMP {
    /// Runs one command and returns its `return` value.
    @discardableResult
    static func execute(_ vm: String, _ command: String, arguments: [String: Any]? = nil, timeout: TimeInterval = 10) async throws -> Any? {
        let path = QEMU.socket(vm, "qmp")
        let request = QEMURequest(command: command, arguments: arguments)
        let result = try await QEMUSocket.run("qmp." + vm) {
            let deadline = Date().addingTimeInterval(timeout)
            let socket = try QEMUSocket(path: path)
            _ = try socket.receive(deadline: deadline)  // {"QMP": {"version": …}}
            try socket.send(["execute": "qmp_capabilities"])
            _ = try reply(socket, deadline: deadline)
            try socket.send(request.json)
            return try reply(socket, deadline: deadline)
        }
        return result.value
    }

    private static func reply(_ socket: QEMUSocket, deadline: Date) throws -> QEMUValue {
        while true {
            let message = try socket.receive(deadline: deadline)
            if message["event"] != nil { continue }
            if let error = message["error"] as? [String: Any] {
                throw QEMUSocket.Failure(error["desc"] as? String ?? "QEMU refused the command")
            }
            return QEMUValue(value: message["return"])
        }
    }
}

/// A JSON value carried across the queue hop (JSONSerialization's output is immutable).
struct QEMUValue: @unchecked Sendable { var value: Any? }

/// A command for QMP or the guest agent, carried across the queue hop.
struct QEMURequest: @unchecked Sendable {
    var command: String
    var arguments: [String: Any]?

    var json: [String: Any] {
        var object: [String: Any] = ["execute": command]
        if let arguments { object["arguments"] = arguments }
        return object
    }
}
#endif
