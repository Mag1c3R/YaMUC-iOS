import Foundation

struct LyricLine: Hashable { let timeMs: Int64; let text: String }

/// synced: lines carry timings. uncensored: the text was taken instead of a censored one (or for a base track).
struct Lyrics { let lines: [LyricLine]; let synced: Bool; let source: String; var uncensored = false }

/// Lyrics of a track. Yandex's own first; for tracks of the mod's base, and whenever Yandex's text
/// has words masked with stars, the full text from LRCLIB (an open lyrics catalogue) is preferred.
@MainActor
final class LyricsRepo {
    private let api: Api
    private var cache: [String: Lyrics?] = [:]

    init(api: Api) { self.api = api }

    func get(_ t: Track) async throws -> Lyrics? {
        let key = t.id + ":\(t.inBase)"
        if let c = cache[key] { return c }
        let r = try await load(t)
        if cache.count > 64 { cache.removeAll() }
        cache[key] = .some(r)
        return r
    }

    private func load(_ t: Track) async throws -> Lyrics? {
        // A base track's Yandex text is the censored release's: look for the full one first.
        if t.inBase, let l = await lrclib(t), !l.masked { var u = l; u.uncensored = true; return u }
        let yandex = try? await yandexLyrics(t.id)
        if let y = yandex, !y.masked { return y }
        let open = t.inBase ? nil : await lrclib(t)
        if let o = open, !o.masked { var u = o; u.uncensored = yandex != nil; return u }
        return yandex ?? open
    }

    private func yandexLyrics(_ id: String) async throws -> Lyrics? {
        if let s = try await api.lyrics(id, synced: true) {
            let lines = LyricsRepo.parseLRC(s)
            if !lines.isEmpty { return Lyrics(lines: lines, synced: true, source: "Яндекс Музыка") }
        }
        return try await api.lyrics(id, synced: false).map { Lyrics(lines: LyricsRepo.plain($0), synced: false, source: "Яндекс Музыка") }
    }

    private func lrclib(_ t: Track) async -> Lyrics? {
        let artist = t.artists.first?.name ?? ""
        let title = t.title.replacingOccurrences(of: "\\s*[(\\[](feat|ft|prod)\\.?[^)\\]]*[)\\]]", with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty, var c = URLComponents(string: "https://lrclib.net/api/search") else { return nil }
        c.queryItems = [URLQueryItem(name: "track_name", value: title)] + (artist.isEmpty ? [] : [URLQueryItem(name: "artist_name", value: artist)])
        guard let url = c.url else { return nil }
        var r = URLRequest(url: url)
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        r.setValue("YaMUC-iOS/\(v) (https://github.com/Mag1c3R/YaMUC-iOS)", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await api.session.data(for: r), (resp as? HTTPURLResponse)?.statusCode == 200,
              let list = (try? JSONSerialization.jsonObject(with: data)) as? [JSON] else { return nil }
        let seconds = Double(t.durationMs) / 1000
        let candidates = list.filter { !$0.bool("instrumental") }
            .filter { seconds <= 0 || abs((($0["duration"] as? NSNumber)?.doubleValue ?? seconds) - seconds) <= 6 }
        let synced = candidates.compactMap { o -> [LyricLine]? in
            guard let s = o["syncedLyrics"] as? String, !s.isEmpty else { return nil }
            let l = LyricsRepo.parseLRC(s); return l.isEmpty ? nil : l
        }
        let bestSynced = synced.first { !$0.contains { LyricsRepo.masked($0.text) } } ?? synced.first
        if let s = bestSynced { return Lyrics(lines: s, synced: true, source: "LRCLIB") }
        let plains = candidates.compactMap { $0["plainLyrics"] as? String }.filter { !$0.isEmpty }
        let plain = plains.first { !LyricsRepo.masked($0) } ?? plains.first
        return plain.map { Lyrics(lines: LyricsRepo.plain($0), synced: false, source: "LRCLIB") }
    }

    nonisolated private static let stamp = try! NSRegularExpression(pattern: "\\[(\\d{1,3}):(\\d{2})(?:[.:](\\d{1,3}))?\\]")

    nonisolated static func parseLRC(_ text: String) -> [LyricLine] {
        var out: [LyricLine] = []
        for raw in text.components(separatedBy: .newlines) {
            let ns = raw as NSString
            let ms = stamp.matches(in: raw, range: NSRange(location: 0, length: ns.length))
            guard let first = ms.first, first.range.location == 0, let last = ms.last else { continue }
            let words = ns.substring(from: last.range.location + last.range.length).trimmingCharacters(in: .whitespaces)
            for m in ms {
                let mm = Int64(ns.substring(with: m.range(at: 1))) ?? 0, ss = Int64(ns.substring(with: m.range(at: 2))) ?? 0
                var frac: Int64 = 0
                if m.range(at: 3).location != NSNotFound {
                    let f = ns.substring(with: m.range(at: 3))
                    frac = f.count == 1 ? (Int64(f) ?? 0) * 100 : f.count == 2 ? (Int64(f) ?? 0) * 10 : Int64(f.prefix(3)) ?? 0
                }
                out.append(LyricLine(timeMs: mm * 60_000 + ss * 1000 + frac, text: words))
            }
        }
        out.sort { $0.timeMs < $1.timeMs }
        // Drop empty lines at the very start, keep pauses (♪) in the middle.
        return Array(out.drop { $0.text.isEmpty })
    }

    nonisolated static func plain(_ text: String) -> [LyricLine] {
        var l = text.components(separatedBy: .newlines).map { LyricLine(timeMs: -1, text: $0.trimmingCharacters(in: .whitespaces)) }
        while l.first?.text.isEmpty == true { l.removeFirst() }
        while l.last?.text.isEmpty == true { l.removeLast() }
        return l
    }

    nonisolated static func masked(_ s: String) -> Bool { s.range(of: "\\p{L}\\*+|\\*+\\p{L}|\\*{2,}", options: .regularExpression) != nil }
}

extension Lyrics { var masked: Bool { lines.contains { LyricsRepo.masked($0.text) } } }
