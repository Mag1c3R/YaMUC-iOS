import Foundation
import Observation

/// What the settings screen shows about the mod.
struct ModState: Equatable {
    var loaded = false
    var enabled = false
    var externalAllowed = false
    var count = 0
    var error = ""
}

/// A base track that played in Yandex's version because the base did not give its audio.
struct BaseFailure: Equatable { let trackId: String; let title: String; let reason: String }

/// The mod inside the client, the same rules as restore.js on the web and desktop
/// (approach and data format: FckCensor by Hazzz895, MIT):
///  - tracks of the base are playable and not grey, masked titles («так по***») get the original;
///  - tracks cut out of albums and artist pages are put back in place;
///  - search also finds tracks Yandex removed from its results;
///  - audio of blocked tracks comes from the base.
@MainActor @Observable
final class Restore {
    @ObservationIgnored let host = ServiceHost()
    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private let idsFile: URL

    private(set) var state = ModState()
    private(set) var failure: BaseFailure?

    @ObservationIgnored private var ids: Set<String> = []
    @ObservationIgnored private var titles: [String: String] = [:]
    @ObservationIgnored private var names: [String: String] = [:]
    @ObservationIgnored private var covers: [String: String] = [:]
    @ObservationIgnored private var durations: [String: Int64] = [:]
    @ObservationIgnored private var albumVolumes: [String: [[String]]] = [:]
    @ObservationIgnored private var artistInsertions: [String: [(String, Int)]] = [:]
    /// Where the base keeps each track's audio; kept on disk so a track plays even when the service sleeps in the background.
    @ObservationIgnored private var sourceCache: [String: [String]]

    private static let cover = try! NSRegularExpression(pattern: "^avatars\\.yandex\\.net/get-music-content/[0-9]{1,12}/[A-Za-z0-9._-]{1,120}/%%$")

    init() {
        idsFile = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("base-ids.txt")
        sourceCache = (UserDefaults.standard.dictionary(forKey: "baseSources") as? [String: [String]]) ?? [:]
        // Without this, a track played before the catalogue loads is not known as a base track
        // and silently plays Yandex's possibly censored version.
        if let s = try? String(contentsOf: idsFile, encoding: .utf8) { ids = Set(s.split(separator: "\n").map(String.init).filter(isID)) }
        host.onChanged = { [weak self] in self?.refresh() }
        refresh()
        // The service keeps its saved base for 6 hours; a fresh app start checks GitHub anyway, in the
        // background after the saved copy is shown, but not again when reopened within 15 minutes.
        let now = Date().timeIntervalSince1970
        if now - defaults.double(forKey: "baseCheckedAt") > 15 * 60 {
            defaults.set(now, forKey: "baseCheckedAt")
            refresh(force: true)
        }
    }

    var enabled: Bool { state.loaded && state.error.isEmpty ? state.enabled : (defaults.object(forKey: "modEnabled") as? Bool ?? true) }

    func inBase(_ id: String) -> Bool { enabled && ids.contains(id) }

    func randomBaseIds(_ n: Int, excluding: Set<String>) -> [String] {
        enabled ? Array(ids.subtracting(excluding).shuffled().prefix(n)) : []
    }

    func reportFailure(_ id: String, _ title: String, _ reason: String) { failure = BaseFailure(trackId: id, title: title, reason: reason) }
    func reportSuccess(_ id: String) { if failure != nil { failure = nil } }

    /// Waits (briefly) for the catalogue, so a track played right after launch still gets the base's audio.
    func ready(timeout: Double = 8) async {
        let end = Date().addingTimeInterval(timeout)
        while !state.loaded && Date() < end { try? await Task.sleep(nanoseconds: 100_000_000) }
    }

    func refresh(force: Bool = false) {
        Task {
            let r = try? await host.message(["type": force ? "refresh" : "catalog"])
            guard let r, r.bool("ok") else {
                state.loaded = true
                state.error = (r?.string("error")).flatMap { $0.isEmpty ? nil : $0 } ?? "Служба мода не ответила"
                return
            }
            parse(r)
            let on = r.bool("enabled")
            defaults.set(on, forKey: "modEnabled")
            if on && !ids.isEmpty { try? ids.joined(separator: "\n").write(to: idsFile, atomically: true, encoding: .utf8) }
            state = ModState(loaded: true, enabled: on, externalAllowed: r.bool("externalAllowed"), count: r.int("count"), error: r.string("error"))
        }
    }

