import Foundation
import AVFoundation
import MediaPlayer
import Observation
import UIKit

enum RepeatMode { case off, all, one }

/// The player: an AVQueuePlayer holding the playing track and the next one (gapless), with the
/// queue, shuffle and repeat kept here. Where the audio comes from, in this order:
///  1. a downloaded file («Скачанные»);
///  2. the playback cache, when the whole track is already there (works offline);
///  3. the mod's base for every track it has: the uncensored original, while Yandex may serve a
///     censored version of the same track even with Plus;
///  4. Yandex's own stream for this account (a 30-second preview without Plus).
/// Network audio fills the cache as it plays. Every item goes through the equalizer.
@MainActor @Observable
final class Player {
    private(set) var queue: [Track] = []
    private(set) var index = -1
    private(set) var playing = false
    private(set) var buffering = false
    private(set) var position: Double = 0
    private(set) var duration: Double = 0
    private(set) var shuffle = false
    private(set) var repeatMode: RepeatMode = .off
    /// +1 when the last change went forward, -1 when it went back; drives the slide direction.
    private(set) var direction = 1

    var current: Track? { queue.indices.contains(index) ? queue[index] : nil }
    var upNext: [(offset: Int, track: Track)] { index < 0 ? [] : Array(queue.enumerated().dropFirst(index + 1)).map { ($0.offset, $0.element) } }
    var hasNext: Bool { index + 1 < queue.count || (repeatMode == .all && !queue.isEmpty) }

    @ObservationIgnored private weak var app: AppModel?
    @ObservationIgnored private let avp = AVQueuePlayer()
    @ObservationIgnored private var original: [Track] = []
    @ObservationIgnored private var token = 0
    @ObservationIgnored private var replacing = false
    /// What each queued AVPlayerItem plays: the track's queue index, its id and the audio candidates left to try.
    @ObservationIgnored private var items: [ObjectIdentifier: Entry] = [:]
    @ObservationIgnored private var observers: [NSKeyValueObservation] = []
    @ObservationIgnored private var itemStatus: [ObjectIdentifier: NSKeyValueObservation] = [:]
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var artwork: (id: String, art: MPMediaItemArtwork)?

    private struct Entry { let index: Int; let id: String; var rest: [AudioSource]; var loader: CachingLoader? }

