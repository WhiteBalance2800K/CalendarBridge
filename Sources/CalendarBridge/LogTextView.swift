import AppKit
import SwiftUI

/// Every insertion carries explicit attributes. TextKit 2 must not fall back to
/// the light appearance's default black typing color after clearing/replacing text.
@MainActor enum LogTextStyle {
    static var attributes: [NSAttributedString.Key: Any] {
        [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor.white]
    }
    static func apply(_ text: String, to view: NSTextView, previous: String?) {
        let attributes = Self.attributes
        if view.textColor != NSColor.white { view.textColor = .white }
        view.typingAttributes = attributes
        guard let storage = view.textStorage else { return }
        if let previous, text.hasPrefix(previous), storage.length == (previous as NSString).length {
            let suffix = (text as NSString).substring(from: storage.length)
            storage.append(NSAttributedString(string: suffix, attributes: attributes))
        } else {
            storage.setAttributedString(NSAttributedString(string: text, attributes: attributes))
        }
        view.typingAttributes = attributes
    }
}

struct NativeLogView: NSViewRepresentable {
    let text: String
    final class Coordinator { var text: String? }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.scrollerKnobStyle = .light
        let textView = NSTextView(usingTextLayoutManager: true)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.usesAdaptiveColorMappingForDarkAppearance = false
        textView.textColor = .white
        textView.typingAttributes = LogTextStyle.attributes
        textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.textContainerInset = NSSize(width: 0, height: 5)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.setAccessibilityLabel("日志")
        scroll.documentView = textView
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard context.coordinator.text != text, let view = scroll.documentView as? NSTextView else { return }
        let follow = context.coordinator.text != nil && scroll.contentView.bounds.maxY >= view.bounds.height - 24
        let position = scroll.contentView.bounds.origin
        LogTextStyle.apply(text, to: view, previous: context.coordinator.text)
        if follow { view.scrollRangeToVisible(NSRange(location: (text as NSString).length, length: 0)) }
        else { scroll.contentView.scroll(to: position); scroll.reflectScrolledClipView(scroll.contentView) }
        context.coordinator.text = text
    }
}

