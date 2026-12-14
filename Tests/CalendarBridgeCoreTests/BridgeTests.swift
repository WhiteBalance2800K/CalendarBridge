import XCTest
import Darwin
@testable import CalendarBridgeCore

@MainActor final class MemoryCalendar: CalendarAccess {
    var items: [EventSnapshot]
    var writes = 0
    var failFinalWrite = false
    var refuseUnsafeWrites = true
    init(_ items: [EventSnapshot]) { self.items = items }
    func events() throws -> [EventSnapshot] { items }
    func current(_ event: EventSnapshot) throws -> EventSnapshot? { items.first { $0.identity == event.identity } }
    func update(_ expected: EventSnapshot, status: TaskStatus, feedback: String) throws -> EventSnapshot {
        try update(expected, status: status, feedback: feedback, completedAt: nil)
    }
    func update(_ expected: EventSnapshot, status: TaskStatus, feedback: String, completedAt: Date?) throws -> EventSnapshot {
        guard let index = items.firstIndex(where: { $0.identity == expected.identity }), items[index] == expected else { throw BridgeError.conflict }
        if refuseUnsafeWrites && (expected.recurring || expected.hasAttendees) { throw BridgeError.conflict }
        if failFinalWrite && status != .running { throw NSError(domain: "offline", code: 1) }
        items[index] = expected.updated(status: status, feedback: feedback, completedAt: completedAt)
        writes += 1
        return items[index]
    }
}

@MainActor final class StubRunner: TaskExecuting {
    var calls = 0
    var outcome = ExecutionOutcome(.completed, "模拟执行完成")
    var duringRun: (() -> Void)?
    func execute(prompt: String, model: String?, runDirectory: URL) async throws -> ExecutionOutcome {
        calls += 1
        duringRun?()
        return outcome
    }
}

final class BridgeTests: XCTestCase {
    func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("CalendarBridgeTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    func event(_ title: String = "执行：整理笔记", notes: String = "模型：auto\n提交版本：1") -> EventSnapshot {
        EventSnapshot(eventID: "local-1", externalID: "cloud-1", calendarID: "calendar-1", title: title, notes: notes)
    }
    func testExecutionPrefixAcceptsBothColonsAndKeepsLegacyIdentity() {
        let original = event()
        for title in ["执行：整理笔记", "执行:整理笔记", " 执行: 整理笔记 ", "[待执行] 整理笔记", "【待执行】整理笔记", "［待执行］整理笔记"] {
            let variant = event(title)
            XCTAssertEqual(variant.status, .pending)
            XCTAssertEqual(variant.taskKey, original.taskKey)
        }
        XCTAssertNil(event("执行整理笔记").status)
        XCTAssertNil(event("明天执行：整理笔记").status)
        XCTAssertEqual(original.updated(status: .running, feedback: "").title, "执行中： 整理笔记")
    }
    func testCalendarNameIgnoresSpacesWidthAndCaseButRejectsAmbiguity() throws {
        let calendars = [CalendarDescriptor(id: "one", name: "ai　任 务")]
        XCTAssertEqual(try CalendarMatcher.select(calendars, name: "AI 任务", identifier: nil), 0)
        XCTAssertEqual(try CalendarMatcher.select(calendars, name: "renamed", identifier: "one"), 0)
        XCTAssertEqual(try CalendarMatcher.select(calendars, name: "AI任务", identifier: "stale"), 0)
        XCTAssertThrowsError(try CalendarMatcher.select(calendars + [CalendarDescriptor(id: "two", name: "AI任务")], name: "AI 任务", identifier: nil))
    }
    func config(_ root: URL) -> Configuration {
        Configuration(codexPath: "/usr/bin/true", workspace: root.appendingPathComponent("workspace").path, stateDirectory: root.appendingPathComponent("state").path)
    }

