import Foundation
import Observation

/// «Моя волна»: Yandex's endless stream for this account (rotor station user:onyourwave), as on Android.
/// The listener's actions go back to Yandex as feedback, so the wave learns like in its own app.
/// With [mixBase] on, every few tracks a restored one joins the stream: by an artist the wave is
/// playing when the base has one, otherwise any track Yandex blocked.
@MainActor @Observable
final class Wave {
    let station = "user:onyourwave"
    /// The player is playing the wave now.
    private(set) var active = false
    private(set) var starting = false
    private(set) var settings: WaveSettings
    private(set) var mixBase: Bool

    @ObservationIgnored weak var app: AppModel?
    @ObservationIgnored private var batchId: String?
    @ObservationIgnored private var seen = Set<String>()
    @ObservationIgnored private var sinceBase = 0
    @ObservationIgnored private(set) var loading = false
    @ObservationIgnored private let defaults = UserDefaults.standard

    init() {
        settings = WaveSettings(mood: defaults.string(forKey: "waveMood") ?? "all", diversity: defaults.string(forKey: "waveDiversity") ?? "default",
                                language: defaults.string(forKey: "waveLanguage") ?? "any")
        mixBase = defaults.object(forKey: "waveMixBase") as? Bool ?? true
    }

    /// Starts a fresh wave in the player.
    func play() {
        guard let app, !starting else { return }
        guard app.signedIn else { app.show("Моя волна — после входа через Яндекс ID"); return }
        starting = true
        Task {
            defer { starting = false }
            do {
                seen.removeAll(); sinceBase = 1
                let tracks = try await next(nil)
                guard !tracks.isEmpty else { throw ApiError(message: "Яндекс не прислал треки волны") }
                app.player.play(tracks, 0, wave: true)
                active = true
                feedback("radioStarted")
                feedback("trackStarted", trackId: tracks[0].id)
            } catch {
                active = false
                app.show("Не удалось запустить волну: \(error.localizedDescription)")
            }
        }
    }

    func stop() { active = false }

    /// More tracks after currentId.
    func next(_ currentId: String?) async throws -> [Track] {
        guard let app else { return [] }
        loading = true
        defer { loading = false }
        let batch = try await app.api.waveTracks(station, queue: currentId)
        batchId = batch.batchId ?? batchId
        let fresh = app.restore.fixAll(batch.tracks).filter { $0.playable && seen.insert($0.id).inserted }
        return await mix(fresh)
    }

    private func mix(_ tracks: [Track]) async -> [Track] {
        guard let app, mixBase, app.restore.enabled else { return tracks }
        var out: [Track] = []
        for t in tracks {
            out.append(t)
            sinceBase += 1
            if sinceBase >= 4, let b = await pickBase(near: t, app) { out.append(b); sinceBase = 0 }
        }
        return out
    }

    private func pickBase(near: Track, _ app: AppModel) async -> Track? {
        // An artist the wave is playing right now, when the base has something of theirs.
        for a in near.artists.prefix(2) {
            let hits = await app.restore.search(a.name).filter { h in
                !h.synthetic && app.restore.inBase(h.id) && !seen.contains(h.id) && h.artists.localizedCaseInsensitiveContains(a.name)
            }
            for h in hits.shuffled().prefix(3) { if let t = await fetch(h.id, app) { return t } }
        }
        for id in app.restore.randomBaseIds(6, excluding: seen) { if let t = await fetch(id, app) { return t } }
        return nil
    }

    /// One base track as Yandex knows it, or nil when Yandex rejects or lacks it.
    private func fetch(_ id: String, _ app: AppModel) async -> Track? {
        guard let t = (try? await app.api.tracks([id]))?.map(app.restore.fix).first(where: { $0.playable && $0.inBase }) else { return nil }
        seen.insert(t.id)
        return t
    }

    func feedback(_ type: String, trackId: String? = nil, playedSeconds: Double? = nil) {
        guard let app, active || type == "radioStarted" else { return }
        let b = batchId, station = station
        Task { try? await app.api.waveFeedback(station, type: type, batchId: b, trackId: trackId, playedSeconds: playedSeconds) }
    }

    func loadSettings() async {
        guard let app, let s = try? await app.api.waveSettings(station) else { return }
        settings = s; save()
    }

    func update(_ s: WaveSettings) {
        settings = s; save()
        guard let app else { return }
        Task { try? await app.api.setWaveSettings(station, s) }
    }

    func setMixBase(_ on: Bool) { mixBase = on; defaults.set(on, forKey: "waveMixBase") }

    private func save() {
        defaults.set(settings.mood, forKey: "waveMood"); defaults.set(settings.diversity, forKey: "waveDiversity"); defaults.set(settings.language, forKey: "waveLanguage")
    }
}
