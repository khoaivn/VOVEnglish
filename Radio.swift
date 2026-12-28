import SwiftUI
import AVFoundation
import MediaPlayer

enum PodcastSource: String, Codable {
    case bbc, voa

    var feed: URL {
        switch self {
        case .bbc: return URL(string: "https://podcasts.files.bbci.co.uk/p02nq0gn.rss")!
        case .voa: return URL(string: "https://learningenglish.voanews.com/podcast/?zoneId=1689")!
        }
    }

    var library: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(self == .bbc ? "BBCNews" : "VOALearningEnglish", isDirectory: true)
    }
}

struct Episode: Codable {
    let title: String
    let date: Date
    let url: URL
    let source: PodcastSource? // Older BBC manifests have no source.

    // These exact VOA files contain silence, including over 15 minutes at the start of March 24.
    var unusableRecording: Bool {
        guard source == .voa else { return false }
        return [22, 23, 24, 25, 26, 30, 31].contains {
            url.lastPathComponent == "202503\($0)-003003-vle122-program_hq.mp3"
        }
    }

    var published: String {
        let format = DateFormatter()
        format.timeZone = TimeZone(identifier: "Asia/Ho_Chi_Minh")
        format.locale = Locale(identifier: "en_GB")
        format.dateFormat = "d MMM yyyy • HH:mm"
        return format.string(from: date) + " (VN)"
    }

    static func episodes(_ source: PodcastSource) async throws -> [Episode] {
        let feed = source.feed
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try NewsFeed(source).read(data)
    }
}

final class NewsFeed: NSObject, XMLParserDelegate {
    private let source: PodcastSource
    private var items: [Episode] = []

    init(_ source: PodcastSource) { self.source = source }
    private var inItem = false
    private var title = "", value = ""
    private var audio: URL?
    private var date: Date?
    private let format: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, d MMM yyyy HH:mm:ss Z"
        return formatter
    }()

    func read(_ data: Data) throws -> [Episode] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        guard parser.parse(), !items.isEmpty else { throw URLError(.cannotParseResponse) }
        return items.sorted { $0.date > $1.date }
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes attrs: [String: String]) {
        value = ""
        if name == "item" {
            inItem = true
            title = ""
            audio = nil
            date = nil
        } else if inItem, name == "enclosure", let raw = attrs["url"], var parts = URLComponents(string: raw) {
            // BBC's selector sets the redirect protocol separately from the request scheme.
            if parts.host == "open.live.bbc.co.uk", parts.path.hasPrefix("/mediaselector/") {
                parts.scheme = "https"
                parts.path = parts.path.replacingOccurrences(of: "/proto/http/", with: "/proto/https/")
            }
            if parts.scheme == "https" { audio = parts.url }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { value += string }
    func parser(_ parser: XMLParser, foundCDATA data: Data) { value += String(decoding: data, as: UTF8.self) }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard inItem else { return }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "title": title = text
        case "pubDate": date = format.date(from: text)
        case "item":
            inItem = false
            if source == .voa || !["the happy pod", "the global story", "bonus:", "introducing:"].contains(where: { title.lowercased().hasPrefix($0) }),
               let audio, let date, date <= Date() {
                let item = Episode(title: title, date: date, url: audio, source: source)
                if !item.unusableRecording { items.append(item) }
            }
        default: break
        }
    }
}

import Speech
extension Episode {
    var folder: URL {
        (source ?? .bbc).library.appendingPathComponent("episode-\(Int(date.timeIntervalSince1970))", isDirectory: true)
    }
    var audioFile: URL { folder.appendingPathComponent("audio.mp3") }
    var transcript: URL { folder.appendingPathComponent("transcript.json") }
    var progress: URL { folder.appendingPathComponent("parts.json") }
    var playbackURL: URL {
        FileManager.default.fileExists(atPath: audioFile.path) ? audioFile : url
    }
}

// Valid MP3 headers and duration do not guarantee an audible programme.
private func hasAudibleOpening(_ url: URL) async throws -> Bool {
    let file = try AVAudioFile(forReading: url)
    let format = file.processingFormat
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192),
          let channels = buffer.floatChannelData else { throw URLError(.cannotDecodeContentData) }
    let limit = min(file.length, AVAudioFramePosition(format.sampleRate * 60))
    var audibleFrames = 0
    while file.framePosition < limit {
        try file.read(into: buffer)
        let count = Int(buffer.frameLength)
        if count == 0 { break }
        for channel in 0..<Int(format.channelCount) {
            let samples = UnsafeBufferPointer(start: channels[channel], count: count)
            if samples.contains(where: { abs($0) > 0.01 }) {
                audibleFrames += count
                break
            }
        }
        if Double(audibleFrames) >= format.sampleRate { return true }
    }
    return false
}

