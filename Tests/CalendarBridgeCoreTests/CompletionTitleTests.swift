import XCTest
@testable import CalendarBridgeCore

final class CompletionTitleTests: XCTestCase {
    func date(_ day: Int, hour: Int = 12) -> Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour))!
    }
    func task(_ title: String = "执行：用 Terra 做化学讲解") -> EventSnapshot {
        EventSnapshot(eventID: "local", externalID: "cloud", calendarID: "test", title: title, notes: "提交版本：1")
    }
    func testCompletionDatePrefixPreservesBodyKeyAndStatus() {
        let original = task()
        let done = original.updated(status: .completed, feedback: "done", completedAt: date(1))
        XCTAssertEqual(done.title, "2026--11--01 用 Terra 做化学讲解")
        XCTAssertEqual(done.status, .completed)
        XCTAssertEqual(done.cleanTitle, original.cleanTitle)
        XCTAssertEqual(done.taskKey, original.taskKey)
        XCTAssertEqual(done.userNotes, original.userNotes)
        XCTAssertEqual(done.updated(status: .completed, feedback: "retry", completedAt: date(1)).title, done.title)
        XCTAssertEqual(done.updated(status: .pending, feedback: "").taskKey, original.taskKey)
    }
    func testLegacyTitlesAndInvalidDates() {
        for title in ["已完成：用 Terra 做化学讲解", "[已完成] 用 Terra 做化学讲解", "【已完成】用 Terra 做化学讲解"] {
            XCTAssertEqual(task(title).status, .completed)
            XCTAssertEqual(task(title).taskKey, task().taskKey)
        }
        XCTAssertNil(task("2026--02--30 非法日期").status)
        XCTAssertNil(task("2026--13--01 非法月份").status)
        XCTAssertNil(task("2026--11--01").status)
        XCTAssertEqual(task("执行：2026--11--01 用 Terra 做化学讲解").taskKey, task().taskKey)
        XCTAssertEqual(task().updated(status: .failed, feedback: "error").title, "执行失败： 用 Terra 做化学讲解")
    }
    @MainActor func testNextDayWritebackUsesActualFinishDateAndNeverReruns() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var c = Configuration(codexPath: "/bin/true", workspace: root.appendingPathComponent("work").path, stateDirectory: root.appendingPathComponent("state").path)
        c.models = ModelFamily.defaults
        var now = date(1, hour: 23)
        let original = task(), calendar = MemoryCalendar([original]), runner = StubRunner()
        calendar.failFinalWrite = true
        let ledger = try Ledger(directory: URL(fileURLWithPath: c.stateDirectory))
        let engine = Engine(calendar: calendar, runner: runner, ledger: ledger, config: c, clock: { now })
        do { try await engine.scan(execute: true); XCTFail("Writeback should fail") } catch {}
        XCTAssertEqual(ledger[original.taskKey]?.status, .completed)
        XCTAssertEqual(ledger[original.taskKey]?.finishedAt, now)
        now = date(2, hour: 2); calendar.failFinalWrite = false
        try await engine.scan(execute: true)
        XCTAssertEqual(calendar.items[0].title, "2026--11--01 用 Terra 做化学讲解")
        XCTAssertEqual(calendar.items[0].taskKey, original.taskKey)
        try await engine.scan(execute: true)
        XCTAssertEqual(runner.calls, 1)
        XCTAssertFalse(ledger[original.taskKey]!.needsWriteback)
    }
}
