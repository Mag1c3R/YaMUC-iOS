import SwiftUI

enum Theme {
    static let accent = Color(red: 1, green: 0.839, blue: 0.039)
    static let background = Color(red: 0.055, green: 0.055, blue: 0.055)
    static let muted = Color(white: 0.6)
    static let card = Color(white: 0.11)
    static let placeholder = Color(white: 0.14)
}

/// A short tap of the Taptic Engine under a finger: light for the player's buttons, firmer for play and pause, a
/// tick when a choice is made. The generators are kept, so the tap comes without delay.
@MainActor enum Haptics {
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let medium = UIImpactFeedbackGenerator(style: .medium)
    private static let tick = UISelectionFeedbackGenerator()
    static func tap() { light.impactOccurred() }
    static func play() { medium.impactOccurred() }
    static func select() { tick.selectionChanged() }
}

enum Route: Hashable {
    case album(String), artist(String), artistTracks(String), playlist(String, String), likes, chart, releases, freshReleases, popularPlaylists, listening, base, settings, downloads, equalizer, quality(download: Bool), transition, whatsNew
}

private struct NavigateKey: EnvironmentKey { static let defaultValue: (Route) -> Void = { _ in } }
private struct LoginKey: EnvironmentKey { static let defaultValue: () -> Void = {} }
extension EnvironmentValues {
    /// Opens a screen in the current tab.
    var navigate: (Route) -> Void { get { self[NavigateKey.self] } set { self[NavigateKey.self] = newValue } }
    /// Opens Yandex ID sign-in.
    var openLogin: () -> Void { get { self[LoginKey.self] } set { self[LoginKey.self] = newValue } }
}

// MARK: Loading
enum Load<T> { case loading, failed(String), ready(T) }

/// Runs load whenever key changes and shows a spinner, an error with «Повторить», or the content.
/// What screens loaded, by a [Loader]'s cache name and key, for this run of the app.
/// Read and written only from views, on the main thread.
enum LoadCache { nonisolated(unsafe) static var values: [String: Any] = [:] }

/// Loads for [key] and shows the result. With [cache], what was loaded before shows at once (no spinner when
/// coming back to a tab) and is refreshed quietly behind it; an error then keeps what is shown.
struct Loader<T, Content: View>: View {
    let key: AnyHashable
    let cacheKey: String?
    let load: () async throws -> T
    @ViewBuilder let content: (T) -> Content
    @State private var state: Load<T>
    @State private var attempt = 0

    init(_ key: AnyHashable, cache: String? = nil, load: @escaping () async throws -> T, @ViewBuilder content: @escaping (T) -> Content) {
        self.key = key; self.load = load; self.content = content
        let ck = cache.map { "\($0)|\(key)" }
        cacheKey = ck
        _state = State(initialValue: ck.flatMap { LoadCache.values[$0] as? T }.map { .ready($0) } ?? .loading)
    }

    var body: some View {
        Group {
            switch state {
            case .loading: ProgressView().tint(Theme.accent).frame(maxWidth: .infinity, maxHeight: .infinity).padding(.top, 40)
            case .failed(let m): MessageView(icon: "icloud.slash", text: m, action: "Повторить") { attempt += 1 }
            case .ready(let v): content(v)
            }
        }
        .task(id: Pair(key, attempt)) {
            var shown = false
            if case .ready = state { shown = true }
            // A new key: what is cached for it, if anything, else a spinner.
            if let ck = cacheKey, let cached = LoadCache.values[ck] as? T { state = .ready(cached); shown = true }
            else if !shown || cacheKey == nil { state = .loading; shown = false }
            do {
                let v = try await load()
                if Task.isCancelled { return }
                if let ck = cacheKey { LoadCache.values[ck] = v }
                state = .ready(v)
            } catch {
                if !Task.isCancelled && !shown { state = .failed(error.localizedDescription) }
            }
        }
    }

    private struct Pair: Hashable { let a: AnyHashable; let b: Int; init(_ a: AnyHashable, _ b: Int) { self.a = a; self.b = b } }
}

struct MessageView: View {
    let icon: String
    let text: String
    var action: String?
    var onAction: () -> Void = {}
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 40)).foregroundStyle(Theme.muted)
            Text(text).multilineTextAlignment(.center).foregroundStyle(Theme.muted)
            if let action { Button(action, action: onAction).buttonStyle(.borderedProminent).tint(Theme.accent).foregroundStyle(.black) }
        }
        .padding(32).frame(maxWidth: .infinity)
    }
}

// MARK: Pieces
struct CoverView: View {
    let uri: String?
    var size: CGFloat
    var radius: CGFloat = 8
    var round = false
    var fallback = "music.note"
    var body: some View {
        CachedImage(url: coverURL(uri, size > 120 ? 600 : 200)) {
            ZStack { Theme.placeholder; Image(systemName: fallback).font(.system(size: size / 3)).foregroundStyle(Color(white: 0.35)) }
        }
        .frame(width: size, height: size)
        .clipShape(round ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: radius, style: .continuous)))
    }
}