@MainActor
final class PodcastCache {
    static let bbc = PodcastCache(.bbc)
    static let voa = PodcastCache(.voa)
    private let source: PodcastSource
    private let files = FileManager.default
    private var manifest: URL { source.library.appendingPathComponent("latest.json") }
    private var checking: Task<Episode?, Never>?
    private var checkedAt = Date.distantPast
    private(set) var latest: Episode?
    private var playing: URL?

    private init(_ source: PodcastSource) {
        self.source = source
        if let data = try? Data(contentsOf: manifest),
           let saved = try? JSONDecoder().decode(Episode.self, from: data), !saved.unusableRecording, saved.playbackURL.isFileURL {
            latest = saved
        } else if source == .bbc, let data = UserDefaults.standard.data(forKey: "latestDownloadedBBC"),
                  let saved = try? JSONDecoder().decode(Episode.self, from: data) {
            let cache = files.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            let name = saved.url.lastPathComponent
            let audio = cache.appendingPathComponent("vov-audio-" + name)
            let text = cache.appendingPathComponent("bbc-" + name + ".json.sentences-v4")
            do {
                try files.createDirectory(at: saved.folder, withIntermediateDirectories: true)
                for (source, target) in [(audio, saved.audioFile), (text, saved.transcript),
                                         (text.appendingPathExtension("parts"), saved.progress)] {
                    if files.fileExists(atPath: source.path), !files.fileExists(atPath: target.path) {
                        try files.copyItem(at: source, to: target)
                    }
                }
                if saved.playbackURL.isFileURL { try commit(saved) }
            } catch { NSLog("BBC migration failed: %@", error.localizedDescription) }
        }
        if latest != nil { cleanUp() }
    }

    func retainPlayback(_ episode: Episode?) {
        playing = episode?.folder
        cleanUp()
    }

    private func cleanUp() {
        guard let latest, latest.playbackURL.isFileURL else { return }
        let folders = try? files.contentsOfDirectory(at: source.library, includingPropertiesForKeys: nil)
        for folder in folders ?? [] where folder.lastPathComponent.hasPrefix("episode-")
            && folder.lastPathComponent != latest.folder.lastPathComponent
            && folder.lastPathComponent != playing?.lastPathComponent {
            try? files.removeItem(at: folder)
        }
        guard source == .bbc else { return }
        let cache = files.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        for file in (try? files.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)) ?? [] {
            let name = file.lastPathComponent
            if name.hasPrefix("vov-audio-") || (name.hasPrefix("bbc-") && name.contains(".json")) {
                try? files.removeItem(at: file)
            }
        }
        UserDefaults.standard.removeObject(forKey: "latestDownloadedBBC")
    }

    private func commit(_ episode: Episode) throws {
        try JSONEncoder().encode(episode).write(to: manifest, options: .atomic)
        latest = episode
        cleanUp()
    }

    private func download(_ news: Episode) async throws -> Bool {
        let (temp, response) = try await URLSession.shared.download(from: news.url)
        defer { try? files.removeItem(at: temp) }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              response.mimeType?.hasPrefix("audio/") == true else { throw URLError(.badServerResponse) }
        try files.createDirectory(at: news.folder, withIntermediateDirectories: true)
        if files.fileExists(atPath: news.audioFile.path) { try files.removeItem(at: news.audioFile) }
        try files.moveItem(at: temp, to: news.audioFile)
        guard try AVAudioFile(forReading: news.audioFile).length > 0 else { throw URLError(.cannotDecodeContentData) }
        if source == .voa, try await !hasAudibleOpening(news.audioFile) {
            try files.removeItem(at: news.audioFile)
            return false
        }
        return true
    }

    func refresh(force: Bool = false, selection: Episode? = nil) async -> Episode? {
        if let checking {
            let result = await checking.value
            if selection == nil || result?.url == selection?.url { return result }
            return await refresh(force: force, selection: selection)
        }
        if selection == nil, !force, Date().timeIntervalSince(checkedAt) < 900, let latest { return latest }
        let job = Task<Episode?, Never> {
            defer { checking = nil }
            do {
                let candidates: [Episode]
                if let selection { candidates = [selection] }
                else { candidates = try await Episode.episodes(source) }
                for news in candidates {
                    if news.url == latest?.url || (selection == nil && news.date <= (latest?.date ?? .distantPast)) {
                        checkedAt = Date()
                        return latest
                    }
                    guard try await download(news) else {
                        if selection != nil { return nil }
                        continue
                    }
                    try commit(news)
                    checkedAt = Date()
                    break
                }
            } catch { NSLog("Podcast refresh failed: %@", error.localizedDescription)
                if selection != nil { return nil } }
            return latest
        }
        checking = job
        return await job.value
    }
}

