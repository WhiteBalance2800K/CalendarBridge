import Foundation
import CryptoKit

public enum BridgeError: Error, LocalizedError {
    case invalid(String), conflict, alreadyRunning
    public var errorDescription: String? {
        switch self {
        case .invalid(let text): return text
        case .conflict: return "日程已被修改、移动或删除；未覆盖手机端的修改。"
        case .alreadyRunning: return "已有 CalendarBridge 实例使用此状态目录。"
        }
    }
}

public func digest(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

// Resolve even dangling symlinks: validation runs before some directories are created.
public func canonicalPath(_ path: String) throws -> String {
    var pending = path.split(separator: "/").map(String.init)
    var resolved: [String] = []
    var links = 0
    while !pending.isEmpty {
        let component = pending.removeFirst()
        if component == "." { continue }
        if component == ".." { if !resolved.isEmpty { resolved.removeLast() }; continue }
        let candidate = "/" + (resolved + [component]).joined(separator: "/")
        if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: candidate) {
            links += 1
            guard links <= 40 else { throw BridgeError.invalid("配置路径包含符号链接循环。") }
            if destination.hasPrefix("/") { resolved = [] }
            pending = destination.split(separator: "/").map(String.init) + pending
        } else { resolved.append(component) }
    }
    return "/" + resolved.joined(separator: "/")
}

public enum TaskStatus: String, Codable {
    case pending = "待执行", running = "执行中", completed = "已完成"
    case failed = "执行失败", waiting = "等待确认"
    public var prefix: String { self == .pending ? "执行：" : "\(rawValue)：" }
    public var acceptedPrefixes: [String] {
        let plain = self == .pending ? "执行" : rawValue
        // Preserve old submissions and feedback without changing task identity.
        return (self == .pending ? ["定时：", "定时:"] : []) + [plain + "：", plain + ":", "[\(rawValue)]", "【\(rawValue)】", "［\(rawValue)］"]
    }
}

public struct EventSnapshot: Equatable {
    public var eventID: String
    public var externalID: String
    public var calendarID: String
    public var title: String
    public var notes: String
    public var start: Date
    public var end: Date
    public var recurring: Bool
    public var hasAttendees: Bool
    public var allDay: Bool

