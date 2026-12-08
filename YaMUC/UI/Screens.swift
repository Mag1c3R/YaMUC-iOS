import SwiftUI

struct RouteView: View {
    @Environment(AppModel.self) private var app
    let route: Route
    var body: some View {
        switch route {
        case .album(let id): AlbumScreen(id: id)
        case .artist(let id): ArtistScreen(id: id)
        case .artistTracks(let id): ArtistTracksScreen(id: id)
        case .playlist(let uid, let kind): PlaylistScreen(uid: uid, kind: kind)
        case .likes: LikesScreen()
        case .chart: ChartScreen()
        case .releases: ReleasesScreen()
        case .freshReleases: AlbumGridScreen(title: "Новые релизы", empty: "Новых релизов нет", cache: "fresh", key: "fresh", load: { try await app.freshReleases() })
        case .listening: AlbumGridScreen(title: "Все слушают", empty: "Список пуст", withDate: false, cache: "listening", key: "listening", load: { try await app.listening() })
        case .popularPlaylists: PopularPlaylistsScreen()
        case .base: BaseScreen()
        case .settings: SettingsScreen()
        case .downloads: DownloadsScreen()
        case .equalizer: EqualizerScreen()
        case .whatsNew: WhatsNewScreen()
        case .quality(let download): QualityScreen(download: download)
        case .transition: TransitionScreen()
        }
    }
}

private extension View {
    func screen(_ title: String = "") -> some View {
        self.background(Theme.background).navigationTitle(title).navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: Главная
struct HomeScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.navigate) private var navigate
    @Environment(\.openLogin) private var openLogin

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("YaMUC").font(.system(size: 30, weight: .black)).foregroundStyle(Theme.accent)
                        Text(app.account.map { "Привет, \($0.name.isEmpty ? $0.login : $0.name)" } ?? "Яндекс Музыка без цензуры").foregroundStyle(Theme.muted)
                    }
                    Spacer()
                    Button { navigate(.settings) } label: { Image(systemName: "gearshape.fill").font(.title2).foregroundStyle(.white) }
                }
                .padding(.horizontal, 16).padding(.top, 12)
                .padding(.bottom, 4)
                // As in Apple Music: each shelf shows a part, its title opens everything.
                if app.account == nil && app.localLikes.isEmpty { LoginCard().padding(.top, 12) }
                else {
                    ShelfTitle(text: "Мне нравится") { navigate(.likes) }
                    Loader("likes:\(app.account?.uid ?? ""):\(app.likes.count)", cache: "home", load: { try await app.likedTracks() }) { likes in
                        if likes.isEmpty { ShelfNote(text: "Отмечайте треки сердечком — они появятся здесь") }
                        else { TrackShelf(tracks: Array(likes.prefix(20))) { app.player.play(likes, $0) } }
                    }
                    .frame(minHeight: 120)
                }
                if app.account != nil {
                    ShelfTitle(text: "Новинки ваших артистов") { navigate(.releases) }
                    Loader("releases:\(app.account?.uid ?? ""):\(app.likes.count)", cache: "home", load: { try await app.newReleases() }) { albums in
                        if albums.isEmpty { ShelfNote(text: "За полгода у ваших артистов ничего не вышло") }
                        else { AlbumShelf(albums: Array(albums.prefix(12))) }
                    }
                    .frame(minHeight: 120)
                }
                // Tracks in the style of the artists the listener likes.
                if app.account != nil || !app.localLikes.isEmpty { InStyleSection() }
                ShelfTitle(text: "Чарт") { navigate(.chart) }
                Loader("chart", cache: "home", load: { try await app.chart() }) { chart in
                    TrackShelf(tracks: Array(chart.prefix(20)), numbered: true) { app.player.play(chart, $0) }
                }
                .frame(minHeight: 120)
                ShelfTitle(text: "Новые релизы") { navigate(.freshReleases) }
                Loader("fresh", cache: "home", load: { try await app.freshReleases() }) { albums in
                    AlbumShelf(albums: Array(albums.prefix(12)))
                }
                .frame(minHeight: 120)
                ShelfTitle(text: "Популярные плейлисты") { navigate(.popularPlaylists) }
                Loader("playlists", cache: "home", load: { try await app.popularPlaylists() }) { list in
                    PlaylistShelf(playlists: Array(list.prefix(12)))
                }
                .frame(minHeight: 120)
                ShelfTitle(text: "Все слушают") { navigate(.listening) }
                Loader("listening", cache: "home", load: { try await app.listening() }) { albums in
                    AlbumShelf(albums: Array(albums.prefix(12)), withDate: false)
                }
                .frame(minHeight: 120)
            }
            .padding(.bottom, 24)
        }
        .screen()
        .toolbar(.hidden, for: .navigationBar)
    }
}

