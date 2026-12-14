import XCTest
@testable import CalendarBridgeCore

final class CodexThreadLinkTests: XCTestCase {
    func testLinksValidateIDsAndReadExistingJSONLWithoutExecution() throws {
        XCTAssertNil(CodexThreadLink.url(nil)); XCTAssertNil(CodexThreadLink.url("../bad?prompt=execute"))
        let id = "00000000-0000-4000-8000-000000000001"
        XCTAssertEqual(CodexThreadLink.url(id)?.absoluteString, "codex://threads/" + id)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("events.jsonl")
        try Data(("{\"type\":\"thread.started\",\"thread_id\":\"" + id + "\"}\n").utf8).write(to: file)
        XCTAssertEqual(CodexThreadLink.readID(directory: root), id)
    }
    func testLiveIDArrivesWithoutAnyTitle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("events.jsonl"), id = "00000000-0000-4000-8000-000000000001"
        let found = expectation(description: "thread ID received before title")
        let monitor = LiveTaskTitleMonitor(file: file, threadStarted: { value in XCTAssertEqual(value, id); found.fulfill() }) { _ in XCTFail("No title should be generated") }
        monitor.start(); defer { monitor.finish() }
        try Data(("{\"type\":\"thread.started\",\"thread_id\":\"" + id + "\"}\n").utf8).write(to: file)
        await fulfillment(of: [found], timeout: 2)
        XCTAssertEqual(monitor.capturedThreadID, id)
    }
    func testOfficialNamingHandshakeWithFakeServerNeverStartsTurn() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("fake-server"), requests = root.appendingPathComponent("requests")
        let script = """
        #!/bin/sh
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> '\(requests.path)'
          case "$line" in
            *'"id":1'*) printf '%s\\n' '{"id":1,"result":{}}';;
            *'"id":2'*) printf '%s\\n' '{"id":2,"result":{}}';;
          esac
        done
        """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try CodexThreadNaming.setName(executable: executable.path, threadID: "00000000-0000-4000-8000-000000000001", title: "化学反应讲解")
        let messages = try String(contentsOf: requests).split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        XCTAssertEqual(messages.compactMap { $0["method"] as? String }, ["initialize", "initialized", "thread/name/set"])
    }
}
