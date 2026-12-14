import AppKit
import SwiftUI
import CalendarBridgeCore
import QuartzCore

private enum BoardStyle {
    static let paper = Color(red: 0.973, green: 0.965, blue: 0.945)
    static let ink = Color(red: 0.176, green: 0.165, blue: 0.149)
    static let waiting = Color(red: 0.52, green: 0.51, blue: 0.48)
    static let running = Color(red: 0.78, green: 0.43, blue: 0.18)
    static let completed = Color(red: 0.34, green: 0.55, blue: 0.40)
    static let duration = 0.42
}

private enum BoardLane: String, CaseIterable {
    case waiting = "等待", running = "进行", completed = "完成"
    var color: Color {
        switch self {
        case .waiting: return BoardStyle.waiting
        case .running: return BoardStyle.running
        case .completed: return BoardStyle.completed
        }
    }
    func includes(_ status: TaskStatus) -> Bool {
        switch self {
        case .waiting: return [.pending, .waiting, .failed].contains(status)
        case .running: return status == .running
        case .completed: return status == .completed
        }
    }
}

private struct BoardButtonStyle: ButtonStyle {
    let selected: Bool
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    func makeBody(configuration: SwiftUI.ButtonStyleConfiguration) -> some View {
        configuration.label
            .foregroundStyle(selected ? BoardStyle.paper : BoardStyle.ink.opacity(hovered ? 0.78 : 1))
            .background(selected ? BoardStyle.ink : BoardStyle.paper, in: RoundedRectangle(cornerRadius: 10))
            .scaleEffect(configuration.isPressed && !reducedMotion ? 0.98 : 1)
            .animation(reducedMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
            .onHover { hovered = $0 }
    }
}

struct DashboardView: View {
    @ObservedObject var model: DashboardModel
    @State private var inspectorOpen = false
    @State private var previousRun: DisplayRun?
    @State private var motionRevision: UInt64 = 0
    @State private var readError = false
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    var body: some View {
        GeometryReader { geometry in
            let drawerWidth: CGFloat = geometry.size.width < 1000 ? 280 : 320
            // Keep columns at a fixed size throughout the reveal; animate translation only.
            let boardWidth = min(720, geometry.size.width - drawerWidth - 96)
            ZStack(alignment: .topLeading) {
                BoardStyle.paper.onTapGesture { closeInspector() }
                CompositedSlide(rect: CGRect(x: inspectorOpen ? 48 : 64, y: 69, width: 320, height: 40),
                                revision: motionRevision, reducedMotion: reducedMotion) {
                    Text("CalendarBridge")
                        .font(.system(size: 28, weight: .medium, design: .serif)).tracking(-0.7)
                        .foregroundStyle(BoardStyle.ink)
                }
                CompositedSlide(rect: CGRect(x: geometry.size.width - 112 - (inspectorOpen ? drawerWidth : 0), y: 58, width: 48, height: 100),
                                revision: motionRevision, reducedMotion: reducedMotion) {
                    VStack(spacing: 16) {
                        Image(nsImage: NSApplication.shared.applicationIconImage)
                            .resizable().interpolation(.high).frame(width: 48, height: 48)
                            .clipShape(RoundedRectangle(cornerRadius: 11)).accessibilityHidden(true)
                        Button(action: model.revealConfig) {
                            Image(systemName: "gearshape").font(.system(size: 19, weight: .regular))
                                .frame(width: 40, height: 36)
                        }.buttonStyle(BoardButtonStyle(selected: false))
                            .help("设置").accessibilityLabel("设置").keyboardShortcut(",", modifiers: .command)
                    }
                }
                CompositedSlide(rect: CGRect(x: (geometry.size.width - boardWidth) / 2 - (inspectorOpen ? drawerWidth / 2 : 0),
                                             y: 218, width: boardWidth, height: geometry.size.height - 218),
                                revision: motionRevision, reducedMotion: reducedMotion) {
                    HStack(alignment: .top, spacing: boardWidth < 580 ? 24 : 48) {
                        ForEach(BoardLane.allCases, id: \.self) { lane in
                            laneView(lane, height: max(180, geometry.size.height - 270))
                        }
                    }
                }
                CompositedSlide(rect: CGRect(x: geometry.size.width - (inspectorOpen ? drawerWidth : 0), y: 0,
                                             width: drawerWidth, height: geometry.size.height),
                                revision: motionRevision, reducedMotion: reducedMotion, finished: transitionFinished) {
                    inspector.background(BoardStyle.ink)
                }
                .allowsHitTesting(inspectorOpen).accessibilityHidden(!inspectorOpen)
                CompositedSlide(rect: CGRect(x: geometry.size.width - (inspectorOpen ? drawerWidth : 0) - 14,
                                             y: geometry.size.height / 2 - 14, width: 28, height: 28),
                                revision: motionRevision, reducedMotion: reducedMotion) {
                    Button(action: closeInspector) {
                        Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(BoardStyle.ink).frame(width: 28, height: 28)
                            .background(BoardStyle.paper, in: Circle()).contentShape(Circle())
                    }.buttonStyle(.plain).help("返回主界面").accessibilityLabel("收起任务详情")
                }
                .opacity(inspectorOpen ? 1 : 0)
                .allowsHitTesting(inspectorOpen).accessibilityHidden(!inspectorOpen)
            }
            .clipped()
        }
        .preferredColorScheme(.light).ignoresSafeArea(.container, edges: .top)
        .background {
            Button("") { closeInspector() }.keyboardShortcut(.escape, modifiers: [])
                .disabled(!inspectorOpen).hidden().accessibilityHidden(true)
        }
        .onExitCommand(perform: closeInspector)
        .onChange(of: model.closeRequest) { _, _ in closeInspector() }
        .onChange(of: model.error, initial: true) { _, error in readError = error != nil }
        .alert("无法读取任务", isPresented: $readError) {
            Button("好", role: .cancel) {}
        } message: { Text(model.error ?? "") }
    }