/// «Title ›»: the whole title opens the full list.
private struct ShelfTitle: View {
    let text: String
    let onTap: () -> Void
    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 4) {
                Text(text).font(.title3.bold()).foregroundStyle(.white)
                Image(systemName: "chevron.right").font(.subheadline.weight(.bold)).foregroundStyle(Theme.muted)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .padding(.horizontal, 16).padding(.top, 24).padding(.bottom, 8)
        .accessibilityHint("Открыть всё")
    }
}

private struct ShelfNote: View {
    let text: String
    var body: some View {
        Text(text).font(.subheadline).foregroundStyle(Theme.muted).padding(.horizontal, 16).frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Tracks four to a column; the columns page sideways and the next one peeks in, as in Apple Music.
struct TrackShelf: View {
    @Environment(AppModel.self) private var app
    let tracks: [Track]
    var numbered = false
    let onPlay: (Int) -> Void
    var body: some View {
        let columns = stride(from: 0, to: tracks.count, by: 4).map { Array($0..<min($0 + 4, tracks.count)) }
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(columns, id: \.first) { column in
                    VStack(spacing: 0) {
                        ForEach(column, id: \.self) { i in
                            ShelfRow(track: tracks[i], number: numbered ? i + 1 : nil) { onPlay(i) }
                            if i != column.last { Divider().overlay(Color.white.opacity(0.06)).padding(.leading, numbered ? 82 : 58) }
                        }
                        Spacer(minLength: 0)
                    }
                    .containerRelativeFrame(.horizontal) { w, _ in w - 56 }
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
        .contentMargins(.horizontal, 16, for: .scrollContent)
    }
}

private struct ShelfRow: View {
    @Environment(AppModel.self) private var app
    let track: Track
    let number: Int?
    let onPlay: () -> Void
    var body: some View {
        let isCurrent = app.player.current?.id == track.id
        Button(action: onPlay) {
            HStack(spacing: 10) {
                if let number {
                    Text("\(number)").font(.subheadline.weight(.semibold).monospacedDigit()).foregroundStyle(Theme.muted).frame(width: 24)
                }
                ZStack {
                    CoverView(uri: track.coverUri, size: 48, radius: 6)
                    if isCurrent { Color.black.opacity(0.45).clipShape(RoundedRectangle(cornerRadius: 6)); PlayingBars(playing: app.player.playing) }
                }
                .frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 3) {
                    Text(track.fullTitle).font(.subheadline).lineLimit(1).foregroundStyle(isCurrent ? Theme.accent : .white)
                    HStack(spacing: 4) {
                        if track.explicit { Badge(text: "E") }
                        if track.inBase { Badge(text: "UNC", filled: true) }
                        Text(track.artistLine).lineLimit(1).font(.caption).foregroundStyle(Theme.muted)
                    }
                }
                Spacer(minLength: 0)
                Menu { TrackMenu(track: track) } label: {
                    Image(systemName: "ellipsis").foregroundStyle(Theme.muted).frame(width: 26, height: 40).contentShape(Rectangle())
                }
            }
            .padding(.vertical, 5)
            .contentShape(Rectangle())
            .opacity(track.playable ? 1 : 0.55)
        }
        .buttonStyle(PressStyle())
        .disabled(!track.playable)
        .contextMenu { TrackMenu(track: track) }
    }
}

/// «В стиле»: a chip for each of the artists the listener likes most (the title rides in front of them) and,
/// under the one picked, popular tracks of the artists alike.
private struct InStyleSection: View {
    @Environment(AppModel.self) private var app
    @State private var picked: String?
    var body: some View {
        Loader("style:\(app.account?.uid ?? ""):\(app.likes.count)", cache: "home", load: { try await app.styleArtists() }) { artists in
            if let first = artists.first {
                let sel = picked.flatMap { p in artists.first { $0.id == p } } ?? first
                VStack(alignment: .leading, spacing: 12) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            Text("В стиле").font(.title3.bold()).foregroundStyle(.white).padding(.trailing, 4)
                            ForEach(artists) { a in
                                StyleChip(artist: a, on: a.id == sel.id) { withAnimation(.snappy(duration: 0.25)) { picked = a.id } }
                            }
                        }
                    }
                    .contentMargins(.horizontal, 16, for: .scrollContent)
                    Loader("instyle:\(sel.id)", cache: "home", load: { try await app.tracksInStyle(of: sel.id) }) { tracks in
                        if tracks.isEmpty { ShelfNote(text: "Похожих исполнителей не нашлось") }
                        else { TrackTiles(tracks: tracks) }
                    }
                    .frame(minHeight: 196, alignment: .top)
                    .id(sel.id)
                    .transition(.opacity)
                }
                .padding(.top, 24)
            }
        }
    }
}

