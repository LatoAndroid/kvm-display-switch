import Darwin
import Foundation

final class FileLease {
    private let fd: Int32

    init(_ name: String, nonBlocking: Bool = false, current: (() -> Bool)? = nil,
         directory: URL = AppConfig.defaultConfigURL.deletingLastPathComponent()) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let path = directory.appendingPathComponent(name).path
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw AppError("cannot open \(name): \(String(cString: strerror(errno)))") }
        fd = try Self.lock(descriptor, label: name, nonBlocking: nonBlocking, current: current)
    }

    init(directory: URL, nonBlocking: Bool = false) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw AppError("cannot open \(directory.path): \(String(cString: strerror(errno)))") }
        fd = try Self.lock(descriptor, label: directory.path, nonBlocking: nonBlocking, current: nil)
    }

    private static func lock(_ descriptor: Int32, label: String, nonBlocking: Bool, current: (() -> Bool)?) throws -> Int32 {
        var acquired = false
        defer { if !acquired { close(descriptor) } }
        let flags = LOCK_EX | (nonBlocking || current != nil ? LOCK_NB : 0)
        while true {
            if let current { try requireCurrent(current) }
            if flock(descriptor, flags) == 0 { break }
            let reason = errno
            if reason == EINTR { continue }
            if reason == EWOULDBLOCK {
                if nonBlocking { throw AppError("another daemon is already running") }
                if current != nil { usleep(20_000); continue }
            }
            throw AppError("cannot lock \(label): \(String(cString: strerror(reason)))")
        }
        if let current { try requireCurrent(current) }
        acquired = true
        return descriptor
    }

    deinit { close(fd) }
}

func requireCurrent(_ current: () -> Bool) throws {
    guard current() else { throw AppError("switch intent expired") }
}

enum CommandRunner {
    static func run(_ command: CommandConfig, current: () -> Bool, begin: () -> Bool = { true }) throws {
        guard command.executable.hasPrefix("/"),
              !command.executable.utf8.contains(0), !command.args.contains(where: { $0.utf8.contains(0) }) else {
            throw AppError("command requires a native absolute executable path and NUL-free arguments")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.args
        // 直接丢弃输出，子进程可持续写入而无需等待管道读取。
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try requireCurrent(current)
        try requireCurrent(begin)
        try process.run()

        let started = monotonicMs()
        while true {
            let elapsed = monotonicMs() - started
            let active = current()
            if !active || elapsed >= command.timeoutMs {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                _ = finished.wait(timeout: .now() + .seconds(1))
                throw AppError(active ? "command timed out after \(command.timeoutMs) ms" : "switch intent expired")
            }
            let wait = min(50, command.timeoutMs - elapsed)
            if finished.wait(timeout: .now() + .milliseconds(Int(wait))) == .success { break }
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw AppError("command failed (status \(process.terminationStatus))")
        }
    }
}

final class RotatingLogger {
    private let queue = DispatchQueue(label: "kvm-display-switch.log")
    private let file: URL?
    private let maxBytes: Int
    private let maxBackups: Int
    private let formatter = ISO8601DateFormatter()

    init(settings: LoggingConfig?, configURL: URL) {
        file = Self.logURL(settings: settings, configURL: configURL)
        maxBytes = settings?.maxBytes ?? 2097152
        maxBackups = settings?.maxBackups ?? 3
    }

    static func logURL(settings: LoggingConfig?, configURL: URL) -> URL? {
        guard let name = settings?.file, !name.isEmpty else { return nil }
        return URL(fileURLWithPath: name, relativeTo: configURL.deletingLastPathComponent()).absoluteURL
    }

    func write(_ message: String) {
        queue.async {
            let line = "\(self.formatter.string(from: Date())) \(message)\n"
            if let file = self.file {
                do { try self.append(line, to: file) }
                catch { FileHandle.standardError.write(Data("Log file error: \(error.localizedDescription)\n".utf8)) }
            } else {
                FileHandle.standardError.write(Data(line.utf8))
            }
        }
    }

    func flush() { queue.sync {} }

    private func append(_ line: String, to url: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var bytes = Data(line.utf8.prefix(maxBytes))
        if line.utf8.count > maxBytes {
            bytes.removeLast()
            while String(data: bytes, encoding: .utf8) == nil { bytes.removeLast() }
            bytes.append(10)
        }
        if let size = (try? manager.attributesOfItem(atPath: url.path)[.size]) as? NSNumber,
           size.int64Value > Int64(maxBytes - bytes.count) {
            for index in stride(from: maxBackups, through: 0, by: -1) {
                let from = index == 0 ? url : URL(fileURLWithPath: "\(url.path).\(index)")
                guard manager.fileExists(atPath: from.path) else { continue }
                if index == maxBackups { try manager.removeItem(at: from) }
                else { try manager.moveItem(at: from, to: URL(fileURLWithPath: "\(url.path).\(index + 1)")) }
            }
        }
        if !manager.fileExists(atPath: url.path) {
            guard manager.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw AppError("cannot create log file")
            }
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: bytes)
    }
}
