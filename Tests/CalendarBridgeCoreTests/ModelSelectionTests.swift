import XCTest
@testable import CalendarBridgeCore

final class ModelSelectionTests: XCTestCase {
    func submission(_ title: String, _ notes: String = "") throws -> Submission {
        try Submission(event: EventSnapshot(eventID: "local", externalID: "cloud", calendarID: "test", title: "执行：" + title, notes: notes))
    }
    func testLooseCodesInTitleAndNotes() throws {
        for name in ModelFamily.names {
            for (title, notes) in [("用" + name.uppercased() + "写报告", ""), ("调研报告，模型 ： " + name.capitalized, ""), ("写报告", name.uppercased()), ("写报告", "请用 " + name + " 执行"), ("[" + name + "] 写报告", ""), ("写报告", "Model: " + name.uppercased())] {
                let task = try submission(title, notes)
                XCTAssertEqual(task.requestedModel, name, title + notes)
            }
        }
        XCTAssertEqual(try submission("普通任务").requestedModel, "auto")
        XCTAssertEqual(try submission("用Sol写报告", "模型：SOL").requestedModel, "sol")
        XCTAssertEqual(try submission("用Sol写报告", "模型：auto").requestedModel, "sol")
        XCTAssertThrowsError(try submission("用Sol写报告", "Astra"))
        XCTAssertThrowsError(try submission("报告", "模型：sol\n模型：luna"))
        XCTAssertEqual(try submission("solar lunatic terracotta astra.js gpt-6-sol").requestedModel, "auto")
    }
    func testLatestVersionIsNumericAndStaysInFamily() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let data = #"{"models":[{"slug":"gpt-6.9-sol","visibility":"list"},{"slug":"gpt-6.10-sol","visibility":"list"},{"slug":"gpt-99-sol","visibility":"hide"},{"slug":"gpt-88-astra","visibility":"list"},{"slug":"gpt-100-sol-preview","visibility":"list"}]}"#
        try Data(data.utf8).write(to: file)
        XCTAssertEqual(ModelFamily.latest("sol", fallback: "gpt-6.1-sol", catalogPath: file.path), "gpt-6.10-sol")
        XCTAssertEqual(ModelFamily.latest("terra", fallback: "gpt-6.1-terra", catalogPath: file.path), "gpt-6.1-terra")
        XCTAssertEqual(ModelFamily.latest("sol", fallback: "my-pinned-model", catalogPath: file.path), "my-pinned-model")
        try Data("broken cache".utf8).write(to: file)
        XCTAssertEqual(ModelFamily.latest("sol", fallback: "gpt-6.1-sol", catalogPath: file.path), "gpt-6.1-sol")
    }
    func testFourFamiliesRouteCaseInsensitively() throws {
        var config = Configuration(codexPath: "/bin/echo", workspace: "/tmp/model-work", stateDirectory: "/tmp/model-state")
        config.models = ModelFamily.defaults
        try config.validate()
        for name in ModelFamily.names {
            XCTAssertEqual(try config.route(submission("写报告", "模型：" + name.uppercased())), ModelFamily.defaults[name])
        }
        XCTAssertThrowsError(try config.route(submission("写报告", "模型：Standard")))
        config.writableDirectories = ["/tmp"]
        XCTAssertThrowsError(try config.validate()) // Cannot grant access to the state directory's parent.
        config.writableDirectories = ["/tmp/model-reports"]
        try config.validate()
    }
    @MainActor func testNonzeroExitAndEmptyResponseFailWithoutConfirmation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = root.appendingPathComponent("fake")
        for script in ["#!/bin/sh\ncat >/dev/null\nexit 2\n", "#!/bin/sh\ncat >/dev/null\nexit 0\n"] {
            try Data(script.utf8).write(to: fake)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
            let config = Configuration(codexPath: fake.path, workspace: root.path, stateDirectory: "/tmp/unrelated-state")
            let result = try await CodexRunner(config: config).execute(prompt: "test", model: nil, runDirectory: root)
            XCTAssertEqual(result.status, .failed)
        }
    }
}
