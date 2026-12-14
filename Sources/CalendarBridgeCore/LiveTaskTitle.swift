import Foundation
import Darwin

public enum TaskTitleParser {
    public static func normalized(_ value: String) -> String? {
        let value = value.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "*`\"“”「」")))
        guard (4...16).contains(value.count), !value.contains(where: { $0.isNewline }),
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return value
    }
    static func title(in line: Data) -> String? {
        guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              event["type"] as? String == "item.completed",
              let item = event["item"] as? [String: Any], item["type"] as? String == "agent_message",
              let text = item["text"] as? String,
              let first = text.split(separator: "\n", omittingEmptySubsequences: false).first else { return nil }
        let firstLine = first.trimmingCharacters(in: .whitespaces)
        for marker in ["任务简称：", "任务简称:"] where firstLine.hasPrefix(marker) {
            return normalized(String(firstLine.dropFirst(marker.count)))
        }
        return nil
    }
}

/// Incremental bounded JSONL reader, driven solely by filesystem notifications.
/// The model sends a progress message; only the host writes display metadata to the ledger.
public final class LiveTaskTitleMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "CalendarBridge.live-task-title", qos: .utility)
    private let file: URL
    private let found: @Sendable (String) -> Void
    private let threadStarted: @Sendable (String) -> Void
    private var threadID: String?
    private var directorySource: DispatchSourceFileSystemObject?
    private var fileSource: DispatchSourceFileSystemObject?
    private var offset: UInt64 = 0
    private var line = Data()
    private var discardLine = false
    private var title: String?
    private var finished = false
    private let byteLimit: UInt64 = 2_000_000

    public init(file: URL, threadStarted: @escaping @Sendable (String) -> Void = { _ in }, found: @escaping @Sendable (String) -> Void) {
        self.file = file; self.found = found; self.threadStarted = threadStarted
    }
    public var capturedThreadID: String? { queue.sync { threadID } }
    public func start() {
        queue.sync {
            guard !finished else { return }
            let fd = open(file.deletingLastPathComponent().path, O_EVTONLY | O_CLOEXEC)
            if fd >= 0 {
                let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write], queue: queue)
                source.setEventHandler { [weak self] in self?.attachAndRead() }
                source.setCancelHandler { close(fd) }
                directorySource = source; source.resume()
            }
            attachAndRead()
        }
    }
    private func attachAndRead() {
        guard !finished, title == nil else { return }
        if fileSource == nil {
            let fd = open(file.path, O_EVTONLY | O_CLOEXEC)
            if fd >= 0 {
                let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend], queue: queue)
                source.setEventHandler { [weak self] in self?.readAvailable() }
                source.setCancelHandler { close(fd) }
                fileSource = source; source.resume()
            }
        }
        readAvailable()
    }
    private func readAvailable() {
        guard title == nil, offset < byteLimit,
              let handle = try? FileHandle(forReadingFrom: file) else { return }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: offset)) != nil else { return }
        while title == nil, offset < byteLimit {
            guard let chunk = try? handle.read(upToCount: min(65_536, Int(byteLimit - offset))), !chunk.isEmpty else { return }
            offset += UInt64(chunk.count)
            for byte in chunk {
                if byte == 10 {
                    if !discardLine, threadID == nil,
                       let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                       event["type"] as? String == "thread.started", let id = event["thread_id"] as? String,
                       CodexThreadLink.url(id) != nil {
                        threadID = id; threadStarted(id)
                    }
                    if !discardLine, let parsed = TaskTitleParser.title(in: line) {
                        title = parsed; found(parsed)
                        directorySource?.cancel(); directorySource = nil
                        fileSource?.cancel(); fileSource = nil
                        line.removeAll(); return
                    }
                    line.removeAll(keepingCapacity: true); discardLine = false
                } else if !discardLine {
                    if line.count >= 65_536 { line.removeAll(keepingCapacity: true); discardLine = true }
                    else { line.append(byte) }
                }
            }
        }
    }
    @discardableResult public func finish() -> String? {
        queue.sync {
            if !finished {
                readAvailable()
                // Permit a final JSONL record without trailing newline.
                if title == nil, !discardLine { title = TaskTitleParser.title(in: line) }
                finished = true
                directorySource?.cancel(); directorySource = nil
                fileSource?.cancel(); fileSource = nil
            }
            return title
        }
    }
    deinit { directorySource?.cancel(); fileSource?.cancel() }
}
