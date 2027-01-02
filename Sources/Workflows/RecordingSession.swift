import AVFoundation
import Foundation

/// A take lives outside Redact's disposable transcription workspace, even if import fails.
enum RecordingFiles {
    static var directory: URL {
        URL.moviesDirectory.appending(path: "Redact Recordings", directoryHint: .isDirectory)
    }

    static func destination(in directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stamp = Date().ISO8601Format().replacingOccurrences(of: ":", with: "-")
        return directory.appendingPathComponent("Take \(stamp) \(UUID().uuidString.prefix(8)).mov")
    }

    static func validate(_ url: URL) async throws {
        let asset = AVURLAsset(url: url)
        let (duration, tracks) = try await asset.load(.duration, .tracks)
        guard duration.seconds.isFinite, duration.seconds > 0,
              tracks.contains(where: { $0.mediaType == .video }),
              tracks.contains(where: { $0.mediaType == .audio }) else {
            throw RecordingError.unavailable("The movie needs both video and audio. Check your camera and microphone.")
        }
    }
}

@MainActor
final class RecordingSession {
    enum Phase: Equatable {
        case preparing, ready, starting, recording, saving, failed(String), closed

        var canCancel: Bool {
            switch self {
            case .preparing, .ready, .failed: return true
            default: return false
            }
        }
    }

    private let capture: CameraCapture
    private let authorize: () async throws -> Void
    private var task: Task<Void, Never>?
    private var configurationID = UUID()
    private var destination: URL?
    private var startedAt: TimeInterval?
    let folder: URL
    let previewLayer: AVCaptureVideoPreviewLayer
    private(set) var phase: Phase = .preparing { didSet { onChange?() } }
    private(set) var inputs: RecordingInputs?
    var onChange: (() -> Void)?
    var onDismiss: ((URL?) -> Void)?

    init(capture: CameraCapture = CameraCaptureService(),
         folder: URL = RecordingFiles.directory,
         authorize: @escaping () async throws -> Void = CameraCaptureService.authorize) {
        self.capture = capture
        previewLayer = AVCaptureVideoPreviewLayer(session: capture.previewSession)
        self.folder = folder
        self.authorize = authorize
    }

    func prepare(cameraID: String? = nil, microphoneID: String? = nil) {
        guard phase.canCancel, task == nil else { return }
        let id = UUID()
        configurationID = id
        phase = .preparing
        let authorize = self.authorize
        task = Task { [weak self] in
            do {
                try await authorize()
                guard let self, !Task.isCancelled, id == self.configurationID else { return }
                self.task = nil
                self.capture.prepare(cameraID: cameraID, microphoneID: microphoneID) { [weak self] event in
                    guard let self, id == self.configurationID else { return }
                    self.receive(event)
                }
            } catch {
                self?.fail(error.localizedDescription)
            }
        }
    }

    func connectVoice(_ input: PromptAudioInput) async -> Bool {
        guard phase == .ready else { return false }
        return await capture.connectVoice(input)
    }

    func disconnectVoice(_ input: PromptAudioInput) {
        capture.disconnectVoice(input)
    }

    func record() {
        guard phase == .ready else { return }
        do {
            let url = try RecordingFiles.destination(in: folder)
            destination = url
            phase = .starting
            capture.record(to: url)
        } catch {
            fail("Cannot save to \(folder.lastPathComponent). \(error.localizedDescription)")
        }
    }

    func stop() {
        guard phase == .starting || phase == .recording else { return }
        phase = .saving
        capture.stop()
    }

    func readLevel(_ receive: @escaping @MainActor @Sendable (Double?) -> Void) {
        capture.readLevel(receive)
    }

    func cancel() {
        guard phase.canCancel else { return }
        close { [self] in onDismiss?(nil) }
    }

    func close(then completion: @escaping @MainActor @Sendable () -> Void = {}) {
        guard phase != .closed else { return }
        task?.cancel()
        task = nil
        phase = .closed
        // Releasing the last layer reference during stopRunning() deadlocks AVFoundation.
        // Retain it even if AppKit closes the parent window before capture has stopped.
        capture.close { [previewLayer] in
            previewLayer.session = nil
            completion()
        }
    }

    var elapsed: String {
        let now = ProcessInfo.processInfo.systemUptime
        let seconds = max(0, Int(now - (startedAt ?? now)))
        return String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }

    private func receive(_ event: CaptureEvent) {
        guard phase != .closed else { return }
        if case .failed = phase { return }
        switch event {
        case .inputs(let choices):
            inputs = choices
            onChange?()
        case .ready:
            guard phase == .preparing else { return }
            phase = .ready
        case .started:
            guard phase == .starting else { return }
            startedAt = ProcessInfo.processInfo.systemUptime
            phase = .recording
        case .failed(let message):
            fail(message)
        case .finished(let url):
            // Stop is asynchronous. Never give the importer an open or incomplete movie.
            guard url == destination, task == nil else { return }
            phase = .saving
            task = Task { [weak self] in
                do {
                    try await RecordingFiles.validate(url)
                    guard let self, !Task.isCancelled else { return }
                    self.close { self.onDismiss?(url) }
                } catch {
                    self?.fail("\(error.localizedDescription) Check Redact Recordings for the original.")
                }
            }
        }
    }

    private func fail(_ message: String) {
        guard phase != .closed else { return }
        task?.cancel()
        capture.close {}
        destination = nil
        startedAt = nil
        task = nil
        phase = .failed(message)
    }
}
