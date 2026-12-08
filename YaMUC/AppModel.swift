import Foundation
import Observation
import SwiftUI

@MainActor @Observable
final class AppModel {
    @ObservationIgnored let auth: Auth
    @ObservationIgnored let api: Api
    let restore = Restore()
    @ObservationIgnored let lyrics: LyricsRepo
    let store = AudioStore()
    let equalizer = Equalizer()
    let wave = Wave()
    let connectivity = Connectivity()
    let updates = Updates()
    @ObservationIgnored private(set) var player: Player!

    private(set) var account: Account?
    /// Yandex's likes plus the local ones.
    private(set) var likes: Set<String> = []
    @ObservationIgnored private var yandexLikes: Set<String> = []
    /// Likes of tracks Yandex removed or blocked: kept only in YaMUC with when they were liked (so they
    /// take their place among Yandex's likes by time), never sent to Yandex.
    private(set) var localLikes: [String: Date] = AppModel.loadLocalLikes() {
        didSet { UserDefaults.standard.set(localLikes.mapValues(\.timeIntervalSince1970), forKey: "localLikeTimes") }
    }

    private static func loadLocalLikes() -> [String: Date] {
        let d = UserDefaults.standard
        if let times = d.dictionary(forKey: "localLikeTimes") as? [String: Double] { return times.mapValues(Date.init(timeIntervalSince1970:)) }
        // Version 0.1.3 kept only the order, newest first.
        let now = Date().timeIntervalSince1970
        return Dictionary(uniqueKeysWithValues: (d.stringArray(forKey: "localLikes") ?? []).enumerated().map { ($1, Date(timeIntervalSince1970: now - Double($0))) })
    }
    private(set) var toast: String?
    /// Tracks played from search results, newest first: the Search tab shows them while nothing is typed.
    private(set) var searchHistory: [Track] = AppModel.loadSearchHistory() {
        didSet { if let data = try? JSONEncoder().encode(searchHistory) { UserDefaults.standard.set(data, forKey: "searchHistory") } }
    }
    var quality: Quality = Quality(rawValue: UserDefaults.standard.string(forKey: "streamQuality") ?? "") ?? .high {
        didSet { UserDefaults.standard.set(quality.rawValue, forKey: "streamQuality") }
    }
    var downloadQuality: Quality = Quality(rawValue: UserDefaults.standard.string(forKey: "downloadQuality") ?? "") ?? .high {
        didSet { UserDefaults.standard.set(downloadQuality.rawValue, forKey: "downloadQuality") }
    }
    var signedIn: Bool { auth.token != nil }

    init() {
        let auth = Auth()
        self.auth = auth
        api = Api(token: { auth.token })
        lyrics = LyricsRepo(api: api)
        // Without a token the saved account means nothing: the app is signed out.
        account = auth.token != nil ? auth.account : nil
        likes = Set(localLikes.keys)
        // URLCache keeps covers between launches.
        URLCache.shared = URLCache(memoryCapacity: 32 << 20, diskCapacity: 256 << 20)
        player = Player(app: self)
        store.app = self
        wave.app = self
        refreshAccount()
    }

    private static func loadSearchHistory() -> [Track] {
        guard let data = UserDefaults.standard.data(forKey: "searchHistory") else { return [] }
        return (try? JSONDecoder().decode([Track].self, from: data)) ?? []
    }

    func addToSearchHistory(_ t: Track) {
        var list = searchHistory.filter { $0.id != t.id }
        list.insert(t, at: 0)
        searchHistory = Array(list.prefix(50))
    }

    func removeFromSearchHistory(_ id: String) { searchHistory.removeAll { $0.id == id } }
    func clearSearchHistory() { searchHistory = [] }

    func show(_ message: String) {
        toast = message
        Task { try? await Task.sleep(nanoseconds: 3_500_000_000); if toast == message { toast = nil } }
    }

    func signedIn(token: String) {
        auth.save(token: token)
        refreshAccount()
    }

    func refreshAccount() {
        guard auth.token != nil else { return }
        Task {
            if let a = try? await api.account() { auth.account = a; account = a }
            await loadLikes()
        }
    }

    func loadLikes() async {
        guard let uid = account?.uid, let ids = try? await api.likedIds(uid) else { return }
        yandexLikes = Set(ids)
        likes = yandexLikes.union(localLikes.keys)
    }

    func setLiked(_ t: Track, _ liked: Bool) {
        // A track that is gone from Yandex is liked here only.
        if !t.available && (liked || !yandexLikes.contains(t.id)) {
            localLikes[t.id] = liked ? Date() : nil
            if liked { likes.insert(t.id) } else { likes.remove(t.id) }
            publishWidget()
            return
        }
        guard let uid = account?.uid else { show("Войдите через Яндекс ID"); return }
        localLikes[t.id] = nil
        if liked { likes.insert(t.id); yandexLikes.insert(t.id) } else { likes.remove(t.id); yandexLikes.remove(t.id) }
        publishWidget()
        Task {
            do { try await api.setLiked(uid, t.id, liked) }
            catch {
                if liked { likes.remove(t.id); yandexLikes.remove(t.id) } else { likes.insert(t.id); yandexLikes.insert(t.id) }
                publishWidget(); show("Не удалось: \(error.localizedDescription)") }
        }
    }

