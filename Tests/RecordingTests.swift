import AppKit
import AVFoundation
import Testing
@testable import Redact

/// No test asks macOS for access. Only the physical device and delegate events are simulated.
private final class TestCamera: CameraCapture {
    let previewSession = AVCaptureSession()
    var send: (@MainActor @Sendable (CaptureEvent) -> Void)?
    var requests: [(String?, String?)] = []
    var destinations: [URL] = []
    var stopCount = 0
    var closeCount = 0
    var delayClose = false
    var completeClose: (@MainActor @Sendable () -> Void)?

    func prepare(cameraID: String?, microphoneID: String?,
                 send: @escaping @MainActor @Sendable (CaptureEvent) -> Void) {
        requests.append((cameraID, microphoneID))
        self.send = send
    }

    @MainActor func ready() {
        send?(.inputs(RecordingInputs(
            cameras: [.init(id: "cam", name: "Studio Camera"), .init(id: "cam2", name: "Desk Camera")],
            microphones: [.init(id: "mic", name: "Studio Microphone")],
            cameraID: requests.last?.0 ?? "cam", microphoneID: "mic"
        )))
        send?(.ready)
    }

    var supportsVoice = false
    @MainActor var voiceInput: PromptAudioInput?
    func connectVoice(_ input: PromptAudioInput) async -> Bool {
        await MainActor.run {
            guard supportsVoice else { return false }
            voiceInput = input
            return true
        }
    }
    func disconnectVoice(_ input: PromptAudioInput) {
        Task { @MainActor in if voiceInput === input { voiceInput = nil } }
    }
    func record(to url: URL) { destinations.append(url) }
    func stop() { stopCount += 1 }
    func readLevel(_ receive: @escaping @MainActor @Sendable (Double?) -> Void) {}
    @MainActor func close(completion: @escaping @MainActor @Sendable () -> Void) {
        closeCount += 1
        if delayClose { completeClose = completion } else { completion() }
    }
}

@Suite(.serialized) @MainActor
struct RecordingTests {
    private func waitFor(seconds: Int = 5, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }

    @Test func denialAndMissingDevicesPermitRetryWithoutRecording() async throws {
        let camera = TestCamera()
        var permission = false
        let session = RecordingSession(capture: camera) {
            if !permission { throw RecordingError.unavailable("Allow microphone access.") }
        }
        session.prepare()
        try await waitFor { session.phase == .failed("Allow microphone access.") }
        #expect(camera.requests.isEmpty)
        permission = true
        session.prepare()
        try await waitFor { camera.requests.count == 1 }
        camera.send?(.failed("Connect a camera."))
        #expect(session.phase == .failed("Connect a camera."))
        session.record()
        #expect(camera.destinations.isEmpty)
        #expect(camera.closeCount == 2)
        session.prepare()
        try await waitFor { camera.requests.count == 2 }
        camera.ready()
        #expect(session.phase == .ready)
        session.cancel()
    }

    @Test func cancellationClosesPreviewAndIgnoresLateCallbacks() async throws {
        let camera = TestCamera()
        let session = RecordingSession(capture: camera, authorize: {})
        var cancelled = 0
        session.onDismiss = { url in
            #expect(url == nil)
            cancelled += 1
        }
        session.prepare()
        try await waitFor { camera.send != nil }
        session.cancel()
        camera.ready()
        session.record()
        session.cancel()
        #expect(cancelled == 1)
        #expect(camera.closeCount == 1)
        #expect(camera.destinations.isEmpty)
        #expect(session.phase == .closed)
    }

