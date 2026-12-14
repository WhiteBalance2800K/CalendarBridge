import XCTest
@testable import CalendarBridgeCore

final class TaskTitleTests: XCTestCase {
    func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TaskTitle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    func message(_ text: String, kind: String = "agent_message") throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: ["type": "item.completed", "item": ["type": kind, "text": text]])
        data.append(10); return data
    }
    func testParserAcceptsOnlyShortAgentMessageTitle() throws {
        XCTAssertEqual(TaskTitleParser.title(in: try message("任务简称：化学反应知识交互讲解")), "化学反应知识交互讲解")
        XCTAssertEqual(TaskTitleParser.title(in: try message("任务简称: **岳西开店调研**\n现在开始工作")), "岳西开店调研")
        XCTAssertNil(TaskTitleParser.title(in: try message("任务简称：化学反应讲解", kind: "command_execution")))
        XCTAssertNil(TaskTitleParser.title(in: try message("先工作\n任务简称：化学反应讲解")))
        XCTAssertNil(TaskTitleParser.normalized("过短"))
        XCTAssertNil(TaskTitleParser.normalized(String(repeating: "字", count: 17)))
        XCTAssertNil(TaskTitleParser.normalized("不能\n跨行标题"))
    }
    func testFileCreationSplitUTF8AndLiveTitleBeforeFinish() async throws {
        let root = try root(), file = root.appendingPathComponent("events.jsonl")
        let found = expectation(description: "live alias without process exit")
        let monitor = LiveTaskTitleMonitor(file: file) { value in
            XCTAssertEqual(value, "化学反应知识交互讲解"); found.fulfill()
        }
        monitor.start(); defer { monitor.finish() }
        let data = try message("任务简称：化学反应知识交互讲解")
        try Data(data.prefix(15)).write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd(); try handle.write(contentsOf: data.dropFirst(15)); try handle.close()
        await fulfillment(of: [found], timeout: 2)
        XCTAssertEqual(monitor.finish(), "化学反应知识交互讲解")
    }
    func testOversizedLinesIgnoredFirstTitleWinsAndFinalLineCanLackNewline() throws {
        let root = try root(), file = root.appendingPathComponent("events.jsonl")
        var data = Data(repeating: 65, count: 100_000); data.append(10)
        data.append(try message("任务简称：首次有效任务名称"))
        data.append(try message("任务简称：后续不能覆盖名称"))
        try data.write(to: file)
        let monitor = LiveTaskTitleMonitor(file: file) { _ in }
        monitor.start(); XCTAssertEqual(monitor.finish(), "首次有效任务名称")
        try Data(try message("任务简称：没有尾部换行标题").dropLast()).write(to: file)
        let last = LiveTaskTitleMonitor(file: file) { _ in }
        last.start(); XCTAssertEqual(last.finish(), "没有尾部换行标题")
    }
    @MainActor func testRunnerStreamsTitleToLedgerBeforeCompletionAndPreservesOriginalIdentity() async throws {
        let root = try root(), fake = root.appendingPathComponent("fake-codex")
        let script = """
        #!/bin/sh
        while [ "$#" -gt 0 ]; do
          case "$1" in --output-last-message) shift; result="$1";; esac
          shift
        done
        cat >/dev/null
        /usr/bin/printf '%s\\n' '{"type":"item.completed","item":{"type":"agent_message","text":"任务简称：化学反应知识交互讲解"}}'
        sleep 2
        printf '执行完成' > "$result"
        """
        try Data(script.utf8).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
        let c = Configuration(codexPath: fake.path, workspace: root.appendingPathComponent("workspace").path, stateDirectory: root.appendingPathComponent("state").path)
        let original = EventSnapshot(eventID: "local", externalID: "cloud", calendarID: "calendar", title: "执行：做一份关于各种化学反应知识的交互讲解网页")
        let calendar = MemoryCalendar([original]), runner = CodexRunner(config: c)
        let ledger = try Ledger(directory: URL(fileURLWithPath: c.stateDirectory))
        let engine = Engine(calendar: calendar, runner: runner, ledger: ledger, config: c)
        let work = Task { try await engine.scan(execute: true) }
        var live: TaskRecord?
        for _ in 0..<150 {
            if let record = ledger[original.taskKey], record.displayTitle != nil { live = record; break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(live?.status, .running)
        XCTAssertEqual(live?.displayTitle, "化学反应知识交互讲解")
        try await work.value
        let finished = try XCTUnwrap(ledger[original.taskKey])
        XCTAssertEqual(finished.displayTitle, "化学反应知识交互讲解")
        XCTAssertEqual(finished.title, original.cleanTitle)
        XCTAssertEqual(calendar.items[0].taskKey, original.taskKey)
        XCTAssertEqual(calendar.items[0].cleanTitle, original.cleanTitle)
        XCTAssertEqual(finished.status, .completed)
        let configURL = root.appendingPathComponent("config.json")
        try JSONEncoder().encode(c).write(to: configURL)
        let snapshot = try await TaskHistoryReader().overview(configURL: configURL)
        XCTAssertEqual(snapshot.entries.first?.displayTitle, "化学反应知识交互讲解")
        XCTAssertEqual(snapshot.entries.first?.title, original.cleanTitle)
        try await engine.scan(execute: true)
        XCTAssertEqual(ledger.records.count, 1)
    }
    @MainActor func testMissingTitleDoesNotBlockCompletionAndOldRecordsUseTwentyCharacters() async throws {
        let root = try root()
        let c = Configuration(codexPath: "/bin/true", workspace: root.appendingPathComponent("workspace").path, stateDirectory: root.appendingPathComponent("state").path)
        let event = EventSnapshot(eventID: "local", externalID: "cloud", calendarID: "calendar", title: "执行：" + String(repeating: "字", count: 25))
        let calendar = MemoryCalendar([event]), runner = StubRunner()
        let ledger = try Ledger(directory: URL(fileURLWithPath: c.stateDirectory))
        try await Engine(calendar: calendar, runner: runner, ledger: ledger, config: c).scan(execute: true)
        XCTAssertEqual(calendar.items[0].status, .completed); XCTAssertNil(ledger[event.taskKey]?.displayTitle)
        let configURL = root.appendingPathComponent("config.json")
        try JSONEncoder().encode(c).write(to: configURL)
        let snapshot = try await TaskHistoryReader().overview(configURL: configURL)
        XCTAssertEqual(snapshot.entries.first?.displayTitle.count, 20)
    }
}


extension TaskTitleTests {
    @MainActor func testLateTitleFromPreviousRunCannotRenameNextTask() async throws {
        final class ReportingRunner: TaskExecuting, TaskTitleReporting {
            var handler: ((String) -> Void)?
            var previous: ((String) -> Void)?
            var calls = 0
            func setTitleHandler(_ handler: ((String) -> Void)?) { self.handler = handler }
            func execute(prompt: String, model: String?, runDirectory: URL) async throws -> ExecutionOutcome {
                calls += 1
                previous?("旧任务延迟回调名称")
                handler?(calls == 1 ? "第一项任务简短名称" : "第二项任务简短名称")
                previous = handler
                return ExecutionOutcome(.completed, "done")
            }
        }
        let root = try root()
        let c = Configuration(codexPath: "/bin/true", workspace: root.appendingPathComponent("workspace").path, stateDirectory: root.appendingPathComponent("state").path)
        let first = EventSnapshot(eventID: "one", externalID: "one", calendarID: "calendar", title: "执行：第一项任务")
        let second = EventSnapshot(eventID: "two", externalID: "two", calendarID: "calendar", title: "执行：第二项任务")
        let calendar = MemoryCalendar([first, second]), runner = ReportingRunner()
        let ledger = try Ledger(directory: URL(fileURLWithPath: c.stateDirectory))
        try await Engine(calendar: calendar, runner: runner, ledger: ledger, config: c).scan(execute: true)
        XCTAssertEqual(ledger[first.taskKey]?.displayTitle, "第一项任务简短名称")
        XCTAssertEqual(ledger[second.taskKey]?.displayTitle, "第二项任务简短名称")
        runner.previous?("执行结束后的迟到消息")
        XCTAssertEqual(ledger[second.taskKey]?.displayTitle, "第二项任务简短名称")
    }
}
