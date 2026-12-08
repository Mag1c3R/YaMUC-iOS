import Foundation
import CryptoKit

struct ApiError: LocalizedError {
    let message: String
    var code: Int = 0
    var errorDescription: String? { message }
}

/// Stream location of a track; preview = Yandex gave only 30 seconds (no Plus or not signed in).
/// codec is "mp3", "flac" or "flac-mp4"; aesKey is set when the file comes encrypted (AES-CTR, zero nonce).
struct StreamURL {
    let url: URL
    let preview: Bool
    var codec = "mp3"
    var aesKey: Data? = nil
    var isLossless: Bool { codec.hasPrefix("flac") }
}

/// Yandex Music's API (api.music.yandex.net), the one its own apps use. Requests carry the
/// user's own token when signed in; without it the catalogue is readable and audio is a preview.
final class Api {
    static let base = "https://api.music.yandex.net/"
    private static let client = "YandexMusicAndroid/24023621"
    /// A random id for this run of the app, sent only while signed out.
    private static let device = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    private static let salt = "XGRlBW9FXlekgbPrRHuSiA"
    /// Key the Yandex Music apps sign lyrics and get-file-info requests with.
    private static let signKey = "p93jhgh689SBReK6ghtw62"

    let session: URLSession
    private let token: () -> String?

    init(token: @escaping () -> String?) {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 30
        c.httpAdditionalHeaders = ["Accept-Language": "ru"]
        session = URLSession(configuration: c)
        self.token = token
    }

    private func request(_ path: String) -> URLRequest {
        var r = URLRequest(url: URL(string: path.hasPrefix("https://") ? path : Api.base + path)!)
        r.setValue(Api.client, forHTTPHeaderField: "X-Yandex-Music-Client")
        if let t = token() { r.setValue("OAuth \(t)", forHTTPHeaderField: "Authorization") }
        // Without an account Yandex wants to know the device for its landing lists (new releases, playlists).
        else { r.setValue("os=iOS; os_version=17; manufacturer=Apple; model=iPhone; clid=0; device_id=\(Api.device); uuid=\(Api.device)", forHTTPHeaderField: "X-Yandex-Music-Device") }
        return r
    }

    private func call(_ req: URLRequest) async throws -> JSON {
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? JSON else {
            throw ApiError(message: "Яндекс Музыка ответила не так (\(code))", code: code)
        }
        if let e = json.obj("error") { throw ApiError(message: e.str("message").flatMap { $0.isEmpty ? nil : $0 } ?? e.string("name"), code: code) }
        if let e = json["error"] as? String { throw ApiError(message: json.str("error_description") ?? e, code: code) }
        guard (200..<300).contains(code) else { throw ApiError(message: "Ошибка \(code)", code: code) }
        return json
    }

    func get(_ path: String) async throws -> JSON { try await call(request(path)) }

    func post(_ path: String, form: [String: String]) async throws -> JSON {
        var r = request(path)
        r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        r.httpBody = form.map { "\(Api.enc($0.key))=\(Api.enc($0.value))" }.joined(separator: "&").data(using: .utf8)
        return try await call(r)
    }

    func postJSON(_ path: String, body: JSON) async throws -> JSON {
        var r = request(path)
        r.httpMethod = "POST"
        r.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await call(r)
    }

    // MARK: Account
    func account() async throws -> Account {
        let r = try await get("account/status").obj("result") ?? [:]
        let a = r.obj("account") ?? [:]
        guard let uid = a.id("uid") else { throw ApiError(message: "Вход не выполнен") }
        let name = a.string("displayName").isEmpty ? a.string("fullName") : a.string("displayName")
        return Account(uid: uid, login: a.string("login"), name: name, hasPlus: r.obj("plus")?.bool("hasPlus") == true)
    }

    // MARK: Catalogue
    func search(_ text: String) async throws -> SearchResult {
        let r = try await get("search?text=\(Api.enc(text))&type=all&page=0&nocorrect=false").obj("result") ?? [:]
        func list(_ k: String) -> [JSON] { r.obj(k)?.objects("results") ?? [] }
        return SearchResult(tracks: list("tracks").compactMap(Api.parseTrack), albums: list("albums").compactMap(Api.parseAlbum),
                            artists: list("artists").compactMap(Api.parseArtist), playlists: list("playlists").compactMap(Api.parsePlaylist))
    }