private actor Recording {
    let file: AVAudioFile
    init(_ url: URL) throws { file = try AVAudioFile(forReading: url) }

    func clip(_ seconds: Range<Int>) throws -> URL? {
        let format = file.processingFormat
        let first = AVAudioFramePosition(format.sampleRate * Double(seconds.lowerBound))
        guard first < file.length else { return nil }
        file.framePosition = first
        let remaining = file.length - first
        guard remaining > 0 else { return nil }
        let size = AVAudioFrameCount(min(remaining, AVAudioFramePosition(format.sampleRate * Double(seconds.count))))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: size) else {
            throw CocoaError(.fileReadUnknown)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        let output = try AVAudioFile(forWriting: url, settings: format.settings)
        var left = size
        while left > 0 {
            do {
                try file.read(into: buffer, frameCount: left)
            } catch let error as NSError where error.domain == NSOSStatusErrorDomain && error.code == -39 {
                break
            }
            guard buffer.frameLength > 0 else { break }
            try output.write(from: buffer)
            left -= buffer.frameLength
        }
        if left == size {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return url
    }
    var duration: Double { Double(file.length) / file.processingFormat.sampleRate }
}



struct NewsParagraph: Codable {
    let start: Int
    let text: String

    var pauseBefore: Double? = nil

    static func group(_ words: [NewsParagraph]) -> [NewsParagraph] {
        let titles = ["mr.", "mrs.", "ms.", "dr.", "prof.", "st.", "e.g.", "i.e."]
        let quotes = CharacterSet(charactersIn: "“”‘’\"'()[]{}«»")
        let starters: Set<String> = ["i", "we", "he", "she", "it", "they", "you", "this", "that",
            "these", "those", "the", "there", "what", "why", "how", "who", "where", "when",
            "meanwhile", "however", "now", "today", "here", "yes", "no", "i'm", "it's", "we're"]
        let connectors: Set<String> = ["and", "or", "but", "because", "which", "while", "although", "of", "to"]
        let continuations = connectors.union(["a", "an", "the", "in", "on", "for", "with", "from", "by", "if", "that"])
        var result: [NewsParagraph] = []
        var first = 0
        while first < words.count {
            let start = words[first].start
            var end = first + 1
            while end < words.count {
                let previous = words[end - 1].text.trimmingCharacters(in: quotes)
                let next = words[end].text.trimmingCharacters(in: quotes)
                let pause = words[end].pauseBefore ?? 0
                let last = previous.last ?? " "
                let lower = previous.lowercased()
                let initial = previous.count == 2 && previous.first?.isUppercase == true && last == "."
                let acronym = previous.hasSuffix(".") && previous.dropLast().contains(".") &&
                    previous.first?.isLetter == true
                let startsSentence = starters.contains(next.lowercased())
                if "!?…".contains(last) { break }
                if last == "." {
                    if !titles.contains(lower) && !initial &&
                        (!acronym || startsSentence || pause >= 0.65) { break }
                } else if !",;:—–-".contains(last) && !continuations.contains(lower) &&
                            !connectors.contains(next.lowercased()) {
                    // A pause alone may be hesitation within a clause.
                    if (pause >= 0.5 && startsSentence) ||
                        (pause >= 0.85 && next.first?.isUppercase == true) { break }
                }
                end += 1
            }
            result.append(NewsParagraph(start: start, text: words[first..<end].map(\.text).joined(separator: " ")))
            first = end
        }
        return result
    }

    static func tokens(_ text: String, clip: Range<Int>, core: Range<Int>, timing: [(Int, Double, Double)]) -> [NewsParagraph] {
        let words = text.split(whereSeparator: { $0.isWhitespace })
        var index = 0
        return words.enumerated().compactMap { i, word in
            let location = word.startIndex.utf16Offset(in: text)
            while index + 1 < timing.count && timing[index + 1].0 <= location { index += 1 }
            let timed = (timing.last?.1 ?? 0) > 0
            let time = timed ? Int(timing[index].1) : i * clip.count / words.count
            let start = clip.lowerBound + time
            guard core.contains(start) else { return nil }
            let pause = timed && index > 0 && timing[index].0 == location
                ? max(0, timing[index].1 - timing[index - 1].2) : nil
            return NewsParagraph(start: start, text: String(word), pauseBefore: pause)
        }
    }

    // Keep the primary wording. Recover omissions only between matching phrases
    // at the same time, never by appending a second version of a sentence.
    static func reconcile(_ primary: [NewsParagraph], _ review: [NewsParagraph]) -> [NewsParagraph] {
        guard !primary.isEmpty else { return review }
        guard !review.isEmpty else { return primary }
        func key(_ word: NewsParagraph) -> String {
            word.text.lowercased().trimmingCharacters(in: .punctuationCharacters)
        }
        let a = primary.map(key)
        let b = review.map(key)
        var output: [NewsParagraph] = []
        var cursor = 0
        for i in a.indices {
            if i >= 2, i + 1 < a.count, cursor + 3 < b.count {
                for j in cursor..<(b.count - 3) where b[j] == a[i - 2] && b[j + 1] == a[i - 1] {
                    guard abs(review[j + 1].start - primary[i - 1].start) <= 1 else { continue }
                    let limit = min(b.count - 1, j + 20)
                    guard let k = ((j + 2)..<limit).first(where: {
                        b[$0] == a[i] && b[$0 + 1] == a[i + 1] && abs(review[$0].start - primary[i].start) <= 1
                    }) else { continue }
                    let extra = review[(j + 2)..<k]
                    if !extra.isEmpty, extra.first!.start >= primary[i - 1].start,
                       extra.last!.start <= primary[i].start,
                       !b[(j + 2)..<k].elementsEqual(a[i..<min(a.count, i + extra.count)]),
                       !b[(j + 2)..<k].elementsEqual(a[max(0, i - extra.count)..<i]) {
                        output.append(contentsOf: extra)
                    }
                    cursor = k - 1
                    break
                }
            }
            output.append(primary[i])
        }
        return output
    }

    // A long gap can also be music or silence. Use it to request a second pass.
    static func gaps(_ words: [NewsParagraph], in range: Range<Int>) -> Int {
        var previous = range.lowerBound
        var missing = 0
        for word in words {
            missing += max(0, word.start - previous - 4)
            previous = word.start
        }
        return missing + max(0, range.upperBound - previous - 4)
    }
}

@MainActor
final class Captions: ObservableObject {
    @Published var lines: [NewsParagraph] = []
    @Published var hint = ""
    @Published var position = 0
    private var work: Task<Void, Never>?

    func stop() {
        work?.cancel()
        work = nil
        hint = ""
    }

    func prepare(_ episode: Episode) {
        stop()
        lines = []
        position = 0
        let paragraphCache = episode.transcript.appendingPathExtension("v3")
        if let data = try? Data(contentsOf: paragraphCache),
           let saved = try? JSONDecoder().decode([NewsParagraph].self, from: data), !saved.isEmpty {
            lines = saved
            hint = "Full transcript ready"
            return
        }
        let progress = episode.progress.appendingPathExtension("v2")
        var parts = (try? JSONDecoder().decode([Int: [NewsParagraph]].self,
            from: Data(contentsOf: progress))) ?? [:]
        func restoredLines() -> [NewsParagraph] {
            NewsParagraph.group(parts.keys.sorted().flatMap { parts[$0] ?? [] })
        }
        lines = restoredLines()
        hint = "Preparing transcript…"
        work = Task {
            let permission = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
            guard !Task.isCancelled else { return }
            guard permission == .authorized else {
                hint = "Allow Speech Recognition in Settings, then reopen the podcast."
                return
            }
            guard let recognizer = (episode.source == .voa ? ["en-US", "en-GB"] : ["en-GB", "en-US"]).compactMap({ SFSpeechRecognizer(locale: Locale(identifier: $0)) })
                .first(where: { $0.supportsOnDeviceRecognition && $0.isAvailable }) else {
                hint = "Turn on English dictation on your iPhone, then reopen the podcast."
                return
            }
            do {
                let recording = try Recording(episode.audioFile)
                let duration = Int(ceil(await recording.duration))
                try Task.checkCancellation()
                let step = 20
                let count = (duration + step - 1) / step
                var missed = 0
                for part in 0..<count {
                    try Task.checkCancellation()
                    hint = "Transcribing and checking part \(part + 1) of \(count)…"
                    let start = part * step
                    let core = start..<min(start + step, duration)
                    var text = parts[part] ?? []
                    let saved = text
                    if text.isEmpty || NewsParagraph.gaps(text, in: core) > 0 || text.count < core.count {
                        text = try await transcribe(core, recording: recording, duration: duration, recognizer: recognizer)
                        // A different window length changes the speech recognizer's context.
                        var review: [NewsParagraph] = []
                        for lower in stride(from: start, to: core.upperBound, by: 10) {
                            let subrange = lower..<min(lower + 10, core.upperBound)
                            let alternate = try await transcribe(subrange, recording: recording,
                                duration: duration, recognizer: recognizer, padding: 3)
                            review += alternate
                        }
                        let merged = NewsParagraph.reconcile(text, review)
                        var checked: [NewsParagraph] = []
                        for lower in stride(from: start, to: core.upperBound, by: 10) {
                            let range = lower..<min(lower + 10, core.upperBound)
                            let original = merged.filter { range.contains($0.start) }
                            let alternate = review.filter { range.contains($0.start) }
                            let before = NewsParagraph.gaps(original, in: range)
                            let after = NewsParagraph.gaps(alternate, in: range)
                            let better = alternate.count > original.count && (after < before ||
                                (original.count < range.count && after <= before))
                            checked += better ? alternate : original
                        }
                        try Task.checkCancellation()
                        let oldGaps = NewsParagraph.gaps(saved, in: core)
                        let newGaps = NewsParagraph.gaps(checked, in: core)
                        text = !saved.isEmpty && (checked.isEmpty || newGaps > oldGaps ||
                            (newGaps == oldGaps && checked.count < saved.count)) ? saved : checked
                        if text.isEmpty || NewsParagraph.gaps(text, in: core) > 0 || text.count < core.count {
                            missed += 1
                        }
                        if !text.isEmpty {
                            parts[part] = text
                            lines = restoredLines()
                            try JSONEncoder().encode(parts).write(to: progress, options: .atomic)
                        }
                    }
                }
                try Task.checkCancellation()
                if missed == 0 && !lines.isEmpty {
                    hint = "Full transcript ready"
                    try JSONEncoder().encode(lines).write(to: paragraphCache, options: .atomic)
                    try? FileManager.default.removeItem(at: progress)
                } else {
                    hint = "Possible transcript gaps • \(missed) parts"
                }
            } catch {
                if !Task.isCancelled { hint = "Couldn’t finish the transcript. Reopen the episode to try again." }
            }
        }
    }

    private func transcribe(_ core: Range<Int>, recording: Recording, duration: Int,
                            recognizer: SFSpeechRecognizer, padding: Int = 2) async throws -> [NewsParagraph] {
        try Task.checkCancellation()
        // Give the recognizer context on both sides, keeping only words in this window.
        let clip = max(0, core.lowerBound - padding)..<min(duration, core.upperBound + padding)
        guard let url = try await recording.clip(clip) else { return [] }
        defer { try? FileManager.default.removeItem(at: url) }
        try Task.checkCancellation()
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        let (stream, output) = AsyncStream<[NewsParagraph]>.makeStream()
        let job = recognizer.recognitionTask(with: request) { result, error in
            if let result, result.isFinal {
                let transcript = result.bestTranscription
                let timing = transcript.segments.map { ($0.substringRange.location, $0.timestamp, $0.timestamp + $0.duration) }
                output.yield(NewsParagraph.tokens(transcript.formattedString, clip: clip, core: core, timing: timing))
                output.finish()
            } else if error != nil { output.finish() }
        }
        let timeout = Task {
            try? await Task.sleep(nanoseconds: 90_000_000_000)
            output.finish()
        }
        defer { timeout.cancel(); job.cancel() }
        for await text in stream { return text }
        return []
    }
}

private struct ActiveParagraphBounds: PreferenceKey {
    static var defaultValue: CGRect = .null
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let bounds = nextValue()
        if !bounds.isNull { value = bounds }
    }
}

