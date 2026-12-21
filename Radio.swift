import SwiftUI
import AVFoundation
import MediaPlayer

struct Episode: Codable {
    let title: String
    let date: Date
    let url: URL

    var published: String {
        let format = DateFormatter()
        format.timeZone = TimeZone(identifier: "Asia/Ho_Chi_Minh")
        format.locale = Locale(identifier: "en_GB")
        format.dateFormat = "d MMM yyyy • HH:mm"
        return format.string(from: date) + " (VN)"
    }

    static func latest() async throws -> Episode {
        let feed = URL(string: "https://podcasts.files.bbci.co.uk/p02nq0gn.rss")!
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try NewsFeed().read(data)
    }
}

final class NewsFeed: NSObject, XMLParserDelegate {
    private var latest: Episode?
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

    func read(_ data: Data) throws -> Episode {
        let parser = XMLParser(data: data)
        parser.delegate = self
        guard parser.parse(), let latest else { throw URLError(.cannotParseResponse) }
        return latest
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
            if !["the happy pod", "the global story", "bonus:", "introducing:"].contains(where: { title.lowercased().hasPrefix($0) }),
               let audio, let date, date <= Date(), date > (latest?.date ?? .distantPast) {
                latest = Episode(title: title, date: date, url: audio)
            }
        default: break
        }
    }
}

import Speech
extension Episode {
    var audioFile: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("vov-audio-" + url.lastPathComponent)
    }
    var playbackURL: URL {
        FileManager.default.fileExists(atPath: audioFile.path) ? audioFile : url
    }
}

@MainActor
final class PodcastCache {
    static let shared = PodcastCache()
    private let key = "latestDownloadedBBC"
    private var checking: Task<Episode?, Never>?
    private var downloads: [URL: Task<URL, Error>] = [:]
    private var checkedAt = Date.distantPast
    private(set) var latest: Episode?

    private init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let saved = try? JSONDecoder().decode(Episode.self, from: data),
           saved.playbackURL.isFileURL {
            latest = saved
        }
    }

    func refresh(force: Bool = false) async -> Episode? {
        if let checking { return await checking.value }
        if !force, Date().timeIntervalSince(checkedAt) < 900, let latest { return latest }
        let job = Task<Episode?, Never> {
            defer { checking = nil }
            if let news = try? await Episode.latest() {
                checkedAt = Date()
                if news.date >= (latest?.date ?? .distantPast) { latest = news }
            }
            if let latest { Task { _ = try? await audio(for: latest) } }
            return latest
        }
        checking = job
        return await job.value
    }

    func audio(for episode: Episode) async throws -> URL {
        if episode.playbackURL.isFileURL { return episode.audioFile }
        if let job = downloads[episode.url] { return try await job.value }
        let job = Task<URL, Error> {
            defer { downloads[episode.url] = nil }
            let (temp, response) = try await URLSession.shared.download(from: episode.url)
            defer { try? FileManager.default.removeItem(at: temp) }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  response.mimeType?.hasPrefix("audio/") == true else { throw URLError(.badServerResponse) }
            let file = episode.audioFile
            try FileManager.default.moveItem(at: temp, to: file)
            if latest?.url == episode.url {
                UserDefaults.standard.set(try JSONEncoder().encode(episode), forKey: key)
                // Retain the previous episode in case it is still playing.
                let files = try? FileManager.default.contentsOfDirectory(at: file.deletingLastPathComponent(),
                    includingPropertiesForKeys: [.contentModificationDateKey])
                let older = (files ?? []).filter { $0.lastPathComponent.hasPrefix("vov-audio-") && $0 != file }
                    .sorted { a, b in
                        let first = try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                        let second = try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                        return (first ?? .distantPast) > (second ?? .distantPast)
                    }
                for old in older.dropFirst() { try? FileManager.default.removeItem(at: old) }
            }
            return file
        }
        downloads[episode.url] = job
        return try await job.value
    }
}