private struct StyleChip: View {
    let artist: Artist
    let on: Bool
    let onTap: () -> Void
    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 7) {
                CoverView(uri: artist.coverUri, size: 26, radius: 13, round: true, fallback: "person.fill")
                Text(artist.name).font(.subheadline.weight(on ? .semibold : .regular)).lineLimit(1)
                    .foregroundStyle(on ? .white : Theme.muted)
            }
            .padding(.leading, 4).padding(.trailing, 12).padding(.vertical, 4)
            .background(Capsule().fill(Color.white.opacity(on ? 0.16 : 0.06)))
        }
        .buttonStyle(PressStyle())
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Tracks as covers in a row: a tap plays the row from there.
private struct TrackTiles: View {
    @Environment(AppModel.self) private var app
    let tracks: [Track]
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(Array(tracks.enumerated()), id: \.element.id) { i, t in
                    Tile(title: t.fullTitle, subtitle: t.artistLine, cover: t.coverUri, size: 140) { app.player.play(tracks, i) }
                        .contextMenu { TrackMenu(track: t) }
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
        .contentMargins(.horizontal, 16, for: .scrollContent)
    }
}

/// Big album covers in a row.
private struct AlbumShelf: View {
    @Environment(\.navigate) private var navigate
    let albums: [Album]
    var withDate = true
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(albums) { a in
                    Tile(title: a.title, subtitle: withDate ? releaseLine(a) : a.artistLine, cover: a.coverUri, size: 160) { navigate(.album(a.id)) }
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
        .contentMargins(.horizontal, 16, for: .scrollContent)
    }
}

/// Big playlist covers in a row.
private struct PlaylistShelf: View {
    @Environment(\.navigate) private var navigate
    let playlists: [Playlist]
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(playlists) { p in Tile(title: p.title, subtitle: nil, cover: p.coverUri, size: 160) { navigate(.playlist(p.uid, p.kind)) } }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
        .contentMargins(.horizontal, 16, for: .scrollContent)
    }
}

private let releaseDay: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "ru_RU"); f.dateFormat = "d MMMM"; return f }()
func releaseLine(_ a: Album) -> String {
    [a.artistLine, a.released.map { releaseDay.string(from: $0) } ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
}

/// Everything new from the artists the listener likes.
struct ReleasesScreen: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        AlbumGridScreen(title: "Новинки ваших артистов", empty: "За полгода у ваших артистов ничего не вышло",
                        cache: "releases", key: "releases:\(app.account?.uid ?? ""):\(app.likes.count)", load: { try await app.newReleases() })
    }
}

