import Foundation

typealias JSON = [String: Any]

extension Dictionary where Key == String, Value == Any {
    func str(_ k: String) -> String? {
        switch self[k] {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return nil
        }
    }
    func string(_ k: String) -> String { str(k) ?? "" }
    func obj(_ k: String) -> JSON? { self[k] as? JSON }
    func objects(_ k: String) -> [JSON] { (self[k] as? [Any])?.compactMap { $0 as? JSON } ?? [] }
    func int(_ k: String) -> Int { (self[k] as? NSNumber)?.intValue ?? Int(str(k) ?? "") ?? 0 }
    func int64(_ k: String) -> Int64 { (self[k] as? NSNumber)?.int64Value ?? Int64(str(k) ?? "") ?? 0 }
    func double(_ k: String) -> Double? { (self[k] as? NSNumber)?.doubleValue }
    func bool(_ k: String, _ fallback: Bool = false) -> Bool { (self[k] as? NSNumber)?.boolValue ?? fallback }
    func id(_ k: String = "id") -> String? { str(k).flatMap { isID($0) ? $0 : nil } }
}

func isID(_ s: String) -> Bool { !s.isEmpty && s.count <= 20 && s.allSatisfy { $0.isASCII && $0.isNumber } }

struct ArtistRef: Hashable, Codable { let id: String; let name: String }

struct Track: Identifiable, Hashable, Codable {
    let id: String
    var albumId: String?
    var title: String
    var version: String?
    var artists: [ArtistRef]
    var coverUri: String?
    var durationMs: Int64
    /// What Yandex says: false for tracks blocked in the region.
    var available: Bool
    /// The mod can play it from its base.
    var inBase: Bool = false
    var explicit: Bool = false
    /// Loudness from Yandex (r128): integrated, LUFS, and the true peak, dBTP.
    var lufs: Double? = nil
    var peakDb: Double? = nil
    /// Where Yandex says the track starts to fade out, seconds.
    var fadeOut: Double? = nil
    /// The album's genre as Yandex names it («rusrap», «electronics», «pop», «rock»…), for the automix's style.
    var genre: String? = nil

    var fullTitle: String { (version ?? "").isEmpty ? title : "\(title) (\(version!))" }
    var artistLine: String { let s = artists.map(\.name).joined(separator: ", "); return s.isEmpty ? "Неизвестный исполнитель" : s }
    var playable: Bool { available || inBase }
}

struct Album: Identifiable, Hashable {
    let id: String
    var title: String
    var artists: [ArtistRef]
    var coverUri: String?
    var year: Int?
    var trackCount: Int
    /// The release day, when Yandex gives it.
    var released: Date? = nil
    var volumes: [[Track]] = []
    var artistLine: String { artists.map(\.name).joined(separator: ", ") }
    var tracks: [Track] { volumes.flatMap { $0 } }
}

struct Artist: Identifiable, Hashable { let id: String; let name: String; let coverUri: String? }

struct ArtistPage { let artist: Artist; var popular: [Track]; let albums: [Album] }

struct Playlist: Identifiable, Hashable {
    let uid: String
    let kind: String
    let title: String
    let coverUri: String?
    let trackCount: Int
    let owner: String?
    var id: String { uid + ":" + kind }
}

struct SearchResult {
    var tracks: [Track] = []
    var albums: [Album] = []
    var artists: [Artist] = []
    var playlists: [Playlist] = []
    var isEmpty: Bool { tracks.isEmpty && albums.isEmpty && artists.isEmpty && playlists.isEmpty }
}

struct WaveBatch { let batchId: String?; let tracks: [Track] }
struct WaveSettings: Equatable { var mood = "all"; var diversity = "default"; var language = "any" }

struct Account: Codable, Equatable { let uid: String; let login: String; let name: String; let hasPlus: Bool }

/// avatars.yandex.net/…/%% → https URL of the given size.
func coverURL(_ uri: String?, _ size: Int = 400) -> URL? {
    guard var u = uri, !u.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
    if u.hasPrefix("https://") { u.removeFirst(8) }
    return URL(string: "https://" + u.replacingOccurrences(of: "%%", with: "\(size)x\(size)"))
}

func formatDuration(_ ms: Int64) -> String {
    guard ms > 0 else { return "" }
    let s = ms / 1000
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
}

func tracksWord(_ n: Int) -> String {
    let m10 = n % 10, m100 = n % 100
    let w = m10 == 1 && m100 != 11 ? "трек" : (2...4).contains(m10) && !(12...14).contains(m100) ? "трека" : "треков"
    return "\(n) \(w)"
}

enum Quality: String, CaseIterable, Identifiable {
    case low, normal, high, lossless
    var id: String { rawValue }
    /// The MP3 bitrate; for «Без потерь» the one taken where Yandex has no FLAC.
    var kbps: Int { switch self { case .low: 128; case .normal: 192; case .high, .lossless: 320 } }
    var isLossless: Bool { self == .lossless }
    var title: String { switch self { case .low: "Экономичное"; case .normal: "Оптимальное"; case .high: "Превосходное"; case .lossless: "Без потерь" } }
    var subtitle: String {
        switch self {
        case .low: "128 кбит/с и ниже — бережёт трафик"
        case .normal: "192 кбит/с — баланс звука и трафика"
        case .high: "До 320 кбит/с"
        case .lossless: "FLAC, файлы в 3–4 раза больше; где его нет — 320 кбит/с"
        }
    }
}
