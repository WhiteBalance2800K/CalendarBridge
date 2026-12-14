import Foundation
import Darwin

public enum CodexThreadLink {
    public static func url(_ id: String?) -> URL? {
        guard let id, UUID(uuidString: id) != nil else { return nil }
        return URL(string: "codex://threads/" + id)
    }
    public static func readID(directory: URL) -> String? {
        guard let file = try? FileHandle(forReadingFrom: directory.appendingPathComponent("events.jsonl")) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 65_536) else { return nil }
        for line in data.split(separator: 10) {
            guard let value = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  value["type"] as? String == "thread.started", let id = value["thread_id"] as? String,
                  url(id) != nil else { continue }
            return id
        }
        return nil
    }
}

/// Official App Server naming only; never starts/resumes a turn or changes private SQLite records.
public final class CodexThreadNaming: @unchecked Sendable {
    private let queue = DispatchQueue(label: "CalendarBridge.codex-thread-naming", qos: .utility)
    public init() {}
    public func enqueue(executable: String, threadID: String, title: String) {
        guard CodexThreadLink.url(threadID) != nil else { return }
        queue.async { try? Self.setName(executable: executable, threadID: threadID, title: title) }
    }
    static func setName(executable: String, threadID: String, title: String) throws {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["app-server", "--listen", "stdio://"]
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = URL(fileURLWithPath: executable).deletingLastPathComponent().path + ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        process.environment = environment
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        // A helper exiting early must not deliver SIGPIPE to the task service.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
            let end = Date().addingTimeInterval(1)
            while process.isRunning && Date() < end { usleep(10_000) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            try? output.fileHandleForReading.close()
        }
        var buffered = Data()
        let deadline = Date().addingTimeInterval(8)
        func send(_ object: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: object); data.append(10)
            try input.fileHandleForWriting.write(contentsOf: data)
        }
        func response(_ id: Int) throws {
            while Date() < deadline {
                while let newline = buffered.firstIndex(of: 10) {
                    let line = Data(buffered[..<newline]); buffered.removeSubrange(...newline)
                    if let value = try? JSONSerialization.jsonObject(with: line) as? [String: Any], value["id"] as? Int == id {
                        guard value["error"] == nil else { throw BridgeError.invalid("Codex 会话命名接口拒绝请求。") }
                        return
                    }
                }
                var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
                if poll(&descriptor, 1, 100) > 0 {
                    var bytes = [UInt8](repeating: 0, count: 16_384)
                    let count = Darwin.read(descriptor.fd, &bytes, bytes.count)
                    guard count > 0, buffered.count + count <= 1_000_000 else { throw BridgeError.invalid("Codex 会话命名连接已关闭。") }
                    buffered.append(contentsOf: bytes.prefix(count))
                }
            }
            throw BridgeError.invalid("Codex 会话命名超时；任务执行不受影响。")
        }
        try send(["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "calendarbridge", "version": "0.8.1"]]])
        try response(1); try send(["method": "initialized"])
        try send(["id": 2, "method": "thread/name/set", "params": ["threadId": threadID, "name": "日历 · " + TaskLabel.text(title)]])
        try response(2)
    }
}