/// Albums two to a row, with a title and a line under each.
struct AlbumGridScreen: View {
    @Environment(\.navigate) private var navigate
    let title: String
    let empty: String
    var withDate = true
    let cache: String
    let key: String
    let load: () async throws -> [Album]
    var body: some View {
        Loader(key, cache: cache, load: load) { albums in
            if albums.isEmpty { MessageView(icon: "sparkles", text: empty) }
            else {
                ScrollView {
                    LazyVGrid(columns: gridColumns, spacing: 18) {
                        ForEach(albums) { a in
                            GridCell(title: a.title, subtitle: withDate ? releaseLine(a) : a.artistLine, cover: a.coverUri) { navigate(.album(a.id)) }
                        }
                    }
                    .padding(16).padding(.bottom, 8)
                }
            }
        }
        .screen(title)
    }
}

/// «Популярные плейлисты», all of them.
struct PopularPlaylistsScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.navigate) private var navigate
    var body: some View {
        Loader("playlists", cache: "home", load: { try await app.popularPlaylists() }) { list in
            ScrollView {
                LazyVGrid(columns: gridColumns, spacing: 18) {
                    ForEach(list) { p in GridCell(title: p.title, subtitle: nil, cover: p.coverUri) { navigate(.playlist(p.uid, p.kind)) } }
                }
                .padding(16).padding(.bottom, 8)
            }
        }
        .screen("Популярные плейлисты")
    }
}

private let gridColumns = [GridItem(.flexible(), spacing: 12, alignment: .top), GridItem(.flexible(), spacing: 12, alignment: .top)]

private struct GridCell: View {
    let title: String
    let subtitle: String?
    let cover: String?
    let onTap: () -> Void
    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 6) {
                CachedCover(uri: cover)
                Text(title).font(.subheadline.weight(.medium)).lineLimit(1).foregroundStyle(.white)
                if let subtitle, !subtitle.isEmpty { Text(subtitle).font(.caption).lineLimit(1).foregroundStyle(Theme.muted) }
            }
        }
        .buttonStyle(PressStyle())
    }
}

/// A square cover as wide as its column.
private struct CachedCover: View {
    let uri: String?
    var body: some View {
        Color.clear.aspectRatio(1, contentMode: .fit)
            .overlay { GeometryReader { g in CoverView(uri: uri, size: g.size.width, radius: 10) } }
    }
}

struct LoginCard: View {
    @Environment(\.openLogin) private var openLogin
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Войдите через Яндекс ID").font(.headline)
            Text("Без входа треки Яндекса играют 30 секунд. С подпиской Плюс — целиком. Восстановленные треки играют целиком всегда.")
                .font(.footnote).foregroundStyle(Theme.muted)
            Button("Войти", action: openLogin).buttonStyle(.borderedProminent).tint(Theme.accent).foregroundStyle(.black).padding(.top, 4)
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(LinearGradient(colors: [Color(red: 0.16, green: 0.145, blue: 0.06), Color(white: 0.1)], startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 16)
    }
}

