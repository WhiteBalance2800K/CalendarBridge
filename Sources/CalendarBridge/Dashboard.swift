import AppKit
import SwiftUI
import CalendarBridgeCore

typealias DisplayRun = HistoryEntry

/// Descriptor creation, replacement and cancellation stay off the UI thread too.
private final class FileWatch {
    private let queue = DispatchQueue(label: "CalendarBridge.file-watch", qos: .utility)
    private var sources: [URL: DispatchSourceFileSystemObject] = [:]
    private let changed: () -> Void
    init(changed: @escaping () -> Void) { self.changed = changed }
    func update(_ urls: [URL]) {
        queue.async { [self] in
            let wanted = Set(urls)
            for url in Set(sources.keys).subtracting(wanted) { sources.removeValue(forKey: url)?.cancel() }
            for url in wanted where sources[url] == nil {
                let fd = open(url.path, O_EVTONLY | O_CLOEXEC)
                guard fd >= 0 else { continue }
                let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                    eventMask: [.write, .extend, .rename, .delete, .attrib], queue: queue)
                source.setEventHandler { [weak self] in
                    guard let self else { return }
                    if let active = self.sources[url], !active.data.intersection([.rename, .delete]).isEmpty {
                        self.sources.removeValue(forKey: url)?.cancel()
                    }
                    self.changed()
                }
                source.setCancelHandler { close(fd) }
                source.resume(); sources[url] = source
            }
        }
    }
    deinit { sources.values.forEach { $0.cancel() } }
}

/// Log publications invalidate only the inspector, never the board or its geometry.
@MainActor final class DetailLogModel: ObservableObject {
    @Published private(set) var text = ""
    func set(_ value: String) { if text != value { text = value } }
}

@MainActor final class DashboardModel: ObservableObject {
    @Published private(set) var runs: [DisplayRun] = []
    @Published private(set) var selectedID: String?
    @Published private(set) var error: String?
    @Published private(set) var closeRequest: UInt64 = 0
    let log = DetailLogModel()
    let configURL: URL
    private let reader = TaskHistoryReader()
    private var config: Configuration?
    private var overviewRevision: UInt64?
    private var readInFlight = false
    private var readAgain = false
    private var detailRevision: UInt64 = 0
    private var transitioning = false
    private var pendingDetail: HistoryDetail?
    private var cache: [String: HistoryDetail] = [:]
    private var throttle: Task<Void, Never>?
    private lazy var watch = FileWatch { [weak self] in Task { @MainActor in self?.scheduleRefresh() } }

    init(configURL: URL) {
        self.configURL = configURL
        watch.update([configURL.deletingLastPathComponent(), configURL])
        refresh()
    }
    var selected: DisplayRun? { runs.first { $0.id == selectedID } }
    func refresh() {
        guard !readInFlight else { readAgain = true; return }
        readInFlight = true
        Task { [weak self, reader, configURL] in
            do {
                let snapshot = try await reader.overview(configURL: configURL)
                guard let self else { return }
                self.config = snapshot.configuration
                if self.overviewRevision != snapshot.revision {
                    self.overviewRevision = snapshot.revision
                    self.runs = snapshot.entries
                    if let id = self.selectedID, !self.runs.contains(where: { $0.id == id }) { self.select(nil) }
                }
                if self.error != nil { self.error = nil }
                self.updateWatch()
                self.requestDetail()
            } catch {
                let message = "无法读取运行记录：\(error.localizedDescription)"
                if self?.error != message { self?.error = message }
            }
            self?.readInFlight = false
            if self?.readAgain == true { self?.readAgain = false; self?.refresh() }
        }
    }
    private func scheduleRefresh() {
        guard throttle == nil else { return }
        throttle = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            self?.throttle = nil; self?.refresh()
        }
    }
    private func updateWatch() {
        var urls = [configURL.deletingLastPathComponent(), configURL]
        if let config {
            let state = URL(fileURLWithPath: config.stateDirectory)
            urls += [state, state.appendingPathComponent("ledger.json")]
            if let selected { urls += [selected.directory, selected.directory.appendingPathComponent("events.jsonl"), selected.directory.appendingPathComponent("result.json")] }
        }
        watch.update(urls)
    }
    /// Selection performs no file access. Slow results carry a revision and cannot replace a newer selection.
    func select(_ id: String?) {
        guard selectedID != id else { return }
        selectedID = id
        detailRevision &+= 1
        pendingDetail = nil
        let text = id.flatMap { cache[$0]?.text } ?? ""
        if transitioning {
            if let id { pendingDetail = HistoryDetail(runID: id, text: text) }
        } else { log.set(text) }
        updateWatch()
        requestDetail()
    }
    private func requestDetail() {
        guard let entry = selected else { return }
        detailRevision &+= 1
        let revision = detailRevision
        Task { [weak self, reader] in
            let detail = await reader.detail(for: entry)
            guard let self, self.selectedID == detail.runID, self.detailRevision == revision else { return }
            if self.cache.count >= 4, self.cache[detail.runID] == nil { self.cache.removeAll() }
            self.cache[detail.runID] = detail
            if self.transitioning { self.pendingDetail = detail }
            else { self.log.set(detail.text) }
        }
    }
    func requestClose() { closeRequest &+= 1 }
    func beginTransition() { transitioning = true }
    func endTransition() {
        transitioning = false
        if let detail = pendingDetail, detail.runID == selectedID { log.set(detail.text) }
        pendingDetail = nil
    }
    func revealConfig() { NSWorkspace.shared.activateFileViewerSelecting([configURL]) }
}
