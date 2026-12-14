import Foundation

// The legacy TaskRecord contains only value fields. This immutable wrapper is copied across queues.
public struct HistoryEntry: Identifiable, @unchecked Sendable {
    public var id: String { record.runID }
    public let record: TaskRecord
    public let title: String
    public var displayTitle: String { record.displayTitle.flatMap(TaskTitleParser.normalized) ?? TaskLabel.text(title) }
    public let model: String
    public var codexURL: URL? { CodexThreadLink.url(record.codexThreadID) }
    public let directory: URL
    public var orderDate: Date { record.receivedAt ?? record.updatedAt }
}

public struct HistoryOverview: Sendable {
    public let revision: UInt64
    public let configuration: Configuration
    public let entries: [HistoryEntry]
}

public struct HistoryDetail: Sendable {
    public let runID: String
    public let text: String
    public init(runID: String, text: String) { self.runID = runID; self.text = text }
}

/// All blocking file access and JSON work is confined to this serial GCD queue.
/// Neither async callers nor MainActor tasks execute the read implementation inline.
public final class TaskHistoryReader: @unchecked Sendable {
    private let queue = DispatchQueue(label: "CalendarBridge.history-reader", qos: .userInitiated)
    private let beforeRead: (() -> Void)?
    private var configBytes: Data?
    private var ledgerBytes: Data?
    private var overviewCache: HistoryOverview?
    private var revision: UInt64 = 0
    private var titles: [String: String] = [:]
    private var details: [String: (DetailKey, HistoryDetail)] = [:]
    private var recent: [String] = []

    public init() { beforeRead = nil }
    init(beforeRead: @escaping () -> Void) { self.beforeRead = beforeRead }

    public func overview(configURL: URL) async throws -> HistoryOverview {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    self.beforeRead?()
                    continuation.resume(returning: try self.readOverview(configURL))
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    public func detail(for entry: HistoryEntry) async -> HistoryDetail {
        await withCheckedContinuation { continuation in
            queue.async {
                self.beforeRead?()
                continuation.resume(returning: self.readDetail(entry))
            }
        }
    }

    private func readOverview(_ url: URL) throws -> HistoryOverview {
        let configData = try Data(contentsOf: url)
        let config = try JSONDecoder().decode(Configuration.self, from: configData)
        try config.validate()
        let state = URL(fileURLWithPath: config.stateDirectory)
        let ledgerURL = state.appendingPathComponent("ledger.json")
        let data = FileManager.default.fileExists(atPath: ledgerURL.path) ? try Data(contentsOf: ledgerURL) : Data()
        if configBytes == configData, ledgerBytes == data, let cached = overviewCache { return cached }
        // Use the established read-only snapshot API; never create the ledger writer.
        let records = try Ledger.snapshot(directory: state)
        let entries = records.values.map { record -> HistoryEntry in
            let directory = state.appendingPathComponent("runs/\(record.runID)")
            var title = record.title ?? titles[directory.path]
            if title == nil {
                let prompt = LogReader.tail(directory.appendingPathComponent("prompt.txt"))
                if let marker = prompt.range(of: "用户任务如下：\n") {
                    title = String(prompt[marker.upperBound...].split(separator: "\n").first ?? "历史任务")
                    titles[directory.path] = title
                }
            }
            let model = record.model ?? record.feedback.components(separatedBy: "\n")
                .first(where: { $0.hasPrefix("模型：") }).map { String($0.dropFirst(3)) } ?? "历史未记录"
            return HistoryEntry(record: record, title: title ?? "历史任务", model: model, directory: directory)
        }.sorted { $0.orderDate > $1.orderDate }
        revision &+= 1
        let snapshot = HistoryOverview(revision: revision, configuration: config, entries: entries)
        configBytes = configData; ledgerBytes = data; overviewCache = snapshot
        return snapshot
    }

    private struct Stamp: Hashable {
        let bytes: UInt64
        let modified: Date
        let inode: UInt64
        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
            bytes = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            modified = attributes[.modificationDate] as? Date ?? .distantPast
            inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        }
    }
    private struct DetailKey: Hashable {
        let events: Stamp?
        let result: Stamp?
        let status: String
        let feedback: String
    }
    private func readDetail(_ entry: HistoryEntry) -> HistoryDetail {
        let events = entry.directory.appendingPathComponent("events.jsonl")
        let resultURL = entry.directory.appendingPathComponent("result.json")
        let key = DetailKey(events: Stamp(events), result: Stamp(resultURL), status: entry.record.status.rawValue, feedback: entry.record.feedback)
        if let cached = details[entry.directory.path], cached.0 == key { return cached.1 }
        let raw = LogReader.tail(events)
        let lines = raw.split(separator: "\n").compactMap { line -> String? in
            guard let data = String(line).data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            let type = event["type"] as? String ?? "事件"
            let item = event["item"] as? [String: Any] ?? [:]
            let kind = item["type"] as? String ?? ""
            if kind == "agent_message" { return "反馈\n\(item["text"] as? String ?? "")" }
            if kind == "command_execution" {
                return "\(type == "item.started" ? "开始命令" : "命令结束")\n\(item["command"] as? String ?? "")\n\(String((item["aggregated_output"] as? String ?? "").suffix(3500)))"
            }
            if kind == "web_search" { return "\(type == "item.started" ? "正在检索" : "检索结束")\n\(item["query"] as? String ?? "")" }
            if let message = event["message"] as? String { return "\(type)：\(message)" }
            return "\(type) \(kind)"
        }
        let log = lines.isEmpty ? "尚无执行日志；任务可能还未启动。" : lines.joined(separator: "\n\n")
        var text = log
        if [.pending, .waiting, .failed].contains(entry.record.status) {
            let result = boundedResult(resultURL)
            let feedback = entry.record.feedback.components(separatedBy: "\n\n运行编号：")[0]
            text = [feedback, result?.verification ?? "", log].filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
        let detail = HistoryDetail(runID: entry.id, text: text)
        details[entry.directory.path] = (key, detail)
        recent.removeAll { $0 == entry.directory.path }; recent.append(entry.directory.path)
        while recent.count > 4 { details.removeValue(forKey: recent.removeFirst()) }
        return detail
    }
    private func boundedResult(_ url: URL) -> AgentResult? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 128_001), data.count <= 128_000 else { return nil }
        return try? JSONDecoder().decode(AgentResult.self, from: data)
    }
}
