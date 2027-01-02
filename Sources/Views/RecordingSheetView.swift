import AppKit
import AVFoundation

/// Plain Space can otherwise activate the focused button before the reader receives it.
@MainActor
final class RecordingWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, let sheet = contentView as? RecordingSheetView,
           sheet.handlePromptKey(event) { return }
        super.sendEvent(event)
    }
}

@MainActor
final class RecordingSheetView: NSView {
    static let size = NSSize(width: 656, height: 544)

    private let session: RecordingSession
    private let prompter: TeleprompterView
    private let promptToggle = NSButton(checkboxWithTitle: "Teleprompter", target: nil, action: nil)
    private let script = NSButton(title: "Script…", target: nil, action: nil)
    private let preview = NSView()
    private let status = NSTextField(labelWithString: "")
    private let message = NSTextField(wrappingLabelWithString: "")
    private let camera = NSPopUpButton()
    private let microphone = NSPopUpButton()
    private let level = NSLevelIndicator()
    private let primary = NSButton()
    private let cancel = NSButton()
    private var clock: Timer?
    private var shownInputs: RecordingInputs?

    init(session: RecordingSession, library: ScriptLibrary = ScriptLibrary(), defaults: UserDefaults = .standard) {
        prompter = TeleprompterView(session: session, library: library, defaults: defaults)
        self.session = session
        super.init(frame: NSRect(origin: .zero, size: Self.size))

        let title = NSTextField(labelWithString: "Record Video")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        status.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        status.setAccessibilityLabel("Recorder status")

        promptToggle.target = self
        promptToggle.action = #selector(togglePrompter)
        script.target = self
        script.action = #selector(editScript)
        script.controlSize = .small

        let layer = session.previewLayer
        layer.videoGravity = .resizeAspect
        layer.cornerRadius = 10
        layer.masksToBounds = true
        layer.backgroundColor = NSColor.black.cgColor
        preview.layer = layer
        preview.wantsLayer = true
        preview.setAccessibilityLabel("Camera preview")
        message.alignment = .center
        message.textColor = Theme.textPrimary
        message.font = .systemFont(ofSize: 14)
        message.maximumNumberOfLines = 6

        let cameraLabel = NSTextField(labelWithString: "Camera")
        let micLabel = NSTextField(labelWithString: "Microphone")
        for (picker, label) in [(camera, cameraLabel), (microphone, micLabel)] {
            label.textColor = Theme.textSecondary
            label.font = .systemFont(ofSize: 12)
            picker.target = self
            picker.action = #selector(changeInput)
            picker.setAccessibilityLabel(label.stringValue)
            picker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            picker.cell?.lineBreakMode = .byTruncatingTail
        }
        level.levelIndicatorStyle = .continuousCapacity
        level.minValue = 0
        level.maxValue = 1
        level.fillColor = Theme.accent
        level.setAccessibilityLabel("Microphone level")
        let folder = NSButton(title: "Movies / Redact Recordings", target: self, action: #selector(showFolder))
        folder.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        folder.imagePosition = .imageLeading
        folder.isBordered = false
        folder.contentTintColor = Theme.textSecondary
        folder.font = .systemFont(ofSize: 12)
        folder.toolTip = "Show the folder where Redact saves original takes"
        for button in [cancel, primary] {
            button.bezelStyle = .rounded
            button.controlSize = .large
            button.target = self
        }
        cancel.title = "Cancel"
        cancel.keyEquivalent = "\u{1b}"
        cancel.action = #selector(cancelClicked)
        primary.keyEquivalent = "\r"
        primary.action = #selector(performPrimary)
        for view in [title, status, preview, message, prompter, promptToggle, script,
                     cameraLabel, micLabel, camera, microphone, level, folder, cancel, primary] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 20),
            promptToggle.leadingAnchor.constraint(equalTo: title.trailingAnchor, constant: 24),
            promptToggle.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            script.leadingAnchor.constraint(equalTo: promptToggle.trailingAnchor, constant: 10),
            script.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            prompter.leadingAnchor.constraint(equalTo: preview.leadingAnchor),
            prompter.trailingAnchor.constraint(equalTo: preview.trailingAnchor),
            prompter.topAnchor.constraint(equalTo: preview.topAnchor),
            prompter.bottomAnchor.constraint(equalTo: preview.bottomAnchor),
            status.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24),
            status.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            preview.topAnchor.constraint(equalTo: topAnchor, constant: 54),
            preview.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: status.trailingAnchor),
            preview.heightAnchor.constraint(equalTo: preview.widthAnchor, multiplier: 9.0 / 16),
            message.centerXAnchor.constraint(equalTo: preview.centerXAnchor),
            message.centerYAnchor.constraint(equalTo: preview.centerYAnchor),
            message.widthAnchor.constraint(equalTo: preview.widthAnchor, constant: -100),
            cameraLabel.leadingAnchor.constraint(equalTo: preview.leadingAnchor),
            cameraLabel.topAnchor.constraint(equalTo: preview.bottomAnchor, constant: 16),
            micLabel.leadingAnchor.constraint(equalTo: centerXAnchor, constant: 8),
            micLabel.topAnchor.constraint(equalTo: cameraLabel.topAnchor),
            level.trailingAnchor.constraint(equalTo: preview.trailingAnchor),
            level.widthAnchor.constraint(equalToConstant: 90),
            level.heightAnchor.constraint(equalToConstant: 6),
            level.centerYAnchor.constraint(equalTo: micLabel.centerYAnchor),
            camera.leadingAnchor.constraint(equalTo: cameraLabel.leadingAnchor),
            camera.topAnchor.constraint(equalTo: cameraLabel.bottomAnchor, constant: 6),
            camera.trailingAnchor.constraint(equalTo: centerXAnchor, constant: -8),
            microphone.leadingAnchor.constraint(equalTo: micLabel.leadingAnchor),
            microphone.trailingAnchor.constraint(equalTo: preview.trailingAnchor),
            microphone.topAnchor.constraint(equalTo: camera.topAnchor),
            primary.trailingAnchor.constraint(equalTo: preview.trailingAnchor),
            primary.widthAnchor.constraint(greaterThanOrEqualToConstant: 112),
            primary.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -22),
            cancel.trailingAnchor.constraint(equalTo: primary.leadingAnchor, constant: -10),
            cancel.centerYAnchor.constraint(equalTo: primary.centerYAnchor),
            folder.leadingAnchor.constraint(equalTo: preview.leadingAnchor),
            folder.centerYAnchor.constraint(equalTo: primary.centerYAnchor),
        ])
        prompter.onChange = { [weak self] in self?.refresh() }
        session.onChange = { [weak self] in
            self?.prompter.phaseChanged()
            self?.refresh()
        }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        Theme.surface1.setFill()
        dirtyRect.fill()
    }

    private func refresh() {
        if let choices = session.inputs, choices != shownInputs {
            func populate(_ picker: NSPopUpButton, _ devices: [RecordingInputs.Device], _ chosen: String) {
                picker.removeAllItems()
                for device in devices {
                    let item = NSMenuItem(title: device.name, action: nil, keyEquivalent: "")
                    item.representedObject = device.id
                    picker.menu?.addItem(item)
                    if device.id == chosen { picker.select(item) }
                }
            }
            populate(camera, choices.cameras, choices.cameraID)
            populate(microphone, choices.microphones, choices.microphoneID)
            shownInputs = choices
        }

        let phase = session.phase
        clock?.invalidate()
        clock = nil
        level.isHidden = true
        cancel.isHidden = !phase.canCancel
        primary.isEnabled = phase == .ready || phase == .recording
        primary.title = "Record"
        message.stringValue = ""
        status.textColor = Theme.textSecondary
        var allowSelection = phase == .ready
        switch phase {
        case .preparing:
            status.stringValue = "Preparing"
            message.stringValue = "Starting the camera and microphone…"
        case .ready, .recording:
            if phase == .recording {
                status.textColor = Theme.error
                primary.title = "Stop & Edit"
            }
            updateMeters()
            clock = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { timer.invalidate(); return }
                    self.prompter.tick(now: ProcessInfo.processInfo.systemUptime)
                    if timer.isValid { self.updateMeters() }
                }
            }
        case .starting:
            status.stringValue = "Starting…"
            primary.title = "Stop & Edit"
            primary.isEnabled = true
        case .saving:
            status.stringValue = "Saving original…"
            primary.title = "Saving…"
        case .failed(let problem):
            status.stringValue = "Unable to record"
            status.textColor = Theme.error
            message.stringValue = problem
            primary.title = "Try Again"
            primary.isEnabled = true
            allowSelection = shownInputs != nil
        case .closed:
            status.stringValue = "Closing…"
            primary.title = "Closing…"
        }
        let busy = prompter.isCounting || prompter.isEditing
        if busy && phase == .ready {
            primary.isEnabled = false
            cancel.title = prompter.isCounting ? "Cancel Countdown" : "Cancel"
            cancel.isHidden = prompter.isEditing
            allowSelection = false
        } else {
            cancel.title = "Cancel"
        }
        promptToggle.state = prompter.isEnabled ? .on : .off
        promptToggle.isEnabled = phase == .ready && !busy
        script.isHidden = !prompter.isEnabled || phase != .ready || busy
        camera.isEnabled = allowSelection
        microphone.isEnabled = allowSelection
    }

    private func updateMeters() {
        status.stringValue = session.phase == .recording ? "Recording  " + session.elapsed : "Preview"
        session.readLevel { [weak self] value in
            guard let self, session.phase == .ready || session.phase == .recording else { return }
            level.isHidden = value == nil
            level.doubleValue = value ?? 0
        }
    }

    @objc private func changeInput() {
        session.prepare(cameraID: camera.selectedItem?.representedObject as? String,
                        microphoneID: microphone.selectedItem?.representedObject as? String)
    }

    @objc private func performPrimary() {
        switch session.phase {
        case .ready:
            if prompter.isEnabled {
                prompter.startCountdown(now: ProcessInfo.processInfo.systemUptime)
            } else {
                session.record()
            }
        case .starting, .recording: session.stop()
        case .failed: changeInput()
        default: break
        }
    }

    @objc private func togglePrompter() { prompter.setEnabled(promptToggle.state == .on) }
    @objc private func editScript() { prompter.editScript() }

    @objc private func cancelClicked() {
        if prompter.isCounting { prompter.cancelCountdown() } else { session.cancel() }
    }

    func handlePromptKey(_ event: NSEvent) -> Bool { prompter.performKeyEquivalent(with: event) }

    @objc private func showFolder() {
        do {
            try FileManager.default.createDirectory(at: session.folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(session.folder)
        } catch {
            presentError(error)
        }
    }
}