// MARK: Поиск
struct SearchScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.navigate) private var navigate
    @State private var query = ""
    @State private var debounced = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted)
                TextField("Трек, альбом, исполнитель", text: $query).textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.search)
                if !query.isEmpty { Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.muted) } }
            }
            .padding(12).background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(16)
            if debounced.isEmpty {
                if app.searchHistory.isEmpty {
                    MessageView(icon: "magnifyingglass", text: "Найдите что угодно — в том числе треки, которые Яндекс убрал из поиска")
                    Spacer()
                } else {
                    history
                }
            } else {
                Loader(debounced, load: { try await search(debounced) }) { r in results(r) }
            }
        }
        .screen()
        .toolbar(.hidden, for: .navigationBar)
        .task(id: query) {
            try? await Task.sleep(nanoseconds: 350_000_000)
            if !Task.isCancelled { debounced = String(query.trimmingCharacters(in: .whitespaces).prefix(160)) }
        }
    }

    /// Tracks played from earlier searches.
    private var history: some View {
        let list = app.searchHistory
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                SectionTitle(text: "История поиска", action: "Очистить") { withAnimation { app.clearSearchHistory() } }
                ForEach(Array(list.enumerated()), id: \.element.id) { i, t in
                    TrackRow(track: t) { app.player.play(list, i) }
                        .contextMenu {
                            Button(role: .destructive) { withAnimation { app.removeFromSearchHistory(t.id) } } label: { Label("Убрать из истории", systemImage: "xmark") }
                        }
                }
            }
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.immediately)
    }

    /// Yandex's results plus tracks of the mod's base that Yandex left out (they go first).
    private func search(_ q: String) async throws -> SearchResult {
        var r = try await app.api.search(q)
        let tracks = app.restore.fixAll(r.tracks)
        let extra = await app.restore.extraSearchTracks(q, present: Set(tracks.map(\.id)), api: app.api)
        r.tracks = extra + tracks
        return r
    }

    @ViewBuilder private func results(_ r: SearchResult) -> some View {
        if r.isEmpty { MessageView(icon: "magnifyingglass", text: "Ничего не найдено"); Spacer() }
        else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !r.artists.isEmpty {
                        SectionTitle(text: "Исполнители")
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 12) { ForEach(r.artists) { a in Tile(title: a.name, subtitle: nil, cover: a.coverUri, size: 110, round: true) { navigate(.artist(a.id)) } } }
                                .padding(.horizontal, 16)
                        }
                    }
                    if !r.tracks.isEmpty {
                        SectionTitle(text: "Треки")
                        ForEach(Array(r.tracks.enumerated()), id: \.offset) { i, t in TrackRow(track: t) { app.player.play(r.tracks, i); if t.playable { app.addToSearchHistory(t) } } }
                    }
                    if !r.albums.isEmpty {
                        SectionTitle(text: "Альбомы")
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 12) {
                                ForEach(r.albums) { a in
                                    Tile(title: a.title, subtitle: [a.artistLine, a.year.map(String.init) ?? ""].filter { !$0.isEmpty }.joined(separator: " · "), cover: a.coverUri) { navigate(.album(a.id)) }
                                }
                            }.padding(.horizontal, 16)
                        }
                    }
                    if !r.playlists.isEmpty {
                        SectionTitle(text: "Плейлисты")
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 12) { ForEach(r.playlists) { p in Tile(title: p.title, subtitle: p.owner, cover: p.coverUri) { navigate(.playlist(p.uid, p.kind)) } } }
                                .padding(.horizontal, 16)
                        }
                    }
                }
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.immediately)
        }
    }
}

// MARK: Альбом, артист, плейлист
private struct BigHeader: View {
    let cover: String?
    let title: String
    let subtitle: String
    var round = false
    var onSubtitle: (() -> Void)?
    @State private var shown = false
    var body: some View {
        VStack(spacing: 6) {
            CoverView(uri: cover, size: 220, radius: 12, round: round, fallback: round ? "person.fill" : "square.stack")
                .shadow(color: .black.opacity(0.5), radius: 20, y: 10)
                .scaleEffect(shown ? 1 : 0.85)
                .onAppear { withAnimation(.spring(response: 0.45, dampingFraction: 0.6)) { shown = true } }
                .padding(.bottom, 8)
            Text(title).font(.title2.bold()).multilineTextAlignment(.center).lineLimit(2)
            if !subtitle.isEmpty {
                if let onSubtitle { Button(subtitle, action: onSubtitle).foregroundStyle(Theme.accent).lineLimit(1) }
                else { Text(subtitle).foregroundStyle(Theme.muted).lineLimit(1) }
            }
        }
        .padding(.horizontal, 24).padding(.top, 8).frame(maxWidth: .infinity)
    }
}

