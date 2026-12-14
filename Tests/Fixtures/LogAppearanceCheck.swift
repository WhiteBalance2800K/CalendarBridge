import AppKit

@main struct LogAppearanceCheck {
    @MainActor static func main() {
        let view = NSTextView(usingTextLayoutManager: true)
        view.isEditable = false
        func check(_ expected: String) {
            precondition(view.string == expected, "Log content changed unexpectedly")
            let storage = view.textStorage!
            storage.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
                guard let color = (value as? NSColor)?.usingColorSpace(.deviceRGB) else { preconditionFailure("Missing log foreground color") }
                precondition(color.redComponent == 1 && color.greenComponent == 1 && color.blueComponent == 1 && color.alphaComponent == 1, "Log text must remain opaque white")
            }
            let typing = (view.typingAttributes[.foregroundColor] as! NSColor).usingColorSpace(.deviceRGB)!
            precondition(typing.redComponent == 1 && typing.greenComponent == 1 && typing.blueComponent == 1, "Typing color reverted")
        }
        let first = "日志：第一行\n"
        LogTextStyle.apply(first, to: view, previous: nil); check(first)
        let appended = first + "第二行 🕊️\n"
        LogTextStyle.apply(appended, to: view, previous: first); check(appended)
        // Simulate a light-appearance text view reverting its insertion defaults.
        view.textColor = .black; view.typingAttributes = [.foregroundColor: NSColor.black]
        LogTextStyle.apply("另一项任务", to: view, previous: appended); check("另一项任务")
        LogTextStyle.apply("", to: view, previous: "另一项任务"); check("")
        LogTextStyle.apply("清空后的新日志", to: view, previous: ""); check("清空后的新日志")
        print("Log appearance: initial, append, replacement, clear and refill passed")
    }
}