    private func parse(_ r: JSON) {
        let on = r.bool("enabled")
        let fresh = Set(((r["ids"] as? [Any]) ?? []).compactMap { ($0 as? String) ?? ($0 as? NSNumber)?.stringValue }.filter(isID))
        ids = !on ? [] : (fresh.isEmpty ? ids : fresh)
        let m = r.obj("meta") ?? [:]
        let tracks = m.obj("tracks") ?? [:]
        var t: [String: String] = [:], c: [String: String] = [:]
        for (k, v) in tracks {
            guard let o = v as? JSON else { continue }
            if let title = o.str("title"), !title.isEmpty { t[k] = title }
            // Yandex gives a hidden track no cover; the base has its album's.
            if let cu = o.str("coverUri"), Restore.cover.firstMatch(in: cu, range: NSRange(cu.startIndex..., in: cu)) != nil { c[k] = cu }
        }
        titles = t; covers = c
        names = (m.obj("names") ?? [:]).compactMapValues { $0 as? String }
        durations = (m.obj("durations") ?? [:]).compactMapValues { ($0 as? NSNumber)?.int64Value }
        albumVolumes = (m.obj("albums") ?? [:]).compactMapValues { v in
            ((v as? JSON)?["volumes"] as? [Any])?.map { (($0 as? [Any]) ?? []).compactMap { ($0 as? String) ?? ($0 as? NSNumber)?.stringValue } }
        }
        artistInsertions = (m.obj("artistsInsertions") ?? [:]).compactMapValues { v in
            (v as? JSON)?.objects("tracks").compactMap { o in o.id("releaseId").map { ($0, (o["index"] as? NSNumber)?.intValue ?? -1) } }
        }
    }

    // MARK: Settings
    func setEnabled(_ on: Bool) async { _ = try? await host.message(["type": "toggle", "enabled": on]); refresh() }
    func setExternalAllowed(_ on: Bool) async { _ = try? await host.request("set", ["allowExternalSources": on]); refresh() }

