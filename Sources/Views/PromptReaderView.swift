import AppKit

/// This view is a sibling of the camera preview. The movie output only sees the capture session.
@MainActor
final class PromptReaderView: NSView {
    override var isFlipped: Bool { true }
    var onSeek: ((Int) -> Void)?
    var opacity = 0.72 { didSet { needsDisplay = true } }
    private let storage = NSTextStorage()
    private let manager = NSLayoutManager()
    private let container = NSTextContainer(size: .zero)
    private var script = PromptScript("")
    private var cursor = 0
    private var offset: CGFloat = 0
    private var target: CGFloat = 0
    private var animation: Timer?
    private var scrollDelta: CGFloat = 0
    private let inset: CGFloat = 18

    override init(frame: NSRect) {
        super.init(frame: frame)
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        container.lineFragmentPadding = 0
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("Teleprompter script")
        toolTip = "Scroll to find a line or click a word to continue there"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ script: PromptScript, fontSize: CGFloat, index: Int) {
        self.script = script
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 4
        style.paragraphSpacing = 5
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.7)
        shadow.shadowBlurRadius = 3
        storage.setAttributedString(NSAttributedString(string: script.text, attributes: [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: NSColor.white, .paragraphStyle: style, .shadow: shadow,
        ]))
        setAccessibilityValue(script.text)
        cursor = index
        updateWidth()
        position(at: index, animated: false)
    }

    override func layout() {
        super.layout()
        if updateWidth() { position(at: cursor, animated: false) }
    }

    @discardableResult
    private func updateWidth() -> Bool {
        let width = max(1, bounds.width - inset * 2)
        guard container.size.width != width else { return false }
        container.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        return true
    }

    func position(at index: Int, animated: Bool) {
        guard !script.words.isEmpty, bounds.width > 2 * inset else { return }
        cursor = min(max(index, 0), script.words.count)
        let current = script.words[min(cursor, script.words.count - 1)].range
        let glyph = manager.glyphIndexForCharacter(at: current.location)
        target = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
        needsDisplay = true
        if !animated || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || abs(target - offset) > bounds.height {
            offset = target
            animation?.invalidate()
            animation = nil
        } else if animation == nil, target != offset {
            animation = Timer.scheduledTimer(withTimeInterval: 1 / 60.0, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { timer.invalidate(); return }
                    self.offset += (self.target - self.offset) * 0.26
                    if abs(self.target - self.offset) < 0.5 {
                        self.offset = self.target
                        timer.invalidate()
                        self.animation = nil
                    }
                    self.needsDisplay = true
                }
            }
        }
    }

    private var origin: NSPoint { NSPoint(x: inset, y: 10 - offset.rounded()) }

    override func draw(_ dirtyRect: NSRect) {
        NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).addClip()
        NSColor.black.withAlphaComponent(opacity).setFill()
        bounds.fill()
        guard !script.words.isEmpty else { return }
        NSBezierPath(rect: bounds.insetBy(dx: 0, dy: 7)).addClip()
        let visible = manager.glyphRange(forBoundingRect: bounds.offsetBy(dx: -origin.x, dy: -origin.y), in: container)
        if cursor < script.words.count {
            let glyphs = manager.glyphRange(forCharacterRange: script.words[cursor].range, actualCharacterRange: nil)
            let rect = manager.boundingRect(forGlyphRange: glyphs, in: container)
                .offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -3, dy: -1)
            Theme.accent.withAlphaComponent(0.8).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
        }
        manager.drawGlyphs(forGlyphRange: visible, at: origin)
    }

    override func scrollWheel(with event: NSEvent) {
        guard !script.words.isEmpty, event.momentumPhase.isEmpty else { return }
        if event.phase == .began { scrollDelta = 0 }
        scrollDelta -= event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 30)
        guard abs(scrollDelta) >= 24 else { return }
        let forward = scrollDelta > 0
        scrollDelta = 0
        seekLine(forward: forward)
    }

    func seekLine(forward: Bool) {
        guard !script.words.isEmpty else { return }
        func line(at word: Int) -> NSRange {
            let glyph = manager.glyphIndexForCharacter(at: script.words[word].range.location)
            var glyphs = NSRange()
            _ = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &glyphs)
            return manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        }
        let current = line(at: min(cursor, script.words.count - 1))
        let start: Int
        if forward {
            start = NSMaxRange(current)
        } else {
            guard let previous = script.words.lastIndex(where: { $0.range.location < current.location }) else {
                onSeek?(0)
                return
            }
            start = line(at: previous).location
        }
        if let first = script.words.firstIndex(where: { $0.range.location >= start }) { onSeek?(first) }
    }

    override func mouseDown(with event: NSEvent) {
        guard !script.words.isEmpty else { return }
        let click = convert(event.locationInWindow, from: nil)
        let point = NSPoint(x: click.x - origin.x, y: click.y - origin.y)
        let char = manager.characterIndex(for: point, in: container, fractionOfDistanceBetweenInsertionPoints: nil)
        if let index = script.words.firstIndex(where: { NSMaxRange($0.range) > char }) { onSeek?(index) }
    }
}