/// Covers seen once stay in memory, so the same cover elsewhere (the player's flying cover, the mini
/// player, a list) is there at once instead of showing a placeholder while it loads again.
@MainActor
enum ImageMemory {
    static let cache: NSCache<NSURL, UIImage> = { let c = NSCache<NSURL, UIImage>(); c.totalCostLimit = 48 << 20; return c }()
    /// One download per address: the cover, the blurred backdrop and the flying cover ask for the same one at once.
    private static var loading: [URL: Task<UIImage?, Never>] = [:]
    static func image(_ url: URL) -> UIImage? { cache.object(forKey: url as NSURL) }
    static func load(_ url: URL) async -> UIImage? {
        if let i = image(url) { return i }
        if let t = loading[url] { return await t.value }
        let t = Task<UIImage?, Never> {
            guard let (data, _) = try? await URLSession.shared.data(from: url), let i = UIImage(data: data) else { return nil }
            cache.setObject(i, forKey: url as NSURL, cost: data.count)
            return i
        }
        loading[url] = t
        let i = await t.value
        loading[url] = nil
        return i
    }
}

struct CachedImage<Placeholder: View>: View {
    let url: URL?
    @ViewBuilder let placeholder: () -> Placeholder
    @State private var loaded: (URL, UIImage)?

    var body: some View {
        let ready = url.flatMap { u in loaded?.0 == u ? loaded?.1 : ImageMemory.image(u) }
        Group {
            if let ready { Image(uiImage: ready).resizable().scaledToFill() } else { placeholder() }
        }
        .task(id: url) {
            guard let url else { return }
            // A download that fails is tried again. A track that changes while the app is in the background starts
            // its cover's download there, and the system cuts it off; one try left the full player's cover a
            // placeholder for good, even once the same picture had come in for the backdrop behind it.
            var wait: UInt64 = 1
            while !Task.isCancelled {
                if let i = await ImageMemory.load(url) { loaded = (url, i); return }
                try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
                wait = min(wait * 2, 30)
            }
        }
    }
}

struct SectionTitle: View {
    let text: String
    var action: String?
    var onAction: () -> Void = {}
    var body: some View {
        HStack {
            Text(text).font(.title3.bold())
            Spacer()
            if let action { Button(action, action: onAction).foregroundStyle(Theme.accent) }
        }
        .padding(.horizontal, 16).padding(.top, 20).padding(.bottom, 6)
    }
}

struct Badge: View {
    let text: String
    var filled = false
    var body: some View {
        Text(text).font(.system(size: 9, weight: .bold)).padding(.horizontal, 3).padding(.vertical, 1)
            .foregroundStyle(filled ? .black : Theme.muted)
            .background(filled ? Theme.accent : Color(white: 0.25), in: RoundedRectangle(cornerRadius: 3))
    }
}

/// Little bars that move while the row's track plays.
struct PlayingBars: View {
    let playing: Bool
    var body: some View {
        TimelineView(.animation(minimumInterval: 0.12, paused: !playing)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(0..<3) { i in
                    RoundedRectangle(cornerRadius: 1).fill(Theme.accent)
                        .frame(width: 3, height: playing ? 4 + 10 * abs(sin(t * 5 + Double(i) * 1.7)) : 6)
                }
            }
            .frame(width: 16, height: 16, alignment: .bottom)
        }
    }
}

struct TrackRow: View {
    @Environment(AppModel.self) private var app
    @Environment(\.navigate) private var navigate
    let track: Track
    var number: Int?
    var showCover = true
    let onPlay: () -> Void

