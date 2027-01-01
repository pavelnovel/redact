import AppKit
import AVFoundation

@MainActor
final class RecordingSheetView: NSView {
    static let size = NSSize(width: 656, height: 544)

    private let session: RecordingSession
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

    init(session: RecordingSession) {
        self.session = session
        super.init(frame: NSRect(origin: .zero, size: Self.size))

        let title = NSTextField(labelWithString: "Record Video")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        status.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        status.setAccessibilityLabel("Recorder status")

        let layer = AVCaptureVideoPreviewLayer(session: session.preview)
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
        for view in [title, status, preview, message, cameraLabel, micLabel, camera, microphone, level, folder, cancel, primary] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 20),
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
        session.onChange = { [weak self] in self?.refresh() }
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
                    self.updateMeters()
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
            return
        }
        camera.isEnabled = allowSelection
        microphone.isEnabled = allowSelection
    }

    private func updateMeters() {
        status.stringValue = session.phase == .recording ? "Recording  " + session.elapsed : "Preview"
        let channels = session.preview.outputs.first?.connection(with: .audio)?.audioChannels ?? []
        level.isHidden = channels.isEmpty
        let power = channels.map(\.averagePowerLevel).max() ?? -60
        level.doubleValue = min(1, max(0, Double(power + 60) / 60))
    }

    @objc private func changeInput() {
        session.prepare(cameraID: camera.selectedItem?.representedObject as? String,
                        microphoneID: microphone.selectedItem?.representedObject as? String)
    }

    @objc private func performPrimary() {
        switch session.phase {
        case .ready: session.record()
        case .starting, .recording: session.stop()
        case .failed: changeInput()
        default: break
        }
    }

    @objc private func cancelClicked() { session.cancel() }

    @objc private func showFolder() {
        do {
            try FileManager.default.createDirectory(at: session.folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(session.folder)
        } catch {
            presentError(error)
        }
    }
}