    // MARK: Home
    @ObservationIgnored private var likedCache: (key: String, tracks: [Track])?
    @ObservationIgnored private var releasesCache: (key: String, albums: [Album])?
    @ObservationIgnored private var landing: (fresh: [Album]?, playlists: [Playlist]?, chart: [Track]?, listening: [Album]?) = (nil, nil, nil, nil)

    /// «Новые релизы»: what Yandex shows as out this week.
    func freshReleases() async throws -> [Album] {
        if let v = landing.fresh { return v }
        let v = try await api.newReleases(); landing.fresh = v; return v
    }

    /// «Популярные плейлисты» by Yandex's editors.
    func popularPlaylists() async throws -> [Playlist] {
        if let v = landing.playlists { return v }
        let v = try await api.popularPlaylists(); landing.playlists = v; return v
    }

    /// «Чарт».
    func chart() async throws -> [Track] {
        if let v = landing.chart { return v }
        let v = restore.fixAll(try await api.chart()); landing.chart = v; return v
    }

    /// «Все слушают»: the albums the chart's tracks come from, the hottest first.
    func listening() async throws -> [Album] {
        if let v = landing.listening { return v }
        var seen = Set<String>()
        let ids = try await chart().compactMap(\.albumId).filter { seen.insert($0).inserted }.prefix(30)
        let v = try await api.albums(Array(ids)); landing.listening = v; return v
    }

    /// Yandex's likes and the local ones (tracks gone from Yandex), newest like first.
    func likedTracks() async throws -> [Track] {
        let key = "\(account?.uid ?? ""):\(likes.count)"
        if let c = likedCache, c.key == key { return c.tracks }
        let local = localLikes
        guard !local.isEmpty || account != nil else { throw ApiError(message: "Войдите через Яндекс ID") }
        var yandex: [(id: String, at: Date?)] = []
        if let uid = account?.uid { yandex = try await api.likedTracks(uid) }
        // A Yandex like without a time keeps its place after the dated ones.
        let all = yandex.filter { local[$0.id] == nil }.enumerated().map { ($1.id, $1.at ?? Date(timeIntervalSince1970: -Double($0))) }
            + local.map { ($0.key, $0.value) }
        let ids = all.sorted { $0.1 > $1.1 }.map(\.0)
        let tracks = restore.fixAll(try await api.tracks(ids))
        likedCache = (key, tracks)
        return tracks
    }

    @ObservationIgnored private var styleCache: (key: String, artists: [Artist])?
    @ObservationIgnored private var inStyle: [String: [Track]] = [:]

    /// The artists met most often among the latest likes, for «В стиле»: one chip each.
    func styleArtists() async throws -> [Artist] {
        let liked = try await likedTracks()
        let key = liked.prefix(400).map(\.id).joined(separator: ",").hashValue.description
        if let c = styleCache, c.key == key { return c.artists }
        var count: [String: Int] = [:]
        for t in liked.prefix(400) { for a in t.artists where isID(a.id) { count[a.id, default: 0] += 1 } }
        let top = count.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(10).map(\.key)
        let artists = try await api.artists(top)
        styleCache = (key, artists)
        return artists
    }

    /// «В стиле <artist>»: the popular tracks of the artists alike, one round over them and then a second, so the
    /// shelf goes from artist to artist; what the listener already likes is left out.
    func tracksInStyle(of artistId: String) async throws -> [Track] {
        if let v = inStyle[artistId] { return v }
        let alike = try await api.similarArtists(artistId).prefix(12).map(\.id)
        let api = api, liked = likes
        var byArtist: [String: [Track]] = [:]
        await withTaskGroup(of: (String, [Track]).self) { group in
            for id in alike {
                group.addTask {
                    // Their own tracks first (not the ones they only sing on), as Yandex ranks them.
                    let list = (try? await api.artistTracks(id, size: 10)) ?? []
                    let own = list.filter { $0.artists.first?.id == id && $0.playable && !liked.contains($0.id) }
                    return (id, Array(own.prefix(2)))
                }
            }
            for await (id, list) in group { byArtist[id] = list }
        }
        var out: [Track] = [], seen = Set<String>()
        for round in 0..<2 {
            for id in alike { if let t = byArtist[id], t.count > round, seen.insert(t[round].id).inserted { out.append(t[round]) } }
        }
        let v = restore.fixAll(out)
        inStyle[artistId] = v
        return v
    }

    /// What came out in the last half year from the artists the listener likes most, newest first.
    func newReleases() async throws -> [Album] {
        let liked = try await likedTracks()
        let key = liked.prefix(400).map(\.id).joined(separator: ",").hashValue.description
        if let c = releasesCache, c.key == key { return c.albums }
        // The artists met most often among the latest likes.
        var count: [String: Int] = [:]
        for t in liked.prefix(400) { for a in t.artists where isID(a.id) { count[a.id, default: 0] += 1 } }
        let artists = count.sorted { $0.value > $1.value }.prefix(40).map(\.key)
        let since = Date().addingTimeInterval(-183 * 86400)
        let api = api
        var found: [String: Album] = [:]
        await withTaskGroup(of: [Album].self) { group in
            for id in artists { group.addTask { (try? await api.artistReleases(id)) ?? [] } }
            for await list in group {
                for a in list where (a.released ?? .distantPast) >= since { found[a.id] = a }
            }
        }
        let albums = found.values.sorted { ($0.released ?? .distantPast) > ($1.released ?? .distantPast) }
        releasesCache = (key, albums)
        return albums
    }

    func signOut() {
        auth.signOut()
        account = nil
        yandexLikes = []
        likes = Set(localLikes.keys)
    }
}