struct Transcript: View {
    @ObservedObject var captions: Captions
    let follow: Bool
    var body: some View {
        let current = captions.lines.lastIndex { $0.start <= captions.position }
        VStack(alignment: .leading, spacing: 10) {
            if !captions.hint.isEmpty && captions.hint != "Full transcript ready" {
                Text(captions.hint).font(.caption).foregroundStyle(.secondary)
            }
            ScrollViewReader { reader in
                GeometryReader { viewport in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            ForEach(captions.lines.indices, id: \.self) { i in
                                VStack(alignment: .leading, spacing: 5) {
                                    let line = captions.lines[i]
                                    Text(String(format: "%02d:%02d", line.start / 60, line.start % 60))
                                        .font(.caption.monospacedDigit()).foregroundStyle(.mint)
                                    Text(line.text).lineSpacing(5).textSelection(.enabled)
                                        .foregroundStyle(Color.white.opacity(i == current ? 1 : 0.68))
                                }
                                .background {
                                    if i == current && follow {
                                        GeometryReader { paragraph in
                                            Color.clear.preference(key: ActiveParagraphBounds.self,
                                                value: paragraph.frame(in: .named("transcript")))
                                        }
                                    }
                                }
                                .id(i)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .coordinateSpace(name: "transcript")
                    .onPreferenceChange(ActiveParagraphBounds.self) { bounds in
                        guard follow, let current, !bounds.isNull else { return }
                        if bounds.maxY <= 0 || bounds.minY >= viewport.size.height {
                            reader.scrollTo(current, anchor: .top)
                        }
                    }
                    .onChange(of: follow ? current : nil) { index in
                        if let index { reader.scrollTo(index, anchor: .top) }
                    }
                }
            }
        }.padding().background(Color(red: 0.05, green: 0.08, blue: 0.12), in: RoundedRectangle(cornerRadius: 16))
    }
}

@MainActor
final class Radio: NSObject, ObservableObject {
    enum State: String {
        case idle = "Ready"
        case loading = "Connecting…"
        case live = "Live"
        case paused = "Paused"
        case failed = "Playback failed. Tap play to retry."
    }