    init(app: AppModel) {
        self.app = app
        avp.automaticallyWaitsToMinimizeStalling = true
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        observers.append(avp.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            let status = p.timeControlStatus
            MainActor.assumeIsolated {
                self?.playing = status != .paused
                self?.buffering = status == .waitingToPlayAtSpecifiedRate
                self?.updateNowPlaying()
            }
        })
        observers.append(avp.observe(\.currentItem, options: [.new]) { [weak self] p, _ in
            let item = p.currentItem
            MainActor.assumeIsolated { self?.currentItemChanged(item) }
        })
        timeObserver = avp.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                // While a seek is under way the player still reports the old time: keep the target.
                guard let self, self.seeking == 0 else { return }
                self.position = t.seconds.isFinite ? t.seconds : 0
                let d = self.avp.currentItem?.duration.seconds ?? 0
                self.duration = d.isFinite && d > 0 ? d : Double(self.current?.durationMs ?? 0) / 1000
            }
        }
        NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] n in
            let item = n.object as? AVPlayerItem
            MainActor.assumeIsolated { self?.ended(item) }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            let type = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            let opts = AVAudioSession.InterruptionOptions(rawValue: n.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            MainActor.assumeIsolated { if type == .ended && opts.contains(.shouldResume) { self?.avp.play() } }
        }
        remoteCommands()
    }

    // MARK: Queue
    func play(_ list: [Track], _ at: Int, wave: Bool = false) {
        guard list.indices.contains(at) else { return }
        let target = list[at]
        // Tapping the track that is already playing pauses or resumes it, like in Yandex Music.
        if current?.id == target.id && !wave { toggle(); return }
        if !wave { app?.wave.stop() }
        let playable = list.filter(\.playable)
        guard let start = playable.firstIndex(where: { $0.id == target.id }) ?? playable.indices.first else { return }
        original = playable
        queue = playable
        index = start
        if shuffle { shuffleUpcoming() }
        direction = 1
        startCurrent()
    }

    func playNext(_ t: Track) {
        if queue.isEmpty { play([t], 0); return }
        queue.insert(t, at: index + 1); original.append(t)
        requeueNext()
    }

    func addToQueue(_ t: Track) {
        if queue.isEmpty { play([t], 0); return }
        queue.append(t); original.append(t)
        requeueNext()
    }

    func remove(at i: Int) {
        guard queue.indices.contains(i), i != index else { return }
        let t = queue.remove(at: i)
        if let o = original.firstIndex(of: t) { original.remove(at: o) }
        if i < index { index -= 1 }
        requeueNext()
    }

    func move(from: Int, to: Int) {
        guard queue.indices.contains(from), queue.indices.contains(to), from != index, to > index else { return }
        let t = queue.remove(at: from)
        queue.insert(t, at: to)
        requeueNext()
    }

    func playAt(_ i: Int) {
        guard queue.indices.contains(i) else { return }
        let prev = current
        direction = i >= index ? 1 : -1
        index = i
        startCurrent()
        waveTransition(from: prev, auto: false)
    }

    func toggle() {
        if avp.currentItem == nil { if current != nil { startCurrent() }; return }
        if avp.timeControlStatus == .paused { activate(); avp.play() } else { avp.pause() }
    }

    func next() {
        guard !queue.isEmpty else { return }
        let prev = current
        direction = 1
        if index + 1 < queue.count { index += 1 } else if repeatMode == .all { index = 0 } else { return }
        startCurrent()
        waveTransition(from: prev, auto: false)
    }

    func previous() {
        if position > 3 || index <= 0 { seek(0); return }
        let prev = current
        direction = -1
        index -= 1
        startCurrent()
        waveTransition(from: prev, auto: false)
    }

    /// «Не нравится» in the wave: Yandex stops suggesting it, and the wave moves on.
    func dislike(_ t: Track) {
        guard let app, let uid = app.account?.uid else { return }
        Task { do { try await app.api.setDisliked(uid, t.id, true) } catch { app.show("Не удалось отметить: \(error.localizedDescription)") } }
        if app.likes.contains(t.id) { app.setLiked(t, false) }
        if current?.id == t.id { next() }
    }

    /// Tells Yandex how the last wave track went and keeps the wave from running out.
    private func waveTransition(from prev: Track?, auto: Bool) {
        guard let app, app.wave.active, let cur = current, prev?.id != cur.id else { return }
        if let prev { app.wave.feedback(auto ? "trackFinished" : "skip", trackId: prev.id, playedSeconds: auto ? Double(prev.durationMs) / 1000 : position) }
        app.wave.feedback("trackStarted", trackId: cur.id)
        guard queue.count - 1 - index <= 2, !app.wave.loading else { return }
        let my = token
        Task {
            guard let more = try? await app.wave.next(cur.id), app.wave.active, !more.isEmpty, my == token || current?.id == cur.id else { return }
            queue += more; original += more
            preloadNext()
        }
    }

    /// Seeks under way; the time observer leaves `position` at the target until they finish,
    /// so the slider does not jump back to the old place first.
    @ObservationIgnored private var seeking = 0

    func seek(_ seconds: Double) {
        let target = max(0, duration > 0 ? min(seconds, duration) : seconds)
        seeking += 1
        position = target
        avp.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.seeking -= 1
                self.updateNowPlaying()
            }
        }
    }

    func toggleShuffle() {
        shuffle.toggle()
        guard let cur = current else { return }
        if shuffle { shuffleUpcoming() } else { queue = original; index = queue.firstIndex(of: cur) ?? 0 }
        requeueNext()
    }

    func cycleRepeat() {
        repeatMode = repeatMode == .off ? .all : repeatMode == .all ? .one : .off
        avp.actionAtItemEnd = repeatMode == .one ? .none : .advance
        requeueNext()
    }

    private func shuffleUpcoming() {
        guard index >= 0 else { return }
        let cur = queue[index]
        var rest = queue
        rest.remove(at: index)
        queue = [cur] + rest.shuffled()
        index = 0
    }

    // MARK: Playback
    private func activate() { try? AVAudioSession.sharedInstance().setActive(true) }

    private func startCurrent() {
        guard let track = current else { return }
        token += 1
        let my = token
        replacing = true
        avp.removeAllItems()
        replacing = false
        items.values.forEach { $0.loader?.cancel() }
        items.removeAll(); itemStatus.removeAll()
        position = 0
        duration = Double(track.durationMs) / 1000
        buffering = true
        updateNowPlaying()
        activate()
        let at = index
        Task {
            do {
                let sources = try await resolve(track)
                guard my == token else { return }
                enqueue(sources, index: at, id: track.id, after: nil)
                avp.play()
            } catch {
                guard my == token else { return }
                buffering = false
                app?.show(error.localizedDescription)
                if index + 1 < queue.count { next() }
            }
        }
    }

    /// Audio candidates for a track, best first.
    private func resolve(_ t: Track) async throws -> [AudioSource] {
        guard let app else { return [] }
        if let f = app.store.downloadedFile(t.id) { return [.file(f)] }
        await app.restore.ready()
        let restore = app.restore
        var out: [AudioSource] = []
        var failure: Error?
        let inBase = restore.inBase(t.id)
        if inBase {
            if let f = app.store.cachedFile("b:\(t.id)") { restore.reportSuccess(t.id); return [.file(f)] }
            do { out += try await restore.sources(t.id).map { .remote($0, cacheKey: "b:\(t.id)") } } catch { failure = error }
        }
        if t.available {
            let kbps = app.quality.kbps
            if !inBase, let f = app.store.cachedFile("y:\(t.id):\(kbps)") { return [.file(f)] }
            do {
                let s = try await app.api.streamURL(t.id, maxKbps: kbps)
                // For a base track this is the fallback when the base failed: a full stream only, not a preview.
                if !s.preview { out.append(.remote(s.url, cacheKey: "y:\(t.id):\(kbps)")) }
                else if !inBase { out.append(.remote(s.url, cacheKey: nil)) }
            } catch {
                failure = failure ?? error
                // Offline: any quality already in the cache is better than nothing.
                if !inBase, let f = app.store.anyCachedYandex(t.id) { out.append(.file(f)) }
            }
        }
        if inBase {
            if out.first?.isBase == true { restore.reportSuccess(t.id) }
            else { restore.reportFailure(t.id, "\(t.artistLine) — \(t.fullTitle)", failure?.localizedDescription ?? "источник базы недоступен") }
        }
        guard !out.isEmpty else { throw failure ?? ApiError(message: "Трек недоступен") }
        return out
    }

    private func enqueue(_ sources: [AudioSource], index: Int, id: String, after: AVPlayerItem?) {
        guard let first = sources.first, let app else { return }
        var loader: CachingLoader?
        let item: AVPlayerItem
        switch first {
        case .file(let u): item = AVPlayerItem(url: u)
        case .remote(let u, let key?):
            let l = CachingLoader(remote: u, cacheKey: key, cacheDir: app.store.cacheDir)
            loader = l
            item = AVPlayerItem(asset: l.asset())
        case .remote(let u, nil): item = AVPlayerItem(url: u)
        }
        let key = ObjectIdentifier(item)
        items[key] = Entry(index: index, id: id, rest: Array(sources.dropFirst()), loader: loader)
        itemStatus[key] = item.observe(\.status, options: [.new]) { [weak self] it, _ in
            let failed = it.status == .failed
            let message = it.error?.localizedDescription
            MainActor.assumeIsolated { if failed { self?.itemFailed(it, message) } }
        }
        avp.insert(item, after: after ?? avp.items().last)
        Task { if let mix = await Equalizer.audioMix(for: item) { item.audioMix = mix } }
    }

    private func drop(_ item: AVPlayerItem) {
        let key = ObjectIdentifier(item)
        items[key]?.loader?.cancel()
        items[key] = nil; itemStatus[key] = nil
    }

    /// A source failed: the next candidate of the same track, else skip the track.
    private func itemFailed(_ item: AVPlayerItem, _ message: String?) {
        let key = ObjectIdentifier(item)
        guard let e = items[key] else { return }
        let wasCurrent = avp.currentItem === item
        drop(item)
        if !e.rest.isEmpty {
            enqueue(e.rest, index: e.index, id: e.id, after: item)
            avp.remove(item)
            if wasCurrent { avp.play() }
            return
        }
        avp.remove(item)
        if wasCurrent {
            app?.show(message ?? "Не удалось воспроизвести")
            next()
        }
    }

    private func currentItemChanged(_ item: AVPlayerItem?) {
        if replacing { return }
        guard let item else {
            // The last track ended with nothing after it.
            if repeatMode == .all && !queue.isEmpty && index + 1 >= queue.count { index = 0; startCurrent() }
            else { playing = false; updateNowPlaying() }
            return
        }
        // Items already played are done: their memory goes (a finished download is in the cache by now).
        let live = Set(avp.items().map(ObjectIdentifier.init))
        for k in items.keys where !live.contains(k) { items[k]?.loader?.cancel(); items[k] = nil; itemStatus[k] = nil }
        if let e = items[ObjectIdentifier(item)], e.index != index, queue.indices.contains(e.index), queue[e.index].id == e.id {
            let prev = current
            direction = 1
            index = e.index
            position = 0
            waveTransition(from: prev, auto: true)
        }
        updateNowPlaying()
        preloadNext()
    }

    private func ended(_ item: AVPlayerItem?) {
        guard let item, item === avp.currentItem else { return }
        if repeatMode == .one { avp.seek(to: .zero); avp.play() }
    }

    /// Drops what was queued after the playing item and queues the right next track again.
    private func requeueNext() {
        guard let cur = avp.currentItem else { return }
        for it in avp.items() where it !== cur { avp.remove(it); drop(it) }
        if let e = items[ObjectIdentifier(cur)], let i = queue.firstIndex(where: { $0.id == e.id }) {
            items[ObjectIdentifier(cur)] = Entry(index: i, id: e.id, rest: e.rest, loader: e.loader)
        }
        preloadNext()
    }

    /// Gets the next track ready while this one plays, so it starts at once (and in the background).
    private func preloadNext() {
        guard repeatMode != .one, avp.items().count < 2, !queue.isEmpty else { return }
        let nextIndex = index + 1 < queue.count ? index + 1 : (repeatMode == .all ? 0 : -1)
        guard nextIndex >= 0, nextIndex != index || queue.count == 1 else { return }
        let t = queue[nextIndex]
        let my = token
        Task {
            guard let sources = try? await resolve(t), my == token, avp.items().count < 2,
                  queue.indices.contains(nextIndex), queue[nextIndex].id == t.id else { return }
            enqueue(sources, index: nextIndex, id: t.id, after: avp.currentItem)
        }
    }

    // MARK: Lock screen
    private func remoteCommands() {
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.activate(); self?.avp.play() }; return .success }
        c.pauseCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.avp.pause() }; return .success }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.toggle() }; return .success }
        c.nextTrackCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.next() }; return .success }
        c.previousTrackCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.previous() }; return .success }
        c.changePlaybackPositionCommand.addTarget { [weak self] e in
            let t = (e as? MPChangePlaybackPositionCommandEvent)?.positionTime ?? 0
            MainActor.assumeIsolated { self?.seek(t) }
            return .success
        }
    }

    private func updateNowPlaying() {
        app?.publishWidget()
        guard let t = current else { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil; return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: t.fullTitle,
            MPMediaItemPropertyArtist: t.artistLine,
            MPMediaItemPropertyPlaybackDuration: duration > 0 ? duration : Double(t.durationMs) / 1000,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
        ]
        if let a = artwork, a.id == t.id { info[MPMediaItemPropertyArtwork] = a.art }
        else if let url = coverURL(t.coverUri, 600) {
            let id = t.id
            Task {
                guard let (data, _) = try? await URLSession.shared.data(from: url), let img = UIImage(data: data), current?.id == id else { return }
                artwork = (id, MPMediaItemArtwork(boundsSize: img.size) { _ in img })
                updateNowPlaying()
            }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
