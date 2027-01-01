import AVFoundation
import Speech

/// A second output on the recorder's existing microphone. Only copied PCM reaches the
/// local recognizer. Never hold a camera buffer while waiting for a recognition result.
final class PromptAudioInput: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    static let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
    ]
    static let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                      channels: 1, interleaved: false)!
    let queue = DispatchQueue(label: "Redact.PromptAudio")
    private var listening = false
    private let channel = AsyncThrowingStream<AVAudioPCMBuffer, Error>.makeStream(bufferingPolicy: .bufferingNewest(80))
    var buffers: AsyncThrowingStream<AVAudioPCMBuffer, Error> { channel.stream }

    func listen(_ enabled: Bool) { queue.async { self.listening = enabled } }

    func finish() {
        listen(false)
        channel.continuation.finish()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        receive(sampleBuffer)
    }

    func receive(_ sample: CMSampleBuffer) {
        guard listening, sample.numSamples > 0 else { return }
        guard let description = sample.formatDescription,
              let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              format.mFormatID == kAudioFormatLinearPCM, format.mSampleRate == 16_000,
              format.mChannelsPerFrame == 1, format.mBitsPerChannel == 16,
              let buffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(sample.numSamples))
        else { return fail() }
        buffer.frameLength = buffer.frameCapacity
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(sample.numSamples),
                                                          into: buffer.mutableAudioBufferList) == noErr else {
            return fail()
        }
        channel.continuation.yield(buffer)
    }

    private func fail() {
        listening = false
        channel.continuation.finish(throwing: RecordingError.unavailable("Unsupported mic format."))
    }
}

@available(macOS 26, *)
enum LocalDictation {
    /// Use installed speech assets only. Live recognition never replaces the final Whisper transcript.
    static func follow(_ input: PromptAudioInput, locale: Locale = .current,
                       onText: @escaping @MainActor @Sendable (String) -> Void) async throws {
        guard let supported = await DictationTranscriber.supportedLocale(equivalentTo: locale),
              await DictationTranscriber.installedLocales.contains(where: {
                  $0.identifier(.bcp47) == supported.identifier(.bcp47)
              }) else { throw RecordingError.unavailable("Install Dictation for your language in System Settings.") }
        let transcriber = DictationTranscriber(locale: supported, preset: .progressiveLongDictation)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        try Task.checkCancellation()
        try await analyzer.prepareToAnalyze(in: PromptAudioInput.format)
        try Task.checkCancellation()
        let audio = input.buffers.map { AnalyzerInput(buffer: $0) }
        try await withTaskCancellationHandler {
            async let results: Void = publish(transcriber, onText: onText)
            do {
                _ = try await analyzer.analyzeSequence(audio)
                try Task.checkCancellation()
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                try await results
            } catch {
                await analyzer.cancelAndFinishNow()
                throw error
            }
        } onCancel: {
            input.finish()
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    private static func publish(_ transcriber: DictationTranscriber,
                                onText: @escaping @MainActor @Sendable (String) -> Void) async throws {
        for try await result in transcriber.results {
            try Task.checkCancellation()
            await onText(String(result.text.characters))
        }
    }
}