    func album(_ id: String) async throws -> Album {
        let r = try await get("albums/\(id)/with-tracks").obj("result") ?? [:]
        guard var a = Api.parseAlbum(r) else { throw ApiError(message: "Альбом не найден") }
        a.volumes = ((r["volumes"] as? [Any]) ?? []).compactMap { $0 as? [Any] }.map { $0.compactMap { ($0 as? JSON).flatMap(Api.parseTrack) } }
        return a
    }

    func artist(_ id: String) async throws -> ArtistPage {
        let r = try await get("artists/\(id)/brief-info").obj("result") ?? [:]
        guard let artist = r.obj("artist").flatMap(Api.parseArtist) else { throw ApiError(message: "Артист не найден") }
        return ArtistPage(artist: artist, popular: r.objects("popularTracks").compactMap(Api.parseTrack), albums: r.objects("albums").compactMap(Api.parseAlbum))
    }

    func artistTracks(_ id: String, page: Int = 0, size: Int = 100) async throws -> [Track] {
        try await get("artists/\(id)/tracks?page=\(page)&page-size=\(size)").obj("result")?.objects("tracks").compactMap(Api.parseTrack) ?? []
    }

    /// The artist's own releases, newest first.
    func artistReleases(_ id: String, size: Int = 4) async throws -> [Album] {
        try await get("artists/\(id)/direct-albums?page=0&page-size=\(size)&sort-by=year").obj("result")?.objects("albums").compactMap(Api.parseAlbum) ?? []
    }

    /// Artists Yandex counts as alike, the closest first.
    func similarArtists(_ id: String) async throws -> [Artist] {
        try await get("artists/\(id)/similar").obj("result")?.objects("similarArtists").compactMap(Api.parseArtist) ?? []
    }

    /// Artists by id (with their pictures), in the order asked.
    func artists(_ ids: [String]) async throws -> [Artist] {
        guard !ids.isEmpty else { return [] }
        let list = ((try await get("artists?artist-ids=\(ids.joined(separator: ","))"))["result"] as? [Any] ?? [])
            .compactMap { ($0 as? JSON).flatMap(Api.parseArtist) }
        let byId = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return ids.compactMap { byId[$0] }
    }

    func tracks(_ ids: [String]) async throws -> [Track] {
        guard !ids.isEmpty else { return [] }
        var out: [Track] = []
        for start in stride(from: 0, to: ids.count, by: 100) {
            let chunk = ids[start..<min(start + 100, ids.count)]
            let r = try await post("tracks", form: ["track-ids": chunk.joined(separator: ","), "with-positions": "true"])
            out += ((r["result"] as? [Any]) ?? []).compactMap { ($0 as? JSON).flatMap(Api.parseTrack) }
        }
        let byId = Dictionary(out.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return ids.compactMap { byId[$0] }
    }

    /// Yandex's «Новые релизы»: albums and singles out this week.
    func newReleases(limit: Int = 40) async throws -> [Album] {
        let ids = (try await get("landing3/new-releases").obj("result")?["newReleases"] as? [Any]) ?? []
        return try await albums(ids.prefix(limit).map { "\($0)" })
    }

    /// Albums by id, in the order asked.
    func albums(_ ids: [String]) async throws -> [Album] {
        if ids.isEmpty { return [] }
        let list = ((try await post("albums", form: ["album-ids": ids.joined(separator: ",")])["result"] as? [Any]) ?? [])
            .compactMap { ($0 as? JSON).flatMap(Api.parseAlbum) }
        let byId = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }.compactMap { byId[$0] }
    }

    /// Yandex's «Популярные плейлисты», made by its editors.
    func popularPlaylists(limit: Int = 30) async throws -> [Playlist] {
        let refs = (try await get("landing3/new-playlists").obj("result")?.objects("newPlaylists") ?? [])
            .prefix(limit).map { "\($0["uid"] ?? ""):\($0["kind"] ?? "")" }
        if refs.isEmpty { return [] }
        return ((try await post("playlists/list", form: ["playlistIds": refs.joined(separator: ",")])["result"] as? [Any]) ?? [])
            .compactMap { ($0 as? JSON).flatMap(Api.parsePlaylist) }
    }

    func chart() async throws -> [Track] {
        let list = try await get("landing3/chart").obj("result")?.obj("chart")?.objects("tracks") ?? []
        return list.compactMap { Api.parseTrack($0.obj("track") ?? $0) }
    }

    // MARK: Library
    func likedIds(_ uid: String) async throws -> [String] { try await likedTracks(uid).map(\.id) }

