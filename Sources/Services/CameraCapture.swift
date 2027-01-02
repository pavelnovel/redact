import AVFoundation
import Foundation

struct RecordingInputs: Equatable, Sendable {
    struct Device: Equatable, Sendable {
        let id: String
        let name: String
    }

    let cameras: [Device]
    let microphones: [Device]
    let cameraID: String
    let microphoneID: String
}

enum CaptureEvent: Sendable {
    case inputs(RecordingInputs)
    case ready
    case started
    case finished(URL)
    case failed(String)
}

protocol CameraCapture: AnyObject {
    var previewSession: AVCaptureSession { get }
    func prepare(cameraID: String?, microphoneID: String?,
                 send: @escaping @MainActor @Sendable (CaptureEvent) -> Void)
    func connectVoice(_ input: PromptAudioInput) async -> Bool
    func disconnectVoice(_ input: PromptAudioInput)
    func record(to url: URL)
    func stop()
    func readLevel(_ receive: @escaping @MainActor @Sendable (Double?) -> Void)
    @MainActor func close(completion: @escaping @MainActor @Sendable () -> Void)
}

enum RecordingError: LocalizedError {
    case unavailable(String)
    var errorDescription: String? {
        switch self {
        case .unavailable(let message): return message
        }
    }
}

/// All capture mutations, including blocking startRunning/stopRunning, run on one queue.
/// The main thread only attaches the preview layer and receives events.
final class CameraCaptureService: NSObject, CameraCapture, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    let previewSession = AVCaptureSession()
    private let queue = DispatchQueue(label: "Redact.CameraCapture", qos: .userInitiated)
    private let output = AVCaptureMovieFileOutput()
    private var send: (@MainActor @Sendable (CaptureEvent) -> Void)?
    private var voiceOutput: AVCaptureAudioDataOutput?
    private var observers: [NSObjectProtocol] = []
    private var observerID = UUID()
    private var recordingURL: URL?
    private var interruption: String?
    private var closeHandlers: [@MainActor @Sendable () -> Void] = []

    static func authorize() async throws {
        for (type, label, key) in [(AVMediaType.video, "Camera", "NSCameraUsageDescription"),
                                   (.audio, "Microphone", "NSMicrophoneUsageDescription")] {
            // Requesting access from a bare SwiftPM binary would terminate the process.
            guard Bundle.main.object(forInfoDictionaryKey: key) != nil else {
                throw RecordingError.unavailable("Open the built Redact.app to give it camera and microphone access.")
            }
            try Task.checkCancellation()
            let status = AVCaptureDevice.authorizationStatus(for: type)
            var granted = status == .authorized
            if status == .notDetermined {
                granted = await AVCaptureDevice.requestAccess(for: type)
            }
            guard granted else {
                throw RecordingError.unavailable(
                    "Allow Redact in System Settings > Privacy & Security > \(label), then try again."
                )
            }
        }
    }

    func prepare(cameraID: String?, microphoneID: String?,
                 send: @escaping @MainActor @Sendable (CaptureEvent) -> Void) {
        queue.async { [self] in
            reset()
            self.send = send
            do {
                let cameras = AVCaptureDevice.DiscoverySession(
                    deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                    mediaType: .video, position: .unspecified
                ).devices
                let microphones = AVCaptureDevice.DiscoverySession(
                    deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified
                ).devices

                func select(_ devices: [AVCaptureDevice], _ id: String?, _ type: AVMediaType) throws -> AVCaptureDevice {
                    let preferred = id ?? AVCaptureDevice.default(for: type)?.uniqueID
                    if let device = devices.first(where: { $0.uniqueID == preferred }) ?? devices.first {
                        return device
                    }
                    let name = type == .video ? "camera" : "microphone"
                    throw RecordingError.unavailable("Connect a \(name), then try again.")
                }
                func describe(_ device: AVCaptureDevice) -> RecordingInputs.Device {
                    RecordingInputs.Device(id: device.uniqueID, name: device.localizedName)
                }

                let camera = try select(cameras, cameraID, .video)
                let microphone = try select(microphones, microphoneID, .audio)
                emit(.inputs(RecordingInputs(
                    cameras: cameras.map(describe), microphones: microphones.map(describe),
                    cameraID: camera.uniqueID, microphoneID: microphone.uniqueID
                )))
                try configure(camera: camera, microphone: microphone)
                observeFailures(devices: [camera, microphone])
                previewSession.startRunning()
                guard previewSession.isRunning else {
                    throw RecordingError.unavailable("Could not start the preview. Close other camera apps or choose another input.")
                }
                emit(.ready)
            } catch {
                fail(error.localizedDescription)
            }
        }
    }

    private func configure(camera: AVCaptureDevice, microphone: AVCaptureDevice) throws {
        previewSession.beginConfiguration()
        defer { previewSession.commitConfiguration() }
        for device in [camera, microphone] {
            let input = try AVCaptureDeviceInput(device: device)
            guard previewSession.canAddInput(input) else {
                throw RecordingError.unavailable("Cannot use \(device.localizedName). Choose another input.")
            }
            previewSession.addInput(input)
        }
        if previewSession.canSetSessionPreset(.hd1920x1080) {
            previewSession.sessionPreset = .hd1920x1080
        }
        guard previewSession.canAddOutput(output) else {
            throw RecordingError.unavailable("This camera configuration cannot save a movie. Choose another camera.")
        }
        previewSession.addOutput(output)
        output.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
        output.minFreeDiskSpaceLimit = 256 * 1024 * 1024
    }

    func connectVoice(_ input: PromptAudioInput) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard recordingURL == nil, previewSession.isRunning else {
                    continuation.resume(returning: false)
                    return
                }
                // Only configure an audio tap when requested, and always before starting a take.
                if voiceOutput == nil {
                    let tap = AVCaptureAudioDataOutput()
                    tap.audioSettings = PromptAudioInput.settings
                    guard previewSession.canAddOutput(tap) else {
                        continuation.resume(returning: false)
                        return
                    }
                    previewSession.beginConfiguration()
                    previewSession.addOutput(tap)
                    previewSession.commitConfiguration()
                    voiceOutput = tap
                }
                voiceOutput?.setSampleBufferDelegate(input, queue: input.queue)
                continuation.resume(returning: voiceOutput?.connection(with: .audio)?.isActive == true)
            }
        }
    }

    func disconnectVoice(_ input: PromptAudioInput) {
        queue.async { [self] in
            guard voiceOutput?.sampleBufferDelegate === input else { return }
            // Only detach the delegate. Changing a running movie's outputs can interrupt the file.
            voiceOutput?.setSampleBufferDelegate(nil, queue: nil)
        }
    }

    func record(to url: URL) {
        queue.async { [self] in
            guard recordingURL == nil else { return }
            guard previewSession.isRunning, output.connection(with: .video) != nil,
                  output.connection(with: .audio) != nil else {
                fail("Check the camera and microphone connections, then try again.")
                return
            }
            recordingURL = url
            output.startRecording(to: url, recordingDelegate: self)
        }
    }

    func stop() {
        queue.async { [self] in
            // Stop is valid even before the first sample reaches the delegate.
            if recordingURL != nil { output.stopRecording() }
        }
    }

    func readLevel(_ receive: @escaping @MainActor @Sendable (Double?) -> Void) {
        // Accessing the session from a main-thread timer can block behind stopRunning().
        queue.async { [self] in
            guard send != nil else { return }
            let channels = output.connection(with: .audio)?.audioChannels ?? []
            let level = channels.map(\.averagePowerLevel).max().map { min(1, max(0, Double($0 + 60) / 60)) }
            DispatchQueue.main.async { receive(level) }
        }
    }

    func close(completion: @escaping @MainActor @Sendable () -> Void) {
        queue.async { [self] in
            send = nil
            closeHandlers.append(completion)
            if recordingURL != nil {
                output.stopRecording() // The delegate owns final cleanup until the movie is closed.
            } else {
                reset()
            }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL,
                    from connections: [AVCaptureConnection]) {
        queue.async { [self] in
            guard recordingURL?.standardizedFileURL == fileURL.standardizedFileURL else { return }
            emit(.started)
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        queue.async { [self] in
            guard let url = recordingURL, url.standardizedFileURL == outputFileURL.standardizedFileURL else { return }
            recordingURL = nil
            if let problem = interruption ?? error?.localizedDescription {
                fail("Recording stopped. \(problem) Check Redact Recordings for a partial take.")
            } else {
                finish(.finished(url))
            }
        }
    }

    private func observeFailures(devices: [AVCaptureDevice]) {
        let id = observerID
        let center = NotificationCenter.default
        func watch(_ name: Notification.Name, _ object: AnyObject, _ message: String) {
            let observer = center.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
                self?.queue.async { [weak self] in
                    guard let self, observerID == id, send != nil else { return }
                    if recordingURL != nil {
                        interruption = message
                        output.stopRecording()
                    } else {
                        fail(message)
                    }
                }
            }
            observers.append(observer)
        }
        watch(AVCaptureSession.runtimeErrorNotification, previewSession,
              "Camera or microphone unavailable. Check your devices and try again.")
        for device in devices {
            watch(AVCaptureDevice.wasDisconnectedNotification, device,
                  "\(device.localizedName) disconnected. Reconnect it and try again.")
        }
    }

    private func emit(_ event: CaptureEvent) {
        guard let send else { return }
        DispatchQueue.main.async { send(event) }
    }

    private func fail(_ message: String) {
        finish(.failed(message))
    }

    private func finish(_ event: CaptureEvent) {
        let handler = send
        // macOS may synchronously call the main thread while stopping a movie output.
        // Let it finish before the editor can tear down the preview layer.
        reset()
        if let handler { DispatchQueue.main.async { handler(event) } }
    }

    private func reset() {
        send = nil
        interruption = nil
        observerID = UUID()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        voiceOutput?.setSampleBufferDelegate(nil, queue: nil)
        voiceOutput = nil
        if previewSession.isRunning { previewSession.stopRunning() }
        if !previewSession.inputs.isEmpty || !previewSession.outputs.isEmpty {
            previewSession.beginConfiguration()
            for input in previewSession.inputs { previewSession.removeInput(input) }
            for output in previewSession.outputs { previewSession.removeOutput(output) }
            previewSession.sessionPreset = .high
            previewSession.commitConfiguration()
        }
        for handler in closeHandlers { DispatchQueue.main.async(execute: handler) }
        closeHandlers.removeAll()
    }
}
