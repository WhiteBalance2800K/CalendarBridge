import AppKit
import Foundation
import Network
import CalendarBridgeCore

private let usage = """
CalendarBridge — iCloud 日历 → Codex → 状态回写（macOS 14+）

  calendarbridge init-config [--config PATH] [--codex PATH]
  calendarbridge validate-config [--config PATH]
  calendarbridge authorize [--config PATH]
  calendarbridge calendars [--config PATH]
  calendarbridge once [--config PATH] [--execute]
  calendarbridge watch [--config PATH] [--execute]
  calendarbridge dashboard [--config PATH]

once/watch 默认仅预览，不执行 Codex、不写日历。--execute 显式启用。
提交格式：执行：任务内容（立即）或 定时：任务内容（按日程开始时间）。中英文冒号均可。
不带命令启动会打开任务工作台；查看界面不启动或停止后台服务。
"""

private func supportDirectory() -> URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("CalendarBridge")
}

private struct Options {
    var command: String
    var configURL = supportDirectory().appendingPathComponent("config.json")
    var execute = false
    var codex: String? = nil
    init(_ args: [String]) throws {
        command = args.first ?? "dashboard"
        guard ["init-config", "validate-config", "authorize", "calendars", "once", "watch", "dashboard", "help", "--help", "-h"].contains(command) else {
            throw BridgeError.invalid("未知命令：\(command)")
        }
        var index = 1
        while index < args.count {
            switch args[index] {
            case "--execute": execute = true
            case "--config", "--codex":
                let flag = args[index]; index += 1
                guard index < args.count, args[index].hasPrefix("/") else { throw BridgeError.invalid("\(flag) 需要绝对路径。") }
                if flag == "--config" { configURL = URL(fileURLWithPath: args[index]) }
                else { codex = args[index] }
            default: throw BridgeError.invalid("未知参数：\(args[index])")
            }
            index += 1
        }
    }
    func load() throws -> Configuration {
        let config = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: configURL))
        try config.validate()
        return config
    }
    func initialize() throws {
        guard !FileManager.default.fileExists(atPath: configURL.path) else { throw BridgeError.invalid("配置已存在，未覆盖：\(configURL.path)") }
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":")
        let executable = codex ?? paths.map { String($0) + "/codex" }.first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let executable else { throw BridgeError.invalid("找不到 Codex，请用 --codex 指定绝对路径。") }
        var config = Configuration(codexPath: executable, workspace: supportDirectory().appendingPathComponent("workspace").path,
                                   stateDirectory: supportDirectory().appendingPathComponent("state").path)
        // Bundled catalog verified during development; account access still needs a real execution check.
        config.models = ModelFamily.defaults
        config.modelCatalogPath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/models_cache.json").path
        try config.validate()
        let fm = FileManager.default
        try fm.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(atPath: config.workspace, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        // no-overwrite is intentional, including on concurrent initialization.
        try encoder.encode(config).write(to: configURL, options: .withoutOverwriting)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
        print("已生成配置：\(configURL.path)")
        print("请确认 models 中的模型在你的账户中可用；设为 {} 可沿用 Codex 默认模型。")
    }
}

@MainActor private final class BridgeDelegate: NSObject, NSApplicationDelegate {
    let options: Options
    var engine: Engine?
    var adapter: EventKitCalendar?
    var observers: [NSObjectProtocol] = []
    let network = NWPathMonitor()
    var debounce: Task<Void, Never>?
    var scanTask: Task<Void, Never>?
    var retry: Task<Void, Never>?
    var calendarChanges: CalendarChangeMonitor?
    var scanAgain = false
    var shuttingDown = false
    var reconciliationSeconds: Double = 900
    lazy var alarm = WallClockAlarm { [weak self] in
        Task { @MainActor in self?.schedule(0) }
    }
    var signalSources: [DispatchSourceSignal] = []
    var exitCode: Int32 = 0
    var dashboard: DashboardWindow?
    var statusItem: NSStatusItem?
    var runtime: ServiceRuntime?
    var runtimeURL: URL?
    var activeLedger: Ledger?

