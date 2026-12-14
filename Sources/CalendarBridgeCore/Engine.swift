import Foundation

@MainActor public final class Engine {
    private let calendar: CalendarAccess
    private let runner: TaskExecuting
    private let ledger: Ledger
    private let config: Configuration
    private let log: (String) -> Void
    private let clock: () -> Date
    private let codexNaming = CodexThreadNaming()
    private var scanning = false
    private var rescanRequested = false

    public init(calendar: CalendarAccess, runner: TaskExecuting, ledger: Ledger,
                config: Configuration, clock: @escaping () -> Date = Date.init, log: @escaping (String) -> Void = { print($0) }) {
        self.calendar = calendar; self.runner = runner; self.ledger = ledger
        self.config = config; self.clock = clock; self.log = log
    }

    public var nextScheduledDate: Date? {
        ledger.records.values.filter { $0.status == .pending }
            .compactMap(\.scheduledFor).filter { $0 > clock() }.min()
    }

    // Called on calendar notifications even while another task is running, so receipt
    // time is captured when the submission is observed, rather than when its turn starts.
    @discardableResult public func discover(execute: Bool) throws -> [EventSnapshot] {
        let events = try calendar.events()
        guard execute else { return events }
        if config.codexGUI == true {
            // Recover IDs from existing saved events without invoking or replaying any model turn.
            for (key, var record) in ledger.records where record.codexThreadID == nil {
                let directory = ledger.directory.appendingPathComponent("runs/\(record.runID)")
                if let id = CodexThreadLink.readID(directory: directory) {
                    record.codexThreadID = id
                    try ledger.put(key, record)
                    if let title = record.displayTitle { codexNaming.enqueue(executable: config.codexPath, threadID: id, title: title) }
                }
            }
        }
        let counts = Dictionary(grouping: events, by: \.identity).mapValues(\.count)
        let currentKeys = Set(events.filter { $0.status == .pending || $0.status == .running }.map(\.taskKey))
        for (key, var record) in ledger.records where record.status == .pending && !currentKeys.contains(key) {
            record.status = .waiting
            record.feedback = "提交已撤回、内容已更改或已移出扫描范围，未启动 Codex。重新执行请提交新版本。"
            record.finishedAt = clock(); record.updatedAt = clock(); record.needsWriteback = false
            try ledger.put(key, record)
        }
        for event in events where event.status == .pending && counts[event.identity] == 1 {
            let planned = event.isScheduled ? event.start : nil
            if var queued = ledger[event.taskKey] {
                if queued.status == .pending, queued.scheduledFor != planned {
                    queued.scheduledFor = planned
                    queued.feedback = receiptFeedback(planned)
                    queued.updatedAt = clock()
                    try ledger.put(event.taskKey, queued)
                }
                continue // Retiming must never replay an already attempted submission.
            }
            var record = TaskRecord(event: StoredEvent(event), runID: UUID().uuidString, status: .pending,
                                    feedback: receiptFeedback(planned), needsWriteback: false, updatedAt: clock())
            record.title = event.cleanTitle
            record.scheduledFor = planned
            record.receivedAt = clock()
            if let submission = try? Submission(event: event) { record.model = try? config.route(submission) }
            try ledger.put(event.taskKey, record)
            log("已接收 run=\(record.runID)")
        }
        return events
    }

    private func receiptFeedback(_ planned: Date?) -> String {
        guard let planned else { return "已接收，等待开始。" }
        return "已接收，计划于 \(planned.formatted(date: .numeric, time: .shortened)) 开始。"
    }