    public init(eventID: String, externalID: String, calendarID: String, title: String,
                notes: String = "", start: Date = Date(), end: Date = Date(),
                recurring: Bool = false, hasAttendees: Bool = false, allDay: Bool = false) {
        self.eventID = eventID; self.externalID = externalID; self.calendarID = calendarID
        self.title = title; self.notes = notes; self.start = start; self.end = end
        self.recurring = recurring; self.hasAttendees = hasAttendees; self.allDay = allDay
    }
    // Single, non-recurring events only. External UID survives local EventKit ID churn.
    public var identity: String { calendarID + "|" + (externalID.isEmpty ? eventID : externalID) }
    public var status: TaskStatus? {
        statusAndTitle?.0
    }
    public var isScheduled: Bool {
        let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasPrefix("定时：") || text.hasPrefix("定时:")
    }
    public var cleanTitle: String {
        statusAndTitle?.1 ?? title.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var statusAndTitle: (TaskStatus, String)? {
        let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let body = Self.completedTitleBody(text) { return (.completed, body) }
        for status in TaskStatus.all {
            for prefix in status.acceptedPrefixes where text.hasPrefix(prefix) {
                let body = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    return (status, Self.completedTitleBody(body) ?? body)
            }
        }
        return nil
    }
    private static func completedTitleBody(_ text: String) -> String? {
        guard let range = text.range(of: #"^\d{4}--\d{2}--\d{2}\s+"#, options: .regularExpression) else { return nil }
        let dateText = String(text.prefix(12))
        let formatter = completionDateFormatter()
        guard let date = formatter.date(from: dateText), formatter.string(from: date) == dateText else { return nil }
        let body = String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? nil : body
    }
    private static func completionDateFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy--MM--dd"; formatter.isLenient = false
        return formatter
    }
    public static let feedbackMarker = "\n\n--- CalendarBridge 自动反馈 ---\n"
    public var userNotes: String {
        notes.components(separatedBy: Self.feedbackMarker)[0]
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    public var fingerprint: String { digest(cleanTitle + "\n" + userNotes) }
    public var taskKey: String { digest(identity + "|" + fingerprint) }
    public func updated(status: TaskStatus, feedback: String, completedAt: Date? = nil) -> Self {
        var copy = self
        copy.title = status == .completed
            ? Self.completionDateFormatter().string(from: completedAt ?? Date()) + " " + cleanTitle
            : status.prefix + " " + cleanTitle
        copy.notes = userNotes + Self.feedbackMarker + feedback
        return copy
    }
}

public struct CalendarDescriptor {
    public var id: String
    public var name: String
    public init(id: String, name: String) { self.id = id; self.name = name }
}

public enum CalendarMatcher {
    public static func normalized(_ name: String) -> String {
        name.precomposedStringWithCompatibilityMapping.lowercased().filter { !$0.isWhitespace }
    }
    public static func select(_ calendars: [CalendarDescriptor], name: String, identifier: String?) throws -> Int {
        if let identifier, let index = calendars.firstIndex(where: { $0.id == identifier }) { return index }
        let matches = calendars.indices.filter { normalized(calendars[$0].name) == normalized(name) }
        guard matches.count == 1, let index = matches.first else {
            throw BridgeError.invalid(matches.isEmpty
                ? "未找到任务日历「\(name)」。名称忽略空格和大小写，请确认已同步到 Mac。"
                : "有多个名称相近的任务日历，请在配置中绑定唯一 calendarIdentifier。")
        }
        return index
    }
}

extension TaskStatus {
    public static let all: [TaskStatus] = [.pending, .running, .completed, .failed, .waiting]
}

public struct Submission {
    public let prompt: String
    public let requestedModel: String
    public init(event: EventSnapshot) throws {
        guard !event.externalID.isEmpty else { throw BridgeError.invalid("日程尚无稳定的同步标识，请等 iCloud 同步后再提交新版本。") }
        guard !event.recurring, !event.hasAttendees else {
            throw BridgeError.invalid("仅处理无参与人的非重复日程，请复制为独立任务。")
        }
        guard !event.isScheduled || !event.allDay else {
            throw BridgeError.invalid("定时任务需要明确的开始时刻，请关闭日历中的全天选项。")
        }
        guard !event.cleanTitle.isEmpty else { throw BridgeError.invalid("任务标题不能为空。") }
        guard event.notes.utf8.count <= 64_000 else { throw BridgeError.invalid("任务备注超过 64 KB。") }
        var revision: String?
        var body: [String] = []
        for line in event.userNotes.components(separatedBy: "\n") {
            let parts = line.replacingOccurrences(of: "：", with: ":").split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(parts[0]).trimmingCharacters(in: .whitespaces).lowercased()
            if parts.count == 2, ["提交版本", "revision"].contains(key) {
                guard revision == nil else { throw BridgeError.invalid("提交版本字段不能重复。") }
                revision = String(parts[1])
            } else { body.append(line) }
        }
        let parsed = try ModelDirective.parse(event.cleanTitle + "\n\n" + body.joined(separator: "\n"))
        requestedModel = parsed.model ?? "auto"
        prompt = parsed.text
    }
}

public struct Configuration: Codable, Sendable {
    public var calendarName = "AI 任务"
    public var calendarIdentifier: String? = nil
    public var codexPath: String
    public var workspace: String
    public var stateDirectory: String
    public var models: [String: String] = [:]
    public var daysBack = 30
    public var daysAhead = 365
    public var debounceSeconds: Double = 2
    public var timeoutSeconds: Double = 3600
    public var sandbox = "workspace-write"
    public var modelCatalogPath: String? = nil
    public var writableDirectories: [String]? = nil
    public var reconciliationSeconds: Double? = nil
    public var codexGUI: Bool? = nil

    public init(codexPath: String, workspace: String, stateDirectory: String) {
        self.codexPath = codexPath; self.workspace = workspace; self.stateDirectory = stateDirectory
    }
    public func validate() throws {
        for path in [codexPath, workspace, stateDirectory] {
            guard path.hasPrefix("/"), !path.contains("\n") else {
                throw BridgeError.invalid("配置路径必须是绝对路径且不能包含换行。")
            }
        }
        let work = try canonicalPath(workspace)
        let state = try canonicalPath(stateDirectory)
        guard work != "/", state != "/", state != work, !state.hasPrefix(work + "/"), !work.hasPrefix(state + "/") else {
            throw BridgeError.invalid("工作目录与状态目录必须相互独立，不能相同或互相包含。")
        }
        guard !calendarName.isEmpty, (1...365).contains(daysBack), (1...730).contains(daysAhead),
              debounceSeconds.isFinite, (0.1...60).contains(debounceSeconds),
              timeoutSeconds.isFinite, (1...86400).contains(timeoutSeconds),
              ["read-only", "workspace-write"].contains(sandbox) else {
            throw BridgeError.invalid("配置范围无效；仅支持 read-only 或 workspace-write 沙箱。")
        }
        for directory in writableDirectories ?? [] {
            guard directory.hasPrefix("/"), !directory.contains("\n") else { throw BridgeError.invalid("额外写入目录必须是绝对路径。") }
            let path = try canonicalPath(directory)
            guard path != "/", !state.hasPrefix(path + "/"), !path.hasPrefix(state + "/"), path != state else {
                throw BridgeError.invalid("额外写入目录不能包含状态目录，也不能位于状态目录内。")
            }
        }
        if let interval = reconciliationSeconds, !interval.isFinite || !(60...86400).contains(interval) {
            throw BridgeError.invalid("安全补查间隔应为 60 至 86400 秒。")
        }
        if let modelCatalogPath, !modelCatalogPath.hasPrefix("/") { throw BridgeError.invalid("模型目录缓存路径必须是绝对路径。") }
        guard models.isEmpty || Set(models.keys) == Set(ModelFamily.names) || Set(models.keys) == Set(["light", "standard", "deep"]),
              models.values.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("-") && !$0.contains(where: { $0.isWhitespace }) }) else {
            throw BridgeError.invalid("models 应为空，或同时配置 astra、sol、terra、luna。")
        }
    }
    public func route(_ submission: Submission) throws -> String? {
        let requested = submission.requestedModel.lowercased()
        // Accept old configuration files while migrating deployed installations.
        var mapping = models
        if Set(models.keys) == Set(["light", "standard", "deep"]) {
            mapping = ["luna": models["light"]!, "sol": models["standard"]!, "astra": models["deep"]!, "terra": ModelFamily.defaults["terra"]!]
        }
        let family: String
        if !["auto", "自动"].contains(requested) {
            if mapping.values.contains(requested) { return requested }
            guard ModelFamily.names.contains(requested), mapping[requested] != nil else {
                throw BridgeError.invalid("模型请填写 Astra、Sol、Terra、Luna 或 auto。")
            }
            family = requested
        } else {
            let text = submission.prompt.lowercased()
            if ["复杂", "深入", "架构", "证明", "architecture", "deep research"].contains(where: text.contains) { family = "astra" }
            else if ["代码", "编程", "分析", "脚本", "调试", "code", "debug", "python", "swift"].contains(where: text.contains) { family = "sol" }
            else { family = "luna" }
        }
        guard let fallback = mapping[family] else { return nil }
        return ModelFamily.latest(family, fallback: fallback, catalogPath: modelCatalogPath)
    }
}