private actor Recording {
    let file: AVAudioFile
    init(_ url: URL) throws { file = try AVAudioFile(forReading: url) }

    func next() throws -> URL? {
        let format = file.processingFormat
        let remaining = file.length - file.framePosition
        guard remaining > 0 else { return nil }
        let size = AVAudioFrameCount(min(remaining, AVAudioFramePosition(format.sampleRate * 45)))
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

@MainActor
final class Captions: ObservableObject {
    @Published var lines: [String] = []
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
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("bbc-" + episode.url.lastPathComponent + ".json")
        if let data = try? Data(contentsOf: cache), let saved = try? JSONDecoder().decode([String].self, from: data), !saved.isEmpty {
            lines = saved
            hint = "Full transcript ready"
            return
        }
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
            guard let recognizer = ["en-GB", "en-US"].compactMap({ SFSpeechRecognizer(locale: Locale(identifier: $0)) })
                .first(where: { $0.supportsOnDeviceRecognition && $0.isAvailable }) else {
                hint = "Turn on English dictation on your iPhone, then reopen the podcast."
                return
            }
            do {
                hint = "Downloading episode for transcription…"
                let local = try await PodcastCache.shared.audio(for: episode)
                try Task.checkCancellation()
                let recording = try Recording(local)
                let count = max(1, Int(ceil(await recording.duration / 45)))
                var missed = 0
                while let chunk = try await recording.next() {
                    defer { try? FileManager.default.removeItem(at: chunk) }
                    try Task.checkCancellation()
                    hint = "Transcribing part \(lines.count + 1) of \(count)…"
                    var text = ""
                    for _ in 0..<2 {
                        text = await recognize(chunk, with: recognizer)
                        try Task.checkCancellation()
                        if !text.isEmpty { break }
                    }
                    if text.isEmpty { missed += 1 }
                    lines.append(text.isEmpty ? "[Transcription unavailable]" : text)
                }
                try Task.checkCancellation()
                if missed == 0 && !lines.isEmpty {
                    hint = "Full transcript ready"
                    try? JSONEncoder().encode(lines).write(to: cache, options: .atomic)
                } else {
                    hint = "Parts without a transcript • \(missed)"
                }
            } catch {
                if !Task.isCancelled { hint = "Couldn’t finish the transcript. Reopen the episode to try again." }
            }
        }
    }

    private func recognize(_ url: URL, with recognizer: SFSpeechRecognizer) async -> String {
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        let (stream, output) = AsyncStream<String>.makeStream()
        let job = recognizer.recognitionTask(with: request) { result, error in
            if let result, result.isFinal {
                output.yield(result.bestTranscription.formattedString)
                output.finish()
            } else if error != nil { output.finish() }
        }
        let timeout = Task {
            try? await Task.sleep(nanoseconds: 90_000_000_000)
            output.finish()
        }
        defer { timeout.cancel(); job.cancel() }
        for await text in stream { return text }
        return ""
    }
}

