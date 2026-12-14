import Foundation
import Darwin

public struct KernelProcessIdentity: Codable, Equatable, Sendable {
    public var seconds: Int64
    public var microseconds: Int64
    public static func read(pid: Int32) -> Self? {
        var process = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &process, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = process.kp_proc.p_un.__p_starttime
        return Self(seconds: Int64(start.tv_sec), microseconds: Int64(start.tv_usec))
    }
}

public struct ProcessRuntime: Codable, Sendable {
    public var pid: Int32
    public var startedAt: Date
    public var finishedAt: Date? = nil
    public var exitCode: Int32? = nil
    public var identity: KernelProcessIdentity? = nil
    public init(pid: Int32, startedAt: Date = Date()) {
        self.pid = pid; self.startedAt = startedAt; self.identity = KernelProcessIdentity.read(pid: pid)
    }
    public var isRunning: Bool {
        finishedAt == nil && pid > 0 && identity != nil && identity == KernelProcessIdentity.read(pid: pid)
    }
    public func save(to url: URL) throws {
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    public static func read(from url: URL) -> Self? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

public struct ServiceRuntime: Codable, Sendable {
    public var pid: Int32
    public var startedAt: Date
    public var lastScanAt: Date?
    public var calendarName: String
    public var mode: String
    public var error: String?
    public var stoppedAt: Date?
    public var identity: KernelProcessIdentity? = nil
    public init(calendarName: String, execute: Bool) {
        self.pid = getpid(); self.startedAt = Date(); self.calendarName = calendarName
        self.mode = execute ? "执行并回写" : "只读预览"
        self.identity = KernelProcessIdentity.read(pid: pid)
    }
    public var isRunning: Bool {
        stoppedAt == nil && pid > 0 && identity != nil && identity == KernelProcessIdentity.read(pid: pid)
    }
    public func save(to url: URL) throws {
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    public static func read(from url: URL) -> Self? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

public enum LogReader {
    public static func tail(_ url: URL, maximumBytes: Int = 120_000) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "暂无日志。" }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return "无法读取日志。" }
        let offset = size > maximumBytes ? size - UInt64(maximumBytes) : 0
        do {
            try handle.seek(toOffset: offset)
            let data = try handle.read(upToCount: maximumBytes) ?? Data()
            var text = String(decoding: data, as: UTF8.self)
            if offset > 0, let newline = text.firstIndex(of: "\n") { text = String(text[text.index(after: newline)...]) }
            return text.isEmpty ? "暂无日志。" : text
        } catch { return "读取日志失败：\(error.localizedDescription)" }
    }
}