public struct Artifact: Codable, Equatable {
    public var path: String
    public var sha256: String
    public init(path: String, sha256: String) { self.path = path; self.sha256 = sha256 }
}

public struct AgentResult: Codable {
    public var status: String
    public var summary: String
    public var artifacts: [Artifact]
    public var verification: String
    public init(status: String, summary: String, artifacts: [Artifact] = [], verification: String = "") {
        self.status = status; self.summary = summary; self.artifacts = artifacts; self.verification = verification
    }
}

public struct ExecutionOutcome {
    public var status: TaskStatus
    public var summary: String
    public init(_ status: TaskStatus, _ summary: String) { self.status = status; self.summary = summary }
}

@MainActor public protocol CalendarAccess {
    func events() throws -> [EventSnapshot]
    func current(_ event: EventSnapshot) throws -> EventSnapshot?
    func update(_ expected: EventSnapshot, status: TaskStatus, feedback: String) throws -> EventSnapshot
    func update(_ expected: EventSnapshot, status: TaskStatus, feedback: String, completedAt: Date?) throws -> EventSnapshot
}

extension CalendarAccess {
    public func update(_ expected: EventSnapshot, status: TaskStatus, feedback: String, completedAt: Date?) throws -> EventSnapshot {
        try update(expected, status: status, feedback: feedback)
    }
}

@MainActor public protocol TaskExecuting {
    func execute(prompt: String, model: String?, runDirectory: URL) async throws -> ExecutionOutcome
}


@MainActor public protocol TaskTitleReporting: AnyObject {
    func setTitleHandler(_ handler: ((String) -> Void)?)
}

@MainActor public protocol TaskThreadReporting: AnyObject {
    func setThreadHandler(_ handler: ((String) -> Void)?)
}