    @Test func cancellationKeepsPreviewAttachedUntilCaptureHasStopped() async throws {
        let camera = TestCamera()
        camera.delayClose = true
        let session = RecordingSession(capture: camera, authorize: {})
        let view = RecordingSheetView(session: session)
        let layer = try #require(view.subviews.compactMap { $0.layer as? AVCaptureVideoPreviewLayer }.first)
        var dismissals = 0
        session.onDismiss = { _ in
            #expect(layer.session == nil)
            dismissals += 1
        }
        session.prepare()
        try await waitFor { camera.send != nil }
        camera.ready()
        session.cancel()
        session.cancel()
        #expect(camera.closeCount == 1)
        #expect(dismissals == 0)
        #expect(layer.session === camera.previewSession)
        let complete = try #require(camera.completeClose)
        camera.completeClose = nil
        complete()
        #expect(dismissals == 1)
        #expect(layer.session == nil)
    }

    @Test func realCaptureQueueDetachesPreviewBeforeDismissingWithoutDeviceAccess() async throws {
        let capture = CameraCaptureService()
        let session = RecordingSession(capture: capture, authorize: {
            Issue.record("Unexpected permission request")
        })
        let preview = session.previewLayer
        var dismissed = false
        session.onDismiss = { _ in
            #expect(preview.session == nil)
            dismissed = true
        }
        #expect(preview.session === capture.previewSession)
        session.cancel()
        try await waitFor { dismissed }
        #expect(capture.previewSession.inputs.isEmpty)
    }

    @Test func cancelBeforeAuthorizationNeverStartsPreview() async throws {
        let camera = TestCamera()
        let session = RecordingSession(capture: camera, authorize: {})
        session.prepare()
        session.cancel()
        await Task.yield()
        #expect(session.phase == .closed)
        #expect(camera.requests.isEmpty)
    }

    @Test func changingDevicesIgnoresStaleEventsAndCanStopBeforeFirstFrame() async throws {
        let camera = TestCamera()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = RecordingSession(capture: camera, folder: folder, authorize: {})
        session.prepare()
        try await waitFor { camera.send != nil }
        let oldCamera = try #require(camera.send)
        camera.ready()
        session.prepare(cameraID: "cam2", microphoneID: "mic")
        try await waitFor { camera.requests.count == 2 }
        oldCamera(.ready)
        #expect(session.phase == .preparing)
        camera.ready()
        oldCamera(.failed("Previous camera disconnected."))
        #expect(session.phase == .ready)
        session.record()
        session.stop()
        camera.send?(.started)
        #expect(session.phase == .saving)
        #expect(camera.stopCount == 1)
        camera.send?(.failed("No frames received."))
        #expect(session.phase == .failed("No frames received."))
        #expect(camera.closeCount == 1)
    }

    @Test func failedFinishPreservesTakeAndNeverImportsOrOverwritesIt() async throws {
        let camera = TestCamera()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = RecordingSession(capture: camera, folder: folder, authorize: {})
        session.onDismiss = { _ in Issue.record("Unexpected import") }
        session.prepare()
        try await waitFor { camera.send != nil }
        camera.ready()
        session.record()
        let first = try #require(camera.destinations.first)
        let partial = Data("incomplete".utf8)
        try partial.write(to: first)
        camera.send?(.failed("Lost camera."))
        #expect(session.phase == .failed("Lost camera."))
        #expect(camera.closeCount == 1)
        session.prepare()
        try await waitFor { camera.requests.count == 2 }
        camera.ready()
        session.record()
        let next = try #require(camera.destinations.last)
        #expect(next != first)
        #expect(try Data(contentsOf: first) == partial)
        camera.send?(.finished(first))
        #expect(session.phase == .starting)
        camera.send?(.finished(next))
        try await waitFor { if case .failed = session.phase { return true }; return false }
        #expect(camera.closeCount == 2)
    }

