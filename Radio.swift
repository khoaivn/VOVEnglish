import SwiftUI
import AVFoundation
import MediaPlayer

struct Episode {
    let title: String
    let date: Date
    let url: URL

    var published: String {
        let format = DateFormatter()
        format.timeZone = TimeZone(identifier: "Asia/Ho_Chi_Minh")
        format.dateFormat = "dd/MM/yyyy • HH:mm"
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
        } else if inItem, name == "enclosure", let raw = attrs["url"], let url = URL(string: raw), url.scheme == "https" {
            audio = url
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

@MainActor
final class Radio: NSObject, ObservableObject {
    enum State: String {
        case idle = "Sẵn sàng"
        case loading = "Đang kết nối…"
        case live = "Đang phát trực tiếp"
        case paused = "Đã tạm dừng"
        case failed = "Không thể phát. Nhấn để thử lại."
    }

    @Published private(set) var state = State.idle
    var active: Bool { state == .loading || state == .live }
    private let player = AVPlayer()
    private let session = AVAudioSession.sharedInstance()
    enum Channel: String, CaseIterable {
        case english = "English 24/7"
        case podcast = "Podcast"
        case traffic = "VOV Giao thông"

        var station: String {
            if self == .podcast { return "BBC • Global News Podcast" }
            return self == .english ? "VOV5 • FM 104 MHz" : "Hà Nội • FM 91 MHz"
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
        if active { return "Tạm dừng" }
        if canResume { return "Nghe tiếp" }
        return podcast ? "Nghe bản tin mới nhất" : "Nghe trực tiếp"
    }
    var canResume: Bool { podcast && state == .paused && player.currentItem != nil }

    func reloadPodcast() {
        pause(.idle)
        play()
    }

    func select(_ choice: Channel) {
        guard choice != channel else { return }
        let resume = active
        pause(.idle)
        episode = nil
        interrupted = false
        channel = choice
        UserDefaults.standard.set(choice.rawValue, forKey: "channel")
        if resume {
            play()
        } else {
            state = .idle
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }
    }

    private var playback: NSKeyValueObservation?
    private var status: NSKeyValueObservation?
    private var interrupted = false

    override init() {
        super.init()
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

    private func play() {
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
            loading = Task { [weak self] in
                do {
                    let news = try await Episode.latest()
                    guard !Task.isCancelled else { return }
                    self?.episode = news
                    self?.start(news.url)
                } catch {
                    if !Task.isCancelled { self?.pause(.failed) }
                }
            }
        } else {
            start(channel.stream)
        }
    }

    private func start(_ url: URL) {
        let item = AVPlayerItem(url: url)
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
            MPMediaItemPropertyTitle: episode?.title ?? channel.rawValue,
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
    @StateObject private var radio = Radio()
    private let mint = Color(red: 0.45, green: 0.96, blue: 0.79)
    var body: some Scene {
        WindowGroup {
            VStack(spacing: 14) {
                Picker("Chọn kênh", selection: Binding(get: { radio.channel }, set: radio.select)) {
                    ForEach(Radio.Channel.allCases, id: \.self) { channel in
                        Text(channel.rawValue).tag(channel)
                    }
                }.pickerStyle(.segmented)
                Label(radio.channel.station, systemImage: radio.podcast ? "headphones" : "antenna.radiowaves.left.and.right")
                    .font(.headline.monospaced()).foregroundStyle(mint)
                Spacer()
                if radio.podcast {
                    Image(systemName: "mic.fill").font(.system(size: 46)).foregroundStyle(mint)
                    if let episode = radio.episode {
                        Text(episode.title).font(.title2.bold()).multilineTextAlignment(.center).minimumScaleFactor(0.7)
                        Text(episode.published).font(.subheadline).foregroundStyle(mint)
                    } else {
                        Text("Bản tin thế giới").font(.title2.bold())
                    }
                    if radio.episode != nil && radio.state != .idle {
                        Button(action: radio.reloadPodcast) {
                            Label("Phát bản tin mới nhất", systemImage: "arrow.clockwise")
                        }
                        .tint(mint).disabled(radio.state == .loading)
                    }
                } else {
                    ZStack {
                        ForEach(1...4, id: \.self) { i in
                            Circle().stroke(mint.opacity(0.55 - Double(i)*0.11))
                                .frame(width: CGFloat(70+i*40))
                        }
                        Image(systemName: "waveform").font(.system(size: 62)).foregroundStyle(mint)
                    }.frame(height: 230)
                    Text(radio.channel.rawValue).lineLimit(1).minimumScaleFactor(0.65).font(.system(size: 40, weight: .bold, design: .rounded))
                }
                Text(radio.podcast && radio.state == .live ? "Đang phát podcast" : radio.state.rawValue).foregroundStyle(radio.state == .live ? mint : .white.opacity(0.8))
                Spacer()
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
        }
    }
}