    @Published private(set) var state = State.idle
    var active: Bool { state == .loading || state == .live }
    let captions = Captions()
    private let player = AVPlayer()
    private let session = AVAudioSession.sharedInstance()
    enum Channel: String, CaseIterable {
        case english = "English 24/7"
        case podcast = "Podcast"
        case voa = "VOA"
        case traffic = "VOV Giao thông"

        var displayName: String { self == .podcast ? "BBC News" : (self == .traffic ? "VOV Traffic" : rawValue) }

        var station: String {
            if self == .voa { return "VOA Learning English" }
            if self == .podcast { return "BBC • Global News Podcast" }
            return self == .english ? "VOV5 • FM 104 MHz" : "Hanoi • FM 91 MHz"
        }

        var stream: URL {
            let name = self == .english ? "vov24_7" : "giao_thong_ha_noi"
            return URL(string: "https://audio-lss.vov.vn/live/\(name).m3u8")!
        }
    }

    @Published private(set) var channel = Channel(rawValue: UserDefaults.standard.string(forKey: "channel") ?? "") ?? .english

    @Published private(set) var episode: Episode?
    private var loading: Task<Void, Never>?
    var podcast: Bool { channel == .podcast || channel == .voa }
    private var podcastCache: PodcastCache { channel == .voa ? .voa : .bbc }