    @Test func previewControlsRequireAnExplicitStartAndWaitForFinalization() async throws {
        let camera = TestCamera()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = RecordingSession(capture: camera, folder: folder, authorize: {})
        let view = RecordingSheetView(session: session)
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = view
        let buttons = view.subviews.compactMap { $0 as? NSButton }
        let record = try #require(buttons.first { $0.title == "Record" })
        let cancel = try #require(buttons.first { $0.title == "Cancel" })
        let pickers = view.subviews.compactMap { $0 as? NSPopUpButton }
        #expect(!record.isEnabled)
        session.prepare()
        try await waitFor { camera.send != nil }
        camera.ready()
        #expect(pickers.count == 2)
        let cameraPicker = try #require(pickers.first)
        cameraPicker.selectItem(at: 1)
        cameraPicker.sendAction(cameraPicker.action, to: cameraPicker.target)
        try await waitFor { camera.requests.count == 2 }
        #expect(camera.requests.last?.0 == "cam2")
        #expect(camera.requests.last?.1 == "mic")
        camera.ready()
        #expect(camera.destinations.isEmpty)
        #expect(record.isEnabled)
        #expect(!cancel.isHidden)
        window.layoutIfNeeded()
        #expect(!record.frame.intersects(cancel.frame))
        try capture(view, name: "recording-preview")
        record.performClick(nil)
        session.record()
        #expect(camera.destinations.count == 1)
        #expect(session.phase == .starting)
        camera.send?(.started)
        #expect(pickers.allSatisfy { !$0.isEnabled })
        #expect(cancel.isHidden)
        #expect(record.title == "Stop & Edit")
        #expect(session.elapsed.hasPrefix("00:00:"))
        try capture(view, name: "recording-active")
        record.performClick(nil)
        session.stop()
        session.cancel()
        #expect(camera.stopCount == 1)
        #expect(!record.isEnabled)
        #expect(session.phase == .saving)
        camera.send?(.failed("Check Redact Recordings for a partial take."))
        #expect(record.title == "Try Again")
        try capture(view, name: "recording-error")
        record.performClick(nil)
        try await waitFor { camera.requests.count == 3 }
        #expect(camera.requests.last?.0 == "cam2")
        #expect(camera.requests.last?.1 == "mic")
        session.cancel()
    }

    private func controls<T: NSView>(in view: NSView, ofType type: T.Type) -> [T] {
        view.subviews.flatMap { child in
            if let control = child as? T { return [control] }
            return controls(in: child, ofType: type)
        }
    }

