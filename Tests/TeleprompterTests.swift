import AVFoundation
import Testing
@testable import Redact

struct TeleprompterTests {
    @Test func followsPartialResultsPausesAndSkippedLines() {
        let text = "Café's doors open at nine. Let us look inside. Fresh bread comes first."
        var cue = PromptPlayback(script: PromptScript(text), mode: .voice, wordsPerMinute: 140)
        cue.hear("cafe’s doors")
        #expect(cue.index == 2)
        cue.hear("cafe’s doors open at 9")
        #expect(cue.index == 5)
        cue.hear("cafe’s doors open at 9.")
        cue.tick(at: 0)
        cue.tick(at: 20)
        cue.hear("an unrelated aside, bread")
        #expect(cue.index == 5)
        cue.hear("fresh bread")
        #expect(cue.index == 11)
        cue.togglePause()
        cue.hear("fresh bread comes")
        #expect(cue.index == 11)
        cue.togglePause()
        cue.hear("fresh bread comes first.")
        #expect(cue.finished)
        cue.move(to: 0)
        #expect(!cue.finished)
    }

    @Test func partialRevisionsAndRepetitionsStayLocal() {
        var cue = PromptPlayback(script: PromptScript("We can do this. We can do that."),
                                 mode: .voice, wordsPerMinute: 120)
        cue.hear("we can do")
        cue.hear("We can do.")
        cue.hear("We can")
        #expect(cue.index == 3)
        cue.hear("we can do this")
        cue.hear("we can do this we")
        #expect(cue.index == 5)
        cue.move(to: 4)
        cue.hear("we can do that")
        #expect(cue.finished)
    }

    @Test func timedModeHoldsThroughPauseAndAllowsRepositioning() {
        var cue = PromptPlayback(script: PromptScript("One two three four five six"), mode: .timed, wordsPerMinute: 120)
        cue.tick(at: 1)
        cue.tick(at: 2)
        #expect(cue.index == 2)
        cue.togglePause()
        cue.tick(at: 12)
        cue.togglePause()
        cue.tick(at: 22)
        #expect(cue.index == 2)
        cue.move(to: 1)
        cue.wordsPerMinute = 60
        cue.tick(at: 23)
        cue.tick(at: 24)
        #expect(cue.index == 2)
        cue.tick(at: 44)
        #expect(cue.index == 6)
    }

    @Test func scriptsSurviveReopeningWithoutTitleCollisions() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ScriptLibrary(url: root.appending(path: "scripts.json"))
        let a = try store.save("Morning\nA", replacing: nil)
        let b = try store.save("Morning\nB", replacing: nil)
        let edit = try store.save("Morning\nC", replacing: a.id)
        #expect(try ScriptLibrary(url: store.url).load() == [edit, b])
        #expect(try FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? Int == 0o600)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["REDACT_TEST_DICTATION"] == "1"))
    @MainActor func followsGeneratedSpeechWithoutDeviceAccess() async throws {
        guard #available(macOS 26, *) else { return }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "voice.aiff")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        process.arguments = ["-v", "Samantha", "-r", "153", "-o", url.path,
                             "Welcome to the coffee shop. [[slnc 1300]] This morning we are baking fresh bread. [[slnc 900]] The door opens at nine."]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try #require(tracks.first), outputSettings: PromptAudioInput.settings)
        reader.add(output)
        try #require(reader.startReading())
        let voice = PromptAudioInput()
        var cue = PromptPlayback(script: PromptScript("Welcome to the coffee shop. Skip these words. This morning we are baking fresh bread. The door opens at nine."), mode: .voice, wordsPerMinute: 130)
        var progress: [Int] = []
        let task = Task {
            try await LocalDictation.follow(voice, locale: Locale(identifier: "en_US")) { partial in
                cue.hear(partial)
                progress.append(cue.index)
            }
        }
        voice.listen(true)
        while let sample = output.copyNextSampleBuffer() {
            voice.queue.sync { voice.receive(sample) }
            try await Task.sleep(for: .milliseconds(25))
        }
        voice.finish()
        try await task.value
        print("Voice cursor positions", progress)
        #expect(progress.contains { $0 > 0 && $0 <= 5 })
        #expect(progress.contains { $0 > 8 && $0 <= 15 })
        #expect(cue.finished)
    }
}
