import Foundation
import CalendarBridgeCore

// Local integration-test host; never packaged into CalendarBridge.app.
@main struct Harness {
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let input = root.appendingPathComponent("input")
        try Data().write(to: input)
        _ = try await Command.run(executable: "/bin/sh", arguments: ["-c", "echo $$ > worker.pid; sleep 60 & wait"],
                                   environment: ["PATH":"/usr/bin:/bin"], cwd: root.path, stdin: input,
                                   stdout: root.appendingPathComponent("out"), stderr: root.appendingPathComponent("err"), timeout: 90)
    }
}
