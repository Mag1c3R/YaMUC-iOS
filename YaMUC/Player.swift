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
    @ObservationIgnored private var avp = AVQueuePlayer()
    @ObservationIgnored private var original: [Track] = []
    @ObservationIgnored private var token = 0
    @ObservationIgnored private var replacing = false
    /// What each queued AVPlayerItem plays: the track's queue index, its id and the audio candidates left to try.
    @ObservationIgnored private var items: [ObjectIdentifier: Entry] = [:]
    @ObservationIgnored private var observers: [NSKeyValueObservation] = []
    @ObservationIgnored private var itemStatus: [ObjectIdentifier: NSKeyValueObservation] = [:]
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var artwork: (id: String, art: MPMediaItemArtwork)?

    private struct Entry { let index: Int; let id: String; var rest: [AudioSource]; var loader: CachingLoader?; var source: AudioSource; var knob: BassKnob }

    // MARK: Transitions (crossfade, automix)
    /// «Переход между треками».
    var transition: Transition = Transition(rawValue: UserDefaults.standard.string(forKey: "transition") ?? "") ?? .none {
        didSet { UserDefaults.standard.set(transition.rawValue, forKey: "transition"); if mixing { abortMix() }; dropSpare(); requeueNext() }
    }
    /// The transition into the next track, for the player screen.
    private(set) var mix: Mix?
    /// The second deck: the next track waits here, silent, and joins in at the mix; then this player takes over.
    @ObservationIgnored private var spare: (player: AVQueuePlayer, item: AVPlayerItem, index: Int, id: String)?
    @ObservationIgnored private var spareBlocked: String?
    @ObservationIgnored private var plan: MixPlan?
    @ObservationIgnored private var planning: Task<Void, Never>?
    @ObservationIgnored private var planningKey: String?
    @ObservationIgnored private var plans: [String: MixPlan] = [:]
    @ObservationIgnored private var cued = false
    @ObservationIgnored private var mixing = false
    @ObservationIgnored private var mixTimer: Timer?
    @ObservationIgnored private var holdUntil = Date.distantPast
    /// The automix rendered ahead (see `MixRenderer`): for which plan, the piece (nil while it renders or if it failed).
    @ObservationIgnored private var rendered: (key: String, result: MixRenderer.Result?, done: Bool)?
    @ObservationIgnored private var rendering: Task<Void, Never>?
    /// The player of the rendered piece, which plays in place of both decks while the mix goes.
    @ObservationIgnored private var mixDeck: AVPlayer?
    @ObservationIgnored private var mixDeckStatus: NSKeyValueObservation?
    @ObservationIgnored private var mixDeckPrerolled = false
    /// The next track is cued where the piece ends (not where a live mix would start it).
    @ObservationIgnored private var cuedForRender = false
    /// The piece is what is heard now; the playing track's deck has gone quiet (and paused) under it.
    @ObservationIgnored private var renderLive = false
    @ObservationIgnored private var outMuted = false
    /// The next track is running under the piece's end, on its clock.
    @ObservationIgnored private var spareRunning = false
    /// Where on the piece's clock the next track's deck was started, and how far its volume nudge has got (0…2).
    @ObservationIgnored private var spareStart: (at: Double, nudge: Int) = (0, 0)
    /// The piece's time when last seen moving, and when (uptime).
    @ObservationIgnored private var pieceSeen: (t: Double, at: Double) = (-1, 0)
    /// The playing track's beats, worked out once it starts (for the screen to pulse with).
    @ObservationIgnored private var pulse: (id: String, p: Pulse)?
    @ObservationIgnored private var pulseFor: String?

    /// 0…1 on the playing track's beats (see `Pulse`), at the player's own position, so it stays on the beat whatever
    /// the tempo; 0 while paused and until the track is measured. Cheap: read it every frame.
    func beat() -> Float {
        guard playing, let pu = pulse, pu.id == current?.id else { return 0 }
        if renderLive, let md = mixDeck, let r = rendered?.result {
            return md.rate != 0 ? pu.p.at(r.outAt(Self.time(md))) : 0
        }
        return avp.rate != 0 ? pu.p.at(Self.time(avp)) : 0
    }

    /// A deck's position, read from its item's timebase. `currentTime()` takes the item's lock, which the audio
    /// rendering holds: with two decks and their speeds changing, the screen waited on it up to ~0.1 s, every frame.
    private static func time(_ p: AVPlayer) -> Double {
        if let tb = p.currentItem?.timebase {
            let t = CMTimebaseGetTime(tb).seconds
            if t.isFinite { return t }
        }
        return p.currentTime().seconds
    }

    private func followBeats() {
        guard let cur = current, pulseFor != cur.id,
              let entry = avp.currentItem.flatMap({ items[ObjectIdentifier($0)] }), entry.id == cur.id else { return }
        pulseFor = cur.id
        let id = cur.id
        Task { [weak self] in
            guard let file = await self?.localFile(entry), let p = await Analyzer.pulse(file) else { return }
            guard let self, self.pulseFor == id else { return }
            self.pulse = (id, p)
        }
    }

    private enum MixStyle: String { case fade = "Кроссфейд", blend = "Сведение по полосам", dj = "Фильтр и эхо" }

    private struct MixPlan {
        let current: String, next: String, kind: Transition, duration: Double
        /// On the playing track: the mix starts, the next track takes over, the mix ends.
        let start: Double, swap: Double, end: Double
        /// Where the next track is cued, and when (on the playing track) it starts to play.
        let nextStart: Double, inAt: Double
        let rate: Float, beat: Double, aligned: Bool, style: MixStyle
        /// The mids change over between these (a beat apart: a clean swap, for clashing keys).
        var midFrom: Double = 0, midTo: Double = 0
        /// The next track's level and this one's during the mix, dB, so that both sound as loud.
        var trimIn: Float = 0, trimOut: Float = 0
        /// The DJ cut's effect, and how this track's level falls in a crossfade (under 1: held up, it fades on its own).
        var fx: MixScript.Fx = .echo
        var fadeShape: Float = 1
        /// The styling for the music, the echo's delay, and where this track's voice is turned down while both sing.
        var flavor: MixScript.Flavor = .plain
        var echoSec: Double = 0.5
        var duckFrom: Double = 0, duckTo: Double = 0
        /// Beat pins (see `MixScript.Pin`): only a rendered mix follows them.
        var pins: [MixScript.Pin] = []
        /// The next track's tempo back to its own (see `MixScript.relFrom`).
        var relFrom: Double = 0, relLen: Double = 0
        var length: Double { max(0.001, end - start) }
        var label: String {
            switch style {
            case .fade, .blend: style.rawValue
            case .dj: switch fx { case .echo: "Фильтр и эхо"; case .repeater: "Фильтр и повтор"; case .tapeStop: "Остановка ленты"; case .gate: "Фильтр и гейт" }
            }
        }
        var key: String { "\(current)>\(next):\(kind.rawValue):\(start)" }
        var script: MixScript {
            MixScript(start: start, swap: swap, end: end, inAt: inAt, nextStart: nextStart, beat: beat, rate: rate,
                      style: style == .blend ? .blend : style == .dj ? .dj : .fade, midFrom: midFrom, midTo: midTo, trimIn: trimIn, trimOut: trimOut,
                      fx: fx, fadeShape: fadeShape, flavor: flavor, echoSec: echoSec, duckFrom: duckFrom, duckTo: duckTo, pins: pins, relFrom: relFrom, relLen: relLen)
        }
        /// The mix is rendered ahead (the tempo glides); a crossfade plays live.
        var rendered: Bool { kind == .automix }
        /// The next track's position when the mix ends.
        var nextEnd: Double { nextStart + (end - inAt) * Double(rate) }
    }

    init(app: AppModel) {
        self.app = app
        avp.automaticallyWaitsToMinimizeStalling = true
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        bind(avp)
        NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] n in
            let item = n.object as? AVPlayerItem
            MainActor.assumeIsolated { self?.ended(item) }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            let type = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            let opts = AVAudioSession.InterruptionOptions(rawValue: n.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            MainActor.assumeIsolated { if type == .ended && opts.contains(.shouldResume) { self?.resume() } }
        }
        remoteCommands()
        mixTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.mixTick() }
        }
    }

    /// Watches the player that is playing (it changes when a mix hands over to the other deck).
    private func bind(_ p: AVQueuePlayer) {
        observers.append(p.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            let status = p.timeControlStatus
            MainActor.assumeIsolated {
                guard let self, p === self.avp, !self.renderLive else { return }
                self.playing = status != .paused
                self.buffering = status == .waitingToPlayAtSpecifiedRate
                self.updateNowPlaying()
            }
        })
        observers.append(p.observe(\.currentItem, options: [.new]) { [weak self] p, _ in
            let item = p.currentItem
            MainActor.assumeIsolated { guard let self, p === self.avp else { return }; self.currentItemChanged(item) }
        })
        timeObserver = p.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                // While a seek is under way the player still reports the old time: keep the target.
                guard let self, self.seeking == 0, p === self.avp else { return }
                self.position = t.seconds.isFinite ? t.seconds : 0
                let d = self.avp.currentItem?.duration.seconds ?? 0
                self.duration = d.isFinite && d > 0 ? d : Double(self.current?.durationMs ?? 0) / 1000
            }
        }
    }

    private func unbind(_ p: AVQueuePlayer) {
        observers.forEach { $0.invalidate() }
        observers.removeAll()
        if let t = timeObserver { p.removeTimeObserver(t) }
        timeObserver = nil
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
        let paused = renderLive ? mixDeck?.timeControlStatus == .paused : avp.timeControlStatus == .paused
        if paused { resume() } else { pause() }
    }

    private func resume() {
        activate()
        if renderLive, let md = mixDeck { md.play() } else { avp.play() }
    }

    private func pause() {
        guard renderLive else { avp.pause(); return }
        // The piece stops; the next track under its end starts again on its clock when it resumes.
        mixDeck?.pause()
        spare?.player.pause(); spareRunning = false
        if !outMuted { outMuted = true; avp.pause() }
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
        if mixing { abortMix() }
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

    /// A seek in the next track during a mix (after the swap the screen shows it): the mix is called off and the next
    /// track takes over at once, at its own tempo and level, from that place. Before the swap `seek` calls it off on
    /// the playing track.
    func seekNext(_ seconds: Double) {
        guard mixing, let sp = spare else { seek(seconds); return }
        let wasPlaying = renderLive ? (mixDeck?.rate ?? 0) != 0 : avp.rate != 0
        NSLog("YMUC mix: stopped (seek in the next track to %.1f)", seconds)
        if renderLive { mixDeck?.pause() }
        sp.player.pause()
        items[ObjectIdentifier(sp.item)]?.knob.restAll()
        sp.player.volume = 1
        sp.player.automaticallyWaitsToMinimizeStalling = true
        handOver()
        holdUntil = .distantPast; publish(nil)
        seek(seconds)
        if wasPlaying { avp.play() }
        playing = wasPlaying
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
        if mixing { abortMix() }
        dropSpare()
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
            let q = app.quality, kbps = q.kbps
            // For «Без потерь» an MP3 already cached does not stop the FLAC: Yandex is asked first.
            if !inBase, q.isLossless, let f = app.store.cachedFile("y:\(t.id):flac") ?? app.store.cachedFile("y:\(t.id):flac-mp4") { return [.file(f)] }
            if !inBase, !q.isLossless, let f = app.store.cachedFile("y:\(t.id):\(kbps)") { return [.file(f)] }
            do {
                let s = try await app.api.streamURL(t.id, quality: q)
                let key = s.isLossless ? "y:\(t.id):\(s.codec)" : "y:\(t.id):\(kbps)"
                CachingLoader.register(s.url, aesKey: s.aesKey)
                // For a base track this is the fallback when the base failed: a full stream only, not a preview.
                if !s.preview, !inBase, !s.isLossless, let f = app.store.cachedFile(key) { out.append(.file(f)) }
                else if !s.preview { out.append(.remote(s.url, cacheKey: key)) }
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
        guard let item = makeItem(sources, index: index, id: id) else { return }
        avp.insert(item, after: after ?? avp.items().last)
    }

    /// A player item for the first source, through the equalizer and its own bass knob.
    private func makeItem(_ sources: [AudioSource], index: Int, id: String) -> AVPlayerItem? {
        guard let first = sources.first, let app else { return nil }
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
        let knob = BassKnob()
        items[key] = Entry(index: index, id: id, rest: Array(sources.dropFirst()), loader: loader, source: first, knob: knob)
        itemStatus[key] = item.observe(\.status, options: [.new]) { [weak self] it, _ in
            let failed = it.status == .failed
            let message = it.error?.localizedDescription
            MainActor.assumeIsolated { if failed { self?.itemFailed(it, message) } }
        }
        Task { if let mix = await Equalizer.audioMix(for: item, bass: knob) { item.audioMix = mix } }
        return item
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
        if spare?.item === item {
            // The next track would not load on the second deck: it plays the plain way.
            if mixing { abortMix() }
            dropSpare(); spareBlocked = e.id
            preloadNext()
            return
        }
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
            // The track ended before a mix could start: the next one, waiting on the other deck, plays from its start.
            if let sp = spare {
                sp.player.seek(to: .zero)
                items[ObjectIdentifier(sp.item)]?.knob.rest()
                sp.player.volume = 1
                sp.player.playImmediately(atRate: 1)
                handOver()
                return
            }
            // The last track ended with nothing after it.
            if repeatMode == .all && !queue.isEmpty && index + 1 >= queue.count { index = 0; startCurrent() }
            else { playing = false; updateNowPlaying() }
            return
        }
        // Items already played are done: their memory goes (a finished download is in the cache by now).
        var live = Set(avp.items().map(ObjectIdentifier.init))
        if let sp = spare { live.insert(ObjectIdentifier(sp.item)) }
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
            items[ObjectIdentifier(cur)] = Entry(index: i, id: e.id, rest: e.rest, loader: e.loader, source: e.source, knob: e.knob)
        }
        preloadNext()
    }

    /// Gets the next track ready while this one plays, so it starts at once (and in the background).
    private func preloadNext() {
        if repeatMode == .one { dropSpare() }
        guard repeatMode != .one, !queue.isEmpty else { return }
        let nextIndex = index + 1 < queue.count ? index + 1 : (repeatMode == .all ? 0 : -1)
        guard nextIndex >= 0, nextIndex != index || queue.count == 1 else { dropSpare(); return }
        let t = queue[nextIndex]
        if transition != .none && spareBlocked != t.id && avp.currentItem != nil { armSpare(nextIndex); return }
        dropSpare()
        guard avp.items().count < 2 else { return }
        let my = token
        Task {
            guard let sources = try? await resolve(t), my == token, avp.items().count < 2,
                  queue.indices.contains(nextIndex), queue[nextIndex].id == t.id else { return }
            enqueue(sources, index: nextIndex, id: t.id, after: avp.currentItem)
        }
    }

    // MARK: Mixing
    /// The next track goes to the second deck (instead of after this one in the queue player), paused and silent.
    private func armSpare(_ nextIndex: Int) {
        let t = queue[nextIndex]
        if let sp = spare, sp.id == t.id {
            if sp.index != nextIndex { spare = (sp.player, sp.item, nextIndex, sp.id) }
            return
        }
        dropSpare()
        // Nothing waits after the playing item in the queue player: the second deck has the next track.
        if let cur = avp.currentItem { for it in avp.items() where it !== cur { avp.remove(it); drop(it) } }
        let my = token
        Task {
            guard let sources = try? await resolve(t), my == token, spare == nil,
                  queue.indices.contains(nextIndex), queue[nextIndex].id == t.id, transition != .none,
                  let item = makeItem(sources, index: nextIndex, id: t.id) else { return }
            let p = AVQueuePlayer(items: [item])
            p.automaticallyWaitsToMinimizeStalling = true
            p.volume = 0
            p.actionAtItemEnd = repeatMode == .one ? .none : .advance
            spare = (p, item, nextIndex, t.id)
            cued = false
            itemStatus[ObjectIdentifier(item)] = item.observe(\.status, options: [.new]) { [weak self] it, _ in
                let failed = it.status == .failed
                let message = it.error?.localizedDescription
                MainActor.assumeIsolated { if failed { self?.itemFailed(it, message) } }
            }
        }
    }

    private func dropSpare() {
        guard let sp = spare else { return }
        spare = nil
        sp.player.pause()
        sp.player.removeAllItems()
        drop(sp.item)
        cued = false
    }

    private func publish(_ m: Mix?) {
        guard Date() >= holdUntil, mix != m else { return }
        mix = m
    }

    private func mixTick() {
        followBeats()
        if mixing { mixStep(); return }
        // The next track's level was matched to the last one's for the mix; it eases back to its own over 20 s.
        if let e = trimEase, let knob = avp.currentItem.flatMap({ items[ObjectIdentifier($0)]?.knob }) {
            let k = Float(min(1, (ProcessInfo.processInfo.systemUptime - e.at) / 20))
            knob.trimDB = k >= 1 ? 0 : e.from * (1 - k * k * (3 - 2 * k))
            if k >= 1 { trimEase = nil }
        }
        guardSound()
        guard transition != .none, let cur = current, let sp = spare, queue.indices.contains(sp.index),
              avp.currentItem != nil, cur.id != spareBlocked else { publish(nil); return }
        let next = queue[sp.index]
        let d = duration
        guard d >= 45 else { publish(nil); return }
        if let pl = plan, pl.current != cur.id || pl.next != next.id || pl.kind != transition || abs(pl.duration - d) > 1.5 {
            plan = nil; cued = false; cuedForRender = false
        }
        guard let pl = plan else {
            startPlanning(cur, next, d)
            publish(Mix(kind: transition, next: next, phase: .preparing)); return
        }
        let pos = Self.time(avp)
        if pos > pl.start + 1.5 { publish(nil); return }
        publish(Mix(kind: pl.kind, next: next, phase: .ready, start: pl.start, end: pl.end, nextStart: pl.nextStart, nextEnd: pl.nextEnd,
                    swap: pl.swap, label: pl.label))
        // The rendered automix: render it, get its player ready, cue the next track where the piece ends.
        if pl.rendered {
            prepareRender(pl)
            if let r = rendered?.result, rendered?.key == pl.key {
                if mixDeck == nil { makeMixDeck(r) }
                if let md = mixDeck, !mixDeckPrerolled, md.currentItem?.status == .readyToPlay {
                    mixDeckPrerolled = true
                    md.preroll(atRate: 1)
                }
                if !cuedForRender, sp.item.status == .readyToPlay {
                    cuedForRender = true; cued = false
                    let knob = items[ObjectIdentifier(sp.item)]?.knob
                    knob?.restAll(); knob?.trimDB = pl.trimIn
                    // Quiet until the piece's last moments, then up as the piece fades: the same samples, so no seam.
                    knob?.setFade(.init(from: r.exit - r.fade, to: r.exit, out: false))
                    sp.player.automaticallyWaitsToMinimizeStalling = false
                    // Its audio loaded and ready where it will start, so the start on the piece's clock lands on time
                    // (a deck that only seeked can start late, and then the piece ends before it is heard).
                    let deck = sp.player
                    deck.seek(to: CMTime(seconds: r.exit - r.fade - 0.25, preferredTimescale: 44100), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] done in
                        MainActor.assumeIsolated {
                            guard done, let self, self.cuedForRender, self.spare?.player === deck, deck.rate == 0, deck.status == .readyToPlay else { return }
                            deck.preroll(atRate: 1) { ok in if !ok { NSLog("YMUC mix: the next track's deck did not preroll") } }
                        }
                    }
                }
                // In: the piece starts on the playing track's sample at its entry, on the same clock.
                if cuedForRender, mixDeckPrerolled, let md = mixDeck, playing, avp.rate == 1,
                   pos >= r.entry - 0.6, pos < r.entry - 0.1, let tb = avp.currentItem?.timebase {
                    let host = CMSyncConvertTime(CMTime(seconds: r.entry, preferredTimescale: 44100), from: tb, to: CMClockGetHostTimeClock())
                    md.setRate(1, time: .zero, atHostTime: host)
                    avp.currentItem.flatMap { items[ObjectIdentifier($0)]?.knob }?.setFade(.init(from: r.entry, to: r.entry + r.fade, out: true))
                    mixing = true; renderLive = true; outMuted = false; spareRunning = false
                    NSLog("YMUC mix: rendered piece in at %.3f", r.entry)
                    return
                }
                // Missed its moment (a seek into it): it plays live.
                if pos < r.entry - 0.1 { return }
            } else if rendered?.done != true, pos < pl.start {
                return
            }
        }
        // A live mix: the crossfade, or an automix whose piece is not there (it plays without the tempo glide).
        if !cued, sp.item.status == .readyToPlay {
            cued = true; cuedForRender = false
            sp.player.automaticallyWaitsToMinimizeStalling = true
            let knob = items[ObjectIdentifier(sp.item)]?.knob
            knob?.restAll()
            knob?.set(pl.script.levels(pl.inAt).inn.knobs)
            sp.player.seek(to: CMTime(seconds: pl.nextStart, preferredTimescale: 1000), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        if cued, playing, avp.rate != 0, pos >= pl.start {
            mixing = true
            sp.player.volume = 0
        }
    }

    /// Renders the automix of this plan, once, in the background.
    private func prepareRender(_ pl: MixPlan) {
        let key = pl.key
        guard rendered?.key != key else { return }
        dropRender()
        rendered = (key, nil, false)
        let outEntry = avp.currentItem.flatMap { items[ObjectIdentifier($0)] }
        let inEntry = spare.flatMap { items[ObjectIdentifier($0.item)] }
        let script = pl.script, entry = pl.start - 1
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("automix-\(UUID().uuidString).caf")
        rendering = Task {
            guard let o = await localFile(outEntry), let i = await localFile(inEntry), !Task.isCancelled else {
                if rendered?.key == key { rendered = (key, nil, true) }
                return
            }
            let t0 = Date()
            let r = await Task.detached(priority: .utility) { await MixRenderer.render(out: o, inn: i, script: script, entry: entry, to: dest) }.value
            guard !Task.isCancelled, rendered?.key == key else { if let r { try? FileManager.default.removeItem(at: r.url) }; return }
            rendered = (key, r, true)
            NSLog("YMUC mix: rendered in %.1f s%@", Date().timeIntervalSince(t0), r == nil ? " — failed, it will play live" : "")
            #if DEBUG
            // A copy of each piece for checking how it sounds (Debug builds only).
            if let r, let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                let copy = docs.appendingPathComponent("mix-\(pl.current)-\(pl.next)-\(pl.label).caf")
                try? FileManager.default.removeItem(at: copy); try? FileManager.default.copyItem(at: r.url, to: copy)
            }
            #endif
        }
    }

    private func makeMixDeck(_ r: MixRenderer.Result) {
        let p = AVPlayer(playerItem: AVPlayerItem(url: r.url))
        p.automaticallyWaitsToMinimizeStalling = false
        // At its end it holds (the hand-over follows within a tick), so the screen does not blink «paused».
        p.actionAtItemEnd = .none
        mixDeck = p; mixDeckPrerolled = false
        mixDeckStatus = p.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            let status = p.timeControlStatus
            MainActor.assumeIsolated {
                guard let self, p === self.mixDeck, self.renderLive else { return }
                self.playing = status != .paused
                self.buffering = status == .waitingToPlayAtSpecifiedRate
                self.updateNowPlaying()
            }
        }
    }

    /// Forgets the rendered piece and its player.
    private func dropRender() {
        rendering?.cancel(); rendering = nil
        mixDeckStatus?.invalidate(); mixDeckStatus = nil
        mixDeck?.pause(); mixDeck?.replaceCurrentItem(with: nil); mixDeck = nil
        mixDeckPrerolled = false; renderLive = false; spareRunning = false; cuedForRender = false
        if let url = rendered?.result?.url { try? FileManager.default.removeItem(at: url) }
        rendered = nil
    }

    private func startPlanning(_ cur: Track, _ next: Track, _ d: Double) {
        let kind = transition
        let key = "\(cur.id)>\(next.id):\(kind.rawValue):\(Int(d / 2))"
        if let p = plans[key] { plan = p; return }
        guard planningKey != key else { return }
        planning?.cancel()
        planningKey = key
        if kind == .crossfade {
            let end = d - 0.25
            let p = MixPlan(current: cur.id, next: next.id, kind: kind, duration: d, start: end - 6, swap: end - 3, end: end, nextStart: 0, inAt: end - 6,
                            rate: 1, beat: 0, aligned: false, style: .fade)
            plans[key] = p; plan = p; planningKey = nil
            return
        }
        let outEntry = avp.currentItem.flatMap { items[ObjectIdentifier($0)] }
        let inEntry = spare.flatMap { items[ObjectIdentifier($0.item)] }
        planning = Task {
            // Both tracks are analysed from their files: a stream comes into the cache whole within seconds.
            let outFile = await localFile(outEntry)
            let inFile = await localFile(inEntry)
            var out: Features?, inn: Features?
            // Dance music blends over up to 28 bars: more of both is heard.
            let long = GenreClass.pair(cur.genre, next.genre) == .dance
            if let outFile { out = await Analyzer.analyze(outFile, from: d - (long ? 130 : 90), to: d, ending: true) }
            if let inFile { inn = await Analyzer.analyze(inFile, from: 0, to: long ? 110 : 75, ending: false) }
            guard !Task.isCancelled, planningKey == key else { return }
            let p = Self.automix(cur, next, d, out, inn)
            if plans.count > 20 { plans.removeAll() }
            plans[key] = p; plan = p; planningKey = nil
        }
    }

    private func localFile(_ e: Entry?) async -> URL? {
        guard let e, let app else { return nil }
        for _ in 0..<60 {
            switch e.source {
            case .file(let u): return u
            case .remote(_, let key?): if let f = app.store.cachedFile(key) { return f }
            case .remote(_, nil): return nil
            }
            try? await Task.sleep(for: .milliseconds(500))
            if Task.isCancelled { return nil }
        }
        return nil
    }

    /// The most a track's tempo is changed (past it the stretch is heard), and the score a blend needs.
    private static let maxStretch = 0.08, confidenceMin = 0.55

    /// The kind of music, from the album's genre on Yandex: how long a blend it takes and which DJ effect suits it.
    /// Dance music mixes over long phrases, rap over a few bars (or a cut), pop in between; rock, acoustic and
    /// classical music is not beatmatched at all. Same as Android's.
    enum GenreClass: Int, Comparable {
        case acoustic, rock, hiphop, pop, dance
        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
        /// The kind of mix a genre gets, read off its family on `GenreTree` (the one list of genres for both rules).
        init?(_ genre: String?) {
            guard let f = GenreTree.family(genre) else { return nil }
            switch f {
            case .acoustic: self = .acoustic
            case .rock: self = .rock
            case .urban: self = .hiphop
            case .electronic: self = .dance
            case .pop: self = .pop
            }
        }
        /// For a pair: the stricter of the two known kinds (pop when neither is known).
        static func pair(_ a: String?, _ b: String?) -> GenreClass { [Self(a), Self(b)].compactMap { $0 }.min() ?? .pop }
        /// How many bars the next track leads in before the swap, longest first (with the tail after the swap, a dance
        /// blend runs 19–28 bars, rap 6–10, the rest 10–19).
        var leads: [Int] { switch self { case .dance: [24, 16]; case .hiphop: [8, 4]; default: [16, 8] } }
        /// The overlap (bars) that scores full marks.
        var fullBars: Double { switch self { case .dance: 28; case .hiphop: 6; default: 16 } }
        var name: String { switch self { case .acoustic: "acoustic"; case .rock: "rock"; case .hiphop: "hiphop"; case .pop: "pop"; case .dance: "dance" } }
    }

    /// How well two genres go together, 0…1, on a tree of families: the same genre 1, the same family (rap and
    /// R&B, house and techno) 0.85, neighbouring families (pop and dance, pop and rap, rap and dance) 0.6–0.65, pop
    /// and rock 0.5, the rest less; unknown 0.75. Below 0.4 two tracks are not blended, below 0.7 only the shorter
    /// blend is tried. `GenreClass` (the mix's style) is read off the same families. Same as Android's.
    enum GenreTree {
        enum Family: Int { case acoustic, rock, urban, electronic, pop }
        static func family(_ genre: String?) -> Family? {
            guard let g = genre?.lowercased(), !g.isEmpty else { return nil }
            func has(_ w: [String]) -> Bool { w.contains { g.contains($0) } }
            if has(["classical", "jazz", "folk", "bard", "blues", "country", "soundtrack", "acoustic", "ambient", "romance", "newage", "lounge"]) { return .acoustic }
            if has(["rock", "metal", "punk", "alternative", "grunge", "emo"]) { return .rock }
            if has(["rap", "hip", "trap", "phonk", "grime", "drill", "rnb", "soul", "funk"]) { return .urban }
            if has(["dance", "electr", "house", "techno", "trance", "dnb", "drum", "bass", "dubstep", "edm", "club", "disco", "breakbeat", "garage", "idm"]) { return .electronic }
            return .pop
        }
        static func compat(_ a: String?, _ b: String?) -> Double {
            guard let fa = family(a), let fb = family(b) else { return 0.75 }
            if a?.lowercased() == b?.lowercased() { return 1 }
            if fa == fb { return 0.85 }
            switch Set([fa, fb]) {
            case [.pop, .electronic], [.pop, .urban]: return 0.65
            case [.urban, .electronic]: return 0.6
            case [.rock, .acoustic], [.pop, .rock]: return 0.5
            case [.pop, .acoustic]: return 0.45
            default: return 0.3
            }
        }
    }

    /// A number in 0..<1 fixed by the pair of tracks (FNV-1a, then splitmix64): the same pair always mixes the same
    /// way (and on Android too), different pairs differently.
    static func seed(_ a: String, _ b: String, _ salt: String) -> Double {
        var h: UInt64 = 0xcbf29ce484222325
        for c in "\(a)>\(b)#\(salt)".utf8 { h ^= UInt64(c); h = h &* 0x100000001b3 }
        var z = h &+ 0x9e3779b97f4a7c15
        z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        z ^= z >> 31
        return Double(z >> 11) / 9007199254740992.0
    }

    /// Automix the way a DJ mixes; the same rules as `Mixer` in the Android app, which describes them in words.
    private static func automix(_ curT: Track, _ nextT: Track, _ d: Double, _ out: Features?, _ inn: Features?) -> MixPlan {
        let cur = curT.id, next = nextT.id
        let (trimIn, trimOut) = loudness(curT, nextT, out, inn)
        let cls = GenreClass.pair(curT.genre, nextT.genre)
        let outCls = GenreClass(curT.genre) ?? .pop
        // The DJ cut's effect follows this track's music: a roll for dance music, a tape stop for rap, an echo or a
        // gate in time (fixed by the pair) for the rest.
        let fx: MixScript.Fx = switch outCls {
        case .dance: .repeater
        case .hiphop: .tapeStop
        default: seed(cur, next, "fx") < 0.5 ? .gate : .echo
        }
        let genreFit = GenreTree.compat(curT.genre, nextT.genre)
        let genreNote = "genre \(curT.genre ?? "-")/\(nextT.genre ?? "-") → \(cls.name), fit \(String(format: "%.2f", genreFit))"
        // Where both sing over each other (in steps of half a second, on this track): this one's voice goes down there.
        // `inTime` maps this track's time to the next one's.
        func duckWindow(_ a: Double, _ b: Double, _ inTime: (Double) -> Double) -> (Double, Double)? {
            guard let o = out, let i = inn, o.voiceKnown, i.voiceKnown else { return nil }
            var w: (Double, Double)?
            var p = a
            while p < b { if o.voiced(p) && i.voiced(inTime(p)) { w = (w?.0 ?? p, min(b, p + 1)) }; p += 0.5 }
            guard let w, w.1 - w.0 >= 1 else { return nil }
            return (max(a, w.0 - 0.5), w.1)
        }
        func duckNote(_ w: (Double, Double)?) -> String { w.map { String(format: "%.1f-%.1f", $0.0, $0.1) } ?? "none" }
        // The tempo ratio, or of its double or half, whichever is nearest (a 70 BPM track mixes with a 140 one). The
        // playing track rides to the next one's tempo; past ±8 % that would be heard, so then no blend at all.
        var ratio0 = 1.0
        if let out, let inn, out.bpm > 0, inn.bpm > 0 {
            ratio0 = [1.0, 2.0, 0.5].map { out.bpm / (inn.bpm * $0) }.min { abs(log($0)) < abs(log($1)) }!
        }
        let stretchOk = (out?.bpm ?? 0) > 0 && (inn?.bpm ?? 0) > 0 && abs(log(ratio0)) <= log(1 + maxStretch)
        // Where this track's music ends: its loud part, or where Yandex says it starts to fade.
        // Trusted only if the file is as long as Yandex says (within 3 s): else its times may not be this file's.
        let durationSure = curT.durationMs <= 0 || abs(Double(curT.durationMs) / 1000 - d) <= 3
        let fadeAt = durationSure ? curT.fadeOut.flatMap { $0 > d / 2 && $0 < d ? $0 : nil } : nil
        let outEnd = min(out?.bodyEnd ?? (d - 4), fadeAt ?? d, d - 1)
        // The last sound of the track: what follows is dead air, cut off.
        let lastSound = min(d - 0.3, out.map { $0.lastSound > d / 2 ? $0.lastSound + 0.3 : d } ?? d)
        // The track ends on its own: Yandex's fade-out, or a quiet tail of 3 s or more after the loud part.
        let natural: Double? = fadeAt ?? out.flatMap { $0.lastSound - $0.bodyEnd >= 3 ? $0.bodyEnd : nil }
        let earliest = max(d / 3, 20)

        // A smart crossfade, without any beat: where the track fades on its own, the next one comes in under its fade
        // (6–12 s, this one's level held up, its own fade does the rest); a track that ends loud gives 6 s under its
        // last sound. The silence at its end and at the next one's start is skipped. Tempos untouched.
        func fade(_ why: String) -> MixPlan {
            var start: Double, end: Double, shape: Float = 1
            if let n = natural, lastSound - n >= 3 {
                end = min(lastSound, n + 12); start = min(n, end - 6); shape = 0.5
            } else {
                end = lastSound; start = end - 6
            }
            start = max(start, min(earliest, end - 4))
            let nextStart = max(0, (inn?.firstSound ?? 0) - 0.1)
            // Plain for acoustic music and rock; the rest is filtered: this track thins out while the next one's bass waits.
            let flavor: MixScript.Flavor = cls <= .rock ? .plain : .filtered
            let duck = duckWindow(start, end) { nextStart + ($0 - start) }
            NSLog("YMUC automix plan: %@", "\(cur)→\(next) FADE \(String(format: "%.1f-%.1f", start, end)) (\(String(format: "%.1f", end - start)) s, \(shape < 1 ? "under its own fade" : "loud ending")) " +
                  "dead air cut at \(String(format: "%.1f", lastSound)) of \(String(format: "%.1f", d)) next from \(String(format: "%.2f", nextStart)), trim in \(String(format: "%.1f", trimIn)) dB, " +
                  "\(flavor == .filtered ? "filtered" : "plain"), voice duck \(duckNote(duck)); \(genreNote) — \(why)")
            var p = MixPlan(current: cur, next: next, kind: .automix, duration: d, start: start, swap: (start + end) / 2, end: end, nextStart: nextStart, inAt: start,
                            rate: 1, beat: out?.beat ?? 0.5, aligned: false, style: .fade, trimIn: trimIn, fadeShape: shape)
            p.flavor = flavor; p.duckFrom = duck?.0 ?? 0; p.duckTo = duck?.1 ?? 0
            return p
        }
        // When no blend fits: a DJ cut on a phrase (filter and the effect out, the next track in on a downbeat), as
        // Android's. Pop that ends on its own fades instead; rock and acoustic music always does.
        func fallback(_ why: String, _ best: Double? = nil) -> MixPlan {
            guard let o = out, o.hasGrid else { return fade(why) }
            // Without the next track's analysis its entry (a downbeat, the drop, the silence before its first sound)
            // is not known: a cut would land on a guess. It fades.
            guard inn != nil else { return fade("next track not analysed; \(why)") }
            // A cut counts bars of four beats: a waltz (on either side) fades instead.
            if o.meter != 4 || (inn?.meter ?? 4) != 4 { return fade("time signature \(o.meter)/4 and \(inn?.meter ?? 4)/4; \(why)") }
            if cls <= .rock { return fade("\(cls.name) music is not cut; \(why)") }
            if cls == .pop, natural != nil { return fade("it ends on its own; \(why)") }
            let bar = 4 * o.beat
            let sure = o.phraseSure >= 0.15
            let unit = sure ? 8 * bar : 4 * bar
            let x0 = sure ? o.phraseAtOrBefore(outEnd) : o.barAtOrBefore(outEnd)
            // Not in the middle of a sung line: up to two phrases earlier while a voice runs over the cut, else the
            // nearest bar before it where the voice rests. The voice not known: the last phrase start, as it is.
            var x = x0, shift = 0
            let phrases = (0...2).map { x0 - Double($0) * unit }
            let tries = phrases + (1...15).map { x0 - Double($0) * bar }.filter { b in !phrases.contains { abs(b - $0) < 0.001 } }
            for (k, c) in tries.enumerated() {
                if c - 4 * bar < earliest { continue }
                if !o.voiceKnown || (!o.voiced(c - 0.6) && !o.voiced(c + 0.3)) { x = c; shift = k; break }
            }
            if x - 4 * bar < earliest { return fade(why) }
            let end = min(x + 2 * bar, d - 0.3)
            var nextStart = 0.0, entry = "first downbeat"
            if let i = inn {
                // Its drop when it comes soon (dance music skips a longer intro too), else its first downbeat.
                let drop = i.hasGrid && (i.bodyStart - i.firstSound <= 16 || (GenreClass(nextT.genre) == .dance && i.bodyStart <= 48))
                if !i.hasGrid { nextStart = max(0, i.firstSound - 0.05) }
                else if drop { nextStart = max(i.firstSound, i.downbeat + ((i.bodyStart - i.downbeat) / i.beat).rounded() * i.beat); entry = "its drop" }
                else { nextStart = i.barAtOrAfter(i.firstSound) }
            }
            NSLog("YMUC automix plan: %@", "\(cur)→\(next) DJ cut \(String(format: "%.2f", x)) (filter from \(String(format: "%.2f", x - 4 * bar)), \(fx.rawValue) out to \(String(format: "%.2f", end))) " +
                  "phrase \(o.onPhrase(x)), try \(shift), voice at cut \(o.voiceKnown ? "\(o.voiced(x - 0.6) || o.voiced(x + 0.3))" : "unknown"); next from \(String(format: "%.2f", nextStart)) " +
                  "(\(entry)), trim in \(String(format: "%.1f", trimIn)) dB; \(genreNote) — \(why)\(best.map { String(format: " (best blend %.2f)", $0) } ?? "")")
            return MixPlan(current: cur, next: next, kind: .automix, duration: d, start: x - 4 * bar, swap: x, end: end, nextStart: nextStart, inAt: x,
                           rate: 1, beat: o.beat, aligned: false, style: .dj, trimIn: trimIn, fx: fx)
        }
        if cls == .acoustic { return fade("\(cls.name) music is not beatmatched") }
        guard let o = out, let i = inn else { return fallback("not analysed") }
        // Time signatures first: a waltz is not beatmatched (its bars are not this grid's), nor with a 4/4 track, nor
        // cut on bars of four beats when the tempos are apart. It fades.
        let meterNote = String(format: "meter %d/4 (%.2f/%.2f/%.2f) and %d/4 (%.2f/%.2f/%.2f)", o.meter, o.accents.r2, o.accents.r3, o.accents.r4,
                               i.meter, i.accents.r2, i.accents.r3, i.accents.r4)
        if o.meter != 4 || i.meter != 4 { return fade("time signature: \(meterNote)") }
        guard stretchOk else { return fallback(String(format: "tempo %.1f/%.1f is more than ±8 %% apart", o.bpm, i.bpm)) }
        guard o.hasGrid, i.hasGrid else { return fallback("no beat grid") }
        if genreFit < 0.4 { return fallback(String(format: "genres too far apart (%.2f)", genreFit)) }

        let beat = o.beat, bar = 4 * beat, phrase = 8 * bar
        let first = i.firstSound
        // A short track is not eaten up by its transitions: an overlap takes at most a quarter of either track.
        let nextD = nextT.durationMs > 0 ? Double(nextT.durationMs) / 1000 : d
        let maxLen = 0.25 * min(d, nextD)
        let drop = max(first, i.nearestBar(i.bodyStart))
        let nbar = 4 * i.beat
        // The swap (the basses change places) goes on the last phrase start before the end of the music.
        let swap0 = o.phraseSure >= 0.15 ? o.phraseAtOrBefore(outEnd) : o.barAtOrBefore(outEnd)
        // Genres a step apart (pop and rap, rock and pop: under 0.7 on the tree) get the shorter blend only.
        let shortGenre = genreFit < 0.7
        let leads = shortGenre ? [cls.leads.last!] : cls.leads
        // Both voices listened for: else the voice rules give nothing (neither a bonus nor a penalty).
        let voiceKnown = o.voiceKnown && i.voiceKnown

        // Where the basses may swap: the last phrase start before the end of the music (or up to two phrases
        // earlier), and the last section change if it is elsewhere.
        var swaps: [(at: Double, shift: Int, section: Bool)] = (0...2).map { (swap0 - Double($0) * phrase, $0, false) }
        if let s = o.sectionAtOrBefore(outEnd), s > earliest, !swaps.contains(where: { abs($0.at - s) < bar - 0.05 }) { swaps.append((s, 0, true)) }
        // Where the next track lands on the swap: its drop, a phrase either side, and its first section change past
        // its opening bars.
        var anchors: [(at: Double, section: Bool)] = []
        if let s = i.sectionAfter(first, minBars: 4), s < i.heardTo - 8 { anchors.append((s, true)) }
        for a in [drop, drop + 8 * nbar, drop - 8 * nbar] where a >= first && !anchors.contains(where: { abs($0.at - a) < 0.05 }) { anchors.append((a, false)) }

        struct Cand { let shift: Int, lead: Int; let start: Double, swap: Double, end: Double; var nextStart: Double; let hardMid: Bool
                      let midFrom: Double, midTo: Double; var rate: Double; let score: Double; let parts: String; let where_: String; let fit: String }
        var cands: [Cand] = []
        // Bars cut short: a lead over a stretch where this track's beat drops out (a break, a wandering tempo) is not
        // taken; only the shorter ones after it, if any.
        var skipped: [String] = []
        // Beats that do not hold over the mix itself (see below).
        var unsteady: [String] = []
        for sw in swaps {
            for lead in leads {
                let swap = sw.at, shift = sw.shift
                let start = swap - Double(lead) * bar
                guard start >= max(earliest, o.heardFrom) else { continue }
                if let back = o.skips(start, swap - 2 * bar) {
                    skipped.append(String(format: "%d bars to %.1f (beat back at %.1f)", lead, swap, back)); continue
                }
                let tail = max(2, Int((Double(lead) * 0.15 / 0.85).rounded()))
                let end = min(swap + Double(tail) * bar, d - 0.3)
                let len = end - start
                if len > maxLen { continue }
                for anchor in anchors {
                    var nextStart = anchor.at - (swap - start) * ratio0
                    if nextStart < 0 { nextStart += ceil(-nextStart / nbar) * nbar }
                    let landed = nextStart + (swap - start) * ratio0
                    let ns = nextStart
                    func inTime(_ p: Double) -> Double { ns + (p - start) * ratio0 }
                    // How steadily the beats hold where both are heard: this track from the mix start to its end, the
                    // next one over the same stretch on its own time. Unsteady (under 0.45, the beats would drift
                    // apart): not taken; shaky (under 0.65): only the shortest lead. Not measurable: no limit.
                    let fo = o.beatFit(start, end), fi = i.beatFit(inTime(start), inTime(end))
                    let fitText = [fo, fi].map { $0.map { String(format: "%.2f", $0) } ?? "-" }.joined(separator: "/")
                    if let f = [fo, fi].compactMap({ $0 }).min(), f < 0.45 || (f < 0.65 && lead != cls.leads.last!) {
                        unsteady.append(String(format: "%d bars to %.1f (%@)", lead, swap, fitText))
                        // O1, for the log only: what the split measures say where beatFit turned the plan down.
                        if unsteady.count <= 4 {
                            let so = o.gridStats(start, end), si = i.gridStats(inTime(start), inTime(end))
                            NSLog("YMUC automix O1: %@", String(format: "%d bars to %.1f turned down by beat fit %@ (%@); O1 would: %@; out %@; in %@",
                                  lead, swap, fitText, f < 0.45 ? "reject" : "short only", Features.o1Verdict(so, si), Features.o1Note(so), Features.o1Note(si)))
                        }
                        continue
                    }
                    for hard in [false, true] {
                        let m = o.barAtOrBefore(start + len / 2 + bar / 2)
                        let midFrom = hard ? m - beat / 2 : start + 0.35 * len
                        let midTo = hard ? m + beat / 2 : start + 0.65 * len
                        // Tempo: how far it rides. (How steady the beats are is the beat fit's alone, above.)
                        let tq = 1 - abs(log(ratio0)) / log(1 + maxStretch)
                        let t = 0.5 + 0.5 * tq
                        // Keys: only where both tracks' notes are heard together. A clean mid swap keeps them apart.
                        var h: Double?
                        // Keys that do not go together count for nothing where one of the two has hardly any notes
                        // (drums, a spoken part): there is no clash to hear.
                        var flat = false
                        if let a = o.notes(start, swap), let b = i.notes(inTime(start), inTime(swap)) {
                            h = Listen.harmony(a, b); flat = !Listen.tonal(a) || !Listen.tonal(b)
                        }
                        let hs = hard ? 0.75 : h.map { min(1, max(0, ($0 + 0.1) / 0.6)) } ?? (flat ? 0.9 : 0.7)
                        // Voices: seconds where both sing while both mids are up; with a clean swap, a line cut off at it.
                        var v = 0.0
                        if !hard { var p = midFrom; while p < midTo { if o.voiced(p) && i.voiced(inTime(p)) { v += 0.5 }; p += 0.5 } }
                        else { var p = m - 1; while p < m + 1 { if o.voiced(p) { v += 0.25 }; if i.voiced(inTime(p)) { v += 0.25 }; p += 0.5 } }
                        let vs = voiceKnown ? 1 - min(1, v / 3) : 0.75
                        // Phrases: the swap on this track's phrase (or section) and the next one landing on its own.
                        let ph = 0.5 * (sw.section || o.onPhrase(swap) ? 1 : 0.5) + 0.5 * (anchor.section || i.onPhrase(landed) ? 1 : 0.5)
                        let bars = (end - start) / bar
                        let ov = cls == .hiphop ? (bars <= 10 ? 1 : 0.5) : min(1, max(0, (bars - 4) / (cls.fullBars - 4)))
                        let sec = (sw.section ? 0.03 : 0) + (anchor.section ? 0.03 : 0)
                        // Loudness trend: a mix where this track is already getting quieter (into its outro) is better
                        // than one over a part still building up: up to ±0.04 for 6 dB down or up.
                        let trend = o.level(swap - 4 * bar, swap).flatMap { a in o.level(start - 4 * bar, start).map { a - $0 } } ?? 0
                        let tr = 0.04 * min(1, max(-1, -trend / 6))
                        // A voice leading in: the next track sings while its mids are still down (only a hiss of it is
                        // heard over this one): up to −0.08 for 4 s of it. It ends where `voices` starts counting (the
                        // mids' crossfade, or a second before a cut on a beat), so no second counts twice.
                        var lv = 0.0
                        if voiceKnown { var p = start; let upAt = hard ? m - 1 : midFrom; while p < upAt { if i.voiced(inTime(p)) { lv += 0.5 }; p += 0.5 } }
                        let lead_ = 0.08 * min(1, lv / 4)
                        // The score: the base (0.20…1.00) and then every adjustment once (−0.20…+0.10), 0.00…1.10 in all.
                        let base = 0.25 * t + 0.25 * hs + 0.25 * vs + 0.15 * ph + 0.10 * ov
                        let score = base + sec - 0.04 * Double(shift) + tr - lead_
                        let parts = String(format: "tempo %.2f keys %.2f(%@) voices %.2f(%.1fs) phrase %.2f overlap %.2f sections %.2f trend %+.1fdB(%+.2f) lead voice %.1fs(-%.2f)",
                                           t, hs, h.map { String(format: "%.2f", $0) } ?? "-", vs, v, ph, ov, sec, trend, tr, lv, lead_)
                        cands.append(Cand(shift: shift, lead: lead, start: start, swap: swap, end: end, nextStart: nextStart, hardMid: hard,
                                          midFrom: midFrom, midTo: midTo, rate: ratio0, score: score, parts: parts,
                                          where_: "\(sw.section ? "section" : "phrase") swap, next on \(anchor.section ? "its first section" : abs(anchor.at - drop) < 0.05 ? "its drop" : "a phrase by its drop")",
                                          fit: fitText))
                    }
                }
            }
        }
        let skipNote = skipped.isEmpty ? "" : "; skipped beats cut: " + skipped.joined(separator: ", ")
        let unsteadyNote = unsteady.isEmpty ? "" : "; unsteady beat: " + unsteady.prefix(4).joined(separator: ", ") + (unsteady.count > 4 ? " and \(unsteady.count - 4) more" : "")
        guard let top = cands.map(\.score).max() else {
            return fallback(unsteady.isEmpty ? "no room for \(leads.last!) bars\(skipNote)" : "unsteady beat\(unsteadyNote)\(skipNote)")
        }
        // The threshold, once, on the final scores: 0.55 and within 0.06 of the best; the 8 best of those go on.
        let passed = cands.filter { $0.score >= confidenceMin && $0.score >= top - 0.06 }.sorted { $0.score > $1.score }.prefix(8)
        guard !passed.isEmpty else { return fallback("low score", top) }
        // Beats checked: the onsets of both, laid on each other. This never changes a score. Confirmed: any offset
        // and slow drift are put right, a drift over 25 ms rules the plan out. Too faint to tell (rap, vocals over
        // little drums): not checked, which says nothing against the beat; such plans only come after checked ones.
        var ok: [(c: Cand, note: String, sure: Bool)] = []
        // O1, for the log only: the split measures over a plan's overlap, both tracks, next to its beat fit and how
        // its beats were checked.
        func o1Log(_ c: Cand, _ what: String) {
            let so = o.gridStats(c.start, c.end), si = i.gridStats(c.nextStart, c.nextStart + (c.end - c.start) * c.rate)
            NSLog("YMUC automix O1: %@", String(format: "%@ %d bars to %.1f score %.2f, beat fit %@; O1 would: %@; out %@; in %@",
                  what, c.lead, c.swap, c.score, c.fit, Features.o1Verdict(so, si), Features.o1Note(so), Features.o1Note(si)))
        }
        for var c in passed {
            let s = sync(o, i, start: c.start, swap: c.swap, nextStart: c.nextStart, rate: c.rate, beat: beat)
            o1Log(c, !s.sure ? "not checked" : s.drift > 0.025 ? String(format: "drift %.0f ms", s.drift * 1000) : String(format: "confirmed, drift %.0f ms", s.drift * 1000))
            if !s.sure {
                ok.append((c, String(format: "beats not checked (peak %.1fσ)", s.z), false)); continue
            }
            if s.drift > 0.025 { NSLog("YMUC automix: candidate %.2f rejected, beats drift %.0f ms", c.score, s.drift * 1000); continue }
            let r = c.rate * (1 + s.slope)
            if abs(log(r)) > log(1 + maxStretch) { continue }
            c.rate = r; c.nextStart += s.offset * r
            ok.append((c, String(format: "beats confirmed (peak %.1fσ): offset %.0f ms, drift %.0f ms fixed", s.z, s.offset * 1000, s.drift * 1000), true))
        }
        guard !ok.isEmpty else { return fallback("beats do not meet", top) }
        // As Apple's planner: beatmatched plans first (beats confirmed), if there are any; a draw only among plans
        // scored well enough (below 0.75 the best one is taken); and the draw goes over the plans laid out by their
        // shape (longest first, then the latest swap), not by their scores, so that the two apps, whose scores differ
        // a little, still draw the same shape for the same pair.
        let sure = ok.contains { $0.sure }
        let preferred = ok.filter { $0.sure == sure }
        let best0 = preferred.map(\.c.score).max()!
        var pool = preferred.filter { $0.c.score >= best0 - 0.06 }
        var drawn = "best"
        if best0 >= 0.75 && pool.count > 1 {
            pool.sort { ($0.c.lead, -$0.c.shift, $0.c.swap, $0.c.hardMid ? 0 : 1) > ($1.c.lead, -$1.c.shift, $1.c.swap, $1.c.hardMid ? 0 : 1) }
            drawn = "drawn"
        } else { pool.sort { $0.c.score > $1.c.score } }
        let weights = pool.map { exp(($0.c.score - best0) / 0.03) }
        var u = drawn == "best" ? 0 : seed(cur, next, "pick") * weights.reduce(0, +), k = 0
        while k < pool.count - 1 && u >= weights[k] { u -= weights[k]; k += 1 }
        let (c, syncNote, _) = pool[k]
        let best = c.score
        o1Log(c, "chosen \(cur)→\(next) (\(sure ? "confirmed" : "not checked"))")
        // Beats confirmed: each bar of the mix pinned (see `pins`). Not checked: the offset is not known well enough
        // to pin anything.
        let pinned = sure ? pins(o, i, start: c.start, end: c.end, nextStart: c.nextStart, rate: c.rate, beat: beat)
                          : (pins: [], note: "beat pins: none (beats not checked)")
        // The voice duck only where both mids are up: before, the next one's voice is not heard (its mids are down);
        // after, this one's are gone. A mid swap on a beat leaves nothing to duck.
        let duck = c.hardMid ? nil : duckWindow(c.midFrom, c.midTo) { c.nextStart + ($0 - c.start) * c.rate }
        let flavor: MixScript.Flavor = cls == .dance ? .dance : cls == .hiphop ? .hiphop : .pop
        NSLog("YMUC automix plan: %@", "\(cur)→\(next) BLEND mix \(String(format: "%.1f-%.1f", c.start, c.end)) overlap \(String(format: "%.1f", c.end - c.start)) s " +
              "(\(Int(((c.end - c.start) / bar).rounded())) bars, lead \(c.lead)) swap \(String(format: "%.2f", c.swap)) (phrase \(o.onPhrase(c.swap)), \(c.shift) earlier; \(c.where_)) " +
              "mids \(c.hardMid ? "cut on a beat" : "crossfade") next from \(String(format: "%.2f", c.nextStart)) ratio \(String(format: "%.3f", c.rate)) " +
              "trim in \(String(format: "%.1f", trimIn)) out \(String(format: "%.1f", trimOut)) dB score \(String(format: "%.2f", best)) (\(drawn) \(k + 1) of \(pool.count)\(sure ? "" : ", none beatmatched")): \(c.parts); \(syncNote); \(pinned.note); beat fit \(c.fit); \(genreNote)\(shortGenre ? ", shorter blend" : ""); " +
              "\(meterNote); style \(flavor), echo \(String(format: "%.2f", MixScript.echo(beat))) s, voice duck \(duckNote(duck))\(voiceKnown ? "" : " (voice unknown)")\(skipNote)\(unsteadyNote)")
        var p = MixPlan(current: cur, next: next, kind: .automix, duration: d, start: c.start, swap: c.swap, end: c.end, nextStart: c.nextStart, inAt: c.start,
                        rate: Float(c.rate), beat: beat, aligned: true, style: .blend, midFrom: c.midFrom, midTo: c.midTo,
                        trimIn: trimIn, trimOut: trimOut)
        p.flavor = flavor; p.echoSec = MixScript.echo(beat); p.duckFrom = duck?.0 ?? 0; p.duckTo = duck?.1 ?? 0
        p.pins = pinned.pins
        let rel = release(i, from: c.nextStart + (c.end - c.start) * c.rate, rate: c.rate, voiceKnown: i.voiceKnown)
        p.relFrom = c.end + rel.wait; p.relLen = rel.len
        NSLog("YMUC automix: tempo back %@", rel.note)
        return p
    }

    /// When the next track's tempo goes back to its own after the mix: over 6.5 s, and only while its voice rests,
    /// so that the voice is not heard while the tempo moves. `from`: the next track's moment at the mix end; the wait
    /// and the length in this track's seconds (the next one runs `rate` of its own seconds per one of them).
    /// - Voice not known, or the tempo not changed (within 0.2 %): at the mix end, over 6.5 s.
    /// - Silent at the mix end: at once, over the voice's gap less half a second, 6.5 s at most and 2 s at least.
    /// - Singing at the mix end: from the first rest of a second or more within 8 s, over that rest (2…6.5 s); no
    ///   such rest: at the mix end, over 6.5 s (logged). Same as Android's.
    private static func release(_ i: Features, from: Double, rate: Double, voiceKnown: Bool) -> (wait: Double, len: Double, note: String) {
        let full = 6.5, least = 2.0, look = 8.0
        guard abs(rate - 1) > 0.002 else { return (0, 0, "not needed") }
        guard voiceKnown, i.heardTo > from + 1 else { return (0, full, String(format: "at the mix end over %.1f s (voice unknown)", full)) }
        // The voice second by second from the mix end on (on the next track's clock): where it rests and where it sings.
        func voiced(_ k: Int) -> Bool { i.voiced(from + Double(k)) }
        let span = Int(min(look + full + 1, i.heardTo - from))
        func gap(_ k0: Int) -> Int { var k = k0; while k < span && !voiced(k) { k += 1 }; return k - k0 }
        if !voiced(0) {
            let g = Double(gap(0)) / rate, len = min(full, max(least, g - 0.5))
            return (0, len, String(format: "at the mix end over %.1f s (voice rests %@)", len, gap(0) >= span ? "on" : String(format: "%.0f s", g)))
        }
        var k = 1
        while Double(k) <= look && k < span {
            if !voiced(k) && gap(k) >= 1 {
                let g = Double(gap(k)) / rate, len = min(full, max(least, g - 0.5))
                return (Double(k) / rate, len, String(format: "%.0f s after the mix end, in the voice's rest, over %.1f s", Double(k) / rate, len))
            }
            k += 1
        }
        return (0, full, String(format: "at the mix end over %.1f s (the voice does not rest within %.0f s)", full, look))
    }

    /// Beat pins over the mix (`start`…`end` on this track, both heard): in a window of two bars around each bar line,
    /// the next track's onsets are laid on this one's at every lag within half a beat, in half-hop steps (the onsets
    /// read between their frames). A bar counts if its best lag within ±60 ms of the plan stands 3σ or more above all
    /// those lags (as the beat check over the whole lead) and is not at the edge of the ±60 ms, and if it is within
    /// 12 ms of the median of it and its neighbours (a lone jump is a wrong match, not a tempo). The lags left are averaged with their neighbours, three at a time. Fewer than 3 bars:
    /// no pins. The pins start at 0 at the mix start (the offset is already put right) and change by at most 1 % of
    /// the speed. Same as Android's.
    private static func pins(_ o: Features, _ i: Features, start: Double, end: Double, nextStart: Double, rate: Double, beat: Double)
        -> (pins: [MixScript.Pin], note: String) {
        let bar = 4 * beat, hop = o.hop, maxLag = 0.06, step = hop / 2
        func read(_ f: Features, _ t: Double) -> Double {
            let x = (t - f.heardFrom) / f.hop, k = Int(x.rounded(.down))
            guard k >= 0, k + 1 < f.onset.count else { return 0 }
            let u = x - Double(k)
            return Double(f.onset[k]) * (1 - u) + Double(f.onset[k + 1]) * u
        }
        let a = max(start, o.heardFrom), b = min(end, o.heardTo)
        let n = Int(2 * bar / hop), lags = Int(maxLag / step), wide = max(lags + 1, Int(beat / 2 / step))
        var raw: [(at: Double, lag: Double)] = [], tried = 0
        var c = a + bar
        while c + bar <= b + 1e-6 {
            tried += 1
            let from = c - bar
            // The next track must be heard over the whole window too.
            guard nextStart + (from - start) * rate - Double(wide) * step >= i.heardFrom, nextStart + (c + bar - start) * rate + Double(wide) * step <= i.heardTo else { c += bar; continue }
            let x = (0..<n).map { read(o, from + Double($0) * hop) }
            let mx = x.reduce(0, +) / Double(n)
            var best = -2.0, bestK = 0, all: [Double] = []
            for k in -wide...wide {
                let lag = Double(k) * step
                let y = (0..<n).map { read(i, nextStart + (from + Double($0) * hop + lag - start) * rate) }
                let my = y.reduce(0, +) / Double(n)
                var dot = 0.0, xx = 0.0, yy = 0.0
                for j in 0..<n { let u = x[j] - mx, v = y[j] - my; dot += u * v; xx += u * u; yy += v * v }
                let r = xx > 0 && yy > 0 ? dot / (xx * yy).squareRoot() : 0
                all.append(r)
                if abs(k) <= lags && r > best { best = r; bestK = k }
            }
            let mean = all.reduce(0, +) / Double(all.count)
            let sd = (all.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(all.count)).squareRoot()
            if sd > 0 && (best - mean) / sd >= 3 && abs(bestK) < lags { raw.append((c, Double(bestK) * step)) }
            c += bar
        }
        var kept: [(at: Double, lag: Double)] = []
        for (j, p) in raw.enumerated() {
            let near = raw[max(0, j - 1)...min(raw.count - 1, j + 1)].map(\.lag).sorted()
            if abs(p.lag - near[near.count / 2]) <= 0.012 { kept.append(p) }
        }
        guard kept.count >= 3 else { return ([], "beat pins: none (\(kept.count) of \(tried) bars clear)") }
        let smooth = kept.indices.map { j -> (at: Double, lag: Double) in
            let w = kept[max(0, j - 1)...min(kept.count - 1, j + 1)]
            return (kept[j].at, w.map(\.lag).reduce(0, +) / Double(w.count))
        }
        var pins = [MixScript.Pin(at: start, shift: 0)]
        for p in smooth where p.at > pins[pins.count - 1].at {
            let last = pins[pins.count - 1], most = 0.01 * (p.at - last.at)
            pins.append(.init(at: p.at, shift: last.shift + min(most, max(-most, p.lag * rate - last.shift))))
        }
        let shifts = pins.map(\.shift)
        return (pins, String(format: "beat pins: %d of %d bars, shift %+.0f…%+.0f ms", kept.count, tried,
                             shifts.min()! * 1000, shifts.max()! * 1000))
    }

    /// Levels to make the next track as loud as this one: Yandex's loudness (r128), else the measured one, which only
    /// ever turns down. A quieter next track is not pushed past its peak; this one is turned down instead.
    private static func loudness(_ outT: Track, _ inT: Track, _ out: Features?, _ inn: Features?) -> (Float, Float) {
        var diff = 0.0
        if let a = outT.lufs, let b = inT.lufs { diff = a - b } else if let out, let inn { diff = min(0, out.loudDb - inn.loudDb) }
        let want = min(6, max(-9, diff))
        let room = max(0, -0.5 - (inT.peakDb ?? 0))
        let up = want > 0 ? min(want, room) : want
        return (Float(up), Float(want > up ? -(want - up) : 0))
    }

    /// Lays the next track's onsets on this one's over the whole lead and finds how late it is (within half a beat): the
    /// best lag must stand at least 3σ above the others to count. Then each half on its own, near that lag: the change
    /// between them is the drift, a small tempo error. Same as Android's.
    private static func sync(_ o: Features, _ i: Features, start: Double, swap: Double, nextStart: Double, rate: Double, beat: Double)
        -> (offset: Double, slope: Double, drift: Double, z: Double, sure: Bool) {
        let none = (offset: 0.0, slope: 0.0, drift: 0.0, z: 0.0, sure: false)
        let hop = o.hop
        let a = max(start, o.heardFrom), b = min(swap, o.heardTo)
        let n = Int((b - a) / hop)
        guard n >= 200 else { return none }
        let x = (0..<n).map { Double(o.onsetAt(a + Double($0) * hop)) }
        func corr(_ from: Int, _ to: Int, _ lag: Double) -> Double {
            let m = to - from
            let y = (0..<m).map { Double(i.onsetAt(nextStart + (a + Double(from + $0) * hop + lag - start) * rate)) }
            var mx = 0.0, my = 0.0
            for j in 0..<m { mx += x[from + j]; my += y[j] }
            mx /= Double(m); my /= Double(m)
            var dot = 0.0, xx = 0.0, yy = 0.0
            for j in 0..<m { let u = x[from + j] - mx, v = y[j] - my; dot += u * v; xx += u * u; yy += v * v }
            return xx > 0 && yy > 0 ? dot / (xx * yy).squareRoot() : 0
        }
        let maxLag = Int(beat / 2 / hop)
        let cs = (0...(2 * maxLag)).map { corr(0, n, Double($0 - maxLag) * hop) }
        guard let k = cs.indices.max(by: { cs[$0] < cs[$1] }) else { return none }
        let mean = cs.reduce(0, +) / Double(cs.count)
        let sd = (cs.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(cs.count)).squareRoot()
        let z = sd > 0 ? (cs[k] - mean) / sd : 0
        let lag = Double(k - maxLag) * hop
        func near(_ from: Int, _ to: Int) -> Double {
            lag + Double((-6...6).max(by: { corr(from, to, lag + Double($0) * hop) < corr(from, to, lag + Double($1) * hop) }) ?? 0) * hop
        }
        let l1 = near(0, n / 2), l2 = near(n / 2, n)
        let drift = l2 - l1
        NSLog("YMUC automix: sync lag %.0f ms corr %.2f peak %.1fσ, halves %.0f/%.0f ms", lag * 1000, cs[k], z, l1 * 1000, l2 * 1000)
        return (lag, drift / ((b - a) / 2), abs(drift), z, z >= 3.0)
    }

    private func mixStep() {
        guard let pl = plan, let sp = spare else { abortMix(); return }
        if renderLive, let r = rendered?.result, let md = mixDeck { renderStep(pl, sp, r, md); return }
        // A live mix: both decks at their own speed, the levels and controls of the script.
        let inn = sp.player
        let pos = Self.time(avp)
        // The next track plays from its moment on; pausing pauses both, and they carry on together.
        if avp.rate == 0 { if inn.rate != 0 { inn.pause() }; return }
        if pos >= pl.inAt, inn.rate == 0 { inn.playImmediately(atRate: 1) }
        let k = min(1, max(0, (pos - pl.start) / pl.length))
        let lv = pl.script.levels(pos)
        avp.volume = lv.out.volume; inn.volume = lv.inn.volume
        avp.currentItem.flatMap { items[ObjectIdentifier($0)]?.knob }?.set(lv.out.knobs)
        items[ObjectIdentifier(sp.item)]?.knob.set(lv.inn.knobs)
        let nd = sp.item.duration.seconds
        publish(Mix(kind: pl.kind, next: queue.indices.contains(sp.index) ? queue[sp.index] : (current ?? queue[0]), phase: .mixing,
                    start: pl.start, end: pl.end, nextStart: pl.nextStart, nextEnd: pl.nextEnd,
                    progress: k, nextPosition: pos >= pl.inAt ? Self.time(inn) : pl.nextStart, nextDuration: nd.isFinite && nd > 0 ? nd : 0,
                    swap: pl.swap, swapped: pos >= pl.swap, label: pl.label))
        if k >= 1 { handOver() }
    }

    /// The rendered mix plays: the screen follows the piece's map of both tracks; near its end the next track is
    /// started on the piece's clock, so it is already running, on the same sample, when the piece fades into it.
    private func renderStep(_ pl: MixPlan, _ sp: (player: AVQueuePlayer, item: AVPlayerItem, index: Int, id: String), _ r: MixRenderer.Result, _ md: AVPlayer) {
        let t = Self.time(md)
        // The piece has to be running: a piece that failed or stands still (while it should play) would leave only
        // the faded-out track, silence. Back to the track, where the piece had got to.
        let now = ProcessInfo.processInfo.systemUptime
        if md.currentItem?.status == .failed { NSLog("YMUC mix: the piece failed — back to the track"); abortMix(); return }
        if md.rate == 0 || t != pieceSeen.t || t >= r.duration - 0.05 { pieceSeen = (t, now) }
        else if now - pieceSeen.at > 1.2 { NSLog("YMUC mix: the piece stands still at %.2f — back to the track", t); pieceSeen = (-1, now); abortMix(); return }
        // The playing track's deck went quiet at the join: it rests now.
        if !outMuted, t >= r.fade + 0.15 { outMuted = true; avp.pause() }
        let pos = r.outAt(t)
        // Past the playing track's end (the next one's tempo going back to its own) the clock stops at the end.
        if seeking == 0 { position = duration > 0 ? min(pos, duration) : pos }
        let lead = 0.25
        let joinAt = r.duration - r.fade - lead
        if md.rate != 0, !spareRunning, t >= joinAt - 1, let tb = md.currentItem?.timebase {
            let at = max(joinAt, t + 0.1)
            let host = CMSyncConvertTime(CMTime(seconds: at, preferredTimescale: 44100), from: tb, to: CMClockGetHostTimeClock())
            sp.player.volume = 1
            sp.player.setRate(1, time: CMTime(seconds: r.exit - r.fade - lead + (at - joinAt), preferredTimescale: 44100), atHostTime: host)
            spareRunning = true; spareStart = (at, 0)
        }
        // A deck started on a host time is muted by AVFoundation for the start, and now and then that mute stays. Its
        // volume is changed (so it reaches the audio queue) just after the start, while its own fade still holds it
        // silent: so it is heard when the piece fades into it, and not only after the hand-over — that gap was heard.
        if spareRunning, spareStart.nudge < 2, t >= spareStart.at + 0.04 {
            if spareStart.nudge == 0 { sp.player.volume = 0.99; spareStart.nudge = 1 }
            else if t >= spareStart.at + 0.08 { sp.player.volume = 1; spareStart.nudge = 2 }
        }
        let k = min(1, max(0, (pos - pl.start) / pl.length))
        let ip = r.inAt(t)
        let nd = sp.item.duration.seconds
        publish(Mix(kind: pl.kind, next: queue.indices.contains(sp.index) ? queue[sp.index] : (current ?? queue[0]), phase: .mixing,
                    start: pl.start, end: pl.end, nextStart: pl.nextStart, nextEnd: pl.nextEnd,
                    progress: max(k, t / r.duration), nextPosition: ip >= 0 ? ip : pl.nextStart, nextDuration: nd.isFinite && nd > 0 ? nd : 0,
                    swap: pl.swap, swapped: pos >= pl.swap, label: pl.label, ramping: pl.rate != 1 && pos < pl.end))
        if t >= r.duration - 0.03, spareRunning {
            let expected = r.exit + (t - r.duration)
            NSLog("YMUC mix: next track's deck at %.3f (piece says %.3f), status %d", Self.time(sp.player), expected, sp.player.timeControlStatus.rawValue)
            handOver()
        }
    }

    /// The mix is over (or the track ended): the second deck, already playing the next track, becomes the player.
    private func handOver() {
        guard let sp = spare else { return }
        let old = avp
        mixing = false; spare = nil; plan = nil; cued = false
        dropRender()
        unbind(old)
        old.pause()
        old.removeAllItems()
        for k in items.keys where k != ObjectIdentifier(sp.item) { items[k]?.loader?.cancel(); items[k] = nil; itemStatus[k] = nil }
        avp = sp.player
        // The deck was started on a host time: AVFoundation mutes it for the start and unmutes it on its own. Its
        // volume is set again here (a change, so it reaches the audio queue), in case that unmute did not land.
        let deck = avp
        deck.volume = 0.99
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { MainActor.assumeIsolated { if deck.volume == 0.99 { deck.volume = 1 } } }
        avp.automaticallyWaitsToMinimizeStalling = true
        if let knob = items[ObjectIdentifier(sp.item)]?.knob {
            knob.rest()
            trimEase = knob.trimDB != 0 ? (knob.trimDB, ProcessInfo.processInfo.systemUptime) : nil
        }
        avp.actionAtItemEnd = repeatMode == .one ? .none : .advance
        bind(avp)
        let prev = current
        direction = 1
        index = queue.indices.contains(sp.index) && queue[sp.index].id == sp.id ? sp.index : (queue.firstIndex { $0.id == sp.id } ?? sp.index)
        let t = Self.time(avp)
        position = t.isFinite ? t : 0
        let d = sp.item.duration.seconds
        duration = d.isFinite && d > 0 ? d : Double(current?.durationMs ?? 0) / 1000
        playing = avp.rate != 0; buffering = false
        holdUntil = Date().addingTimeInterval(0.5)
        NSLog("YMUC mix: handed over at %.3f", position)
        afterMix("handed over")
        waveTransition(from: prev, auto: true)
        updateNowPlaying()
        preloadNext()
    }

    private func abortMix() {
        mixing = false
        if renderLive {
            // Back to the playing track, where the piece had got to.
            let md = mixDeck
            let wasPlaying = md.map { $0.rate != 0 } ?? false
            let pos = md.flatMap { m in rendered?.result.map { $0.outAt(Self.time(m)) } } ?? Self.time(avp)
            md?.pause(); md?.seek(to: .zero)
            mixDeckPrerolled = false
            renderLive = false; spareRunning = false
            avp.seek(to: CMTime(seconds: pos, preferredTimescale: 1000), toleranceBefore: .zero, toleranceAfter: .zero)
            if wasPlaying { avp.play() }
            playing = wasPlaying
        }
        avp.volume = 1
        avp.currentItem.flatMap { items[ObjectIdentifier($0)]?.knob }?.restAll()
        trimEase = nil
        if let sp = spare {
            items[ObjectIdentifier(sp.item)]?.knob.restAll()
            sp.player.pause(); sp.player.volume = 0
            sp.player.automaticallyWaitsToMinimizeStalling = true
            sp.player.seek(to: CMTime(seconds: plan?.nextStart ?? 0, preferredTimescale: 1000))
        }
        cued = false; cuedForRender = false
        publish(nil)
        afterMix("stopped")
    }

    /// After every mix: the playing deck at full volume, its controls at rest. Logged twice (with how loud the sound
    /// going out is) and put right if anything was left.
    private func afterMix(_ why: String) {
        for delay in [1.0, 4.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.mixing else { return }
                    let knob = self.avp.currentItem.flatMap { self.items[ObjectIdentifier($0)]?.knob }
                    let m = knob?.meter
                    NSLog("YMUC mix: after (%@, +%.0fs): volume %.2f rate %.2f status %d knob %@ sound in %.3f out %.3f heard %.1fs ago, spare %@",
                          why, delay, self.avp.volume, self.avp.rate, self.avp.timeControlStatus.rawValue, knob?.describe ?? "none",
                          m?.inn ?? -1, m?.out ?? -1, m.map { ProcessInfo.processInfo.systemUptime - $0.at } ?? -1,
                          self.spare.map { String(format: "volume %.2f rate %.2f", $0.player.volume, $0.player.rate) } ?? "none")
                    self.guardSound()
                }
            }
        }
    }

    @ObservationIgnored private var trimEase: (from: Float, at: Double)?
    @ObservationIgnored private var silentSince: Double = 0
    @ObservationIgnored private var lastKick: Double = 0
    @ObservationIgnored private var lastLevelLog: Double = 0
    @ObservationIgnored private var repairsSeen: (item: ObjectIdentifier?, count: Int) = (nil, 0)

    /// Outside a mix nothing of it may stay on: the playing deck at full volume, its controls at rest. And if it plays
    /// but no sound has gone through it for a while, its audio is started again where it is.
    private func guardSound() {
        guard !mixing, let item = avp.currentItem else { return }
        let knob = items[ObjectIdentifier(item)]?.knob
        if (avp.volume != 1 && avp.volume != 0.99) || knob?.atRest == false {
            NSLog("YMUC mix: left over after a mix (volume %.2f, knob %@) — reset", avp.volume, knob?.describe ?? "none")
            avp.volume = 1; knob?.rest()
        }
        if trimEase == nil, let knob, knob.trimDB != 0 { NSLog("YMUC mix: level left at %.1f dB — reset", knob.trimDB); knob.trimDB = 0 }
        let now = ProcessInfo.processInfo.systemUptime
        if let knob {
            let r = knob.repairs, id = ObjectIdentifier(item)
            if repairsSeen.item != id { repairsSeen = (id, 0) }
            if r > repairsSeen.count { NSLog("YMUC mix: the sound went off the numbers (%d times on this track) — filters started again", r); repairsSeen.count = r }
            if now - lastLevelLog > 10, avp.timeControlStatus == .playing {
                lastLevelLog = now
                let m = knob.meter
                NSLog("YMUC level: at %.1f volume %.2f in %.3f out %.3f, %@", Self.time(avp), avp.volume, m.inn, m.out, knob.describe)
            }
        }
        guard let m = knob?.meter, m.at > 0, avp.timeControlStatus == .playing, seeking == 0 else { silentSince = 0; return }
        let stuck = now - m.at > 2.5 || (m.inn > 0.02 && m.out < 0.0005)
        if !stuck { silentSince = 0; return }
        if silentSince == 0 { silentSince = now; return }
        if now - silentSince > 1.5, now - lastKick > 10 {
            lastKick = now; silentSince = 0
            NSLog("YMUC mix: playing without sound (heard %.1fs ago, in %.3f out %.3f) — restarting the audio", now - m.at, m.inn, m.out)
            knob?.rest(); avp.volume = 1
            seek(Self.time(avp))
        }
    }

    // MARK: Lock screen
    private func remoteCommands() {
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.resume() }; return .success }
        c.pauseCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.pause() }; return .success }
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
