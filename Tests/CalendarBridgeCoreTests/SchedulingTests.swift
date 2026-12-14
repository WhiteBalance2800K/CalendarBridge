import XCTest
@testable import CalendarBridgeCore

final class SchedulingTests: XCTestCase {
    func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("CalendarSchedule-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    func config(_ root: URL) -> Configuration {
        var c = Configuration(codexPath: "/bin/true", workspace: root.appendingPathComponent("work").path, stateDirectory: root.appendingPathComponent("state").path)
        c.models = ModelFamily.defaults
        return c
    }
    func event(_ title: String = "定时：整理笔记", at date: Date) -> EventSnapshot {
        EventSnapshot(eventID: "local", externalID: "cloud", calendarID: "test", title: title, start: date, end: date.addingTimeInterval(3600))
    }
    @MainActor func testFutureScheduledTaskIsPersistedWithoutClaimAndStartsAtDueTime() async throws {
        let root = try root(), c = config(root)
        var now = Date(timeIntervalSince1970: 2_000_000_000)
        let due = now.addingTimeInterval(3600)
        let task = event(at: due), calendar = MemoryCalendar([task]), runner = StubRunner()
        let ledger = try Ledger(directory: URL(fileURLWithPath: c.stateDirectory))
        let engine = Engine(calendar: calendar, runner: runner, ledger: ledger, config: c, clock: { now })
        try await engine.scan(execute: true)
        let queued = try XCTUnwrap(ledger[task.taskKey])
        XCTAssertEqual(queued.status, .pending); XCTAssertEqual(queued.scheduledFor, due)
        XCTAssertNil(queued.startedAt); XCTAssertEqual(runner.calls, 0); XCTAssertEqual(calendar.writes, 0)
        XCTAssertEqual(engine.nextScheduledDate, due)
        now = due.addingTimeInterval(-1)
        try await engine.scan(execute: true); XCTAssertEqual(runner.calls, 0)
        now = due
        try await engine.scan(execute: true)
        XCTAssertEqual(runner.calls, 1); XCTAssertEqual(calendar.items[0].status, .completed)
        XCTAssertEqual(ledger[task.taskKey]?.runID, queued.runID)
        XCTAssertEqual(ledger[task.taskKey]?.scheduledFor, due)
        XCTAssertNil(engine.nextScheduledDate)
    }
    @MainActor func testImmediateTaskIgnoresFutureEventStartAndScheduledColonVariants() async throws {
        let root = try root(), c = config(root), now = Date()
        let calendar = MemoryCalendar([event("执行：立即任务", at: now.addingTimeInterval(3600))]), runner = StubRunner()
        let ledger = try Ledger(directory: URL(fileURLWithPath: c.stateDirectory))
        try await Engine(calendar: calendar, runner: runner, ledger: ledger, config: c).scan(execute: true)
        XCTAssertEqual(runner.calls, 1)
        for title in ["定时：整理笔记", "定时: 整理笔记", " 定时： 整理笔记 "] {
            let task = event(title, at: now)
            XCTAssertTrue(task.isScheduled); XCTAssertEqual(task.status, .pending); XCTAssertEqual(task.cleanTitle, "整理笔记")
            XCTAssertEqual(task.taskKey, event("执行：整理笔记", at: now).taskKey)
            XCTAssertEqual(task.updated(status: .running, feedback: "started").taskKey, task.taskKey)
        }
    }
    @MainActor func testRetimingPendingTaskReusesRunAndDoesNotExecuteOriginalDeadline() async throws {
        let root = try root(), c = config(root)
        var now = Date(timeIntervalSince1970: 2_000_000_000)
        let originalDue = now.addingTimeInterval(60), changedDue = now.addingTimeInterval(600)
        let task = event(at: originalDue), calendar = MemoryCalendar([task]), runner = StubRunner()
        let ledger = try Ledger(directory: URL(fileURLWithPath: c.stateDirectory))
        let engine = Engine(calendar: calendar, runner: runner, ledger: ledger, config: c, clock: { now })
        try await engine.scan(execute: true); let id = ledger[task.taskKey]?.runID
        calendar.items[0].start = changedDue
        try engine.discover(execute: true)
        XCTAssertEqual(engine.nextScheduledDate, changedDue); XCTAssertEqual(ledger[task.taskKey]?.runID, id)
        now = originalDue
        try await engine.scan(execute: true); XCTAssertEqual(runner.calls, 0)
        now = changedDue
        try await engine.scan(execute: true); XCTAssertEqual(runner.calls, 1)
    }
    @MainActor func testWithdrawalAndBodyEditCancelOldQueuedSchedule() async throws {
        let root = try root(), c = config(root), now = Date(), due = now.addingTimeInterval(100)
        let original = event(at: due), calendar = MemoryCalendar([original]), runner = StubRunner()
        let ledger = try Ledger(directory: URL(fileURLWithPath: c.stateDirectory))
        let engine = Engine(calendar: calendar, runner: runner, ledger: ledger, config: c)
        try engine.discover(execute: true)
        calendar.items[0].notes = "改成新的要求"
        try engine.discover(execute: true)
        XCTAssertEqual(ledger[original.taskKey]?.status, .waiting)
        let changed = calendar.items[0]
        XCTAssertEqual(ledger[changed.taskKey]?.status, .pending)
        calendar.items[0].title = "草稿"
        try engine.discover(execute: true)
        XCTAssertEqual(ledger[changed.taskKey]?.status, .waiting)
        XCTAssertNil(engine.nextScheduledDate); XCTAssertEqual(runner.calls, 0)
    }
    @MainActor func testQueuedTaskCanSwitchToImmediateWithoutDuplicateRun() async throws {
        let root = try root(), c = config(root), now = Date()
        let task = event(at: now.addingTimeInterval(3600)), calendar = MemoryCalendar([task]), runner = StubRunner()
        let ledger = try Ledger(directory: URL(fileURLWithPath: c.stateDirectory))
        let engine = Engine(calendar: calendar, runner: runner, ledger: ledger, config: c)
        try engine.discover(execute: true)
        let id = ledger[task.taskKey]?.runID
        calendar.items[0].title = "执行：整理笔记"
        try await engine.scan(execute: true)
        XCTAssertEqual(runner.calls, 1); XCTAssertEqual(ledger[task.taskKey]?.runID, id)
        XCTAssertNil(ledger[task.taskKey]?.scheduledFor)
    }
    @MainActor func testRestartAndOverdueCatchupDoNotReplayCompletedTaskAfterDateMove() async throws {
        let root = try root(), c = config(root), due = Date().addingTimeInterval(60)
        var now = due.addingTimeInterval(-60)
        let task = event(at: due), calendar = MemoryCalendar([task]), runner = StubRunner()
        var ledger: Ledger? = try Ledger(directory: URL(fileURLWithPath: c.stateDirectory))
        var engine: Engine? = Engine(calendar: calendar, runner: runner, ledger: ledger!, config: c, clock: { now })
        try engine!.discover(execute: true)
        let id = ledger![task.taskKey]?.runID
        engine = nil; ledger = nil
        now = due.addingTimeInterval(3600) // Restart after missing the due time while asleep/offline.
        ledger = try Ledger(directory: URL(fileURLWithPath: c.stateDirectory))
        engine = Engine(calendar: calendar, runner: runner, ledger: ledger!, config: c, clock: { now })
        try await engine!.scan(execute: true)
        XCTAssertEqual(runner.calls, 1); XCTAssertEqual(ledger![task.taskKey]?.runID, id)
        calendar.items[0].title = "定时：整理笔记"; calendar.items[0].start = now.addingTimeInterval(-1)
        try await engine!.scan(execute: true)
        XCTAssertEqual(runner.calls, 1); XCTAssertEqual(ledger!.records.count, 1)
    }
    @MainActor func testAllDayScheduledTaskRejectedAndPreviewIsReadOnly() async throws {
        let root = try root(), c = config(root)
        var task = event(at: Date().addingTimeInterval(3600)); task.allDay = true
        let calendar = MemoryCalendar([task]), runner = StubRunner()
        let ledger = try Ledger(directory: URL(fileURLWithPath: c.stateDirectory))
        let engine = Engine(calendar: calendar, runner: runner, ledger: ledger, config: c)
        try await engine.scan(execute: false)
        XCTAssertTrue(ledger.records.isEmpty); XCTAssertEqual(calendar.writes, 0)
        try await engine.scan(execute: true)
        XCTAssertEqual(runner.calls, 0); XCTAssertEqual(calendar.items[0].status, .waiting)
        XCTAssertTrue(ledger[task.taskKey]!.feedback.contains("全天"))
        XCTAssertNil(engine.nextScheduledDate)
    }
    @MainActor func testDueTasksRemainSerialAndUseLatestContentBeforeLaunch() async throws {
        let root = try root(), c = config(root), now = Date()
        var later = event("定时：另一个任务", at: now.addingTimeInterval(-1)); later.externalID = "cloud-2"
        let calendar = MemoryCalendar([event(at: now.addingTimeInterval(-2)), later]), runner = StubRunner()
        let ledger = try Ledger(directory: URL(fileURLWithPath: c.stateDirectory))
        runner.duringRun = { if runner.calls == 1 { calendar.items[1].notes = "启动前手机已修改" } }
        let engine = Engine(calendar: calendar, runner: runner, ledger: ledger, config: c)
        try await engine.scan(execute: true)
        XCTAssertEqual(runner.calls, 1) // The stale second snapshot cannot be launched.
        try await engine.scan(execute: true)
        XCTAssertEqual(runner.calls, 2)
    }
    func testWakeupPlanChoosesEarliestTaskOrSafetyDeadline() {
        let now = Date()
        XCTAssertEqual(WakeupPlan.next(now: now, scheduled: nil, reconciliationSeconds: 900), now.addingTimeInterval(900))
        XCTAssertEqual(WakeupPlan.next(now: now, scheduled: now.addingTimeInterval(10), reconciliationSeconds: 900), now.addingTimeInterval(10))
        XCTAssertEqual(WakeupPlan.next(now: now, scheduled: now.addingTimeInterval(1000), reconciliationSeconds: 900), now.addingTimeInterval(900))
    }
    func testWallAlarmReplacesCancelsAndFiresOnlyOnce() async {
        let fired = expectation(description: "replacement fires once")
        let alarm = WallClockAlarm { fired.fulfill() }
        alarm.arm(at: Date().addingTimeInterval(0.05))
        alarm.arm(at: Date().addingTimeInterval(0.2))
        await fulfillment(of: [fired], timeout: 2)
        alarm.arm(at: nil)
        let canceled = expectation(description: "canceled alarm does not fire"); canceled.isInverted = true
        let other = WallClockAlarm { canceled.fulfill() }
        other.arm(at: Date().addingTimeInterval(0.05)); other.arm(at: nil)
        await fulfillment(of: [canceled], timeout: 0.2)
    }
    func testTwentyCharacterLabelsPreserveUnicodeCharacters() {
        XCTAssertEqual(TaskLabel.text("  一二三四五六七八九十一二三四五六七八九十更多  "), "一二三四五六七八九十一二三四五六七八九十")
        XCTAssertEqual(TaskLabel.text("👨‍👩‍👧‍👦" + String(repeating: "字", count: 20)).count, 20)
        XCTAssertEqual(TaskLabel.text(" 短标题 "), "短标题")
    }
}