    public func scan(execute: Bool) async throws {
        if scanning { rescanRequested = true; return }
        scanning = true
        defer { scanning = false }
        repeat {
            rescanRequested = false
            let events = try discover(execute: execute)
            // Ambiguous external UIDs must not collapse two submissions into one execution.
            let counts = Dictionary(grouping: events, by: \.identity).mapValues(\.count)
            for candidate in events {
                try Task.checkCancellation()
                guard counts[candidate.identity] == 1 else { log("跳过身份重复的日程。"); continue }
                guard let status = candidate.status, status == .pending || status == .running else { continue }
                if !execute {
                    log("预览：\(digest(candidate.identity).prefix(12)) 状态=\(status.rawValue) 已记录=\(ledger[candidate.taskKey] != nil)")
                    continue
                }
                // Never modify invitations or any occurrence of a recurring series.
                // These cannot safely receive rejection feedback through EventKit either.
                if candidate.recurring || candidate.hasAttendees {
                    if ledger[candidate.taskKey]?.status != .waiting {
                        let reason = "跳过重复/邀请日程；请创建无参与人的独立任务。"
                        try ledger.put(candidate.taskKey, TaskRecord(event: StoredEvent(candidate), runID: UUID().uuidString,
                            status: .waiting, feedback: reason, needsWriteback: false, updatedAt: clock()))
                        log(reason + " id=\(digest(candidate.identity).prefix(12))")
                    }
                    continue
                }
                if let existing = ledger[candidate.taskKey], existing.status != .pending {
                    if existing.needsWriteback || candidate.status == .pending {
                        try writeback(candidate, key: candidate.taskKey, record: existing)
                    }
                    continue
                }
                guard let fresh = try calendar.current(candidate), fresh == candidate else { continue }
                // Orphaned running events must also never be executed automatically.
                if status == .running {
                    try reject(fresh, "日程显示执行中，但本机没有对应记录；请先核对，增加提交版本后再提交。")
                    continue
                }
                let submission: Submission
                let model: String?
                do { submission = try Submission(event: fresh); model = try config.route(submission) }
                catch { try reject(fresh, error.localizedDescription); continue }
                // Gate before calendar claim or process creation; moving a queued task updates metadata only.
                if fresh.isScheduled, fresh.start > clock() { continue }
                do { try await run(fresh, submission: submission, model: model) }
                catch BridgeError.conflict { log("检测到日程修改冲突，保留当前内容。") }
            }
        } while rescanRequested
    }

    private func reject(_ event: EventSnapshot, _ reason: String) throws {
        var record = TaskRecord(event: StoredEvent(event), runID: ledger[event.taskKey]?.runID ?? UUID().uuidString, status: .waiting,
                                feedback: reason, needsWriteback: true, updatedAt: clock())
        record.title = event.cleanTitle
        record.receivedAt = ledger[event.taskKey]?.receivedAt ?? clock()
        record.finishedAt = clock()
        try ledger.put(event.taskKey, record)
        try writeback(event, key: event.taskKey, record: record)
    }

