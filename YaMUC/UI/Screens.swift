import SwiftUI

struct RouteView: View {
    let route: Route
    var body: some View {
        switch route {
        case .album(let id): AlbumScreen(id: id)
        case .artist(let id): ArtistScreen(id: id)
        case .artistTracks(let id): ArtistTracksScreen(id: id)
        case .playlist(let uid, let kind): PlaylistScreen(uid: uid, kind: kind)
        case .likes: LikesScreen()
        case .base: BaseScreen()
        case .settings: SettingsScreen()
        case .downloads: DownloadsScreen()
        case .equalizer: EqualizerScreen()
        case .quality(let download): QualityScreen(download: download)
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
                HStack(spacing: 8) {
                    QuickTile(title: "Мне нравится", icon: "heart.fill") { if app.account != nil { navigate(.likes) } else { openLogin() } }
                    QuickTile(title: "Скачанные", icon: "arrow.down.circle.fill") { navigate(.downloads) }
                    QuickTile(title: "База мода", icon: "arrow.counterclockwise.circle.fill") { navigate(.base) }
                }
                .padding(.horizontal, 12).padding(.vertical, 16)
                if app.account == nil { LoginCard() } else { WaveCard() }
                SectionTitle(text: "Чарт")
                Loader("chart", load: { app.restore.fixAll(try await app.api.chart()) }) { chart in
                    LazyVStack(spacing: 0) {
                        ForEach(Array(chart.prefix(50).enumerated()), id: \.element.id) { i, t in
                            TrackRow(track: t, number: i + 1) { app.player.play(chart, i) }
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

private struct QuickTile: View {
    let title: String
    let icon: String
    let onTap: () -> Void
    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: icon).foregroundStyle(Theme.accent).font(.title3)
                Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(14)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(PressStyle(scale: 0.93))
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
        Loader(id, load: { await app.restore.fillAlbum(try await app.api.album(id), api: app.api) }) { album in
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
        Loader(id, load: {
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
        Loader(uid + ":" + kind, load: { let (p, t) = try await app.api.playlist(uid, kind); return (p, app.restore.fixAll(t)) }) { (data: (Playlist, [Track])) in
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
                    Loader(uid, load: { try await app.api.playlists(uid) }) { list in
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
        TrackListScreen(title: "Мне нравится", key: "\(app.account?.uid ?? ""):\(app.likes.count)") {
            // Yandex's likes and the local ones (tracks gone from Yandex), newest like first.
            let local = app.localLikes
            guard !local.isEmpty || app.account != nil else { throw ApiError(message: "Войдите через Яндекс ID") }
            var yandex: [(id: String, at: Date?)] = []
            if let uid = app.account?.uid { yandex = try await app.api.likedTracks(uid) }
            // A Yandex like without a time keeps its place after the dated ones.
            let all = yandex.filter { local[$0.id] == nil }.enumerated().map { ($1.id, $1.at ?? Date(timeIntervalSince1970: -Double($0))) }
                + local.map { ($0.key, $0.value) }
            let ids = all.sorted { $0.1 > $1.1 }.map(\.0)
            return app.restore.fixAll(try await app.api.tracks(ids))
        }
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