    // MARK: Tracks
    /// «так по***» fits «так похуй»: every masked run stands for a few non-space characters.
    private func fitsMask(_ masked: String, _ original: String) -> Bool {
        guard masked.contains("*"), !original.isEmpty, !original.contains("*") else { return false }
        var pattern = "^"
        var stars = 0
        for ch in masked {
            if ch == "*" { stars += 1; continue }
            if stars > 0 { pattern += "\\S{1,\(stars + 3)}"; stars = 0 }
            pattern += NSRegularExpression.escapedPattern(for: String(ch))
        }
        if stars > 0 { pattern += "\\S{1,\(stars + 3)}" }
        pattern += "$"
        return original.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    func fix(_ t: Track) -> Track {
        guard enabled else { return t }
        var out = t
        out.title = titles[t.id] ?? names[t.id].flatMap { fitsMask(t.title, $0) ? $0 : nil } ?? t.title
        out.inBase = ids.contains(t.id)
        if t.durationMs <= 0 { out.durationMs = durations[t.id] ?? 0 }
        out.coverUri = t.coverUri ?? covers[t.id]
        return out
    }

    func fixAll(_ list: [Track]) -> [Track] { list.map(fix) }

    /// Puts tracks cut out of the album back where they were in the original order.
    func fillAlbum(_ album: Album, api: Api) async -> Album {
        var fixed = album
        fixed.volumes = album.volumes.map(fixAll)
        guard enabled, let order = albumVolumes[album.id] else { return fixed }
        let present = Set(fixed.tracks.map(\.id))
        let missing = order.flatMap { $0 }.filter { ids.contains($0) && !present.contains($0) }
        guard !missing.isEmpty else { return fixed }
        let loaded = Dictionary(((try? await api.tracks(missing)) ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var volumes = fixed.volumes
        for (vi, vol) in order.enumerated() {
            while volumes.count <= vi { volumes.append([]) }
            for (ii, tid) in vol.enumerated() {
                guard var t = loaded[tid], !volumes[vi].contains(where: { $0.id == tid }) else { continue }
                var at = 0
                for j in stride(from: ii - 1, through: 0, by: -1) {
                    if let k = volumes[vi].firstIndex(where: { $0.id == vol[j] }) { at = k + 1; break }
                }
                t.albumId = t.albumId ?? album.id
                t.coverUri = t.coverUri ?? album.coverUri
                volumes[vi].insert(fix(t), at: at)
            }
        }
        fixed.volumes = volumes
        fixed.trackCount = volumes.reduce(0) { $0 + $1.count }
        return fixed
    }

    /// Tracks cut out of an artist's track list, at their original positions.
    func fillArtist(_ artistId: String, _ list: [Track], api: Api) async -> [Track] {
        let fixed = fixAll(list)
        guard enabled, let wanted = artistInsertions[artistId]?.filter({ w in ids.contains(w.0) && !fixed.contains { $0.id == w.0 } }), !wanted.isEmpty else { return fixed }
        let loaded = Dictionary(((try? await api.tracks(wanted.map(\.0))) ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out = fixed
        for (id, index) in wanted {
            guard let t = loaded[id] else { continue }
            out.insert(fix(t), at: (0...out.count).contains(index) ? index : out.count)
        }
        return out
    }

    struct BaseHit { let id: String; let title: String; let artists: String; let durationMs: Int64; let synthetic: Bool }

    /// The base's search (every word must match the title or the artist).
    func search(_ query: String) async -> [BaseHit] {
        guard enabled, let r = try? await host.message(["type": "search", "query": String(query.prefix(160))]) else { return [] }
        return r.objects("results").compactMap { o in
            o.id().map { BaseHit(id: $0, title: o.string("title"), artists: o.string("artists"), durationMs: o.int64("durationMs"), synthetic: o.bool("synthetic")) }
        }
    }

    /// Base hits as tracks: real Yandex data where Yandex has the track, the base's own otherwise.
    func hitsAsTracks(_ hits: [BaseHit], api: Api) async -> [Track] {
        let real = Dictionary(((try? await api.tracks(hits.filter { !$0.synthetic }.map(\.id))) ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return hits.map { h in
            real[h.id].map(fix) ?? Track(id: h.id, albumId: nil, title: h.title.isEmpty ? "Трек \(h.id)" : h.title, version: nil,
                                         artists: h.artists.components(separatedBy: ", ").filter { !$0.isEmpty }.map { ArtistRef(id: "", name: $0) },
                                         coverUri: covers[h.id], durationMs: h.durationMs, available: false, inBase: true)
        }
    }

    /// Site search + base: tracks Yandex left out of its results go first.
    func extraSearchTracks(_ query: String, present: Set<String>, api: Api, limit: Int = 5) async -> [Track] {
        guard enabled, query.filter({ $0.isLetter || $0.isNumber }).count >= 2 else { return [] }
        let hits = await search(query).filter { ids.contains($0.id) && !present.contains($0.id) && !$0.synthetic }.prefix(limit)
        guard !hits.isEmpty else { return [] }
        return ((try? await api.tracks(hits.map(\.id))) ?? []).map(fix)
    }

    /// Where the base keeps the audio of id: checked URLs, own source first.
    func sources(_ id: String) async throws -> [URL] {
        if let c = sourceCache[id] { return c.compactMap(URL.init(string:)) }
        let r = try await withTimeout(20) { try await self.host.message(["type": "sources", "id": id]) }
        guard let r = r ?? nil else { throw ApiError(message: "служба мода не ответила") }
        guard r.bool("ok") else { throw ApiError(message: r.str("error").flatMap { $0.isEmpty ? nil : $0 } ?? "трека нет в базе") }
        let urls = ((r["urls"] as? [String]) ?? []).filter(Restore.trusted)
        guard !urls.isEmpty else { throw ApiError(message: "у трека нет источника") }
        sourceCache[id] = urls
        if sourceCache.count > 3000 { sourceCache = [id: urls] }
        defaults.set(sourceCache, forKey: "baseSources")
        return urls.compactMap(URL.init(string:))
    }

    private static func trusted(_ s: String) -> Bool {
        guard let u = URLComponents(string: s) else { return false }
        return u.scheme == "https" && u.host == "raw.githubusercontent.com" && u.port == nil && u.user == nil
    }
}

func withTimeout<T>(_ seconds: Double, _ op: @escaping @Sendable () async throws -> T) async throws -> T? {
    try await withThrowingTaskGroup(of: T?.self) { g in
        g.addTask { try await op() }
        g.addTask { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)); return nil }
        let first = try await g.next() ?? nil
        g.cancelAll()
        return first
    }
}