struct AlbumScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.navigate) private var navigate
    let id: String
    var body: some View {
        Loader(id, cache: "album", load: { await app.restore.fillAlbum(try await app.api.album(id), api: app.api) }) { album in
            let tracks = album.tracks
            ScrollView {
                LazyVStack(spacing: 0) {
                    BigHeader(cover: album.coverUri, title: album.title,
                              subtitle: [album.artistLine, album.year.map(String.init) ?? ""].filter { !$0.isEmpty }.joined(separator: " · "),
                              onSubtitle: album.artists.first.map { a in { navigate(.artist(a.id)) } })
                    PlayButtons(tracks: tracks)
                    ForEach(Array(tracks.enumerated()), id: \.offset) { i, t in TrackRow(track: t, number: i + 1, showCover: false) { app.player.play(tracks, i) } }
                }
                .padding(.bottom, 24)
            }
        }
        .screen()
    }
}

struct ArtistScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.navigate) private var navigate
    let id: String
    var body: some View {
        Loader(id, cache: "artist", load: {
            var page = try await app.api.artist(id)
            page.popular = await app.restore.fillArtist(id, page.popular, api: app.api)
            return page
        }) { page in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    BigHeader(cover: page.artist.coverUri, title: page.artist.name, subtitle: "", round: true)
                    PlayButtons(tracks: page.popular)
                    SectionTitle(text: "Популярные треки", action: "Все") { navigate(.artistTracks(id)) }
                    ForEach(Array(page.popular.enumerated()), id: \.offset) { i, t in TrackRow(track: t) { app.player.play(page.popular, i) } }
                    if !page.albums.isEmpty {
                        SectionTitle(text: "Альбомы")
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 12) { ForEach(page.albums) { a in Tile(title: a.title, subtitle: a.year.map(String.init), cover: a.coverUri) { navigate(.album(a.id)) } } }
                                .padding(.horizontal, 16)
                        }
                    }
                }
                .padding(.bottom, 24)
            }
        }
        .screen()
    }
}

struct ArtistTracksScreen: View {
    @Environment(AppModel.self) private var app
    let id: String
    var body: some View {
        TrackListScreen(title: "Все треки", key: id) { await app.restore.fillArtist(id, try await app.api.artistTracks(id), api: app.api) }
    }
}

struct PlaylistScreen: View {
    @Environment(AppModel.self) private var app
    let uid: String
    let kind: String
    var body: some View {
        Loader(uid + ":" + kind, cache: "playlist", load: { let (p, t) = try await app.api.playlist(uid, kind); return (p, app.restore.fixAll(t)) }) { (data: (Playlist, [Track])) in
            let (p, tracks) = data
            ScrollView {
                LazyVStack(spacing: 0) {
                    BigHeader(cover: p.coverUri, title: p.title, subtitle: p.owner ?? "")
                    PlayButtons(tracks: tracks)
                    ForEach(Array(tracks.enumerated()), id: \.offset) { i, t in TrackRow(track: t) { app.player.play(tracks, i) } }
                }
                .padding(.bottom, 24)
            }
        }
        .screen()
    }
}

struct TrackListScreen: View {
    @Environment(AppModel.self) private var app
    let title: String
    let key: AnyHashable
    var empty = "Здесь пока пусто"
    let load: () async throws -> [Track]
    var body: some View {
        Loader(key, load: load) { tracks in
            if tracks.isEmpty { MessageView(icon: "music.note.list", text: empty) }
            else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        PlayButtons(tracks: tracks)
                        ForEach(Array(tracks.enumerated()), id: \.offset) { i, t in TrackRow(track: t) { app.player.play(tracks, i) } }
                    }
                    .padding(.bottom, 24)
                }
            }
        }
        .screen(title)
    }
}

