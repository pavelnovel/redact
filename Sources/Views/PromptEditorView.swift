import AppKit

@MainActor
final class PromptEditorView: NSView, NSTextViewDelegate {
    private let library: ScriptLibrary
    private let picker = NSPopUpButton()
    private let editor = NSTextView()
    private let hint = NSTextField(labelWithString: "")
    private let save = NSButton(title: "Use Script", target: nil, action: nil)
    private var scripts: [ScriptLibrary.Entry] = []
    private var selected: ScriptLibrary.Entry?
    var onDone: ((ScriptLibrary.Entry?) -> Void)?

    init(library: ScriptLibrary) {
        self.library = library
        super.init(frame: .zero)
        let heading = NSTextField(labelWithString: "Script")
        heading.font = .systemFont(ofSize: 14, weight: .semibold)
        picker.target = self
        picker.action = #selector(choose)
        picker.setAccessibilityLabel("Saved scripts")
        picker.cell?.lineBreakMode = .byTruncatingTail
        picker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isHorizontallyResizable = false
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.containerSize.height = .greatestFiniteMagnitude
        editor.font = .systemFont(ofSize: 17)
        editor.textColor = Theme.textPrimary
        editor.backgroundColor = Theme.surface0
        editor.textContainerInset = NSSize(width: 12, height: 10)
        editor.setAccessibilityLabel("Teleprompter script")
        editor.delegate = self
        scroll.documentView = editor
        hint.font = .systemFont(ofSize: 12)
        hint.lineBreakMode = .byTruncatingTail
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let back = NSButton(title: "Cancel", target: self, action: #selector(cancel))
        save.target = self
        save.action = #selector(useScript)
        let header = NSStackView(views: [heading, NSView(), picker])
        let footer = NSStackView(views: [hint, NSView(), back, save])
        for view in [header, scroll, footer] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14).isActive = true
            view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14).isActive = true
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            picker.widthAnchor.constraint(equalToConstant: 320),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
            scroll.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -10),
            footer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        Theme.surface2.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill()
    }

    func open(current: ScriptLibrary.Entry?) {
        do {
            scripts = try library.load()
            picker.removeAllItems()
            picker.addItem(withTitle: "New Script")
            for (i, entry) in scripts.enumerated() {
                picker.addItem(withTitle: "\(i + 1). \(entry.title)")
            }
            let selection = current ?? scripts.first
            picker.selectItem(at: scripts.firstIndex(where: { $0.id == selection?.id }).map { $0 + 1 } ?? 0)
            choose()
        } catch { show(error) }
    }

    @objc private func choose() {
        let index = picker.indexOfSelectedItem - 1
        selected = scripts.indices.contains(index) ? scripts[index] : nil
        editor.string = selected?.text ?? ""
        editor.undoManager?.removeAllActions(withTarget: editor)
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        editor.scrollToBeginningOfDocument(nil)
        updateHint()
        window?.makeFirstResponder(editor)
    }

    func textDidChange(_ notification: Notification) { updateHint() }

    private func updateHint() {
        let count = PromptScript(editor.string).words.count
        picker.isEnabled = editor.string == (selected?.text ?? "")
        save.isEnabled = count > 0
        hint.textColor = Theme.textSecondary
        hint.stringValue = count == 0 ? "Type or paste your script here." : "\(count) words · Use Script saves on this Mac"
    }

    private func show(_ error: Error) {
        hint.textColor = Theme.error
        hint.stringValue = error.localizedDescription
        hint.toolTip = error.localizedDescription
    }

    @objc func cancel() { onDone?(nil) }

    @objc private func useScript() {
        do {
            let text = editor.string.trimmingCharacters(in: .whitespacesAndNewlines)
            onDone?(try library.save(text, replacing: selected?.id))
        } catch { show(error) }
    }

    // Redact's normal Edit menu routes Select All and Undo to the transcript window.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === editor else { return super.performKeyEquivalent(with: event) }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "z" {
            editor.undoManager?.redo()
            return true
        }
        guard modifiers == .command else { return super.performKeyEquivalent(with: event) }
        switch event.charactersIgnoringModifiers {
        case "a": editor.selectAll(nil)
        case "x": editor.cut(nil)
        case "c": editor.copy(nil)
        case "v": editor.pasteAsPlainText(nil)
        case "z": editor.undoManager?.undo()
        case "\r": if save.isEnabled { useScript() }
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }
}