    private func laneView(_ lane: BoardLane, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 23) {
            Text(lane.rawValue).font(.system(size: 14, weight: .medium))
                .foregroundStyle(BoardStyle.ink.opacity(0.7)).padding(.leading, 12)
                .accessibilityAddTraits(.isHeader)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 7) {
                    ForEach(model.runs.filter { lane.includes($0.record.status) }) { run in
                        Button { select(run) } label: {
                            HStack(alignment: .top, spacing: 12) {
                                Circle().fill(lane.color).frame(width: 7, height: 7).padding(.top, 7)
                                Text(run.displayTitle)
                                    .font(.system(size: 16, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                                    .multilineTextAlignment(.leading)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12).padding(.vertical, 12).frame(minHeight: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(BoardButtonStyle(selected: inspectorOpen && model.selectedID == run.id))
                        .contextMenu {
                            if let url = run.codexURL { Link("在 Codex 中打开", destination: url) }
                        }
                        .help(run.title).accessibilityLabel(run.title)
                        .accessibilityValue(run.record.status.rawValue)
                        .accessibilityAddTraits(inspectorOpen && model.selectedID == run.id ? .isSelected : [])
                    }
                }
            }.scrollIndicators(.hidden).frame(height: height)
        }.frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var inspector: some View {
        VStack(alignment: .leading, spacing: 30) {
            if let run = model.selected ?? previousRun {
                if let url = run.codexURL {
                    Link(destination: url) {
                        HStack(spacing: 10) {
                            Text("在 Codex 中打开").font(.system(size: 13, weight: .medium))
                            Spacer(minLength: 10)
                            Image(systemName: "arrow.up.right").font(.system(size: 11, weight: .semibold))
                        }.padding(.horizontal, 14).frame(height: 40)
                    }
                    .buttonStyle(InspectorOpenButtonStyle())
                    .help("在外部应用 Codex 中打开此任务会话")
                    .accessibilityLabel("在 Codex 中打开，外部应用")
                }
                detailField("开始于", value: run.record.startedAt?.formatted(date: .numeric, time: .shortened) ?? "未记录")
                detailField("模型", value: run.model, monospaced: true)
                VStack(alignment: .leading, spacing: 15) {
                    Text("日志").font(.system(size: 11, weight: .medium)).foregroundStyle(BoardStyle.paper.opacity(0.55))
                    InspectorLog(model: model.log)
                }.frame(maxHeight: .infinity, alignment: .topLeading)
            }
        }.padding(.horizontal, 28).padding(.top, 75).padding(.bottom, 28)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func detailField(_ name: String, value: String, monospaced: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(name).font(.system(size: 11, weight: .medium)).foregroundStyle(BoardStyle.paper.opacity(0.55))
            Text(value).font(.system(size: 13, weight: .regular, design: monospaced ? .monospaced : .default))
                .foregroundStyle(BoardStyle.paper).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func select(_ run: DisplayRun) {
        if inspectorOpen && model.selectedID == run.id { closeInspector(); return }
        if !inspectorOpen { model.beginTransition() }
        model.select(run.id)
        previousRun = model.selected ?? run
        if !inspectorOpen { motionRevision &+= 1; inspectorOpen = true }
    }

    private func closeInspector() {
        guard inspectorOpen else { return }
        model.beginTransition()
        motionRevision &+= 1; inspectorOpen = false
    }
    private func transitionFinished() {
        model.endTransition()
        if !inspectorOpen { model.select(nil) }
    }
}

private struct InspectorLog: View {
    @ObservedObject var model: DetailLogModel
    var body: some View { NativeLogView(text: model.text) }
}

/// A persistent AppKit backing layer owns the slide. SwiftUI commits the end state once,
/// rather than updating offsets for a subtree containing NSTextView every animation frame.
private struct CompositedSlide<Content: View>: NSViewRepresentable {
    let rect: CGRect
    let revision: UInt64
    let reducedMotion: Bool
    var finished: (() -> Void)? = nil
    @ViewBuilder var content: () -> Content
    func makeNSView(context: Context) -> MotionHost { MotionHost() }
    func updateNSView(_ view: MotionHost, context: Context) {
        view.host.rootView = AnyView(content().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).ignoresSafeArea(.container, edges: .top))
        view.move(to: rect, revision: revision, reducedMotion: reducedMotion, finished: finished)
    }
}

@MainActor private final class MotionHost: NSView {
    let host = NSHostingView(rootView: AnyView(EmptyView()))
    private var target: CGRect?
    private var revision: UInt64?
    private var generation: UInt64 = 0
    override var isFlipped: Bool { true }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true; clipsToBounds = true
        host.wantsLayer = true
        host.layerContentsRedrawPolicy = .onSetNeedsDisplay
        addSubview(host)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard host.frame.contains(local) else { return nil }
        return super.hitTest(point)
    }
    func move(to rect: CGRect, revision newRevision: UInt64, reducedMotion: Bool, finished: (() -> Void)?) {
        guard target != rect || revision != newRevision else { return }
        let animate = target != nil && revision != newRevision && !reducedMotion && target?.size == rect.size
        let origin = host.layer?.presentation()?.position ?? host.layer?.position
        generation &+= 1
        let token = generation
        host.layer?.removeAnimation(forKey: "inspector-slide")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        host.frame = rect
        target = rect; revision = newRevision
        CATransaction.commit()
        guard animate, let layer = host.layer, let origin else {
            DispatchQueue.main.async { [weak self] in if self?.generation == token { finished?() } }
            return
        }
        let animation = CABasicAnimation(keyPath: "position")
        animation.fromValue = NSValue(point: origin)
        animation.toValue = NSValue(point: layer.position)
        animation.duration = BoardStyle.duration
        animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            DispatchQueue.main.async { if self?.generation == token { finished?() } }
        }
        layer.add(animation, forKey: "inspector-slide")
        CATransaction.commit()
    }
}

@MainActor final class DashboardWindow: NSWindowController, NSWindowDelegate {
    let model: DashboardModel
    var onClose: (() -> Void)?
    private var keyboardMonitor: Any?
    init(configURL: URL) {
        model = DashboardModel(configURL: configURL)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1160, height: 740),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "CalendarBridge"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = NSColor(BoardStyle.paper)
        window.isMovableByWindowBackground = true
        window.minSize = NSSize(width: 820, height: 600)
        window.contentView = NSHostingView(rootView: DashboardView(model: model))
        window.center()
        super.init(window: window)
        window.delegate = self
        window.setFrameAutosaveName("CalendarBridgeBoardV4")
        installWindowMenu()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    func present() {
        if keyboardMonitor == nil {
            keyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, NSApplication.shared.keyWindow === self.window, self.window?.attachedSheet == nil, event.keyCode == 53,
                      event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return event }
                self.model.requestClose()
                return nil
            }
        }
        NSApplication.shared.setActivationPolicy(.regular)
        showWindow(nil); window?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
    func windowWillClose(_ notification: Notification) {
        if let keyboardMonitor { NSEvent.removeMonitor(keyboardMonitor); self.keyboardMonitor = nil }
        onClose?()
    }
    private func installWindowMenu() {
        guard let menu = NSApplication.shared.mainMenu, menu.item(withTitle: "窗口") == nil else { return }
        let item = NSMenuItem(title: "窗口", action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: "窗口")
        for (title, selector, key) in [("标准尺寸", #selector(standardSize), "1"), ("紧凑尺寸", #selector(compactSize), "2")] {
            let command = NSMenuItem(title: title, action: selector, keyEquivalent: key)
            command.keyEquivalentModifierMask = [.command, .option]
            command.target = self; submenu.addItem(command)
        }
        submenu.addItem(.separator())
        submenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        submenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        item.submenu = submenu; menu.addItem(item)
        NSApplication.shared.windowsMenu = submenu
    }
    @objc private func standardSize() { window?.setContentSize(NSSize(width: 1160, height: 740)); window?.center() }
    @objc private func compactSize() { window?.setContentSize(NSSize(width: 820, height: 600)); window?.center() }
}


// Native adaptation of EasyUI's Neon Edge Button: conic beam, 3s rotation,
// 1pt edge, 10pt radius. The label and official Codex link remain SwiftUI.
private struct InspectorOpenButtonStyle: ButtonStyle {
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    func makeBody(configuration: SwiftUI.ButtonStyleConfiguration) -> some View {
        configuration.label
            .foregroundStyle(Color(white: 0.98))
            .background(NeonEdgeSurface(hovered: hovered, pressed: configuration.isPressed,
                                        reducedMotion: reducedMotion).allowsHitTesting(false))
            .contentShape(RoundedRectangle(cornerRadius: 10))
            .scaleEffect(configuration.isPressed && !reducedMotion ? 0.98 : 1)
            .animation(reducedMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
            .onHover { hovered = $0 }
    }
}

private struct NeonEdgeSurface: NSViewRepresentable {
    let hovered: Bool
    let pressed: Bool
    let reducedMotion: Bool
    func makeNSView(context: Context) -> NeonEdgeView { NeonEdgeView() }
    func updateNSView(_ view: NeonEdgeView, context: Context) {
        view.update(hovered: hovered, pressed: pressed, reducedMotion: reducedMotion)
    }
}

private final class NeonEdgeView: NSView {
    private let surface = CALayer()
    private let edge = CALayer()
    private let beam = CAGradientLayer()
    private let outline = CAShapeLayer()
    private var reducedMotion = false
    private var observers: [NSObjectProtocol] = []
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        guard let root = layer else { return }
        root.masksToBounds = false
        surface.cornerRadius = 10
        surface.shadowColor = NSColor.white.cgColor
        surface.shadowOpacity = 0.15
        surface.shadowRadius = 9
        surface.shadowOffset = .zero
        root.addSublayer(surface)
        root.addSublayer(edge)
        edge.addSublayer(beam)
        edge.mask = outline
        outline.fillColor = nil
        outline.strokeColor = NSColor.white.cgColor
        outline.lineWidth = 1
        beam.type = .conic
        beam.startPoint = CGPoint(x: 0.5, y: 0.5)
        beam.endPoint = CGPoint(x: 0.5, y: 1)
        beam.colors = [NSColor.white.withAlphaComponent(0).cgColor,
                       NSColor.white.withAlphaComponent(0).cgColor,
                       NSColor.white.withAlphaComponent(0.85).cgColor,
                       NSColor.white.withAlphaComponent(0).cgColor]
        beam.locations = [0, NSNumber(value: 280.0 / 360), NSNumber(value: 340.0 / 360), 1]
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        if let window {
            observers.append(NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in self?.updateAnimation() })
        }
        updateAnimation()
    }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surface.frame = bounds
        surface.shadowPath = CGPath(roundedRect: bounds, cornerWidth: 10, cornerHeight: 10, transform: nil)
        edge.frame = bounds
        outline.frame = bounds
        outline.path = CGPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                              cornerWidth: 9.5, cornerHeight: 9.5, transform: nil)
        // A square extending beyond every corner prevents rotation exposing an empty edge.
        let side = hypot(bounds.width, bounds.height) + 2
        beam.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        beam.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }
    func update(hovered: Bool, pressed: Bool, reducedMotion: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surface.backgroundColor = NSColor(white: pressed ? 0.09 : hovered ? 11.0 / 255 : 5.0 / 255, alpha: 1).cgColor
        beam.opacity = reducedMotion ? 0.4 : 1
        CATransaction.commit()
        self.reducedMotion = reducedMotion
        updateAnimation()
    }
    private func updateAnimation() {
        guard !reducedMotion, let window, window.occlusionState.contains(.visible) else {
            beam.removeAnimation(forKey: "edgeRotation")
            return
        }
        guard beam.animation(forKey: "edgeRotation") == nil else { return }
        let rotation = CABasicAnimation(keyPath: "transform.rotation.z")
        rotation.fromValue = 0
        rotation.toValue = -2 * Double.pi
        rotation.duration = 3
        rotation.repeatCount = .infinity
        rotation.timingFunction = CAMediaTimingFunction(name: .linear)
        beam.add(rotation, forKey: "edgeRotation")
    }
}