    /// Liked tracks with when they were liked (Yandex gives the time with each).
    func likedTracks(_ uid: String) async throws -> [(id: String, at: Date?)] {
        let list = try await get("users/\(uid)/likes/tracks").obj("result")?.obj("library")?.objects("tracks") ?? []
        return list.compactMap { o in o.id().map { ($0, o.str("timestamp").flatMap(Api.date)) } }
    }

    private static let iso: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f }()
    private static let isoFraction: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()
    static func date(_ s: String) -> Date? { iso.date(from: s) ?? isoFraction.date(from: s) }

    func setLiked(_ uid: String, _ trackId: String, _ liked: Bool) async throws {
        _ = try await post("users/\(uid)/likes/tracks/" + (liked ? "add-multiple" : "remove"), form: ["track-ids": trackId])
    }

    func setDisliked(_ uid: String, _ trackId: String, _ on: Bool) async throws {
        _ = try await post("users/\(uid)/dislikes/tracks/" + (on ? "add-multiple" : "remove"), form: ["track-ids": trackId])
    }

    // MARK: Моя волна (rotor)
    func waveTracks(_ station: String, queue: String?) async throws -> WaveBatch {
        let r = try await get("rotor/station/\(station)/tracks?settings2=true" + (queue.map { "&queue=\(Api.enc($0))" } ?? "")).obj("result") ?? [:]
        let batch = r.string("batchId")
        return WaveBatch(batchId: batch.isEmpty ? nil : batch, tracks: r.objects("sequence").compactMap { $0.obj("track").flatMap(Api.parseTrack) })
    }

    /// What the listener did: radioStarted, trackStarted, trackFinished or skip. Yandex tunes the wave by it.
    func waveFeedback(_ station: String, type: String, batchId: String?, trackId: String? = nil, playedSeconds: Double? = nil) async throws {
        var body: JSON = ["type": type, "timestamp": Date().timeIntervalSince1970, "from": "ymuc"]
        if let trackId { body["trackId"] = trackId }
        if let playedSeconds { body["totalPlayedSeconds"] = playedSeconds }
        _ = try await postJSON("rotor/station/\(station)/feedback" + (batchId.map { "?batch-id=\(Api.enc($0))" } ?? ""), body: body)
    }

    func waveSettings(_ station: String) async throws -> WaveSettings {
        let r = try await get("rotor/station/\(station)/info")
        guard let s = ((r["result"] as? [Any])?.first as? JSON)?.obj("settings2") else { return WaveSettings() }
        return WaveSettings(mood: s.str("moodEnergy") ?? "all", diversity: s.str("diversity") ?? "default", language: s.str("language") ?? "any")
    }

    func setWaveSettings(_ station: String, _ s: WaveSettings) async throws {
        _ = try await postJSON("rotor/station/\(station)/settings3", body: ["moodEnergy": s.mood, "diversity": s.diversity, "language": s.language, "type": "rotor"])
    }

    func playlists(_ uid: String) async throws -> [Playlist] {
        ((try await get("users/\(uid)/playlists/list")["result"] as? [Any]) ?? []).compactMap { ($0 as? JSON).flatMap(Api.parsePlaylist) }
    }

    func playlist(_ uid: String, _ kind: String) async throws -> (Playlist, [Track]) {
        let r = try await get("users/\(uid)/playlists/\(kind)").obj("result") ?? [:]
        guard let p = Api.parsePlaylist(r) else { throw ApiError(message: "Плейлист не найден") }
        let items = r.objects("tracks")
        let full = items.compactMap { $0.obj("track").flatMap(Api.parseTrack) }
        // Large playlists come with IDs only: fetch the rest.
        let missing = items.filter { $0.obj("track") == nil }.compactMap { $0.id() }
        return (p, full + (try await tracks(missing)))
    }

    // MARK: Lyrics
    /// Yandex's lyrics as LRC (with timings) or plain text; nil when it has none.
    func lyrics(_ trackId: String, synced: Bool) async throws -> String? {
        let ts = Int(Date().timeIntervalSince1970)
        let mac = HMAC<SHA256>.authenticationCode(for: Data("\(trackId)\(ts)".utf8), using: SymmetricKey(data: Data(Api.signKey.utf8)))
        let sign = Data(mac).base64EncodedString()
        let r: JSON
        do { r = try await get("tracks/\(trackId)/lyrics?format=\(synced ? "LRC" : "TEXT")&timeStamp=\(ts)&sign=\(Api.enc(sign))") }
        catch let e as ApiError where e.code == 404 || e.code == 400 { return nil }
        guard let s = r.obj("result")?.str("downloadUrl"), s.hasPrefix("https://"), let url = URL(string: s) else { return nil }
        let (data, resp) = try await session.data(from: url)
        guard (resp as? HTTPURLResponse)?.statusCode == 200, let text = String(data: data, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    // MARK: Audio
    /// The stream for trackId at the best bitrate up to maxKbps (the lowest one if all are higher).
    func streamURL(_ trackId: String, maxKbps: Int) async throws -> StreamURL {
        let infos = ((try await get("tracks/\(trackId)/download-info")["result"] as? [Any]) ?? []).compactMap { $0 as? JSON }
            .filter { $0.string("codec") == "mp3" }
        let fullOnly = infos.filter { !$0.bool("preview") }
        let full = fullOnly.isEmpty ? infos : fullOnly
        guard let best = full.filter({ $0.int("bitrateInKbps") <= maxKbps }).max(by: { $0.int("bitrateInKbps") < $1.int("bitrateInKbps") })
                ?? full.min(by: { $0.int("bitrateInKbps") < $1.int("bitrateInKbps") }),
              let infoUrl = best.str("downloadInfoUrl") else { throw ApiError(message: "Яндекс не отдаёт этот трек") }
        NSLog("YMUC stream %@: mp3 %@ kbps offered, took %d (limit %d)%@", trackId, full.map { $0.int("bitrateInKbps") }.sorted().description, best.int("bitrateInKbps"), maxKbps, best.bool("preview") ? ", preview" : "")
        let (data, _) = try await session.data(for: request(infoUrl))
        let xml = String(data: data, encoding: .utf8) ?? ""
        func tag(_ name: String) throws -> String {
            guard let r = xml.range(of: "<\(name)>([^<]+)</\(name)>", options: .regularExpression) else { throw ApiError(message: "Нет ссылки на файл") }
            return String(xml[r]).replacingOccurrences(of: "<\(name)>", with: "").replacingOccurrences(of: "</\(name)>", with: "")
        }
        let host = try tag("host"), path = try tag("path"), ts = try tag("ts"), s = try tag("s")
        let p = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let sign = Insecure.MD5.hash(data: Data((Api.salt + p + s).utf8)).map { String(format: "%02x", $0) }.joined()
        guard let url = URL(string: "https://\(host)/get-mp3/\(sign)/\(ts)\(path)") else { throw ApiError(message: "Нет ссылки на файл") }
        return StreamURL(url: url, preview: best.bool("preview"))
    }

    /// The lossless file (FLAC) through get-file-info, the request Yandex's own apps use for «без потерь»; nil when
    /// Yandex gives this track or account no FLAC (then the caller takes the best MP3).
    func losslessURL(_ trackId: String) async throws -> StreamURL? {
        for transport in ["raw", "encraw"] {
            let ts = Int(Date().timeIntervalSince1970), codecs = "flac,flac-mp4"
            let msg = "\(ts)\(trackId)lossless\(codecs.replacingOccurrences(of: ",", with: ""))\(transport)"
            let mac = HMAC<SHA256>.authenticationCode(for: Data(msg.utf8), using: SymmetricKey(data: Data(Api.signKey.utf8)))
            var sign = Data(mac).base64EncodedString()
            while sign.hasSuffix("=") { sign.removeLast() }
            let (data, resp) = try await session.data(for: request("get-file-info?ts=\(ts)&trackId=\(trackId)&quality=lossless&codecs=\(Api.enc(codecs))&transports=\(transport)&sign=\(Api.enc(sign))"))
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else {
                NSLog("YMUC stream %@: lossless (%@) refused %d: %@", trackId, transport, code, String(String(data: data, encoding: .utf8)?.prefix(200) ?? ""))
                continue
            }
            guard let info = ((try? JSONSerialization.jsonObject(with: data)) as? JSON)?.obj("result")?.obj("downloadInfo") else { continue }
            let codec = info.string("codec")
            let link = info.str("url") ?? (info["urls"] as? [String])?.first ?? ""
            let hex = info.string("key")
            let key: Data? = hex.count == 32 || hex.count == 64 ? Data(stride(from: 0, to: hex.count, by: 2).compactMap {
                UInt8(hex[hex.index(hex.startIndex, offsetBy: $0)..<hex.index(hex.startIndex, offsetBy: $0 + 2)], radix: 16) }) : nil
            NSLog("YMUC stream %@: lossless asked → %@ %@, %@%@", trackId, info.string("quality"), codec, info.string("transport"), key != nil ? ", encrypted" : "")
            guard codec.hasPrefix("flac"), link.hasPrefix("https://"), let url = URL(string: link) else { return nil }
            if info.string("transport") == "encraw" && key == nil { continue }
            return StreamURL(url: url, preview: false, codec: codec, aesKey: key)
        }
        return nil
    }

    /// The stream at q: FLAC for «Без потерь» when Yandex has it, else the best MP3 up to the quality's bitrate.
    /// The player opens a track several times (playback, the automix's reads): one link serves them for a while.
    func streamURL(_ trackId: String, quality q: Quality) async throws -> StreamURL {
        let memo = "\(trackId):\(q.rawValue)"
        if let (s, at) = streamsLock.withLock({ streams[memo] }), Date().timeIntervalSince(at) < 600 { return s }
        var s: StreamURL?
        if q.isLossless {
            do { s = try await losslessURL(trackId) } catch { NSLog("YMUC stream %@: lossless failed: %@", trackId, error.localizedDescription) }
        }
        let r: StreamURL
        if let s { r = s } else { r = try await streamURL(trackId, maxKbps: q.kbps) }
        streamsLock.withLock { if streams.count > 200 { streams.removeAll() }; streams[memo] = (r, Date()) }
        return r
    }
    private var streams: [String: (StreamURL, Date)] = [:]
    private let streamsLock = NSLock()

    // MARK: Parsing
    static func enc(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics; allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    static func parseArtists(_ a: [JSON]) -> [ArtistRef] { a.compactMap { o in o.id().map { ArtistRef(id: $0, name: o.string("name")) } } }

    static func parseTrack(_ o: JSON) -> Track? {
        guard let id = o.id() ?? o.str("id").map({ String($0.split(separator: ":").first ?? "") }).flatMap({ isID($0) ? $0 : nil }) else { return nil }
        let album = o.objects("albums").first
        let cover = [o.string("coverUri"), album?.string("coverUri") ?? ""].first { !$0.isEmpty }
        let version = o.string("version")
        return Track(id: id, albumId: album?.id(), title: o.string("title"), version: version.isEmpty ? nil : version,
                     artists: parseArtists(o.objects("artists")), coverUri: cover, durationMs: o.int64("durationMs"),
                     available: o.bool("available", true), explicit: o.string("contentWarning") == "explicit",
                     lufs: o.obj("r128")?.double("i"), peakDb: o.obj("r128")?.double("tp"),
                     fadeOut: o.obj("fade")?.double("outStart").flatMap { $0 > 0 ? $0 : nil },
                     genre: album.map { $0.string("genre") }.flatMap { $0.isEmpty ? nil : $0 })
    }

    static func parseAlbum(_ o: JSON) -> Album? {
        guard let id = o.id() else { return nil }
        let year = o.int("year")
        return Album(id: id, title: o.string("title"), artists: parseArtists(o.objects("artists")),
                     coverUri: o.string("coverUri").isEmpty ? nil : o.string("coverUri"), year: year > 0 ? year : nil, trackCount: o.int("trackCount"),
                     released: o.str("releaseDate").flatMap(date))
    }

    static func parseArtist(_ o: JSON) -> Artist? {
        guard let id = o.id() else { return nil }
        let c = o.obj("cover")?.string("uri") ?? ""
        return Artist(id: id, name: o.string("name"), coverUri: c.isEmpty ? nil : c)
    }

    static func parsePlaylist(_ o: JSON) -> Playlist? {
        guard let uid = o.str("uid") ?? o.obj("owner")?.str("uid"), let kind = o.str("kind") else { return nil }
        var cover: String?
        if let c = o.obj("cover") { cover = c.string("uri").isEmpty ? (c["itemsUri"] as? [String])?.first : c.string("uri") }
        if cover == nil || cover!.isEmpty { cover = o.string("ogImage") }
        let owner = o.obj("owner").map { $0.string("name").isEmpty ? $0.string("login") : $0.string("name") }
        return Playlist(uid: uid, kind: kind, title: o.string("title"), coverUri: (cover ?? "").isEmpty ? nil : cover, trackCount: o.int("trackCount"), owner: owner)
    }
}
