import Foundation

@MainActor public final class CodexRunner: TaskExecuting, TaskTitleReporting, TaskThreadReporting {
    private let config: Configuration
    private var threadHandler: ((String) -> Void)?
    public func setThreadHandler(_ handler: ((String) -> Void)?) { threadHandler = handler }
    private var titleHandler: ((String) -> Void)?
    public func setTitleHandler(_ handler: ((String) -> Void)?) { titleHandler = handler }
    public init(config: Configuration) { self.config = config }

    public func execute(prompt: String, model: String?, runDirectory: URL) async throws -> ExecutionOutcome {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: config.codexPath) else {
            throw BridgeError.invalid("配置的 codexPath 不可执行；请检查 Codex 安装路径。")
        }
        try fm.createDirectory(atPath: config.workspace, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let input = runDirectory.appendingPathComponent("prompt.txt")
        let instructions = """
        你正在执行 CalendarBridge 从用户专用日历接收的任务。请使用中文反馈。
        这是无人值守任务，请直接执行，不要请求确认或等待交互。根据用户指令、适用技能和现有权限完成工作。
        遇到阻碍时尝试可行的替代办法；仍无法完成时，在最终回复中直接说明原因及已完成的部分。
        不要修改日历或 CalendarBridge 的状态文件。
        开始执行时，先单独发送一条简短进度消息，第一行写“任务简称：”后跟一个约 8～12 字的中文任务名称，概括要做的事情，不带模型名、状态或解释。发送后立即继续完成任务；不要为起名额外调用模型。未能生成简称也照常执行。
        用自然语言返回结果，无需固定格式。只有任务或适用技能要求交付文件时才保存文件，保存位置遵循用户要求和对应技能规则。

        用户任务如下：
        \(prompt)
        """
        try Data(instructions.utf8).write(to: input, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: input.path)
        let resultFile = runDirectory.appendingPathComponent("result.txt")
        var args = ["--ask-for-approval", "never", "exec", "--skip-git-repo-check", "--sandbox", config.sandbox,
                    "--cd", config.workspace, "--json",
                    "--output-last-message", resultFile.path]
        for directory in config.writableDirectories ?? [] { args += ["--add-dir", directory] }
        if let model { args += ["--model", model] }
        args.append("-")
        var environment = ProcessInfo.processInfo.environment
        // launchd does not inherit interactive-shell PATH; include the CLI's Node installation.
        let bin = URL(fileURLWithPath: config.codexPath).deletingLastPathComponent().path
        environment["PATH"] = [bin, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin", environment["PATH"] ?? ""].joined(separator: ":")
        let runtimeFile = runDirectory.appendingPathComponent("process.json")
        var exitCode: Int32?
        defer {
            if var runtime = ProcessRuntime.read(from: runtimeFile) {
                runtime.finishedAt = Date(); runtime.exitCode = exitCode
                try? runtime.save(to: runtimeFile)
            }
        }
        let onTitle = titleHandler // Bind this run; late callbacks must never rename the next task.
        let onThread = threadHandler
        let titleStream = LiveTaskTitleMonitor(file: runDirectory.appendingPathComponent("events.jsonl"), threadStarted: { id in
            Task { @MainActor in onThread?(id) }
        }) { title in
            Task { @MainActor in onTitle?(title) }
        }
        titleStream.start()
        defer { if let title = titleStream.finish() { onTitle?(title) } }
        let result = try await Command.run(executable: config.codexPath, arguments: args, environment: environment,
                                           cwd: config.workspace, stdin: input,
                                           stdout: runDirectory.appendingPathComponent("events.jsonl"),
                                           stderr: runDirectory.appendingPathComponent("stderr.log"), timeout: config.timeoutSeconds,
                                           onStart: { pid in try? ProcessRuntime(pid: pid).save(to: runtimeFile) })
        // Drain the last bytes synchronously so fast runs retain the title before final ledger save.
        if let title = titleStream.finish() { onTitle?(title) }
        if let id = titleStream.capturedThreadID { onThread?(id) }
        exitCode = result.exitCode
        if result.timedOut { return ExecutionOutcome(.failed, "任务超时，执行进程已停止。可能已完成部分操作；不会自动重跑。") }
        guard result.exitCode == 0 else {
            return ExecutionOutcome(.failed, "Codex 退出码 \(result.exitCode)。请查看执行日志；未自动重试。")
        }
        let text = Self.readReply(resultFile)
        guard !text.isEmpty else { return ExecutionOutcome(.failed, "Codex 已退出，但未返回最终回复；请查看执行日志。") }
        return ExecutionOutcome(.completed, String(text.prefix(4000)))
    }

    private static func readReply(_ url: URL) -> String {
        guard let file = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 128_000) else { return "" }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