    var body: some View {
        let isCurrent = app.player.current?.id == track.id
        Button(action: onPlay) {
            HStack(spacing: 12) {
                if showCover {
                    ZStack {
                        CoverView(uri: track.coverUri, size: 48, radius: 6)
                        if isCurrent { Color.black.opacity(0.45).clipShape(RoundedRectangle(cornerRadius: 6)); PlayingBars(playing: app.player.playing) }
                    }.frame(width: 48, height: 48)
                } else {
                    ZStack {
                        if isCurrent { PlayingBars(playing: app.player.playing) }
                        else { Text(number.map(String.init) ?? "").foregroundStyle(Theme.muted).font(.subheadline.monospacedDigit()) }
                    }.frame(width: 28)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(track.fullTitle).lineLimit(1).foregroundStyle(isCurrent ? Theme.accent : track.playable ? .white : Theme.muted)
                    HStack(spacing: 4) {
                        if track.explicit { Badge(text: "E") }
                        if track.inBase { Badge(text: "UNC", filled: true) }
                        Text(track.artistLine).lineLimit(1).font(.subheadline).foregroundStyle(Theme.muted)
                    }
                }
                Spacer(minLength: 4)
                DownloadMark(id: track.id)
                Text(formatDuration(track.durationMs)).font(.caption.monospacedDigit()).foregroundStyle(Theme.muted)
                Menu { TrackMenu(track: track) } label: {
                    Image(systemName: "ellipsis").foregroundStyle(Theme.muted).frame(width: 30, height: 40).contentShape(Rectangle())
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 6)
            .contentShape(Rectangle())
            .opacity(track.playable ? 1 : 0.55)
        }
        .buttonStyle(PressStyle())
        .disabled(!track.playable)
        .contextMenu { TrackMenu(track: track) }
    }
}

extension Track {
    /// The track on Yandex Music's site.
    var shareURL: URL {
        URL(string: albumId.map { "https://music.yandex.ru/album/\($0)/track/\(id)" } ?? "https://music.yandex.ru/track/\(id)")!
    }
}

struct TrackMenu: View {
    @Environment(AppModel.self) private var app
    @Environment(\.navigate) private var navigate
    let track: Track
    var body: some View {
        let liked = app.likes.contains(track.id)
        if track.playable {
            Button { app.player.playNext(track) } label: { Label("Играть следующим", systemImage: "text.line.first.and.arrowtriangle.forward") }
            Button { app.player.addToQueue(track) } label: { Label("В конец очереди", systemImage: "text.append") }
        }
        if track.playable {
            if app.store.isDownloaded(track.id) {
                Button(role: .destructive) { app.store.remove(track.id) } label: { Label("Удалить из скачанных", systemImage: "trash") }
            } else if case .running = app.store.states[track.id] {
                Button { app.store.remove(track.id) } label: { Label("Отменить скачивание", systemImage: "xmark.circle") }
            } else if app.restore.inBase(track.id) || app.account?.hasPlus == true {
                Button { app.store.clearFailed(track.id); app.store.download(track) } label: { Label("Скачать", systemImage: "arrow.down.circle") }
            }
        }
        if app.wave.active && app.player.current?.id == track.id && app.account != nil {
            Button { app.player.dislike(track) } label: { Label("Не нравится", systemImage: "hand.thumbsdown") }
        }
        if app.account != nil {
            Button { app.setLiked(track, !liked) } label: { Label(liked ? "Убрать из «Мне нравится»" : "Мне нравится", systemImage: liked ? "heart.slash" : "heart") }
        }
        ShareLink(item: track.shareURL, subject: Text("\(track.artistLine) — \(track.fullTitle)"), message: Text("\(track.artistLine) — \(track.fullTitle)")) {
            Label("Поделиться", systemImage: "square.and.arrow.up")
        }
        if let a = track.albumId { Button { navigate(.album(a)) } label: { Label("К альбому", systemImage: "square.stack") } }
        ForEach(track.artists.filter { isID($0.id) }, id: \.id) { a in
            Button { navigate(.artist(a.id)) } label: { Label(a.name, systemImage: "person") }
        }
    }
}

struct Tile: View {
    let title: String
    let subtitle: String?
    let cover: String?
    var size: CGFloat = 140
    var round = false
    let onTap: () -> Void
    var body: some View {
        Button(action: onTap) {
            VStack(alignment: round ? .center : .leading, spacing: 6) {
                CoverView(uri: cover, size: size, radius: 10, round: round, fallback: round ? "person.fill" : "square.stack")
                Text(title).font(.subheadline.weight(.medium)).lineLimit(1).foregroundStyle(.white)
                if let s = subtitle, !s.isEmpty { Text(s).font(.caption).lineLimit(1).foregroundStyle(Theme.muted) }
            }
            .frame(width: size)
        }
        .buttonStyle(PressStyle())
    }
}

struct PressStyle: ButtonStyle {
    var scale: CGFloat = 0.97
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// «Слушать», shuffle for a list of tracks.
struct PlayButtons: View {
    @Environment(AppModel.self) private var app
    let tracks: [Track]
    var showDownload = true
    var body: some View {
        let any = tracks.contains(where: \.playable)
        HStack(spacing: 10) {
            Button { Haptics.play(); app.player.play(tracks, tracks.firstIndex(where: \.playable) ?? 0) } label: {
                Label("Слушать", systemImage: "play.fill").font(.headline).padding(.horizontal, 18).padding(.vertical, 10)
                    .background(Theme.accent, in: Capsule()).foregroundStyle(.black)
            }
            Button { Haptics.play(); let s = tracks.filter(\.playable).shuffled(); app.player.play(s, 0) } label: {
                Image(systemName: "shuffle").font(.headline).padding(10).background(Theme.card, in: Circle()).foregroundStyle(Theme.accent)
            }
            Spacer()
            if showDownload && (app.account?.hasPlus == true || tracks.contains { app.restore.inBase($0.id) }) {
                let playable = tracks.filter(\.playable)
                let done = !playable.isEmpty && playable.allSatisfy { app.store.isDownloaded($0.id) }
                Button { if !done { app.store.downloadAll(tracks) } } label: {
                    Image(systemName: done ? "arrow.down.circle.fill" : "arrow.down.circle").font(.title2).foregroundStyle(done ? Theme.accent : .white)
                }
                .accessibilityLabel(done ? "Всё скачано" : "Скачать все")
            }
        }
        .buttonStyle(PressStyle(scale: 0.93))
        .disabled(!any).opacity(any ? 1 : 0.5)
        .padding(.horizontal, 16).padding(.vertical, 12)
    }
}