    init(options: Options) { self.options = options }
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            do { try await start() }
            catch { fail(error) }
        }
    }
    func fail(_ error: Error) {
        runtime?.error = error.localizedDescription
        runtime?.stoppedAt = Date()
        persistRuntime()
        fputs("CalendarBridge: \(error.localizedDescription)\n", stderr)
        exitCode = 1
        NSApplication.shared.stop(nil)
        NSApplication.shared.abortModal()
        // Wake NSApplication.run even when there is no visible window.
        if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
            NSApplication.shared.postEvent(event, atStart: true)
        }
    }
    func start() async throws {
        installMenu()
        if options.command == "dashboard" { showDashboard(); return }
        let config = try options.load()
        reconciliationSeconds = config.reconciliationSeconds ?? 900
        if options.command == "watch" {
            // Own the exclusive state lock before publishing service identity.
            // A second instance must never overwrite the running owner's status.
            activeLedger = try Ledger(directory: URL(fileURLWithPath: config.stateDirectory), recoverInterrupted: options.execute)
            runtime = ServiceRuntime(calendarName: config.calendarName, execute: options.execute)
            runtimeURL = URL(fileURLWithPath: config.stateDirectory).appendingPathComponent("service.json")
            persistRuntime()
        }
        let adapter = EventKitCalendar(config: config)
        self.adapter = adapter
        try await adapter.authorize()
        if options.command == "authorize" { print("日历完整访问权限已就绪。"); stop(); return }
        if options.command == "calendars" {
            for calendar in adapter.store.calendars(for: .event) {
                print("\(calendar.title)\t\(calendar.calendarIdentifier)\t\(calendar.source.title)\t\(calendar.allowsContentModifications ? "可写" : "只读")")
            }
            stop(); return
        }
        _ = try adapter.selectedCalendar()
        let ledger = try activeLedger ?? Ledger(directory: URL(fileURLWithPath: config.stateDirectory), recoverInterrupted: options.execute)
        engine = Engine(calendar: adapter, runner: CodexRunner(config: config), ledger: ledger, config: config)
        if options.command == "once" {
            try await engine!.scan(execute: options.execute)
            stop(); return
        }
        // Register before startup scan so changes during startup cannot be lost.
        observers.append(NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.schedule(config.debounceSeconds) }
        })
        let calendarDirectory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.apple.calendar")
        calendarChanges = CalendarChangeMonitor(directory: calendarDirectory,
            filenames: ["Calendar.sqlitedb", "Calendar.sqlitedb-wal"],
            unavailable: { fputs("\($0)\n", stderr) }, changed: { [weak self] in
                Task { @MainActor in
                    print("日历文件发生变化，安排补查。")
                    self?.schedule(config.debounceSeconds)
                }
            })
        calendarChanges?.start()
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.schedule(0) }
        })
        for name in [Notification.Name.NSSystemClockDidChange, Notification.Name.NSSystemTimeZoneDidChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.schedule(0) }
            })
        }
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.schedule(5) }
        })
        network.pathUpdateHandler = { [weak self] path in
            if path.status == .satisfied { Task { @MainActor in self?.schedule(5) } }
        }
        network.start(queue: DispatchQueue(label: "CalendarBridge.network"))
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                // Stop wakeups before canceling the execution loop.
                self?.shuttingDown = true
                self?.alarm.arm(at: nil)
                // Kill in-flight child via cancellation. Ledger remains running for restart recovery.
                self?.scanTask?.cancel(); self?.debounce?.cancel(); self?.retry?.cancel()
                Task { @MainActor in
                    if let task = self?.scanTask { await task.value }
                    self?.stop()
                }
            }
            source.resume(); signalSources.append(source)
        }
        print("CalendarBridge 监听已启动；模式：\(options.execute ? "执行并回写" : "只读预览")。平时不调用模型。")
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem?.button?.image = StatusItemIcon.pigeon()
        statusItem?.button?.target = self
        statusItem?.button?.action = #selector(showDashboard)
        statusItem?.button?.toolTip = "CalendarBridge：点击查看任务与日志"
        schedule(0)
    }
    func schedule(_ delay: Double) {
        // Coalesce external events without postponing the first wakeup deadline.
        guard !shuttingDown, debounce == nil else { return }
        debounce = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
            guard let self else { return }
            self.debounce = nil
            self.adapter?.store.reset()
            do {
                try self.engine?.discover(execute: self.options.execute)
                self.runtime?.lastScanAt = Date(); self.runtime?.error = nil; self.persistRuntime()
            } catch {
                self.runtime?.error = error.localizedDescription; self.persistRuntime()
            }
            self.armWakeup()
            if self.scanTask != nil { self.scanAgain = true; return }
            self.scanTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.scanTask = nil; self.armWakeup() }
                repeat {
                    self.scanAgain = false
                    do {
                        try await self.engine?.scan(execute: self.options.execute)
                        self.runtime?.lastScanAt = Date(); self.runtime?.error = nil; self.persistRuntime()
                        self.retry?.cancel(); self.retry = nil
                    } catch is CancellationError { return }
                    catch {
                        fputs("扫描失败：\(error.localizedDescription)\n", stderr)
                        self.runtime?.error = error.localizedDescription; self.persistRuntime()
                        self.retry?.cancel()
                        self.retry = Task { @MainActor [weak self] in
                            do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { return }
                            self?.schedule(0)
                        }
                        return
                    }
                } while self.scanAgain && !Task.isCancelled
            }
        }
    }
    private func armWakeup() {
        guard !shuttingDown, options.command == "watch" else { return }
        alarm.arm(at: WakeupPlan.next(now: Date(), scheduled: engine?.nextScheduledDate,
                                     reconciliationSeconds: reconciliationSeconds))
    }
    func stop() {
        shuttingDown = true
        debounce?.cancel(); retry?.cancel()
        alarm.arm(at: nil)
        calendarChanges?.stop(); calendarChanges = nil
        runtime?.stoppedAt = Date(); persistRuntime()
        network.cancel()
        failStop()
    }
    private func persistRuntime() {
        if let runtime, let runtimeURL {
            do { try runtime.save(to: runtimeURL) }
            catch { fputs("服务状态记录失败：\(error.localizedDescription)\n", stderr) }
        }
    }
    @objc func showDashboard() {
        if options.command == "watch", engine != nil { schedule(0) }
        if dashboard == nil {
            dashboard = DashboardWindow(configURL: options.configURL)
            dashboard?.onClose = { [weak self] in
                if self?.options.command == "watch" { NSApplication.shared.setActivationPolicy(.accessory) }
            }
        }
        dashboard?.model.refresh()
        dashboard?.present()
    }
    @objc private func closePanel() {
        if options.command == "watch" { dashboard?.close(); NSApplication.shared.setActivationPolicy(.accessory) }
        else { NSApplication.shared.terminate(nil) }
    }
    @objc private func revealConfiguration() { NSWorkspace.shared.activateFileViewerSelecting([options.configURL]) }
    private func installMenu() {
        let menu = NSMenu()
        let application = NSMenuItem()
        let items = NSMenu()
        let show = NSMenuItem(title: "打开任务工作台", action: #selector(showDashboard), keyEquivalent: "0")
        show.target = self; items.addItem(show)
        let configuration = NSMenuItem(title: "查看配置", action: #selector(revealConfiguration), keyEquivalent: ",")
        configuration.target = self; items.addItem(configuration)
        items.addItem(.separator())
        let quit = NSMenuItem(title: options.command == "watch" ? "关闭面板（后台继续运行）" : "退出 CalendarBridge 界面", action: #selector(closePanel), keyEquivalent: "q")
        quit.target = self; items.addItem(quit)
        application.submenu = items; menu.addItem(application)
        let edit = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.submenu = editMenu; menu.addItem(edit)
        NSApplication.shared.mainMenu = menu
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showDashboard(); return true
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        options.command != "watch"
    }
    private func failStop() {
        NSApplication.shared.stop(nil)
        if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
            NSApplication.shared.postEvent(event, atStart: true)
        }
    }
}

// AppKit owns the run loop, including EventKit/TCC and workspace notifications.
MainActor.assumeIsolated {
 setvbuf(stdout, nil, _IOLBF, 0)
 do {
    let options = try Options(Array(CommandLine.arguments.dropFirst()))
    switch options.command {
    case "help", "--help", "-h": print(usage)
    case "init-config": try options.initialize()
    case "validate-config": _ = try options.load(); print("配置格式有效。")
    default:
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let delegate = BridgeDelegate(options: options)
        application.delegate = delegate
        application.run()
        withExtendedLifetime(delegate) {}
        exit(delegate.exitCode)
    }
} catch {
    fputs("CalendarBridge: \(error.localizedDescription)\n", stderr)
    exit(1)
}
}