    private func run(_ event: EventSnapshot, submission: Submission, model: String?) async throws {
        let runID = ledger[event.taskKey]?.runID ?? UUID().uuidString
        let directory = ledger.directory.appendingPathComponent("runs/\(runID)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        var record = TaskRecord(event: StoredEvent(event), runID: runID, status: .running,
                                feedback: "运行编号：\(runID)\n模型：\(model ?? "Codex 默认")",
                                needsWriteback: true, updatedAt: clock())
        record.title = event.cleanTitle
        record.model = model
        record.scheduledFor = event.isScheduled ? event.start : nil
        record.receivedAt = ledger[event.taskKey]?.receivedAt ?? clock()
        // Persist claim BEFORE writing Calendar or spawning a process.
        try ledger.put(event.taskKey, record)
        let claimed: EventSnapshot
        do {
            claimed = try calendar.update(event, status: .running, feedback: record.feedback)
        } catch {
            record.status = .waiting
            record.finishedAt = clock()
            record.feedback = "未能确认日历接单写入，未启动执行。请核对后增加提交版本重新提交。\n运行编号：\(runID)"
            try ledger.put(event.taskKey, record)
            throw error
        }
        // A calendar edit can land between claim and process launch.
        guard try calendar.current(claimed) == claimed else {
            record.status = .waiting; record.feedback = "接单后日程发生变化，未启动执行。"
            record.finishedAt = clock()
            try ledger.put(event.taskKey, record)
            return
        }
        log("开始执行 run=\(runID) model=\(model ?? "default")")
        record.startedAt = clock()
        record.updatedAt = clock()
        try ledger.put(event.taskKey, record)
        let threadReporter = runner as? TaskThreadReporting
        threadReporter?.setThreadHandler { [weak self] id in
            guard let self, CodexThreadLink.url(id) != nil,
                  var current = self.ledger[event.taskKey], current.runID == runID,
                  current.status == .running, current.codexThreadID == nil else { return }
            current.codexThreadID = id
            try? self.ledger.put(event.taskKey, current)
            if self.config.codexGUI == true {
                self.codexNaming.enqueue(executable: self.config.codexPath, threadID: id, title: current.displayTitle ?? event.cleanTitle)
            }
        }
        defer { threadReporter?.setThreadHandler(nil) }
        let reporter = runner as? TaskTitleReporting
        reporter?.setTitleHandler { [weak self] title in
            guard let self, let title = TaskTitleParser.normalized(title),
                  var current = self.ledger[event.taskKey], current.runID == runID,
                  current.status == .running, current.displayTitle == nil else { return }
            current.displayTitle = title
            current.codexThreadID = current.codexThreadID ?? CodexThreadLink.readID(directory: directory)
            if self.config.codexGUI == true, let id = current.codexThreadID {
                self.codexNaming.enqueue(executable: self.config.codexPath, threadID: id, title: title)
            }
            // Naming is display metadata only. Failure must never stop the task.
            do { try self.ledger.put(event.taskKey, current) }
            catch { self.log("任务简称保存失败 run=\(runID)") }
        }
        defer { reporter?.setTitleHandler(nil) }
        let outcome: ExecutionOutcome
        do { outcome = try await runner.execute(prompt: submission.prompt, model: model, runDirectory: directory) }
        catch is CancellationError { outcome = ExecutionOutcome(.waiting, "执行被停止，可能已有部分操作，请核对产物后再提交新版本。") }
        catch { outcome = ExecutionOutcome(.failed, "执行器异常：\(error.localizedDescription)") }
        record.displayTitle = ledger[event.taskKey]?.displayTitle
        record.codexThreadID = ledger[event.taskKey]?.codexThreadID ?? CodexThreadLink.readID(directory: directory)
        if config.codexGUI == true, let id = record.codexThreadID {
            codexNaming.enqueue(executable: config.codexPath, threadID: id, title: record.displayTitle ?? event.cleanTitle)
        }
        record.status = outcome.status == .running || outcome.status == .pending ? .waiting : outcome.status
        record.feedback = "\(outcome.summary)\n\n运行编号：\(runID)\n模型：\(model ?? "Codex 默认")\n更新时间：\(ISO8601DateFormatter().string(from: clock()))"
        record.updatedAt = clock()
        record.finishedAt = clock()
        record.needsWriteback = true
        // Persist terminal outcome BEFORE feedback; a writeback retry must not rerun Codex.
        try ledger.put(event.taskKey, record)
        try writeback(claimed, key: event.taskKey, record: record)
        log("执行结束 run=\(runID) status=\(record.status.rawValue)")
    }

    private func writeback(_ original: EventSnapshot, key: String, record: TaskRecord) throws {
        guard let fresh = try calendar.current(original), fresh.identity == record.event.identity,
              fresh.fingerprint == record.event.fingerprint,
              record.scheduledFor == nil || fresh.start == record.scheduledFor,
              fresh.status == .pending || fresh.status == .running else {
            log("反馈待处理：日程已修改或不再处于待执行/执行中，未覆盖。")
            return
        }
        do {
            _ = try calendar.update(fresh, status: record.status, feedback: record.feedback, completedAt: record.finishedAt)
            var written = record; written.needsWriteback = false
            try ledger.put(key, written)
        } catch BridgeError.conflict { log("反馈写回遇到并发编辑，保留本地结果。") }
        catch { log("反馈写回暂时失败；将重试扫描，不重新执行任务。"); throw error }
    }
}
