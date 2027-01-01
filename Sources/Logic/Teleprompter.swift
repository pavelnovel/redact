import Foundation

/// Character ranges are UTF-16 offsets so AppKit can highlight the original punctuation and casing.
struct PromptScript {
    struct Token {
        let key: String
        let range: NSRange
    }

    let text: String
    let words: [Token]
    private static let pattern = try! NSRegularExpression(pattern: #"[\p{L}\p{N}]+(?:['’][\p{L}\p{N}]+)*"#)
    private static let digits = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]

    init(_ text: String) {
        self.text = text
        let source = text as NSString
        words = Self.pattern.matches(in: text, range: NSRange(location: 0, length: source.length)).map { match in
            var key = source.substring(with: match.range)
                .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale.current)
                .replacingOccurrences(of: "’", with: "").replacingOccurrences(of: "'", with: "")
            if key.count == 1, let digit = Int(key) { key = Self.digits[digit] }
            return Token(key: key, range: match.range)
        }
    }

    /// Match the end of a partial utterance. A single common word may advance only one place.
    /// A skipped line needs two or more consecutive matches, with a higher bar for larger jumps.
    func nextWord(after cursor: Int, hearing phrase: [String]) -> Int {
        guard let last = phrase.last, cursor < words.count else { return cursor }
        var best = cursor
        var longest = 0
        for i in max(0, cursor - 1)..<min(words.count, cursor + 90) where words[i].key == last {
            var length = 1
            while length < phrase.count, i >= length, words[i - length].key == phrase[phrase.count - 1 - length] {
                length += 1
            }
            let minimum = i <= cursor ? 1 : (i - cursor < 12 ? 2 : 3)
            if length >= minimum, length > longest {
                best = max(cursor, i + 1)
                longest = length
            }
        }
        return best
    }
}

struct PromptPlayback {
    enum Mode: Int { case voice, timed }
    let script: PromptScript
    private(set) var mode: Mode
    private(set) var paused = false
    private(set) var position: Double = 0
    private var lastTime: TimeInterval?
    private var lastPhrase: [String] = []
    var wordsPerMinute: Double
    var index: Int { Int(position) }
    var finished: Bool { index >= script.words.count }

    init(script: PromptScript, mode: Mode, wordsPerMinute: Double) {
        self.script = script
        self.mode = mode
        self.wordsPerMinute = wordsPerMinute
    }

    mutating func move(to word: Int) {
        position = Double(min(max(0, word), script.words.count))
        lastTime = nil
        lastPhrase = []
    }

    mutating func togglePause() {
        paused.toggle()
        lastTime = nil
    }

    mutating func switchToTimed() {
        mode = .timed
        lastTime = nil
    }

    mutating func tick(at now: TimeInterval) {
        defer { lastTime = now }
        guard let previous = lastTime, mode == .timed, !paused, !finished else { return }
        position = min(Double(script.words.count), position + max(0, now - previous) * wordsPerMinute / 60)
    }

    mutating func hear(_ partial: String) {
        guard mode == .voice, !finished else { return }
        let phrase = PromptScript(String(partial.suffix(180))).words.suffix(10).map(\.key)
        // Dictation may briefly retract part of a phrase. Do not jump to its next occurrence.
        guard !phrase.isEmpty, !lastPhrase.starts(with: phrase) else { return }
        lastPhrase = phrase
        guard !paused else { return }
        position = Double(script.nextWord(after: index, hearing: phrase))
    }
}

/// Each script has a stable ID so identical opening lines never overwrite another take's script.
struct ScriptLibrary {
    struct Entry: Codable, Equatable, Identifiable {
        let id: UUID
        let text: String
        var title: String { String(text.split(whereSeparator: \.isNewline).first?.prefix(55) ?? "Script") }
    }

    let url: URL
    init(url: URL = URL.applicationSupportDirectory.appending(path: "Redact/Teleprompter/scripts.json")) {
        self.url = url
    }

    func load() throws -> [Entry] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([Entry].self, from: Data(contentsOf: url))
    }

    @discardableResult
    func save(_ text: String, replacing id: UUID?) throws -> Entry {
        var scripts = try load()
        let entry = Entry(id: id ?? UUID(), text: text)
        scripts.removeAll { $0.id == entry.id }
        scripts.insert(entry, at: 0)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(scripts).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return entry
    }
}
