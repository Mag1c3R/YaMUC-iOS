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

    func signOut() {
        auth.signOut()
        account = nil
        yandexLikes = []
        likes = Set(localLikes.keys)
    }
}
