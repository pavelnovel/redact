import AppKit

@MainActor
final class TeleprompterView: NSView {
    private let session: RecordingSession
    private let library: ScriptLibrary
    private let defaults: UserDefaults
    private let reader = PromptReaderView()
    private let editor: PromptEditorView
    private let countdown = NSTextField(labelWithString: "")
    private let mode = NSSegmentedControl(labels: ["Follow Voice", "Timed"], trackingMode: .selectOne,
                                          target: nil, action: nil)
    private let speed = NSPopUpButton()
    private let size = NSPopUpButton()
    private let shade = NSSlider(value: 72, minValue: 15, maxValue: 100, target: nil, action: nil)
    private let options = NSStackView()
    private let transport = NSStackView()
    private let cueHint = NSTextField(labelWithString: "Click a word to start there")
    private let progress = NSTextField(labelWithString: "")
    private let pause = NSButton(title: "Pause", target: nil, action: nil)
    private let timed = NSButton(title: "Use Timed", target: nil, action: nil)
    private var selected: ScriptLibrary.Entry?
    private(set) var playback = PromptPlayback(script: PromptScript(""), mode: .voice, wordsPerMinute: 140)
    private var voiceTask: Task<Void, Never>?
    private var input: PromptAudioInput?
    private var fallback: String?
    private var startTime: TimeInterval?
    private(set) var isEnabled = false
    var isEditing: Bool { !editor.isHidden }
    var isCounting: Bool { startTime != nil }
    var onChange: (() -> Void)?