    func testFingerprintIgnoresMachineFeedbackAndStatusButIncludesRevision() {
        let original = event()
        let updated = original.updated(status: .completed, feedback: "完成")
        XCTAssertEqual(original.taskKey, updated.taskKey)
        var next = updated; next.notes = "模型：auto\n提交版本：2"
        XCTAssertNotEqual(original.taskKey, next.taskKey)
        var localIDChanged = original; localIDChanged.eventID = "local-2"
        XCTAssertEqual(original.taskKey, localIDChanged.taskKey)
    }
    func testModelRoutingAndAllowlist() throws {
        var c = config(try temporary())
        c.models = ["luna":"light-model", "sol":"standard-model", "astra":"deep-model", "terra":"terra-model"]
        try c.validate()
        XCTAssertEqual(try c.route(Submission(event: event())), "light-model")
        XCTAssertEqual(try c.route(Submission(event: event("[待执行] 调试 Swift 代码"))), "standard-model")
        XCTAssertEqual(try c.route(Submission(event: event("[待执行] 深入分析架构"))), "deep-model")
        XCTAssertEqual(try c.route(Submission(event: event(notes: "模型：Sol"))), "standard-model")
        XCTAssertThrowsError(try c.route(Submission(event: event(notes: "模型：--bad"))))
    }
    func testInvalidSubmissions() {
        XCTAssertThrowsError(try Submission(event: event(notes: "模型：Sol\nmodel: Luna")))
        var repeated = event(); repeated.recurring = true
        XCTAssertThrowsError(try Submission(event: repeated))
        var invitation = event(); invitation.hasAttendees = true
        XCTAssertThrowsError(try Submission(event: invitation))
        var unsynced = event(); unsynced.externalID = ""
        XCTAssertThrowsError(try Submission(event: unsynced))
    }
    func testUnsafeConfigurationRejected() throws {
        var c = config(try temporary()); c.sandbox = "danger-full-access"
        XCTAssertThrowsError(try c.validate())
        c.sandbox = "workspace-write"; c.models = ["light":"anything"]
        XCTAssertThrowsError(try c.validate())
    }
    func testStateCannotBeInsideModelWorkspaceEvenThroughSymlink() throws {
        let root = try temporary()
        var c = config(root)
        c.stateDirectory = c.workspace + "/state"
        XCTAssertThrowsError(try c.validate())
        try FileManager.default.createDirectory(atPath: c.workspace, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: c.workspace)
        c.stateDirectory = link.appendingPathComponent("state").path
        XCTAssertThrowsError(try c.validate())
    }
    func testDanglingSymlinkCannotHideOverlappingDirectories() throws {
        let root = try temporary()
        var c = config(root)
        let alias = root.appendingPathComponent("dangling")
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: c.workspace)
        c.stateDirectory = alias.appendingPathComponent("state").path
        XCTAssertThrowsError(try c.validate())
    }
    @MainActor func testPreviewNeverExecutesOrWritesCalendar() async throws {
        let root = try temporary(), c = config(root)
        let calendar = MemoryCalendar([event()]), runner = StubRunner()
        let ledger = try Ledger(directory: root.appendingPathComponent("state"), recoverInterrupted: false)
        let engine = Engine(calendar: calendar, runner: runner, ledger: ledger, config: c)
        try await engine.scan(execute: false)
        XCTAssertEqual(runner.calls, 0); XCTAssertEqual(calendar.writes, 0)
        XCTAssertTrue(ledger.records.isEmpty)
    }
    @MainActor func testDuplicateNotificationsAndResubmissionDoNotReplay() async throws {
        let root = try temporary(), c = config(root)
        let calendar = MemoryCalendar([event()]), runner = StubRunner()
        let ledger = try Ledger(directory: root.appendingPathComponent("state"))
        let engine = Engine(calendar: calendar, runner: runner, ledger: ledger, config: c)
        try await engine.scan(execute: true)
        XCTAssertEqual(calendar.items[0].status, .completed)
        calendar.items[0].title = "[待执行] 整理笔记"
        for _ in 0..<5 { try await engine.scan(execute: true) }
        XCTAssertEqual(runner.calls, 1)
        calendar.items[0].notes = "提交版本：2"
        calendar.items[0].title = "[待执行] 整理笔记"
        try await engine.scan(execute: true)
        XCTAssertEqual(runner.calls, 2)
    }
    @MainActor func testPhoneEditDuringExecutionIsPreserved() async throws {
        let root = try temporary(), c = config(root)
        let calendar = MemoryCalendar([event()]), runner = StubRunner()
        runner.duringRun = { calendar.items[0].notes = "手机端的新要求" }
        let ledger = try Ledger(directory: root.appendingPathComponent("state"))
        let engine = Engine(calendar: calendar, runner: runner, ledger: ledger, config: c)
        try await engine.scan(execute: true)
        XCTAssertEqual(calendar.items[0].notes, "手机端的新要求")
        XCTAssertEqual(calendar.items[0].status, .running)
        XCTAssertTrue(ledger.records.values.first!.needsWriteback)
    }
    @MainActor func testWritebackFailureRetriesOnlyFeedback() async throws {
        let root = try temporary(), c = config(root)
        let calendar = MemoryCalendar([event()]), runner = StubRunner()
        calendar.failFinalWrite = true
        let ledger = try Ledger(directory: root.appendingPathComponent("state"))
        let engine = Engine(calendar: calendar, runner: runner, ledger: ledger, config: c)
        do { try await engine.scan(execute: true); XCTFail("应暴露写回错误以安排重试") } catch {}
        calendar.failFinalWrite = false
        try await engine.scan(execute: true)
        XCTAssertEqual(runner.calls, 1); XCTAssertEqual(calendar.items[0].status, .completed)
    }
    @MainActor func testFailedExecutionNeverBecomesCompleted() async throws {
        let root = try temporary(), c = config(root)
        let calendar = MemoryCalendar([event()]), runner = StubRunner()
        runner.outcome = ExecutionOutcome(.failed, "失败")
        let ledger = try Ledger(directory: root.appendingPathComponent("state"))
        let engine = Engine(calendar: calendar, runner: runner, ledger: ledger, config: c)
        try await engine.scan(execute: true)
        XCTAssertEqual(calendar.items[0].status, .failed)
        try await engine.scan(execute: true)
        XCTAssertEqual(runner.calls, 1)
    }
    @MainActor func testReceiptAndStartFinishTimesAreSeparateAndPersisted() async throws {
        let root = try temporary(); var c = config(root)
        c.models = ["luna":"light-model", "sol":"standard-model", "astra":"deep-model", "terra":"terra-model"]
        let calendar = MemoryCalendar([event()]), runner = StubRunner()
        let ledger = try Ledger(directory: root.appendingPathComponent("state"))
        let engine = Engine(calendar: calendar, runner: runner, ledger: ledger, config: c)
        try engine.discover(execute: true)
        let queued = try XCTUnwrap(ledger.records.values.first)
        XCTAssertEqual(queued.status, .pending)
        XCTAssertNotNil(queued.receivedAt); XCTAssertNil(queued.startedAt); XCTAssertNil(queued.finishedAt)
        XCTAssertEqual(queued.model, "light-model")
        XCTAssertEqual(queued.title, "整理笔记")
        XCTAssertEqual(runner.calls, 0)
        try await engine.scan(execute: true)
        let ended = try XCTUnwrap(ledger.records.values.first)
        XCTAssertEqual(ended.runID, queued.runID)
        XCTAssertEqual(ended.receivedAt, queued.receivedAt)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(ended.startedAt), try XCTUnwrap(ended.receivedAt))
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(ended.finishedAt), try XCTUnwrap(ended.startedAt))
        let snapshot = try Ledger.snapshot(directory: root.appendingPathComponent("state"))
        XCTAssertEqual(snapshot.values.first?.runID, ended.runID) // Read alongside the live exclusive writer.
    }
    func testLegacyRecordDecodesWithoutInventingTiming() throws {
        let json = #"{"event":{"identity":"a","fingerprint":"b"},"runID":"old","status":"等待确认","feedback":"old","needsWriteback":false,"updatedAt":123}"#
        let record = try JSONDecoder().decode(TaskRecord.self, from: Data(json.utf8))
        XCTAssertNil(record.receivedAt); XCTAssertNil(record.startedAt); XCTAssertNil(record.finishedAt)
        XCTAssertNil(record.title); XCTAssertNil(record.model)
    }
    func testLogTailIsBoundedAndHandlesMissingFile() throws {
        let root = try temporary(), file = root.appendingPathComponent("log")
        XCTAssertEqual(LogReader.tail(file), "暂无日志。")
        try Data((String(repeating: "old\n", count: 100) + "latest\n").utf8).write(to: file)
        let tail = LogReader.tail(file, maximumBytes: 20)
        XCTAssertTrue(tail.contains("latest")); XCTAssertLessThanOrEqual(tail.utf8.count, 20)
    }
    func testProcessRuntimeMarksCurrentPIDAliveAndFinishedStopped() {
        var runtime = ProcessRuntime(pid: getpid())
        XCTAssertTrue(runtime.isRunning)
        runtime.finishedAt = Date()
        XCTAssertFalse(runtime.isRunning)
    }
    func testPIDReuseCannotMasqueradeAsOriginalProcess() {
        var runtime = ProcessRuntime(pid: getpid())
        XCTAssertTrue(runtime.isRunning)
        runtime.identity?.seconds += 1
        XCTAssertFalse(runtime.isRunning)
    }
    @MainActor func testWithdrawnAndReplacedQueuedTasksAreTerminatedWithoutExecution() throws {
        let root = try temporary(), c = config(root)
        let original = event()
        let calendar = MemoryCalendar([original]), runner = StubRunner()
        let ledger = try Ledger(directory: root.appendingPathComponent("state"))
        let engine = Engine(calendar: calendar, runner: runner, ledger: ledger, config: c)
        try engine.discover(execute: true)
        calendar.items[0].notes = "提交版本：2"
        try engine.discover(execute: true)
        XCTAssertEqual(ledger[original.taskKey]?.status, .waiting)
        XCTAssertNil(ledger[original.taskKey]?.startedAt)
        XCTAssertEqual(ledger[calendar.items[0].taskKey]?.status, .pending)
        calendar.items = []
        try engine.discover(execute: true)
        XCTAssertFalse(ledger.records.values.contains { $0.status == .pending })
        XCTAssertEqual(runner.calls, 0)
    }
    func testDuplicateWatchDoesNotOverwriteServiceOwner() async throws {
        let root = try temporary(), c = config(root)
        let directory = URL(fileURLWithPath: c.stateDirectory)
        let ledger = try Ledger(directory: directory)
        let runtimeURL = directory.appendingPathComponent("service.json")
        try ServiceRuntime(calendarName: "original owner", execute: true).save(to: runtimeURL)
        let before = try Data(contentsOf: runtimeURL)
        let configURL = root.appendingPathComponent("config.json")
        try JSONEncoder().encode(c).write(to: configURL)
        let input = root.appendingPathComponent("input")
        try Data().write(to: input)
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let result = try await Command.run(executable: project.appendingPathComponent(".build/debug/calendarbridge").path,
                                           arguments: ["watch", "--config", configURL.path], environment: ProcessInfo.processInfo.environment,
                                           cwd: root.path, stdin: input, stdout: root.appendingPathComponent("out"),
                                           stderr: root.appendingPathComponent("err"), timeout: 10)
        XCTAssertEqual(result.exitCode, 1)
        XCTAssertEqual(try Data(contentsOf: runtimeURL), before)
        withExtendedLifetime(ledger) {}
    }
    func testCrashRecoveryNeverReplaysRunningTask() throws {
        let directory = try temporary().appendingPathComponent("state")
        do {
            let ledger = try Ledger(directory: directory)
            let e = event()
            try ledger.put(e.taskKey, TaskRecord(event: StoredEvent(e), runID: "old-run", status: .running,
                                                feedback: "running", needsWriteback: true, updatedAt: Date()))
        }
        let reopened = try Ledger(directory: directory)
        XCTAssertEqual(reopened.records.values.first!.status, .waiting)
        XCTAssertTrue(reopened.records.values.first!.needsWriteback)
    }
    func testExclusiveLockAndCorruptionFailClosed() throws {
        let directory = try temporary().appendingPathComponent("state")
        do {
            let first = try Ledger(directory: directory)
            XCTAssertThrowsError(try Ledger(directory: directory))
            withExtendedLifetime(first) {}
        }
        try Data("broken".utf8).write(to: directory.appendingPathComponent("ledger.json"))
        XCTAssertThrowsError(try Ledger(directory: directory))
    }
    @MainActor func testAmbiguousUIDsAndOrphanedRunningDoNotExecute() async throws {
        let root = try temporary(), c = config(root)
        let e = event(), runner = StubRunner()
        let calendar = MemoryCalendar([e, e])
        let ledger = try Ledger(directory: root.appendingPathComponent("state"))
        let engine = Engine(calendar: calendar, runner: runner, ledger: ledger, config: c)
        try await engine.scan(execute: true)
        XCTAssertEqual(runner.calls, 0)
        calendar.items = [e.updated(status: .running, feedback: "orphan")]
        try await engine.scan(execute: true)
        XCTAssertEqual(runner.calls, 0); XCTAssertEqual(calendar.items[0].status, .waiting)
    }
    @MainActor func testUnsafeEventDoesNotBlockLaterValidTask() async throws {
        let root = try temporary(), c = config(root)
        var unsafe = event(); unsafe.recurring = true
        var valid = event("[待执行] 合法任务"); valid.externalID = "cloud-2"
        let calendar = MemoryCalendar([unsafe, valid]), runner = StubRunner()
        let ledger = try Ledger(directory: root.appendingPathComponent("state"))
        let engine = Engine(calendar: calendar, runner: runner, ledger: ledger, config: c)
        try await engine.scan(execute: true)
        XCTAssertEqual(runner.calls, 1)
        XCTAssertEqual(calendar.items[0].status, .pending)
        XCTAssertEqual(calendar.items[1].status, .completed)
        XCTAssertFalse(ledger[unsafe.taskKey]!.needsWriteback)
    }
    func testCommandUsesLiteralArgumentsAndCapturesExitStatus() async throws {
        let root = try temporary(), input = root.appendingPathComponent("input")
        try Data("task".utf8).write(to: input)
        let out = root.appendingPathComponent("out"), err = root.appendingPathComponent("err")
        let result = try await Command.run(executable: "/usr/bin/printf", arguments: ["%s", "$(touch /should-not-exist); 中文"], environment: ["PATH":"/usr/bin:/bin"], cwd: root.path, stdin: input, stdout: out, stderr: err, timeout: 5)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(try String(contentsOf: out), "$(touch /should-not-exist); 中文")
    }
    func testCommandTimeoutStopsProcessGroup() async throws {
        let root = try temporary(), input = root.appendingPathComponent("input")
        try Data().write(to: input)
        let started = Date()
        let result = try await Command.run(executable: "/bin/sh", arguments: ["-c", "sleep 20 & wait"], environment: ["PATH":"/usr/bin:/bin"], cwd: root.path, stdin: input, stdout: root.appendingPathComponent("out"), stderr: root.appendingPathComponent("err"), timeout: 0.2)
        XCTAssertTrue(result.timedOut); XCTAssertNotEqual(result.exitCode, 0)
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
    }
    func testCommandCancellationStopsPromptly() async throws {
        let root = try temporary(), input = root.appendingPathComponent("input")
        try Data().write(to: input)
        let task = Task {
            try await Command.run(executable: "/bin/sleep", arguments: ["20"], environment: ["PATH":"/usr/bin:/bin"], cwd: root.path, stdin: input, stdout: root.appendingPathComponent("out"), stderr: root.appendingPathComponent("err"), timeout: 30)
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        task.cancel()
        do { _ = try await task.value; XCTFail("应取消") } catch is CancellationError {} catch { XCTFail("\(error)") }
    }
    func testParentSIGKILLClosesLifelineAndStopsWorker() async throws {
        let root = try temporary()
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let host = Process()
        host.executableURL = project.appendingPathComponent(".build/debug/CommandHarness")
        host.arguments = [root.path]
        try host.run()
        defer { if host.isRunning { host.terminate() } }
        let pidFile = root.appendingPathComponent("worker.pid")
        for _ in 0..<50 {
            if FileManager.default.fileExists(atPath: pidFile.path) { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let workerText = try String(contentsOf: pidFile).trimmingCharacters(in: .whitespacesAndNewlines)
        let workerPID = try XCTUnwrap(Int32(workerText))
        XCTAssertEqual(kill(host.processIdentifier, SIGKILL), 0)
        host.waitUntilExit()
        var stillRunning = true
        for _ in 0..<50 {
            if kill(workerPID, 0) != 0 { stillRunning = false; break }
            let ps = Process(), pipe = Pipe()
            ps.executableURL = URL(fileURLWithPath: "/bin/ps")
            ps.arguments = ["-o", "stat=", "-p", String(workerPID)]
            ps.standardOutput = pipe
            try ps.run()
            let state = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            ps.waitUntilExit()
            if state.isEmpty || state.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("Z") {
                stillRunning = false; break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        if stillRunning { kill(workerPID, SIGKILL) }
        XCTAssertFalse(stillRunning, "父进程被 SIGKILL 后，执行进程必须停止")
    }
    @MainActor func testCodexRunnerWithFakeExecutableEndToEnd() async throws {
        let root = try temporary(), run = root.appendingPathComponent("run")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        let fake = root.appendingPathComponent("fake-codex")
        // A normal text response succeeds without files, hashes or a schema.
        let script = """
        #!/bin/sh
        printf '%s\\n' "$@" > "\(root.path)/arguments"
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --output-schema) exit 91;;
            --output-last-message) shift; result="$1";;
          esac
          shift
        done
        cat > "\(root.path)/prompt"
        printf '这是一段普通回复，没有生成任何文件。' > "$result"
        """
        try Data(script.utf8).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
        var c = config(root); c.codexPath = fake.path
        c.writableDirectories = [root.appendingPathComponent("reports").path]
        let outcome = try await CodexRunner(config: c).execute(prompt: "test", model: "fake-model", runDirectory: run)
        XCTAssertEqual(outcome.status, .completed)
        XCTAssertTrue(outcome.summary.contains("普通回复"))
        let arguments = try String(contentsOf: root.appendingPathComponent("arguments"))
        XCTAssertTrue(arguments.contains("--model\nfake-model"))
        XCTAssertTrue(arguments.contains("--add-dir\n" + c.writableDirectories![0]))
        XCTAssertFalse(arguments.contains("--output-schema"))
        let prompt = try String(contentsOf: root.appendingPathComponent("prompt"))
        for removed in ["needs_attention", "SHA-256", "JSON Schema", "最终产物必须", "result.md"] {
            XCTAssertFalse(prompt.contains(removed), removed)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: run.appendingPathComponent("schema.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: URL(fileURLWithPath: c.workspace).appendingPathComponent("tasks").path))
    }
}


extension BridgeTests {
    func testCalendarWALChangeWakesWithoutEventKitNotification() async throws {
        let root = try temporary(), wal = root.appendingPathComponent("Calendar.sqlitedb-wal")
        try Data("initial".utf8).write(to: wal)
        let wake = expectation(description: "file append schedules calendar refresh")
        wake.assertForOverFulfill = false
        let monitor = CalendarChangeMonitor(directory: root, filenames: [wal.lastPathComponent], delay: 0.05) { wake.fulfill() }
        monitor.start(); defer { monitor.stop() }
        let file = try FileHandle(forWritingTo: wal)
        try file.seekToEnd(); try file.write(contentsOf: Data("new synced task".utf8)); try file.close()
        await fulfillment(of: [wake], timeout: 2)
    }
    func testCalendarMonitorReattachesAfterAtomicReplacementAndMissingWALCreation() async throws {
        let root = try temporary(), wal = root.appendingPathComponent("Calendar.sqlitedb-wal")
        let created = expectation(description: "new WAL detected")
        let replaced = expectation(description: "replacement detected")
        created.assertForOverFulfill = false; replaced.assertForOverFulfill = false
        let monitor = CalendarChangeMonitor(directory: root, filenames: [wal.lastPathComponent], delay: 0.05) {
            if (try? String(contentsOf: wal)) == "replacement" { replaced.fulfill() } else { created.fulfill() }
        }
        monitor.start(); defer { monitor.stop() }
        try Data("created".utf8).write(to: wal)
        await fulfillment(of: [created], timeout: 2)
        try Data("replacement".utf8).write(to: wal, options: .atomic)
        await fulfillment(of: [replaced], timeout: 2)
    }
    func testContinuousCalendarWritesDoNotPostponeWakeupUntilQuiet() async throws {
        let root = try temporary(), wal = root.appendingPathComponent("Calendar.sqlitedb-wal")
        try Data("initial".utf8).write(to: wal)
        let wake = expectation(description: "wake while writes continue")
        wake.assertForOverFulfill = false
        let monitor = CalendarChangeMonitor(directory: root, filenames: [wal.lastPathComponent], delay: 0.08) { wake.fulfill() }
        monitor.start(); defer { monitor.stop() }
        let writer = Task {
            for _ in 0..<30 {
                let file = try FileHandle(forWritingTo: wal)
                try file.seekToEnd(); try file.write(contentsOf: Data("x".utf8)); try file.close()
                try await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        await fulfillment(of: [wake], timeout: 0.4)
        try await writer.value
    }
}
