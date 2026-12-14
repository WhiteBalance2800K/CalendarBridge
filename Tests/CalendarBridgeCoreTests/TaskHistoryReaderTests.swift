import XCTest
@testable import CalendarBridgeCore

final class TaskHistoryReaderTests: XCTestCase {
    private func fixture() throws -> (URL, URL, Ledger) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HistoryReader-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("state")
        let configuration = Configuration(codexPath: "/usr/bin/true", workspace: root.appendingPathComponent("workspace").path, stateDirectory: state.path)
        let configURL = root.appendingPathComponent("config.json")
        try JSONEncoder().encode(configuration).write(to: configURL)
        let ledger = try Ledger(directory: state, recoverInterrupted: false)
        let event = EventSnapshot(eventID: "local", externalID: "cloud", calendarID: "calendar", title: "执行：测试后台读取", notes: "")
        let record = TaskRecord(event: StoredEvent(event), runID: "run-one", status: .waiting, feedback: "宿主验收需要处理", needsWriteback: false,
                                updatedAt: Date(), title: "测试后台读取", model: "test-model")
        try ledger.put("one", record)
        let run = state.appendingPathComponent("runs/run-one")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        return (configURL, run, ledger)
    }
    @MainActor func testBlockingDiskWorkDoesNotBlockMainActorAndDoesNotAcquireWriterLock() async throws {
        let (url, _, writer) = try fixture()
        let started = expectation(description: "background read started")
        let gate = DispatchSemaphore(value: 0)
        let reader = TaskHistoryReader(beforeRead: {
            XCTAssertFalse(Thread.isMainThread)
            started.fulfill()
            _ = gate.wait(timeout: .now() + 2)
        })
        let work = Task { try await reader.overview(configURL: url) }
        await fulfillment(of: [started], timeout: 1)
        // This line must execute while disk work is held. An inline MainActor reader cannot reach it in time.
        gate.signal()
        let result = try await work.value
        XCTAssertEqual(result.entries.count, 1)
        XCTAssertEqual(result.entries.first?.title, "测试后台读取")
        withExtendedLifetime(writer) {}
    }
    func testUnchangedLedgerDoesNotInvalidateBoardAndLogChangesStayInDetail() async throws {
        let (url, run, writer) = try fixture()
        let reader = TaskHistoryReader()
        let first = try await reader.overview(configURL: url)
        let entry = try XCTUnwrap(first.entries.first)
        let events = run.appendingPathComponent("events.jsonl")
        try Data("{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"第一条\"}}\n".utf8).write(to: events)
        let detail = await reader.detail(for: entry)
        XCTAssertTrue(detail.text.contains("第一条"))
        try Data("{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"第二条更新日志\"}}\n".utf8).write(to: events, options: .atomic)
        let changed = await reader.detail(for: entry)
        XCTAssertTrue(changed.text.contains("第二条更新日志"))
        XCTAssertFalse(changed.text.contains("第一条"))
        let second = try await reader.overview(configURL: url)
        XCTAssertEqual(first.revision, second.revision)
        withExtendedLifetime(writer) {}
    }
    func testHostFeedbackAndVerificationSurviveFormattingAndLargeResultIsBounded() async throws {
        let (url, run, writer) = try fixture()
        let reader = TaskHistoryReader()
        let overview = try await reader.overview(configURL: url)
        let entry = try XCTUnwrap(overview.entries.first)
        let result = AgentResult(status: "needs_attention", summary: "模型说完成", verification: "真实验收未通过")
        let resultURL = run.appendingPathComponent("result.json")
        try JSONEncoder().encode(result).write(to: resultURL)
        let detail = await reader.detail(for: entry)
        XCTAssertTrue(detail.text.contains("宿主验收需要处理"))
        XCTAssertTrue(detail.text.contains("真实验收未通过"))
        try Data(repeating: 65, count: 300_000).write(to: resultURL, options: .atomic)
        let bounded = await reader.detail(for: entry)
        XCTAssertTrue(bounded.text.contains("宿主验收需要处理"))
        XCTAssertFalse(bounded.text.contains("真实验收未通过"))
        XCTAssertLessThan(bounded.text.utf8.count, 128_000)
        withExtendedLifetime(writer) {}
    }
    func testChangedLedgerRefreshesMetadataWithoutSelectingOrRewritingRecords() async throws {
        let (url, _, writer) = try fixture()
        let reader = TaskHistoryReader()
        let first = try await reader.overview(configURL: url)
        var record = try XCTUnwrap(writer["one"])
        record.status = .completed
        try writer.put("one", record)
        let ledgerURL = url.deletingLastPathComponent().appendingPathComponent("state/ledger.json")
        let before = try Data(contentsOf: ledgerURL)
        let second = try await reader.overview(configURL: url)
        XCTAssertNotEqual(first.revision, second.revision)
        XCTAssertEqual(second.entries.first?.record.status, .completed)
        XCTAssertEqual(try Data(contentsOf: ledgerURL), before)
    }
}
