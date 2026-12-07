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

    private enum MixStyle: String { case fade = "Кроссфейд", blend = "Бас-свап эквалайзером", echo = "Эхо и фильтр" }

    private struct MixPlan {
        let current: String, next: String, kind: Transition, duration: Double
        /// On the playing track: the mix starts, the next track takes over, the mix ends.
        let start: Double, swap: Double, end: Double
        /// Where the next track is cued, and when (on the playing track) it starts to play.
        let nextStart: Double, inAt: Double
        let rate: Float, beat: Double, aligned: Bool, style: MixStyle
        /// This track's speed once it has reached the next one's tempo.
        var outSpeed: Float = 1
        var length: Double { max(0.001, end - start) }
        var key: String { "\(current)>\(next):\(kind.rawValue):\(start)" }
        var script: MixScript {
            MixScript(start: start, swap: swap, end: end, inAt: inAt, nextStart: nextStart, beat: beat, rate: rate, outSpeed: outSpeed,
                      style: style == .blend ? .blend : style == .echo ? .echo : .fade)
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
                    swap: pl.swap, label: pl.style.rawValue))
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
                    knob?.rest()
                    // Quiet until the piece's last moments, then up as the piece fades: the same samples, so no seam.
                    knob?.setFade(.init(from: r.exit - r.fade, to: r.exit, out: false))
                    sp.player.automaticallyWaitsToMinimizeStalling = false
                    sp.player.seek(to: CMTime(seconds: r.exit - r.fade - 0.25, preferredTimescale: 44100), toleranceBefore: .zero, toleranceAfter: .zero)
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
            knob?.rest()
            if pl.kind == .automix { knob?.gainDB = -26 }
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
            if let outFile { out = await Analyzer.analyze(outFile, from: d - 60, to: d, ending: true) }
            if let inFile { inn = await Analyzer.analyze(inFile, from: 0, to: 60, ending: false) }
            guard !Task.isCancelled, planningKey == key else { return }
            let p = Self.automix(cur.id, next.id, d, out, inn)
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

    /// Automix the way a DJ mixes; see `Mixer` in the Android app for the same plan in words. The swap is the
    /// downbeat where this track's loud part ends and the next one's drop comes in. This track rides to the next one's tempo; matched ones
    /// blend (intro under the end without bass, bass swap, filter out); others echo out (filter sweep, last
    /// beat into an echo, the drop on the swap).
    private static func automix(_ cur: String, _ next: String, _ d: Double, _ out: Features?, _ inn: Features?) -> MixPlan {
        // The tempo ratio, or of its double or half, whichever is nearest (a 70 BPM track mixes with a 140 one).
        // Like a DJ riding the pitch: this track speeds up or slows down all the way to the next one's tempo
        // (up to ×1.5), and the next one comes in at its own; then the beats are laid on each other.
        var rate: Float = 1, outSpeed: Float = 1
        var ratio = 1.0
        if let out, let inn, out.bpm > 0, inn.bpm > 0 {
            ratio = [1.0, 2.0, 0.5].map { out.bpm / (inn.bpm * $0) }.min { abs(log($0)) < abs(log($1)) }!
        }
        let matched = out != nil && inn != nil && abs(log(ratio)) <= log(1.5)
        if matched { rate = Float(ratio); outSpeed = Float(1 / ratio) }
        let aligned = matched && out?.hasGrid == true && inn?.hasGrid == true
        let beat = (out?.beat ?? 0) > 0 ? out!.beat : 0.5
        let bar = 4 * beat
        let earliest = max(d / 3, 20)
        var swap = out.map { $0.hasGrid ? $0.nearestBar($0.bodyEnd) : $0.bodyEnd } ?? (d - 4)
        swap = min(d - 1, max(earliest + bar, swap))
        let first = inn?.firstSound ?? 0
        let drop = max(first, inn.map { $0.hasGrid ? $0.nearestBar($0.bodyStart) : $0.bodyStart } ?? first)
        let intro = drop - first
        let quietIntro = intro > 2 && (inn?.introDb ?? 0) <= -9
        // A layout: where the mix starts, where the next track comes in, where it ends, and where it is cued.
        struct Layout { var style: MixStyle; var start: Double; var inAt: Double; var end: Double; var nextStart: Double }
        func layout(_ style: MixStyle, lead: Double, tail: Double, under: Bool) -> Layout {
            let start: Double, inAt: Double, end: Double
            if style == .blend {
                start = max(earliest, swap - lead * bar); inAt = start
                end = min(swap + tail * bar, d - 0.3)
            } else {
                // With the tempo to ride, the mix takes at least 4 bars (8 without an intro), for the glide.
                if under { start = max(earliest, swap - min(8, max(matched ? 4 : 1, (intro / bar).rounded(.down))) * bar) }
                else if matched { start = max(earliest, swap - 8 * bar) }
                else { start = swap - bar }
                inAt = under ? start : swap - 0.3
                end = min(swap + 2.5, d - 0.3)
            }
            var nextStart = drop - (swap - inAt) * Double(rate)
            if nextStart < 0 {
                let nbar = (inn?.beat ?? 0) > 0 ? inn!.beat * 4 : bar * Double(rate)
                nextStart = aligned ? nextStart + ceil(-nextStart / nbar) * nbar : 0
            }
            return Layout(style: style, start: start, inAt: inAt, end: end, nextStart: nextStart)
        }
        // Where the next track is when this one is at `p` (its drop is on the swap).
        func inTime(_ l: Layout, _ p: Double) -> Double {
            p < swap ? l.nextStart + (p - l.inAt) * Double(rate) : drop + (p - swap)
        }
        // How long both voices sound together before and after the swap. After an echo's swap only its echo is left.
        func voices(_ l: Layout) -> (before: Double, after: Double) {
            guard let out, let inn, !out.voice.isEmpty, !inn.voice.isEmpty else { return (0, 0) }
            var before = 0.0, after = 0.0
            var p = max(l.inAt, l.start)
            while p < (l.style == .echo ? swap : l.end) {
                if out.voiced(p) && inn.voiced(inTime(l, p)) { if p < swap { before += 0.5 } else { after += 0.5 } }
                p += 0.5
            }
            return (before, after)
        }
        // How well the notes of what plays together go together (nil: one of them is drums or noise, or unheard).
        func harmony(_ l: Layout) -> Double? {
            let from = max(l.inAt, l.start), to = l.style == .echo ? swap : min(l.end, swap + 2 * bar)
            guard to - from >= 2, let a = out?.notes(from, to), let b = inn?.notes(inTime(l, from), inTime(l, to)) else { return nil }
            return Listen.harmony(a, b)
        }
        // A DJ keeps a long blend for tracks whose keys go together and whose voices don't overlap: clashing notes
        // get the short way (the echo, the next track on the swap); a voice over a voice gets a shorter lead and
        // tail, the echo if even 2 bars clash.
        var why = ""
        var l: Layout
        if aligned {
            let leadBars = min(8, max(4, (intro / (bar * Double(rate))).rounded(.down)))
            l = layout(.blend, lead: leadBars, tail: 4, under: true)
            if let h = harmony(l), h < 0.15 {
                why = String(format: "keys clash (%.2f)", h)
                l = layout(.echo, lead: 0, tail: 0, under: false)
            } else {
                if let h = harmony(l), h < 0.3 { l = layout(.blend, lead: min(leadBars, 4), tail: 2, under: true); why = String(format: "keys apart (%.2f)", h) }
                var v = voices(l)
                let alone = v
                for lead in [4.0, 2.0] where v.before > 1 && (l.inAt < swap - lead * bar - 0.01) {
                    l = layout(.blend, lead: lead, tail: (l.end - swap) / bar, under: true); v = voices(l)
                }
                if v.after > 1 { l = layout(.blend, lead: (swap - l.start) / bar, tail: 1, under: true); v = voices(l) }
                if v.before > 1 { why = "voices"; l = layout(.echo, lead: 0, tail: 0, under: false) }
                else if v != alone { why += why.isEmpty ? "voices" : ", voices" }
            }
        } else {
            l = layout(.echo, lead: 0, tail: 0, under: quietIntro)
            if quietIntro {
                if let h = harmony(l), h < 0.15 { why = String(format: "keys clash (%.2f)", h); l = layout(.echo, lead: 0, tail: 0, under: false) }
                else if voices(l).before > 1 { why = "voices"; l = layout(.echo, lead: 0, tail: 0, under: false) }
            }
        }
        let style = l.style, start = l.start, inAt = l.inAt, end = l.end, nextStart = l.nextStart
        let keys = "\(out?.notes(swap - 30, swap).map(Listen.key) ?? "?")→\(inn?.notes(drop, drop + 30).map(Listen.key) ?? "?")"
        let h = harmony(l).map { String(format: "%.2f", $0) } ?? "-"
        let v = voices(l)
        func share(_ f: Features?) -> String {
            guard let f, !f.voice.isEmpty else { return "-" }
            return "\(f.voice.filter { $0 >= 0.5 }.count * 100 / f.voice.count)%"
        }
        NSLog("YMUC automix listen: %@", "keys \(keys) harmony \(h) voice \(share(out))/\(share(inn)) together \(v.before)+\(v.after) s\(why.isEmpty ? "" : " — " + why)")
        NSLog("YMUC automix plan: %@", "\(cur)→\(next) \(style) mix \(Int(start))-\(Int(end)) swap \(String(format: "%.2f", swap)) next from \(String(format: "%.2f", nextStart)) plays at \(String(format: "%.2f", inAt)) drop \(String(format: "%.2f", drop)) ratio \(String(format: "%.3f", ratio)) speeds out \(String(format: "%.3f", outSpeed)) in \(String(format: "%.3f", rate))→1 bpm \(out?.bpm ?? 0)/\(inn?.bpm ?? 0) steady \(out?.steady ?? false)/\(inn?.steady ?? false)")
        return MixPlan(current: cur, next: next, kind: .automix, duration: d, start: start, swap: swap, end: end, nextStart: nextStart, inAt: inAt,
                       rate: rate, beat: beat, aligned: aligned, style: style, outSpeed: outSpeed)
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
                    swap: pl.swap, swapped: pos >= pl.swap, label: pl.style.rawValue))
        if k >= 1 { handOver() }
    }

    /// The rendered mix plays: the screen follows the piece's map of both tracks; near its end the next track is
    /// started on the piece's clock, so it is already running, on the same sample, when the piece fades into it.
    private func renderStep(_ pl: MixPlan, _ sp: (player: AVQueuePlayer, item: AVPlayerItem, index: Int, id: String), _ r: MixRenderer.Result, _ md: AVPlayer) {
        let t = Self.time(md)
        // The playing track's deck went quiet at the join: it rests now.
        if !outMuted, t >= r.fade + 0.15 { outMuted = true; avp.pause() }
        let pos = r.outAt(t)
        if seeking == 0 { position = pos }
        let lead = 0.25
        let joinAt = r.duration - r.fade - lead
        if md.rate != 0, !spareRunning, t >= joinAt - 1, let tb = md.currentItem?.timebase {
            let at = max(joinAt, t + 0.1)
            let host = CMSyncConvertTime(CMTime(seconds: at, preferredTimescale: 44100), from: tb, to: CMClockGetHostTimeClock())
            sp.player.volume = 1
            sp.player.setRate(1, time: CMTime(seconds: r.exit - r.fade - lead + (at - joinAt), preferredTimescale: 44100), atHostTime: host)
            spareRunning = true
        }
        let k = min(1, max(0, (pos - pl.start) / pl.length))
        let ip = r.inAt(t)
        let nd = sp.item.duration.seconds
        publish(Mix(kind: pl.kind, next: queue.indices.contains(sp.index) ? queue[sp.index] : (current ?? queue[0]), phase: .mixing,
                    start: pl.start, end: pl.end, nextStart: pl.nextStart, nextEnd: pl.nextEnd,
                    progress: max(k, t / r.duration), nextPosition: ip >= 0 ? ip : pl.nextStart, nextDuration: nd.isFinite && nd > 0 ? nd : 0,
                    swap: pl.swap, swapped: pos >= pl.swap, label: pl.style.rawValue, ramping: pl.outSpeed != 1 && pos < pl.swap))
        if t >= r.duration - 0.03, spareRunning { handOver() }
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
        avp.volume = 1
        avp.automaticallyWaitsToMinimizeStalling = true
        items[ObjectIdentifier(sp.item)]?.knob.rest()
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
        avp.currentItem.flatMap { items[ObjectIdentifier($0)]?.knob }?.rest()
        if let sp = spare {
            items[ObjectIdentifier(sp.item)]?.knob.rest()
            sp.player.pause(); sp.player.volume = 0
            sp.player.automaticallyWaitsToMinimizeStalling = true
            sp.player.seek(to: CMTime(seconds: plan?.nextStart ?? 0, preferredTimescale: 1000))
        }
        cued = false; cuedForRender = false
        publish(nil)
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
