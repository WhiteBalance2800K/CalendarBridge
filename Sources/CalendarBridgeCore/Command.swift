import Foundation
import Darwin

public struct CommandResult {
    public let exitCode: Int32
    public let timedOut: Bool
}

// Own process group: timeouts/cancellation stop the entire Codex subprocess tree.
private final class ChildControl: @unchecked Sendable {
    let lock = NSLock()
    var pid: pid_t = 0
    var cancelled = false
    var timedOut = false
    func stop(timeout: Bool) {
        lock.lock(); defer { lock.unlock() }
        if timeout && pid == 0 { return }
        if timeout { timedOut = true } else { cancelled = true }
        if pid > 0 { kill(-pid, SIGKILL) }
    }
}

public enum Command {
    public static func run(executable: String, arguments: [String], environment: [String: String],
                           cwd: String, stdin: URL, stdout: URL, stderr: URL,
                           timeout: Double, onStart: @escaping @Sendable (Int32) -> Void = { _ in }) async throws -> CommandResult {
        let control = ChildControl()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    do {
                        let result = try blocking(executable: executable, arguments: arguments,
                                                  environment: environment, cwd: cwd, stdin: stdin,
                                                  stdout: stdout, stderr: stderr, timeout: timeout, control: control, onStart: onStart)
                        continuation.resume(returning: result)
                    } catch { continuation.resume(throwing: error) }
                }
            }
        }, onCancel: { control.stop(timeout: false) })
    }

    private static func blocking(executable: String, arguments: [String], environment: [String: String],
                                 cwd: String, stdin: URL, stdout: URL, stderr: URL,
                                 timeout: Double, control: ChildControl, onStart: @Sendable (Int32) -> Void) throws -> CommandResult {
        var lifeline: [Int32] = [0, 0]
        guard pipe(&lifeline) == 0 else { throw BridgeError.invalid("无法建立子进程存活管道。") }
        defer { close(lifeline[0]); close(lifeline[1]) }
        guard fcntl(lifeline[0], F_SETFD, FD_CLOEXEC) == 0,
              fcntl(lifeline[1], F_SETFD, FD_CLOEXEC) == 0 else {
            throw BridgeError.invalid("无法设置存活管道权限。")
        }
        var actions: posix_spawn_file_actions_t?
        var attrs: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw BridgeError.invalid("spawn actions 初始化失败") }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attrs) == 0 else { throw BridgeError.invalid("spawn attributes 初始化失败") }
        defer { posix_spawnattr_destroy(&attrs) }
        let codes = [
            posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, stdin.path, O_RDONLY, 0),
            posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, stdout.path, O_CREAT | O_TRUNC | O_WRONLY, 0o600),
            posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, stderr.path, O_CREAT | O_TRUNC | O_WRONLY, 0o600),
            posix_spawn_file_actions_addchdir_np(&actions, cwd),
            posix_spawn_file_actions_addinherit_np(&actions, lifeline[0]),
            posix_spawn_file_actions_adddup2(&actions, lifeline[0], 3),
            posix_spawn_file_actions_addinherit_np(&actions, 3),
            posix_spawnattr_setpgroup(&attrs, 0),
            posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        ]
        guard codes.allSatisfy({ $0 == 0 }) else { throw BridgeError.invalid("无法配置 Codex 子进程。") }
        // Only this static supervisor is shell code. User text is stdin, command arguments
        // remain distinct argv entries. FD 3 is a read-only lifeline; its sole writer is
        // CalendarBridge. Even SIGKILL/crash closes it, causing the watcher to kill the group.
        let supervisor = #"""
        input=$1
        shift
        "$@" < "$input" &
        worker=$!
        ( IFS= read -r ignored <&3; kill -KILL -- "-$$" 2>/dev/null ) &
        watcher=$!
        wait "$worker"
        code=$?
        kill "$watcher" 2>/dev/null || :
        exit "$code"
        """#
        let argv = (["/bin/sh", "-c", supervisor, "calendarbridge-supervisor", stdin.path, executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.sorted(by: { $0.key < $1.key }).map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        control.lock.lock()
        if control.cancelled { control.lock.unlock(); throw CancellationError() }
        let code = argv.withUnsafeBufferPointer { args in
            envp.withUnsafeBufferPointer { env in
                posix_spawn(&pid, "/bin/sh", &actions, &attrs, args.baseAddress!, env.baseAddress!)
            }
        }
        guard code == 0 else { control.lock.unlock(); throw BridgeError.invalid("Codex 启动失败：\(String(cString: strerror(code)))") }
        control.pid = pid
        control.lock.unlock()
        onStart(pid)
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler { control.stop(timeout: true) }
        timer.resume()
        var status: Int32 = 0
        var waited: pid_t
        repeat { waited = waitpid(pid, &status, 0) } while waited == -1 && errno == EINTR
        timer.cancel()
        control.lock.lock()
        // Clean up any background descendants left by a normally exiting agent.
        kill(-pid, SIGKILL)
        control.pid = 0
        let timedOut = control.timedOut
        let cancelled = control.cancelled
        control.lock.unlock()
        if cancelled { throw CancellationError() }
        guard waited == pid else { throw BridgeError.invalid("无法取得 Codex 退出状态。") }
        let signal = status & 0x7f
        return CommandResult(exitCode: signal == 0 ? (status >> 8) & 0xff : 128 + signal, timedOut: timedOut)
    }
}