extension SchedulingTests {
    @MainActor func testRealOneShotTimerStartsPendingTaskWithoutCalendarNotification() async throws {
        let root = try root(), c = config(root), due = Date().addingTimeInterval(0.2)
        let calendar = MemoryCalendar([event(at: due)]), runner = StubRunner()
        let ledger = try Ledger(directory: URL(fileURLWithPath: c.stateDirectory))
        let engine = Engine(calendar: calendar, runner: runner, ledger: ledger, config: c)
        try await engine.scan(execute: true)
        XCTAssertEqual(runner.calls, 0)
        let done = expectation(description: "timer starts pending task")
        let alarm = WallClockAlarm {
            Task { @MainActor in
                do { try await engine.scan(execute: true) }
                catch { XCTFail(error.localizedDescription) }
                done.fulfill()
            }
        }
        alarm.arm(at: engine.nextScheduledDate)
        await fulfillment(of: [done], timeout: 3)
        XCTAssertEqual(runner.calls, 1); XCTAssertEqual(calendar.items[0].status, .completed)
    }
    @MainActor func testTaskBecomingDueDuringAnotherRunRemainsSerial() async throws {
        final class DelayedRunner: TaskExecuting {
            var calls = 0, running = 0, peak = 0
            func execute(prompt: String, model: String?, runDirectory: URL) async throws -> ExecutionOutcome {
                calls += 1; running += 1; peak = max(peak, running)
                try await Task.sleep(nanoseconds: 150_000_000)
                running -= 1
                return ExecutionOutcome(.completed, "done")
            }
        }
        let root = try root(), c = config(root), due = Date().addingTimeInterval(0.1)
        var scheduled = event(at: due); scheduled.externalID = "second"
        let calendar = MemoryCalendar([event("执行：即时任务", at: Date()), scheduled]), runner = DelayedRunner()
        let ledger = try Ledger(directory: URL(fileURLWithPath: c.stateDirectory))
        let engine = Engine(calendar: calendar, runner: runner, ledger: ledger, config: c)
        try await engine.scan(execute: true)
        XCTAssertEqual(runner.calls, 2); XCTAssertEqual(runner.peak, 1)
        XCTAssertTrue(calendar.items.allSatisfy { $0.status == .completed })
    }
}
