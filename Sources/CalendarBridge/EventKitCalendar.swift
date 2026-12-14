import Foundation
import EventKit
import CalendarBridgeCore

@MainActor final class EventKitCalendar: CalendarAccess {
    let store = EKEventStore()
    private let config: Configuration
    init(config: Configuration) { self.config = config }

    func authorize() async throws {
        if EKEventStore.authorizationStatus(for: .event) == .fullAccess { return }
        guard try await store.requestFullAccessToEvents() else {
            throw BridgeError.invalid("需要日历完整访问权限。请在系统设置 → 隐私与安全性 → 日历中允许 CalendarBridge。")
        }
    }

    func selectedCalendar() throws -> EKCalendar {
        let calendars = store.calendars(for: .event)
        let index = try CalendarMatcher.select(calendars.map { CalendarDescriptor(id: $0.calendarIdentifier, name: $0.title) },
                                               name: config.calendarName, identifier: config.calendarIdentifier)
        let selected = calendars[index]
        guard selected.allowsContentModifications else { throw BridgeError.invalid("任务日历只读，不能回写状态。") }
        guard selected.source.sourceType == .calDAV else {
            throw BridgeError.invalid("任务日历必须位于可同步的 CalDAV 账户（例如 iCloud），不能使用 On My Mac 本地日历。")
        }
        return selected
    }

    func events() throws -> [EventSnapshot] {
        let selected = try selectedCalendar()
        let now = Date()
        let start = Calendar.current.date(byAdding: .day, value: -config.daysBack, to: now)!
        let end = Calendar.current.date(byAdding: .day, value: config.daysAhead, to: now)!
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: [selected])
        return store.events(matching: predicate).compactMap(snapshot).sorted { $0.start < $1.start }
    }

    func current(_ event: EventSnapshot) throws -> EventSnapshot? {
        guard let resolved = try resolve(event) else { return nil }
        return snapshot(resolved)
    }

    func update(_ expected: EventSnapshot, status: TaskStatus, feedback: String) throws -> EventSnapshot {
        try update(expected, status: status, feedback: feedback, completedAt: nil)
    }
    func update(_ expected: EventSnapshot, status: TaskStatus, feedback: String, completedAt: Date?) throws -> EventSnapshot {
        guard let event = try resolve(expected), snapshot(event) == expected else { throw BridgeError.conflict }
        guard !event.hasRecurrenceRules, !event.isDetached, event.attendees?.isEmpty ?? true,
              event.calendar.allowsContentModifications else { throw BridgeError.conflict }
        let updated = expected.updated(status: status, feedback: feedback, completedAt: completedAt)
        event.title = updated.title
        event.notes = updated.notes
        // EventKit offers no server-side compare-and-swap; this protects the most recent local snapshot.
        try store.save(event, span: .thisEvent, commit: true)
        guard let result = snapshot(event) else { throw BridgeError.invalid("日历保存后没有有效标识符。") }
        return result
    }

    private func resolve(_ reference: EventSnapshot) throws -> EKEvent? {
        let calendar = try selectedCalendar()
        guard calendar.calendarIdentifier == reference.calendarID else { return nil }
        if let event = store.event(withIdentifier: reference.eventID),
           let item = snapshot(event), item.identity == reference.identity { return event }
        guard !reference.externalID.isEmpty else { return nil }
        let matches = store.calendarItems(withExternalIdentifier: reference.externalID).compactMap { $0 as? EKEvent }
            .filter { $0.calendar.calendarIdentifier == reference.calendarID }
        guard matches.count == 1 else { return nil }
        return matches.first
    }

    private func snapshot(_ event: EKEvent) -> EventSnapshot? {
        guard let id = event.eventIdentifier, let calendar = event.calendar,
              let start = event.startDate, let end = event.endDate else { return nil }
        return EventSnapshot(eventID: id, externalID: event.calendarItemExternalIdentifier ?? "",
                             calendarID: calendar.calendarIdentifier, title: event.title ?? "", notes: event.notes ?? "",
                             start: start, end: end, recurring: event.hasRecurrenceRules || event.isDetached,
                             hasAttendees: !(event.attendees?.isEmpty ?? true), allDay: event.isAllDay)
    }
}