    func chooseVOA(_ item: Episode) {
        guard channel == .voa, state != .loading else { return }
        captions.stop()
        pause(.idle)
        podcastCache.retainPlayback(nil)
        play(selection: item)
    }
    var buttonTitle: String {
        if active { return "Pause" }
        if canResume { return "Resume" }
        return podcast ? "Play latest episode" : "Listen live"
    }
    var canResume: Bool { podcast && state == .paused && player.currentItem != nil }

    func reloadPodcast() {
        captions.stop()
        pause(.idle)
        podcastCache.retainPlayback(nil)
        play(forceRefresh: true)
    }

    func select(_ choice: Channel) {
        guard choice != channel else { return }
        captions.stop()
        pause(.idle)
        podcastCache.retainPlayback(nil)
        episode = nil
        interrupted = false
        channel = choice
        UserDefaults.standard.set(choice.rawValue, forKey: "channel")
        play()
    }

    @Published private(set) var elapsed = 0
    private var clock: Any?
    private var playback: NSKeyValueObservation?
    private var status: NSKeyValueObservation?
    private var interrupted = false

    override init() {
        super.init()
        clock = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 1), queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self, self.podcast, time.seconds.isFinite else { return }
                self.elapsed = max(0, Int(time.seconds))
                if self.captions.position != self.elapsed { self.captions.position = self.elapsed }
            }
        }
        playback = player.observe(\.timeControlStatus) { [weak self] _, _ in
            Task { @MainActor in self?.refresh() }
        }
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.play() }
            return .success
        }
        commands.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        commands.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.toggle() }
            return .success
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(interruption), name: AVAudioSession.interruptionNotification, object: session)
        center.addObserver(self, selector: #selector(finished), name: AVPlayerItem.didPlayToEndTimeNotification, object: nil)
        center.addObserver(self, selector: #selector(ended), name: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil)
    }

    func startIfIdle() { if state == .idle { play() } }

    func activateLiveRadio(returningFromBackground: Bool) {
        guard !podcast, !active, !interrupted else { return }
        if returningFromBackground || state == .idle || state == .failed {
            play()
        }
    }

    func toggle() { active ? pause() : play() }

    private func play(forceRefresh: Bool = false, selection: Episode? = nil) {
        guard !active else { return }
        interrupted = false
        do {
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
        } catch {
            state = .failed
            return
        }
        let resume = canResume
        state = .loading
        if resume {
            player.play()
            refresh()
        } else if podcast {
            episode = nil
            updateControls()
            let cache = podcastCache
            if selection == nil, !forceRefresh, let saved = cache.latest, saved.playbackURL.isFileURL {
                startPodcast(saved)
                if channel == .podcast { Task { _ = await cache.refresh() } }
            } else {
                loading = Task { [weak self] in
                    let news = await cache.refresh(force: forceRefresh, selection: selection)
                    guard !Task.isCancelled else { return }
                    guard let news else { self?.pause(.failed); return }
                    self?.startPodcast(news)
                }
            }
        } else {
            start(AVPlayerItem(url: channel.stream))
        }
    }

    private func startPodcast(_ news: Episode) {
        elapsed = 0
        podcastCache.retainPlayback(news)
        episode = news
        captions.prepare(news)
        start(AVPlayerItem(url: news.playbackURL))
    }

    private func start(_ item: AVPlayerItem) {
        status = item.observe(\.status) { [weak self] _, _ in
            Task { @MainActor in self?.refresh() }
        }
        player.replaceCurrentItem(with: item)
        player.play()
        refresh()
    }

    private func pause(_ next: State = .paused) {
        interrupted = false
        state = next
        loading?.cancel()
        loading = nil
        player.pause()
        if !podcast || next != .paused {
            if next != .idle || episode == nil { captions.stop() }
            status = nil
            player.replaceCurrentItem(with: nil)
        }
        updateControls()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func refresh() {
        guard active, player.currentItem != nil else { return }
        #if DEBUG
        NSLog("VOV playback %@ %@", String(describing: player.timeControlStatus.rawValue), String(describing: player.currentItem?.error))
        #endif
        if player.currentItem?.status == .failed || player.status == .failed {
            pause(.failed)
            return
        }
        switch player.timeControlStatus {
        case .playing: state = .live
        case .paused: pause(); return
        default: state = .loading
        }
        updateControls()
    }

    private func updateControls() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: episode?.title ?? channel.displayName,
            MPMediaItemPropertyArtist: channel.station,
            MPNowPlayingInfoPropertyIsLiveStream: !podcast,
            MPNowPlayingInfoPropertyPlaybackRate: state == .live ? 1.0 : 0.0
        ]
    }

    @objc private func finished(_ note: Notification) {
        if podcast, let item = note.object as? AVPlayerItem, item === player.currentItem { pause(.idle) }
    }

    @objc private func ended(_ note: Notification) {
        if let item = note.object as? AVPlayerItem, item === player.currentItem { pause(.failed) }
    }

    @objc private func interruption(_ note: Notification) {
        guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
        if type == AVAudioSession.InterruptionType.began.rawValue {
            let resume = active
            pause()
            interrupted = resume
        } else if interrupted {
            interrupted = false
            let flags = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            if AVAudioSession.InterruptionOptions(rawValue: flags).contains(.shouldResume) { play() }
        }
    }
}

