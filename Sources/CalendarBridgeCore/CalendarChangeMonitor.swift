import Foundation
import Darwin

/// Supplemental event-driven wakeup when EventKit misses a database change.
/// Observes file metadata only; never reads or modifies Calendar's database.
public final class CalendarChangeMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "CalendarBridge.calendar-change-monitor", qos: .utility)
    private let directory: URL
    private let filenames: [String]
    private let changed: @Sendable () -> Void
    private let unavailable: @Sendable (String) -> Void
    private var sources: [String: DispatchSourceFileSystemObject] = [:]
    private var pending: DispatchWorkItem?
    private var stopped = false
    private let delay: Double

    public init(directory: URL, filenames: [String], delay: Double = 0.25,
                unavailable: @escaping @Sendable (String) -> Void = { _ in },
                changed: @escaping @Sendable () -> Void) {
        self.directory = directory; self.filenames = filenames; self.delay = delay
        self.changed = changed; self.unavailable = unavailable
    }
    public func start() { queue.sync { self.attach() } }
    public func stop() {
        queue.sync {
            stopped = true; pending?.cancel(); pending = nil
            sources.values.forEach { $0.cancel() }; sources.removeAll()
        }
    }
    private func attach() {
        guard !stopped else { return }
        for name in [""] + filenames where sources[name] == nil {
            let url = name.isEmpty ? directory : directory.appendingPathComponent(name)
            let fd = open(url.path, O_EVTONLY | O_CLOEXEC)
            guard fd >= 0 else {
                if name.isEmpty { unavailable("日历文件变更监听不可用：\(String(cString: strerror(errno)))") }
                continue // A missing WAL will be attached when its parent directory changes.
            }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                eventMask: [.write, .extend, .rename, .delete, .attrib], queue: queue)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                if let source = self.sources[name], !source.data.intersection([.rename, .delete]).isEmpty {
                    self.sources.removeValue(forKey: name)?.cancel()
                }
                self.attach()
                self.schedule()
            }
            source.setCancelHandler { close(fd) }
            sources[name] = source; source.resume()
        }
    }
    private func schedule() {
        // Throttle from the first event; continuous writes cannot postpone it forever.
        guard pending == nil, !stopped else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.pending = nil; self.changed()
        }
        pending = work; queue.asyncAfter(deadline: .now() + delay, execute: work)
    }
    deinit { sources.values.forEach { $0.cancel() } }
}
