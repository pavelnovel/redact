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
        let sheet = RecordingSheetView(session: session)
        session.onDismiss = { url in
            if let url { app.openRecording(url, from: parent) }
        }
        session.prepare()
        try await waitFor { camera.send != nil }
        camera.ready()
        let button = try #require(sheet.subviews.compactMap { $0 as? NSButton }.first { $0.title == "Record" })
        button.performClick(nil)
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
        try await waitFor(seconds: 120) { app.mainWindowController?.project.appState == .editing }
        let editor = try #require(app.mainWindowController)
        let project = editor.project
        #expect(project.filePath == source.path)
        #expect(existing.filePath == "previous.mov")
        #expect(existing.appState == .editing)
        #expect(camera.closeCount == 1)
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