// MARK: Коллекция
struct CollectionScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.navigate) private var navigate
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Коллекция").font(.largeTitle.bold())
                    Spacer()
                    Button { navigate(.settings) } label: { Image(systemName: "gearshape.fill").font(.title2).foregroundStyle(.white) }
                }
                .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 8)
                if app.account == nil { LoginCard().padding(.bottom, 8) }
                else { EntryRow(icon: "heart.fill", title: "Мне нравится", subtitle: tracksWord(app.likes.count)) { navigate(.likes) } }
                EntryRow(icon: "arrow.down.circle.fill", title: "Скачанные",
                         subtitle: app.store.downloads.isEmpty ? "Треки без интернета" : "\(tracksWord(app.store.downloads.count)) · играют без интернета") { navigate(.downloads) }
                EntryRow(icon: "arrow.counterclockwise.circle.fill", title: "База мода", subtitle: "Треки, которые Яндекс заблокировал") { navigate(.base) }
                if let uid = app.account?.uid {
                    SectionTitle(text: "Плейлисты")
                    Loader(uid, cache: "my-playlists", load: { try await app.api.playlists(uid) }) { list in
                        LazyVStack(spacing: 0) {
                            ForEach(list) { p in
                                Button { navigate(.playlist(p.uid, p.kind)) } label: {
                                    HStack(spacing: 12) {
                                        CoverView(uri: p.coverUri, size: 56, fallback: "music.note.list")
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(p.title).foregroundStyle(.white).lineLimit(1)
                                            Text(tracksWord(p.trackCount)).font(.footnote).foregroundStyle(Theme.muted)
                                        }
                                        Spacer()
                                    }
                                    .padding(.horizontal, 16).padding(.vertical, 6).contentShape(Rectangle())
                                }
                                .buttonStyle(PressStyle())
                            }
                        }
                    }
                }
            }
            .padding(.bottom, 24)
        }
        .screen()
        .toolbar(.hidden, for: .navigationBar)
    }
}

private struct EntryRow: View {
    let icon: String
    let title: String
    let subtitle: String
    let onTap: () -> Void
    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.title3).foregroundStyle(Theme.accent)
                    .frame(width: 56, height: 56).background(Theme.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body.weight(.medium)).foregroundStyle(.white)
                    Text(subtitle).font(.footnote).foregroundStyle(Theme.muted).lineLimit(1)
                }
                Spacer()
            }
            .padding(.horizontal, 16).padding(.vertical, 6).contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
    }
}

struct LikesScreen: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        TrackListScreen(title: "Мне нравится", key: "\(app.account?.uid ?? ""):\(app.likes.count)") { try await app.likedTracks() }
    }
}

struct ChartScreen: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        Loader("chart", cache: "home", load: { try await app.chart() }) { chart in
            ScrollView {
                LazyVStack(spacing: 0) {
                    PlayButtons(tracks: chart)
                    ForEach(Array(chart.enumerated()), id: \.offset) { i, t in TrackRow(track: t, number: i + 1, showCover: true) { app.player.play(chart, i) } }
                }
                .padding(.bottom, 24)
            }
        }
        .screen("Чарт")
    }
}

/// The mod's base: tracks Yandex blocked, playable here in full.
struct BaseScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.navigate) private var navigate
    @State private var query = ""
    @State private var debounced = ""
    var body: some View {
        let mod = app.restore.state
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted)
                TextField("Трек, артист или ID", text: $query).textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            .padding(12).background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous)).padding(16)
            if !mod.enabled {
                MessageView(icon: "arrow.counterclockwise.circle", text: mod.loaded ? "Антицензура выключена" : "Загрузка базы…", action: mod.loaded ? "Настройки" : nil) { navigate(.settings) }
                Spacer()
            } else if debounced.isEmpty {
                MessageView(icon: "arrow.counterclockwise.circle", text: "В базе \(tracksWord(mod.count)), которые Яндекс заблокировал. Найдите нужный по названию или артисту.")
                Spacer()
            } else {
                Loader("\(debounced):\(mod.count)", load: { await app.restore.hitsAsTracks(await app.restore.search(debounced), api: app.api) }) { tracks in
                    if tracks.isEmpty { MessageView(icon: "magnifyingglass", text: "Ничего не найдено"); Spacer() }
                    else {
                        ScrollView {
                            LazyVStack(spacing: 0) { ForEach(Array(tracks.enumerated()), id: \.offset) { i, t in TrackRow(track: t) { app.player.play(tracks, i) } } }
                                .padding(.bottom, 24)
                        }
                        .scrollDismissesKeyboard(.immediately)
                    }
                }
            }
        }
        .screen("База мода")
        .task(id: query) {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if !Task.isCancelled { debounced = query.trimmingCharacters(in: .whitespaces) }
        }
    }
}
