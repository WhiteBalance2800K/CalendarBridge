import Foundation
import Darwin

public struct TaskRecord: Codable {
    public var event: StoredEvent
    public var runID: String
    public var status: TaskStatus
    public var feedback: String
    public var needsWriteback: Bool
    public var updatedAt: Date
    public var title: String? = nil
    public var displayTitle: String? = nil
    public var codexThreadID: String? = nil
    public var model: String? = nil
    public var receivedAt: Date? = nil
    public var startedAt: Date? = nil
    public var finishedAt: Date? = nil
    public var scheduledFor: Date? = nil
}

// Task text lives in private per-run files. The ledger also stores display metadata/timing.
public struct StoredEvent: Codable {
    public var identity: String
    public var fingerprint: String
    public init(_ snapshot: EventSnapshot) {
        identity = snapshot.identity; fingerprint = snapshot.fingerprint
    }
}

public final class Ledger {
    private struct Document: Codable {
        var version = 1
        var records: [String: TaskRecord] = [:]
    }
    private var document: Document
    private let url: URL
    private var lockFD: Int32 = -1
    public let directory: URL
    public var records: [String: TaskRecord] { document.records }
    public static func snapshot(directory: URL) throws -> [String: TaskRecord] {
        let url = directory.appendingPathComponent("ledger.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let doc = try JSONDecoder().decode(Document.self, from: Data(contentsOf: url))
        guard doc.version == 1 else { throw BridgeError.invalid("不支持的状态文件版本。") }
        return doc.records
    }

    public init(directory: URL, recoverInterrupted: Bool = true) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        url = directory.appendingPathComponent("ledger.json")
        document = Document()
        let fd = open(directory.appendingPathComponent("instance.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw BridgeError.invalid("无法创建实例锁。") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); throw BridgeError.alreadyRunning }
        lockFD = fd
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                document = try JSONDecoder().decode(Document.self, from: Data(contentsOf: url))
                guard document.version == 1 else { throw BridgeError.invalid("不支持的状态文件版本。") }
            }
            // A crash can happen after external side effects but before completion was persisted.
            // Never replay such tasks automatically.
            for (key, var record) in document.records where recoverInterrupted && record.status == .running {
                record.status = .waiting
                record.finishedAt = Date()
                record.feedback = "上次执行被中断，执行结果未知。请核对产物后决定是否增加提交版本重新执行。\n运行编号：\(record.runID)"
                record.needsWriteback = true
                document.records[key] = record
            }
            if recoverInterrupted { try save() }
        } catch { close(fd); lockFD = -1; throw error }
    }
    deinit { if lockFD >= 0 { close(lockFD) } }

    public subscript(key: String) -> TaskRecord? { document.records[key] }
    public func put(_ key: String, _ record: TaskRecord) throws {
        let previous = document.records[key]
        document.records[key] = record
        do { try save() } catch { document.records[key] = previous; throw error }
    }
    private func save() throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(document).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