@main
struct RadioApp: App {
    @Environment(\.scenePhase) private var phase
    @State private var wasInBackground = false
    @State private var archive = false
    @State private var follow = true
    @StateObject private var radio = Radio()
    private let mint = Color(red: 0.45, green: 0.96, blue: 0.79)
    var body: some Scene {
        WindowGroup {
            VStack(spacing: radio.podcast ? 6 : 14) {
                Picker("Choose a channel", selection: Binding(get: { radio.channel }, set: radio.select)) {
                    ForEach(Radio.Channel.allCases, id: \.self) { channel in
                        Text(channel == .podcast ? "BBC" : channel == .traffic ? "Traffic" : channel.displayName).tag(channel)
                    }
                }.pickerStyle(.segmented)
                if radio.podcast {
                    if radio.channel == .voa {
                        Button { archive = true } label: {
                            Label("VOA Learning English · Episodes", systemImage: "list.bullet")
                                .font(.subheadline.bold())
                        }
                        .tint(mint).disabled(radio.state == .loading)
                        .sheet(isPresented: $archive) { VOAArchive(select: radio.chooseVOA) }
                    }
                    Text(radio.episode?.title ?? radio.channel.station)
                        .font(.headline).multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity).fixedSize(horizontal: false, vertical: true)
                    if let episode = radio.episode {
                        Transcript(captions: radio.captions, follow: follow).id(episode.url)
                            .onAppear { follow = true }
                            .frame(maxHeight: .infinity)
                    } else {
                        Spacer()
                    }
                    if radio.state == .failed || radio.state == .loading {
                        Text(radio.state.rawValue).font(.footnote)
                    }
                    GeometryReader { geometry in
                        let third = geometry.size.width / 3
                        HStack(spacing: 0) {
                            VStack(alignment: .leading, spacing: 2) {
                                if let episode = radio.episode {
                                    Text(episode.published).lineLimit(2).minimumScaleFactor(0.8)
                                    Text(String(format: "%02d:%02d", radio.elapsed / 60, radio.elapsed % 60))
                                        .monospacedDigit().foregroundStyle(.white)
                                }
                            }.padding(.leading, 16).padding(.trailing, 4)
                                .frame(width: third, alignment: .leading)
                            Button(action: radio.toggle) {
                                Image(systemName: radio.active ? "pause.fill" : "play.fill")
                                    .font(.title3).foregroundStyle(.black)
                                    .frame(width: third, height: 52).background(mint, in: Capsule())
                            }.accessibilityLabel(radio.buttonTitle)
                            HStack(spacing: 0) {
                                if radio.episode != nil {
                                    Button { follow.toggle() } label: {
                                        HStack(spacing: 2) {
                                            Image(systemName: "text.alignleft").font(.body.bold())
                                            Image(systemName: "arrow.down").font(.caption.bold())
                                        }
                                        .foregroundStyle(follow ? mint : Color.white.opacity(0.65))
                                        .frame(width: 38, height: 32)
                                        .background(mint.opacity(follow ? 0.16 : 0), in: RoundedRectangle(cornerRadius: 9))
                                        .frame(width: 44, height: 44).contentShape(Rectangle())
                                    }.accessibilityLabel(follow ? "Stop scrolling" : "Follow audio")
                                    if radio.state != .idle {
                                        Button(action: radio.reloadPodcast) {
                                            Image(systemName: "arrow.clockwise").font(.headline).frame(width: 44, height: 44)
                                        }.accessibilityLabel("Play latest episode").disabled(radio.state == .loading)
                                    }
                                }
                            }.padding(.trailing, 12).frame(width: third, alignment: .trailing)
                        }.font(.caption).foregroundStyle(mint).tint(mint)
                    }.frame(height: 52).padding(.horizontal, -16)
                } else {
                    Label(radio.channel.station, systemImage: "antenna.radiowaves.left.and.right")
                        .font(.headline.monospaced()).foregroundStyle(mint)
                    Spacer()
                    ZStack {
                        ForEach(1...4, id: \.self) { i in
                            Circle().stroke(mint.opacity(0.55 - Double(i)*0.11))
                                .frame(width: CGFloat(70+i*40))
                        }
                        Image(systemName: "waveform").font(.system(size: 62)).foregroundStyle(mint)
                    }.frame(height: 230)
                    Text(radio.channel.displayName).lineLimit(1).minimumScaleFactor(0.65).font(.system(size: 40, weight: .bold, design: .rounded))
                    Text(radio.state.rawValue).foregroundStyle(radio.state == .live ? mint : .white.opacity(0.8))
                    Spacer()
                    Button(action: radio.toggle) {
                        Label(radio.buttonTitle, systemImage: radio.active ? "pause.fill" : "play.fill")
                            .font(.headline).frame(maxWidth: .infinity).padding()
                            .background(mint, in: Capsule()).foregroundStyle(.black)
                    }
                }
            }
            .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(LinearGradient(colors: [Color(red: 0.04, green: 0.2, blue: 0.24), .black], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
            .preferredColorScheme(.dark)
            .onAppear { radio.startIfIdle() }
            .onChange(of: phase) { next in
                if next == .background {
                    wasInBackground = true
                } else if next == .active {
                    radio.activateLiveRadio(returningFromBackground: wasInBackground)
                    wasInBackground = false
                }
            }
            .task(id: phase) {
                guard phase == .active else { return }
                while !Task.isCancelled {
                    _ = await PodcastCache.bbc.refresh(force: true)
                    try? await Task.sleep(nanoseconds: 900_000_000_000)
                }
            }
        }
    }
}

private struct VOAArchive: View {
    let select: (Episode) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var episodes: [Episode] = []
    @State private var failed = false

    var body: some View {
        NavigationStack {
            List(episodes, id: \.url) { item in
                Button(item.title) {
                    dismiss()
                    select(item)
                }
            }
            .overlay {
                if failed { Text("Could not load episodes. Pull down to retry.") }
                else if episodes.isEmpty { ProgressView() }
            }
            .navigationTitle("VOA Learning English")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Close") { dismiss() } }
            .task { await load() }
            .refreshable { await load() }
        }
    }

    private func load() async {
        failed = false
        do { episodes = try await Episode.episodes(.voa) }
        catch { failed = episodes.isEmpty }
    }
}
