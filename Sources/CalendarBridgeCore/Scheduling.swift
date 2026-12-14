import Foundation

public enum WakeupPlan {
    /// One wall-clock alarm serves both the next known task and the low-frequency safety reconciliation.
    public static func next(now: Date, scheduled: Date?, reconciliationSeconds: Double) -> Date {
        let safety = now.addingTimeInterval(reconciliationSeconds)
        return scheduled.map { max(now, min($0, safety)) } ?? safety
    }
}

/// Replaceable one-shot wall timer. It neither polls Calendar nor keeps a model session open.
public final class WallClockAlarm: @unchecked Sendable {
    private let queue = DispatchQueue(label: "CalendarBridge.wall-clock-alarm", qos: .utility)
    private var source: DispatchSourceTimer?
    private var generation: UInt64 = 0
    private let fired: @Sendable () -> Void
    public init(fired: @escaping @Sendable () -> Void) { self.fired = fired }
    public func arm(at date: Date?) {
        queue.sync {
            generation &+= 1; source?.cancel(); source = nil
            guard let date else { return }
            let token = generation
            let timer = DispatchSource.makeTimerSource(queue: queue)
            let seconds = date.timeIntervalSince1970
            let deadline = timespec(tv_sec: Int(seconds), tv_nsec: Int((seconds - floor(seconds)) * 1_000_000_000))
            timer.schedule(wallDeadline: DispatchWallTime(timespec: deadline), repeating: .never, leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in
                guard let self, token == self.generation else { return }
                self.source?.cancel(); self.source = nil
                self.fired()
            }
            source = timer; timer.resume()
        }
    }
    deinit { source?.cancel() }
}

public enum TaskLabel {
    public static func text(_ title: String) -> String {
        String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(20))
    }
}