    @Test func prompterSavesScriptCountsDownAndPausesIndependently() async throws {
        let camera = TestCamera()
        let id = UUID().uuidString
        let folder = URL.temporaryDirectory.appending(path: id)
        let defaults = try #require(UserDefaults(suiteName: id))
        let library = ScriptLibrary(url: folder.appending(path: "scripts.json"))
        defer {
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: folder)
        }
        let session = RecordingSession(capture: camera, folder: folder, authorize: {})
        let sheet = RecordingSheetView(session: session, library: library, defaults: defaults)
        let window = RecordingWindow(contentRect: sheet.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = sheet
        let buttons = sheet.subviews.compactMap { $0 as? NSButton }
        let record = try #require(buttons.first { $0.title == "Record" })
        let cancel = try #require(buttons.first { $0.title == "Cancel" })
        let toggle = try #require(buttons.first { $0.title == "Teleprompter" })
        let prompter = try #require(sheet.subviews.compactMap { $0 as? TeleprompterView }.first)
        session.prepare()
        try await waitFor { camera.send != nil }
        camera.ready()
        toggle.performClick(nil)
        #expect(prompter.isEditing)
        #expect(!record.isEnabled)
        let editor = try #require(controls(in: prompter, ofType: NSTextView.self).first)
        let text = "Welcome to the coffee shop. Today we’re going behind the counter.\nWatch how the barista pulls a shot, then steams the milk for a cappuccino."
        editor.insertText(text, replacementRange: NSRange(location: 0, length: 0))
        let use = try #require(controls(in: prompter, ofType: NSButton.self).first { $0.title == "Use Script" })
        try #require(use.isEnabled)
        window.layoutIfNeeded()
        try capture(sheet, name: "prompter-editor")
        use.performClick(nil)
        #expect(try library.load().first?.text == text)
        #expect(!prompter.isEditing && record.isEnabled)
        let modes = try #require(controls(in: prompter, ofType: NSSegmentedControl.self).first)
        if #available(macOS 26, *) { #expect(modes.selectedSegment == 0) }
        try capture(sheet, name: "prompter-preview")
        let initialMode = modes.selectedSegment
        modes.selectedSegment = 1
        modes.sendAction(modes.action, to: modes.target)
        let pickers = controls(in: prompter, ofType: NSPopUpButton.self)
        let speed = try #require(pickers.first { $0.selectedTag() == 140 })
        let size = try #require(pickers.first { $0.selectedTag() == 26 })
        let opacity = try #require(controls(in: prompter, ofType: NSSlider.self).first)
        speed.selectItem(withTag: 180)
        size.selectItem(withTag: 32)
        opacity.doubleValue = 64
        opacity.sendAction(opacity.action, to: opacity.target)
        #expect(defaults.integer(forKey: "prompt.speed") == 180)
        #expect(defaults.integer(forKey: "prompt.size") == 32)
        #expect(defaults.double(forKey: "prompt.opacity") == 64)
        modes.selectedSegment = initialMode
        modes.sendAction(modes.action, to: modes.target)
        record.performClick(nil)
        #expect(prompter.isCounting && !record.isEnabled)
        #expect(cancel.title == "Cancel Countdown")
        #expect(camera.destinations.isEmpty)
        cancel.performClick(nil)
        #expect(!prompter.isCounting && record.isEnabled)
        #expect(session.phase == .ready && camera.destinations.isEmpty)
        record.performClick(nil)
        let start = ProcessInfo.processInfo.systemUptime
        try capture(sheet, name: "prompter-countdown")
        try await waitFor(seconds: 6) { session.phase == .starting }
        #expect(ProcessInfo.processInfo.systemUptime - start >= 2.8)
        #expect(camera.destinations.count == 1)
        camera.send?(.started)
        let labels = controls(in: prompter, ofType: NSTextField.self)
        #expect(labels.contains { $0.stringValue.contains("Timed · 180 wpm") })
        try capture(sheet, name: "prompter-timed")
        let space = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                characters: " ", charactersIgnoringModifiers: " ", isARepeat: false,
                                                keyCode: 49))
        window.sendEvent(space)
        #expect(labels.contains { $0.stringValue.contains("Script paused") })
        let reader = try #require(controls(in: prompter, ofType: PromptReaderView.self).first)
        let point = reader.convert(NSPoint(x: 220, y: 30), to: nil)
        let click = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                                                    timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                    eventNumber: 1, clickCount: 1, pressure: 1))
        reader.mouseDown(with: click)
        #expect(prompter.playback.index > 0 && prompter.playback.paused)
        let restart = try #require(controls(in: prompter, ofType: NSButton.self).first { $0.title == "Restart" })
        restart.performClick(nil)
        #expect(prompter.playback.index == 0 && prompter.playback.paused)
        #expect(session.phase == .recording && camera.stopCount == 0)
        window.sendEvent(space)
        #expect(!labels.contains { $0.stringValue.contains("Script paused") })
        record.performClick(nil)
        #expect(camera.stopCount == 1 && session.phase == .saving)
        #expect(prompter.isHidden)
        #expect(try library.load().first?.text == text)
        session.close()
    }

    @Test func readerCanBackUpAcrossParagraphsAndRecoverMidScript() throws {
        let view = PromptReaderView(frame: NSRect(x: 0, y: 0, width: 540, height: 150))
        let script = PromptScript("First line.\n\nSecond line.\nThird line.")
        var index = 0
        view.onSeek = {
            index = $0
            view.position(at: index, animated: false)
        }
        defer { view.onSeek = nil }
        view.show(script, fontSize: 26, index: 0)
        view.seekLine(forward: true)
        #expect(index == 2)
        view.seekLine(forward: true)
        #expect(index == 4)
        view.seekLine(forward: false)
        #expect(index == 2)
        view.seekLine(forward: false)
        #expect(index == 0)
    }

    @Test func emptyEditorHasBothEntryPoints() throws {
        let view = EmptyStateView(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = view
        window.layoutIfNeeded()
        let buttons = view.subviews.compactMap { $0 as? NSButton }
        let record = try #require(buttons.first { $0.action == #selector(AppDelegate.recordVideo(_:)) })
        let existing = try #require(buttons.first { $0.title == "Import Media" })
        #expect(record.isEnabled && existing.isEnabled)
        #expect(!record.frame.intersects(existing.frame))
        var imported = false
        view.onImportClicked = { imported = true }
        existing.performClick(nil)
        #expect(imported)
        try capture(view, name: "recording-home")
    }

    /// Uses real local transcription and export. Opt in because the model may need downloading.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["REDACT_RUN_RECORDING_INTEGRATION"] == "1"))
    func finishedTakeOpensInNewEditorAndExportsOneCut() async throws {
        let camera = TestCamera()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = RecordingSession(capture: camera, folder: directory, authorize: {})
        _ = NSApplication.shared
        let app = AppDelegate()
        let existing = ProjectDocument()
        existing.filePath = "previous.mov"
        existing.appState = .editing
        let parent = MainWindowController(project: existing, document: nil)
        app.mainWindowController = parent
        defer {
            parent.close()
            if let doc = app.mainWindowController?.document as? RedactDocument {
                doc.updateChangeCount(.changeCleared)
                doc.close()
            }
        }
        let suite = directory.lastPathComponent
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = ScriptLibrary(url: directory.appending(path: "scripts.json"))
        let script = try library.save("Welcome to the show. Skip this sentence. Today we are talking about coffee.",
                                      replacing: nil)
        let sheet = RecordingSheetView(session: session, library: library, defaults: defaults)
        let window = RecordingWindow(contentRect: sheet.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = sheet
        session.onDismiss = { url in
            if let url { app.openRecording(url, from: parent) }
        }
        session.prepare()
        try await waitFor { camera.send != nil }
        camera.ready()
        let buttons = sheet.subviews.compactMap { $0 as? NSButton }
        let button = try #require(buttons.first { $0.title == "Record" })
        let prompter = try #require(sheet.subviews.compactMap { $0 as? TeleprompterView }.first)
        if #available(macOS 26, *), ProcessInfo.processInfo.environment["REDACT_TEST_DICTATION"] == "1" {
            camera.supportsVoice = true
            let toggle = try #require(buttons.first { $0.title == "Teleprompter" })
            toggle.performClick(nil)
            #expect(prompter.playback.script.text == script.text)
        }
        button.performClick(nil)
        try await waitFor(seconds: 6) { !camera.destinations.isEmpty }
        let source = try #require(camera.destinations.first)
        #expect(source.pathExtension == "mov")
        camera.send?(.started)
        let ffmpeg = try #require(PathUtilities.findFFmpeg())
        func run(_ executable: String, _ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }
        let voice = directory.appendingPathComponent("voice.aiff")
        try run("/usr/bin/say", ["-v", "Samantha", "-r", "148", "-o", voice.path,
            "Welcome to the show. [[slnc 450]] I need to start again. [[slnc 450]] Today we are talking about coffee."])
        try run(ffmpeg, ["-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30",
                         "-i", voice.path, "-shortest", "-c:v", "libx264", "-c:a", "aac", "-ar", "48000", source.path])
        let original = try Data(contentsOf: source)
        if camera.supportsVoice {
            // Deliver the synthetic movie's mic track while the recorder is still running.
            // The script deliberately omits the retake so the final transcript must come from the file.
            let input = try #require(camera.voiceInput)
            let asset = AVURLAsset(url: source)
            let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: PromptAudioInput.settings)
            reader.add(output)
            try #require(reader.startReading())
            var positions: [Int] = []
            while let buffer = output.copyNextSampleBuffer() {
                input.queue.sync { input.receive(buffer) }
                if positions.last != prompter.playback.index { positions.append(prompter.playback.index) }
                try await Task.sleep(for: .seconds(buffer.duration.seconds))
            }
            print("In-window voice positions before Stop", positions)
            #expect(positions.contains { $0 > 0 && $0 <= 4 })
            #expect(positions.contains { $0 >= 9 })
            #expect(prompter.playback.mode == .voice)
            try capture(sheet, name: "prompter-following")
        }
        await #expect(throws: (any Error).self) { try await RecordingFiles.validate(voice) }
        button.performClick(nil)
        #expect(session.phase == .saving)
        #expect(app.mainWindowController === parent)
        camera.delayClose = true
        camera.send?(.finished(source))
        try await waitFor { camera.closeCount == 1 }
        #expect(app.mainWindowController === parent)
        #expect(session.previewLayer.session === camera.previewSession)
        let complete = try #require(camera.completeClose)
        camera.completeClose = nil
        complete()
        #expect(session.previewLayer.session == nil)
        try await waitFor { app.mainWindowController !== parent }
        try await waitFor(seconds: 120) {
            let project = app.mainWindowController?.project
            return project?.appState == .editing || project?.errorMessage != nil
        }
        try #require(app.mainWindowController?.project.errorMessage == nil)
        let editor = try #require(app.mainWindowController)
        let project = editor.project
        #expect(project.filePath == source.path)
        #expect(existing.filePath == "previous.mov")
        #expect(existing.appState == .editing)
        #expect(camera.closeCount == 1)
        #expect(camera.voiceInput == nil)
        #expect(try library.load() == [script])
        let words = project.allWords.filter { !$0.isActualSilence }
        let first = try #require(words.firstIndex { $0.word.lowercased() == "i" })
        let last = try #require(words.firstIndex { $0.word.lowercased().hasPrefix("again") })
        try #require(first < last)
        project.selectedWordIds = Set(words[first...last].map(\.id))
        editor.deleteSelected(nil)
        let plan = try #require(project.renderPlan(policy: .mediaV1))
        #expect(plan.deletedRanges.count == 1)
        let info = try #require(project.mediaInfo)
        let output = directory.appendingPathComponent("edit.mp4")
        let service = FFmpegService()
        let request = ExportRequest(inputURL: source, outputURL: output, segments: plan.keptRanges,
                                    preset: .mp4Video, sourceInfo: info, sourceIsUnchanged: false,
                                    quality: nil, speed: 1, enhanceAudio: false, totalDuration: plan.editedDuration)
        try await ExportWorkflow(mediaProcessor: service).export(request, operation: ProcessOperation(), onProgress: nil)
        let result = try await service.getMediaInfo(filePath: output.path, operation: ProcessOperation())
        #expect(result.hasVideo && result.hasAudio)
        #expect(result.duration < info.duration - 1)
        #expect(abs(result.duration - plan.editedDuration) < 0.1)
        #expect(try Data(contentsOf: source) == original)
        try run(ffmpeg, ["-v", "error", "-xerror", "-i", output.path, "-f", "null", "-"])
        print("Synthetic take: \(words.count) words, \(info.duration)s. Edited MP4: \(result.duration)s.")
        if let path = ProcessInfo.processInfo.environment["REDACT_UI_CAPTURE_DIR"] {
            let target = URL(fileURLWithPath: path).appendingPathComponent("recording-export.mp4")
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contentsOf: output).write(to: target)
        }
    }

    private func capture(_ view: NSView, name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["REDACT_UI_CAPTURE_DIR"] else { return }
        let url = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: url.appendingPathComponent("\(name).png"))
    }
}