    init(session: RecordingSession, library: ScriptLibrary, defaults: UserDefaults) {
        self.session = session
        self.library = library
        self.defaults = defaults
        self.editor = PromptEditorView(library: library)
        super.init(frame: .zero)
        wantsLayer = true
        isHidden = true
        editor.isHidden = true
        countdown.isHidden = true
        countdown.font = .monospacedDigitSystemFont(ofSize: 46, weight: .bold)
        countdown.textColor = .white
        countdown.alignment = .center
        countdown.wantsLayer = true
        countdown.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.8).cgColor
        countdown.layer?.cornerRadius = 12
        countdown.setAccessibilityLabel("Recording countdown")
        mode.selectedSegment = defaults.bool(forKey: "prompt.timed") ? 1 : 0
        if #unavailable(macOS 26) {
            mode.selectedSegment = 1
            mode.setEnabled(false, forSegment: 0)
            mode.toolTip = "Follow Voice requires macOS 26 and on-device Dictation."
        }
        mode.target = self
        mode.action = #selector(updateOptions)
        for (picker, label, values, suffix, selected) in [
            (speed, "Scroll speed", Array(stride(from: 60, through: 240, by: 10)), "wpm", 140),
            (size, "Text size", [18, 20, 22, 24, 26, 28, 30, 32, 36, 40], "pt", 26)
        ] {
            picker.setAccessibilityLabel(label)
            picker.toolTip = label
            picker.target = self
            picker.action = #selector(updateOptions)
            for value in values {
                picker.addItem(withTitle: "\(value) \(suffix)")
                picker.lastItem?.tag = value
            }
            let preference = defaults.integer(forKey: picker === speed ? "prompt.speed" : "prompt.size")
            picker.selectItem(withTag: values.contains(preference) ? preference : selected)
        }
        shade.target = self
        shade.action = #selector(updateOptions)
        shade.setAccessibilityLabel("Background opacity")
        shade.toolTip = "Background opacity"
        if let opacity = defaults.object(forKey: "prompt.opacity") as? Double { shade.doubleValue = opacity }
        let label = NSTextField(labelWithString: "Opacity")
        label.font = .systemFont(ofSize: 12)
        let restart = NSButton(title: "Restart", target: self, action: #selector(restartScript))
        pause.target = self
        pause.action = #selector(togglePause)
        pause.toolTip = "Pause or resume scrolling (Space)"
        timed.target = self
        timed.action = #selector(useTimed)
        progress.font = .systemFont(ofSize: 12, weight: .medium)
        progress.lineBreakMode = .byTruncatingTail
        progress.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let bar = NSView()
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.94).cgColor
        bar.layer?.cornerRadius = 10
        cueHint.font = .systemFont(ofSize: 13, weight: .medium)
        cueHint.isHidden = true
        cueHint.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(cueHint)
        for stack in [options, transport] {
            stack.orientation = .horizontal
            stack.spacing = 10
            stack.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
                stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
                stack.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            ])
        }
        for view in [mode, speed, size, NSView(), label, shade] { options.addArrangedSubview(view) }
        for view in [progress, NSView(), timed, restart, pause] { transport.addArrangedSubview(view) }
        transport.isHidden = true
        for view in [reader, bar, countdown, editor] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            reader.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            reader.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            reader.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            reader.heightAnchor.constraint(equalToConstant: 152),
            bar.leadingAnchor.constraint(equalTo: reader.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: reader.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: 48),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            cueHint.centerXAnchor.constraint(equalTo: bar.centerXAnchor),
            cueHint.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            shade.widthAnchor.constraint(equalToConstant: 105),
            countdown.widthAnchor.constraint(equalToConstant: 72),
            countdown.heightAnchor.constraint(equalToConstant: 60),
            countdown.centerXAnchor.constraint(equalTo: centerXAnchor),
            countdown.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 54),
            editor.leadingAnchor.constraint(equalTo: leadingAnchor),
            editor.trailingAnchor.constraint(equalTo: trailingAnchor),
            editor.topAnchor.constraint(equalTo: topAnchor),
            editor.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        reader.onSeek = { [weak self] index in self?.seek(index) }
        editor.onDone = { [weak self] entry in self?.finishEditing(entry) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        isHidden = !enabled
        if enabled {
            selected = selected ?? (try? library.load().first)
            if let selected { finishEditing(selected) } else { editScript() }
        } else {
            stop()
            onChange?()
        }
    }

    func editScript() {
        editor.isHidden = false
        editor.open(current: selected)
        onChange?()
    }

    private func finishEditing(_ entry: ScriptLibrary.Entry?) {
        window?.makeFirstResponder(nil)
        editor.isHidden = true
        if let entry { selected = entry }
        guard let selected else { setEnabled(false); return }
        playback = PromptPlayback(script: PromptScript(selected.text), mode: .voice,
                                  wordsPerMinute: Double(speed.selectedTag()))
        updateOptions()
        onChange?()
    }

    @objc private func updateOptions() {
        defaults.set(mode.selectedSegment == 1, forKey: "prompt.timed")
        defaults.set(speed.selectedTag(), forKey: "prompt.speed")
        defaults.set(size.selectedTag(), forKey: "prompt.size")
        defaults.set(shade.doubleValue, forKey: "prompt.opacity")
        speed.isEnabled = mode.selectedSegment == 1
        reader.opacity = shade.doubleValue / 100
        reader.show(playback.script, fontSize: CGFloat(size.selectedTag()), index: playback.index)
    }

    func startCountdown(now: TimeInterval) {
        guard isEnabled, !isEditing, !isCounting, session.phase == .ready else { return }
        let start = playback.finished ? 0 : playback.index
        let choice: PromptPlayback.Mode = mode.selectedSegment == 0 ? .voice : .timed
        playback = PromptPlayback(script: playback.script, mode: choice, wordsPerMinute: Double(speed.selectedTag()))
        seek(start)
        startTime = now
        cueHint.isHidden = false
        cueHint.stringValue = "Click a word to start there"
        countdown.isHidden = false
        countdown.stringValue = "3"
        options.isHidden = true
        transport.isHidden = true
        if choice == .voice { connectVoice() }
        onChange?()
    }

    func tick(now: TimeInterval) {
        if let startTime {
            let remaining = 3 - Int(now - startTime)
            if remaining > 0 {
                countdown.stringValue = String(remaining)
            } else {
                self.startTime = nil
                countdown.isHidden = true
                session.record()
            }
        } else if session.phase == .recording && isEnabled {
            let previous = playback.index
            playback.tick(at: now)
            if playback.index != previous { updateReader() }
        }
    }

    func phaseChanged() {
        guard isEnabled else { return }
        switch session.phase {
        case .recording:
            cueHint.isHidden = true
            input?.listen(true)
            transport.isHidden = false
            updateReader()
        case .starting: break
        case .ready: isHidden = false
        case .preparing, .failed, .saving, .closed:
            stop()
            isHidden = true
        }
    }

    func cancelCountdown() {
        stop()
        onChange?()
    }

    private func stopVoice() {
        voiceTask?.cancel()
        voiceTask = nil
        if let input {
            input.finish()
            session.disconnectVoice(input)
        }
        input = nil
    }

    private func stop() {
        stopVoice()
        startTime = nil
        fallback = nil
        cueHint.isHidden = true
        countdown.isHidden = true
        options.isHidden = false
        transport.isHidden = true
    }

    private func connectVoice() {
        guard #available(macOS 26, *) else { useTimed(); return }
        let feed = PromptAudioInput()
        input = feed
        voiceTask = Task { [weak self, session] in
            do {
                try Task.checkCancellation()
                guard await session.connectVoice(feed) else {
                    throw RecordingError.unavailable("Mic unavailable for dictation.")
                }
                try Task.checkCancellation()
                try await LocalDictation.follow(feed) { [weak self] partial in
                    guard let self, self.input === feed, session.phase == .recording else { return }
                    let previous = self.playback.index
                    self.playback.hear(partial)
                    if previous != self.playback.index { self.updateReader() }
                }
                if !Task.isCancelled { self?.fallBack("Dictation ended.") }
            } catch {
                guard !Task.isCancelled, self?.input === feed else { return }
                self?.fallBack((error as? RecordingError)?.localizedDescription ?? "Dictation unavailable.")
            }
        }
    }

    private func fallBack(_ reason: String) {
        fallback = reason
        cueHint.stringValue = "Using timed scrolling. \(reason)"
        useTimed()
    }

    @objc private func useTimed() {
        stopVoice()
        playback.switchToTimed()
        updateReader()
    }

    @objc private func restartScript() { seek(0) }

    private func seek(_ index: Int) {
        playback.move(to: index)
        updateReader(animated: false)
    }

    @objc private func togglePause() {
        guard !playback.finished else { return }
        playback.togglePause()
        input?.listen(!playback.paused)
        updateReader()
    }

    private func updateReader(animated: Bool = true) {
        reader.position(at: playback.index, animated: animated)
        timed.isHidden = playback.mode == .timed
        pause.title = playback.paused ? "Resume" : "Pause"
        pause.isEnabled = !playback.finished
        let speedText = "Timed · \(Int(playback.wordsPerMinute)) wpm"
        if playback.finished {
            progress.stringValue = "End of script · Still recording"
        } else if playback.paused {
            progress.stringValue = "Script paused · Still recording"
        } else if playback.mode == .voice {
            progress.stringValue = "Following voice · Space to pause"
        } else {
            progress.stringValue = fallback.map { "\(speedText) · \($0)" } ?? "\(speedText) · Space to pause"
        }
        progress.toolTip = progress.stringValue
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isEnabled, !isHidden else { return false }
        if isEditing {
            if event.keyCode == 53 { editor.cancel(); return true }
            return editor.performKeyEquivalent(with: event)
        }
        if isCounting, event.keyCode == 53 { cancelCountdown(); return true }
        guard session.phase == .recording, event.charactersIgnoringModifiers == " ",
              event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return false }
        if !event.isARepeat, !playback.finished { togglePause() }
        return true
    }
}