struct Transcript: View {
    @ObservedObject var captions: Captions
    @State private var follow = true
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Auto transcript").font(.subheadline.bold())
                Spacer()
                Button(follow ? "Stop scrolling" : "Follow audio") { follow.toggle() }
                    .font(.footnote).tint(.mint)
            }
            Text(captions.hint).font(.caption).foregroundStyle(.secondary)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(captions.lines.indices, id: \.self) { i in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(String(format: "%02d:%02d", i*45/60, i*45%60))
                                    .font(.caption.monospacedDigit()).foregroundStyle(.mint)
                                Text(captions.lines[i]).lineSpacing(5).textSelection(.enabled)
                                    .foregroundStyle(i == captions.position ? Color.white : Color.white.opacity(0.8))
                            }.id(i)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .simultaneousGesture(DragGesture().onChanged { _ in follow = false })
                .onChange(of: captions.position) { i in if follow { reader.scrollTo(i, anchor: .top) } }
                .onChange(of: captions.lines.count) { n in
                    if follow && n <= captions.position + 1 { reader.scrollTo(n - 1, anchor: .top) }
                }
                .onChange(of: follow) { if $0 { reader.scrollTo(captions.position, anchor: .top) } }
            }
        }.padding().background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16))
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
        case traffic = "VOV Giao thông"

        var displayName: String { self == .traffic ? "VOV Traffic" : rawValue }

        var station: String {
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
    var podcast: Bool { channel == .podcast }
    var buttonTitle: String {
        if active { return "Pause" }
        if canResume { return "Resume" }
        return podcast ? "Play latest episode" : "Listen live"
    }
    var canResume: Bool { podcast && state == .paused && player.currentItem != nil }

    func reloadPodcast() {
        captions.stop()
        pause(.idle)
        play(forceRefresh: true)
    }

    func select(_ choice: Channel) {
        guard choice != channel else { return }
        captions.stop()
        pause(.idle)
        episode = nil
        interrupted = false
        channel = choice
        UserDefaults.standard.set(choice.rawValue, forKey: "channel")
        play()
    }

    private var clock: Any?
    private var playback: NSKeyValueObservation?
    private var status: NSKeyValueObservation?
    private var interrupted = false

    override init() {
        super.init()
        clock = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 1), queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self, self.podcast, time.seconds.isFinite else { return }
                let index = max(0, Int(time.seconds / 45))
                if self.captions.position != index { self.captions.position = index }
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

    func toggle() { active ? pause() : play() }

    private func play(forceRefresh: Bool = false) {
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
            let cache = PodcastCache.shared
            if !forceRefresh, let saved = cache.latest {
                startPodcast(saved)
                Task { _ = await cache.refresh() }
            } else {
                loading = Task { [weak self] in
                    let news = await cache.refresh(force: forceRefresh)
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
    @StateObject private var radio = Radio()
    private let mint = Color(red: 0.45, green: 0.96, blue: 0.79)
    var body: some Scene {
        WindowGroup {
            VStack(spacing: 14) {
                Picker("Choose a channel", selection: Binding(get: { radio.channel }, set: radio.select)) {
                    ForEach(Radio.Channel.allCases, id: \.self) { channel in
                        Text(channel.displayName).tag(channel)
                    }
                }.pickerStyle(.segmented)
                Label(radio.channel.station, systemImage: radio.podcast ? "headphones" : "antenna.radiowaves.left.and.right")
                    .font(.headline.monospaced()).foregroundStyle(mint)
                if radio.podcast {
                    if let episode = radio.episode {
                        Text(episode.title).font(.title2.bold()).multilineTextAlignment(.center).minimumScaleFactor(0.7)
                        Text(episode.published).font(.subheadline).foregroundStyle(mint)
                        Transcript(captions: radio.captions).id(episode.url)
                    } else {
                        Text("World news").font(.title2.bold())
                    }
                    if radio.episode != nil && radio.state != .idle {
                        Button(action: radio.reloadPodcast) {
                            Label("Play latest episode", systemImage: "arrow.clockwise")
                        }
                        .tint(mint).disabled(radio.state == .loading)
                    }
                } else {
                    Spacer()
                    ZStack {
                        ForEach(1...4, id: \.self) { i in
                            Circle().stroke(mint.opacity(0.55 - Double(i)*0.11))
                                .frame(width: CGFloat(70+i*40))
                        }
                        Image(systemName: "waveform").font(.system(size: 62)).foregroundStyle(mint)
                    }.frame(height: 230)
                    Text(radio.channel.displayName).lineLimit(1).minimumScaleFactor(0.65).font(.system(size: 40, weight: .bold, design: .rounded))
                }
                Text(radio.podcast && radio.state == .live ? "Playing podcast" : radio.state.rawValue).foregroundStyle(radio.state == .live ? mint : .white.opacity(0.8))
                if !radio.podcast || radio.episode == nil { Spacer() }
                Button(action: radio.toggle) {
                    Label(radio.buttonTitle, systemImage: radio.active ? "pause.fill" : "play.fill")
                        .font(.headline).frame(maxWidth: .infinity).padding()
                        .background(mint, in: Capsule()).foregroundStyle(.black)
                }
            }
            .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(LinearGradient(colors: [Color(red: 0.04, green: 0.2, blue: 0.24), .black], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
            .preferredColorScheme(.dark)
            .onAppear { radio.startIfIdle() }
            .task(id: phase) {
                guard phase == .active else { return }
                while !Task.isCancelled {
                    _ = await PodcastCache.shared.refresh(force: true)
                    try? await Task.sleep(nanoseconds: 900_000_000_000)
                }
            }
        }
    }
}
