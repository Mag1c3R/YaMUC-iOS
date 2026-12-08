import Foundation
import AVFoundation
import os

/// «Переход между треками».
enum Transition: String, CaseIterable, Identifiable {
    case none, crossfade, automix
    var id: String { rawValue }
    var title: String {
        switch self { case .none: "Без перехода"; case .crossfade: "Кроссфейд"; case .automix: "Автомикс" }
    }
    var subtitle: String {
        switch self {
        case .none: "Следующий трек начинается, когда закончится этот"
        case .crossfade: "Конец трека плавно перетекает в начало следующего, 6 секунд"
        case .automix: "Как у диджея: темп плавно подходит к темпу следующего трека, биты сводятся, вступление ложится под конец, на сильную долю меняется бас"
        }
    }
}

/// The transition into the next track, as the player screen shows it.
struct Mix: Equatable {
    enum Phase { case preparing, ready, mixing }
    var kind: Transition
    var next: Track
    var phase: Phase
    /// Where the mix starts and ends on the playing track, seconds.
    var start: Double = 0
    var end: Double = 0
    /// Where the next track starts and where it is when the mix ends, seconds.
    var nextStart: Double = 0
    var nextEnd: Double = 0
    /// 0…1 while mixing.
    var progress: Double = 0
    var nextPosition: Double = 0
    var nextDuration: Double = 0
    /// Where on the playing track the next one takes over (the bass swap or the drop), seconds.
    var swap: Double = 0
    /// Past `swap`: the music is the next track's now.
    var swapped = false
    /// How it is mixed, for the screen: «Бас-свап эквалайзером», «Эхо и фильтр».
    var label = ""
    /// In the mix, before the swap: the tempo is gliding to the next track's.
    var ramping = false
}

/// The automix's DJ controls for one player item, read by the item's audio tap: bass (a low shelf at 180 Hz,
/// 0 untouched, −26 gone), filter (a high-pass, 0 off), the track itself (dry, 1 or 0) and an echo
/// (how much goes in, and its delay). The tap glides to whatever is set here, so nothing clicks.
final class BassKnob: @unchecked Sendable {
    /// The three bands of an isolator (0…1, 1 = untouched), the filter, the track itself and its echo, and the level
    /// (dB, to match the next track's loudness to the playing one's).
    struct Knobs { var low: Float = 1, mid: Float = 1, high: Float = 1, highPassHz: Float = 0, dry: Float = 1, echoSend: Float = 0, echoSec: Float = 0.5, trimDB: Float = 0
        /// The DJ effects: a beat repeat (the slice's length, s; 0 off), a tape stop (0…1: how far the tape has
        /// slowed; 0 off) and a gate in time (its step, s, 0 off, and how deep it cuts, 0…1).
        var repeatSec: Float = 0, tapeStop: Float = 0, gateSec: Float = 0, gateDepth: Float = 0 }
    private var lock = os_unfair_lock()
    private var value = Knobs()
    private func set(_ f: (inout Knobs) -> Void) { os_unfair_lock_lock(&lock); f(&value); os_unfair_lock_unlock(&lock) }
    private func get<T>(_ f: (Knobs) -> T) -> T { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return f(value) }
    var trimDB: Float { get { get { $0.trimDB } } set { set { $0.trimDB = newValue } } }
    func set(_ k: Knobs) { set { $0 = k } }

    /// A fade on the item's own clock, to the sample: out (1 to 0) or in (0 to 1) between `from` and `to` seconds of
    /// the track, and held after. It joins the track to the rendered automix without a seam.
    struct Fade: Sendable { var from: Double, to: Double, out: Bool }
    private var fadeValue: Fade?
    func setFade(_ f: Fade?) { os_unfair_lock_lock(&lock); fadeValue = f; os_unfair_lock_unlock(&lock) }

    /// Back to rest: the sound passes untouched (the level stays: it eases back on its own after a mix).
    func rest() { os_unfair_lock_lock(&lock); let t = value.trimDB; value = Knobs(); value.trimDB = t; fadeValue = nil; os_unfair_lock_unlock(&lock) }
    func restAll() { os_unfair_lock_lock(&lock); value = Knobs(); fadeValue = nil; os_unfair_lock_unlock(&lock) }
    var atRest: Bool {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        let v = value
        return v.low == 1 && v.mid == 1 && v.high == 1 && v.highPassHz == 0 && v.dry == 1 && v.echoSend == 0 && v.repeatSec == 0 && v.tapeStop == 0 && v.gateSec == 0 && fadeValue == nil
    }
    var describe: String {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        let f = fadeValue.map { String(format: " fade %@ %.1f-%.1f", $0.out ? "out" : "in", $0.from, $0.to) } ?? ""
        return String(format: "bands %.2f/%.2f/%.2f hp %.0f dry %.2f echo %.2f trim %.1f repeat %.3f tape %.2f gate %.3f/%.2f", value.low, value.mid, value.high, value.highPassHz,
                      value.dry, value.echoSend, value.trimDB, value.repeatSec, value.tapeStop, value.gateSec, value.gateDepth) + f
    }

    /// How loud the sound comes in and goes out (peaks, falling), and when sound last went through (uptime, s).
    private var meterValue: (inn: Float, out: Float, at: Double) = (0, 0, 0)
    /// How many times the audio thread found the sound off the numbers and started its filters again.
    private var repairValue = 0
    /// For the audio thread: skipped rather than waited for.
    func report(inn: Float, out: Float, repairs: Int = 0) {
        guard os_unfair_lock_trylock(&lock) else { return }
        meterValue = (max(inn, meterValue.inn * 0.9), max(out, meterValue.out * 0.9), ProcessInfo.processInfo.systemUptime)
        repairValue = repairs
        os_unfair_lock_unlock(&lock)
    }
    var repairs: Int { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return repairValue }
    var meter: (inn: Float, out: Float, at: Double) { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return meterValue }
    /// For the audio thread: never waits.
    func tryRead() -> (Knobs, Fade?)? {
        guard os_unfair_lock_trylock(&lock) else { return nil }
        defer { os_unfair_lock_unlock(&lock) }
        return (value, fadeValue)
    }
}

/// What the automix needs to know about a piece of a track: tempo, where beats and bars fall, where the music
/// is loud or silent. The ideas follow DJ automix tools (MZehren/Automix: cue points on downbeats;
/// walkywalker/automix: bars from beat tracking, drops from bass energy); the code is YaMUC's own.
struct Features {
    var beat: Double        // seconds; 0 when the tempo is not clear
    var downbeat: Double    // any «one» of a bar, seconds on the track
    var bpm: Double
    var confidence: Double
    var firstSound: Double
    var bodyStart: Double
    var bodyEnd: Double
    /// The tempo is the same over the whole piece and over its loud part: safe to beatmatch.
    var steady = false
    /// How loud the piece is before `bodyStart`, dB against its loud parts (−10 dB or less: a quiet intro).
    var introDb = 0.0
    /// From `heardFrom` seconds on the track: the notes (12 a second, see `Listen.chroma`) and how sure the
    /// classifier is of a voice (one a second, see `Listen.voice`).
    var heardFrom = 0.0
    var chroma: [Float] = []
    var voice: [Float] = []
    /// The voice was listened for. False: nothing is known about it (the voice rules are off), not "no voice".
    var voiceKnown = false
    /// A downbeat where an 8-bar phrase starts, and how clearly the music changes every 8 bars there (0…1; below
    /// ~0.15 the phrase grid is a guess and only the bars are to be trusted).
    var phrase = 0.0
    var phraseSure = 0.0
    /// The loud parts' level, dB (for loudness when Yandex does not give it).
    var loudDb = 0.0
    /// Onsets (kicks and hits) per `hop` seconds from `heardFrom`, for checking that two tracks' beats meet.
    var onset: [Float] = []
    var hop = 0.0116
    /// Where the music changes most (a new section: verse, chorus, drop), on bar lines, seconds on the track.
    var sections: [Double] = []
    /// The last moment with sound (less than 30 dB under the loud parts); the rest is silence.
    var lastSound = 0.0
    /// Beats in a bar: 4, or 3 when the bass clearly repeats every three beats (a waltz). And how the bass on the
    /// beats repeats every 2, 3 and 4 beats (correlations), for the log.
    var meter = 4
    var accents = (r2: 0.0, r3: 0.0, r4: 0.0)
    /// How loud each second from `heardFrom` is, dB against the loud parts.
    var levels: [Float] = []

    var hasGrid: Bool { beat > 0 }
    var heardTo: Double { heardFrom + Double(onset.count) * hop }
    /// The phrase start at or before `t` (a few ms late counts).
    func phraseAtOrBefore(_ t: Double) -> Double { hasGrid ? phrase + ((t - phrase + 0.03) / (beat * 32)).rounded(.down) * beat * 32 : t }
    /// The downbeat at or before `t`.
    func barAtOrBefore(_ t: Double) -> Double { hasGrid ? downbeat + ((t - downbeat + 0.03) / (beat * 4)).rounded(.down) * beat * 4 : t }
    /// `t` falls on a phrase start (within half a beat), with the phrase grid trusted.
    func onPhrase(_ t: Double) -> Bool {
        hasGrid && phraseSure >= 0.15 && abs(t - (phrase + ((t - phrase) / (beat * 32)).rounded() * beat * 32)) < beat / 2
    }
    /// The onset strength at `t` (0 outside what was heard).
    func onsetAt(_ t: Double) -> Float { let i = Int(((t - heardFrom) / hop).rounded()); return onset.indices.contains(i) ? onset[i] : 0 }
    /// The notes of `a`…`b` seconds on the track, summed; nil outside what was heard.
    func notes(_ a: Double, _ b: Double) -> [Float]? {
        let n = chroma.count / 12
        let i = max(0, Int((a - heardFrom).rounded(.down))), j = min(n, Int((b - heardFrom).rounded(.up)))
        guard j - i >= 2 else { return nil }
        var c = [Float](repeating: 0, count: 12)
        for s in i..<j { for p in 0..<12 { c[p] += chroma[s * 12 + p] } }
        return c
    }
    /// A voice is heard at `t` seconds on the track (false where nothing was heard).
    func voiced(_ t: Double) -> Bool {
        let i = Int((t - heardFrom).rounded(.down))
        return voice.indices.contains(i) && voice[i] >= 0.5
    }
    func nearestBar(_ t: Double) -> Double { hasGrid ? downbeat + ((t - downbeat) / (beat * 4)).rounded() * beat * 4 : t }
    func barAtOrAfter(_ t: Double) -> Double { hasGrid ? downbeat + ceil((t - downbeat - 0.03) / (beat * 4)) * beat * 4 : t }
    func beatAtOrAfter(_ t: Double) -> Double { hasGrid ? downbeat + ceil((t - downbeat - 0.03) / beat) * beat : t }
    /// How steadily the beat holds over `a`…`b`: the share of the grid's beats that land on a hit (an onset well above
    /// the average there, within 35 ms). Nil with no grid or under 8 beats heard. A low share: beats skipped or the
    /// tempo wandering, so a long beatmatched overlap would drift.
    func beatFit(_ a: Double, _ b: Double) -> Double? {
        guard hasGrid, !onset.isEmpty else { return nil }
        let lo = max(a, heardFrom), hi = min(b, heardTo)
        let i0 = Int(((lo - heardFrom) / hop).rounded()), i1 = Int(((hi - heardFrom) / hop).rounded())
        guard i1 - i0 > 8 else { return nil }
        var mean: Float = 0; for i in i0..<i1 { mean += onset[i] }; mean /= Float(i1 - i0)
        let w = max(1, Int((0.035 / hop).rounded()))
        var n = 0, hits = 0, t = beatAtOrAfter(lo)
        while t < hi {
            let c = Int(((t - heardFrom) / hop).rounded())
            var m: Float = 0
            for j in max(0, c - w)...min(onset.count - 1, c + w) { m = max(m, onset[j]) }
            n += 1; if m >= 1.5 * mean { hits += 1 }
            t += beat
        }
        return n >= 8 ? Double(hits) / Double(n) : nil
    }
    /// The open decision O1 (for the log only; `beatFit` still decides): whether the grid holds, apart from how many
    /// hits there are. Strong hits are the onset's peaks at 2× its median on `a`…`b` (and at least a tenth of its
    /// largest, so a quiet stretch gives no noise), 70 ms apart at least. `align`: the share of their strength within
    /// 35 ms of the grid's eighths. `drift`: how far those on the grid move off it from the start to the end (the
    /// Theil–Sen slope of their offsets, times the length), seconds. `presence`: the share of whole bars with a hit
    /// within 35 ms of a quarter (at a quarter of the strong hits there at least); `brk`: the longest run of bars without. Nil under 8 strong hits or 4 bars.
    struct GridStats {
        let align: Double, drift: Double, presence: Double, brk: Int, peaks: Int
        /// For the log only: how the strong hits keep to the grid's quarters, eighths and sixteenths whatever its
        /// phase (the strength-weighted resultant length of their phases, 0…1; about 1/√peaks by chance), and where
        /// they sit against the quarters on average (ms, + late).
        var r4 = 0.0, r8 = 0.0, r16 = 0.0, lag = 0.0
        /// For the log only, a drift that does not lean on the ±35 ms window: the stretch in four parts, in each the
        /// strength-weighted mean phase of all strong hits against the grid's eighths, unwrapped part to part; the
        /// spread of those offsets (seconds). Parts whose hits keep no eighth period (R under 0.3, or under 3 hits)
        /// are left out; nil when fewer than two parts are left.
        var drift2: Double? = nil
    }
    func gridStats(_ a: Double, _ b: Double) -> GridStats? {
        guard hasGrid, !onset.isEmpty else { return nil }
        let lo = max(a, heardFrom), hi = min(b, heardTo)
        let i0 = max(0, Int(((lo - heardFrom) / hop).rounded())), i1 = min(onset.count, Int(((hi - heardFrom) / hop).rounded()))
        guard i1 - i0 > 8, hi - lo >= 16 * beat else { return nil }
        let seg = onset[i0..<i1]
        let sorted = seg.sorted()
        let thr = max(2 * sorted[sorted.count / 2], 0.1 * (sorted.last ?? 0))
        guard thr > 0 else { return nil }
        let g = max(1, Int((0.07 / hop).rounded()))
        var peaks: [(t: Double, v: Double)] = []
        for i in i0..<i1 where onset[i] >= thr {
            var top = true
            for j in max(i0, i - g)...min(i1 - 1, i + g) where j != i { if onset[j] > onset[i] || (onset[j] == onset[i] && j < i) { top = false; break } }
            if top { peaks.append((heardFrom + Double(i) * hop, Double(onset[i]))) }
        }
        guard peaks.count >= 8 else { return nil }
        func off(_ t: Double, _ step: Double) -> Double { let k = ((t - downbeat) / step).rounded(); return t - (downbeat + k * step) }
        let on = peaks.filter { abs(off($0.t, beat / 2)) <= 0.035 }
        let align = on.reduce(0) { $0 + $1.v } / peaks.reduce(0) { $0 + $1.v }
        var slopes: [Double] = []
        for x in 0..<on.count { for y in (x + 1)..<max(x + 1, on.count) where on[y].t - on[x].t > 0.001 {
            slopes.append((off(on[y].t, beat / 2) - off(on[x].t, beat / 2)) / (on[y].t - on[x].t)) } }
        let drift = slopes.isEmpty ? 0 : abs(slopes.sorted()[slopes.count / 2]) * (hi - lo)
        // A bar counts as played only with a hit at a quarter of the strong ones on the grid (their 90th percentile)
        // at least: a pad or a voice in a break leaves faint peaks that may land on the grid by chance.
        let strong = on.isEmpty ? 0 : on.map(\.v).sorted()[on.count * 9 / 10]
        var bars = 0, hit = 0, run = 0, brk = 0, bar = barAtOrAfter(lo)
        while bar + 4 * beat <= hi + 0.001 {
            let has = on.contains { $0.v >= 0.25 * strong && $0.t >= bar - 0.035 && $0.t < bar + 4 * beat - 0.035 && abs(off($0.t, beat)) <= 0.035 }
            bars += 1; if has { hit += 1; run = 0 } else { run += 1; brk = max(brk, run) }
            bar += 4 * beat
        }
        guard bars >= 4 else { return nil }
        var stats = GridStats(align: align, drift: drift, presence: Double(hit) / Double(bars), brk: brk, peaks: peaks.count)
        let total = peaks.reduce(0) { $0 + $1.v }
        func phase(_ step: Double) -> (r: Double, mean: Double) {
            var c = 0.0, s = 0.0
            for p in peaks { let a = 2 * Double.pi * (p.t - downbeat) / step; c += p.v * cos(a); s += p.v * sin(a) }
            return (hypot(c, s) / total, atan2(s, c) / (2 * Double.pi) * step)
        }
        let q = phase(beat)
        stats.r4 = q.r; stats.lag = q.mean; stats.r8 = phase(beat / 2).r; stats.r16 = phase(beat / 4).r
        let step = beat / 2, part = (hi - lo) / 4
        var offs: [Double] = []
        for k in 0..<4 {
            let a0 = lo + Double(k) * part, a1 = a0 + part
            var c = 0.0, sn = 0.0, w = 0.0, n = 0
            for p in peaks where p.t >= a0 && p.t < a1 { let a = 2 * Double.pi * (p.t - downbeat) / step; c += p.v * cos(a); sn += p.v * sin(a); w += p.v; n += 1 }
            guard n >= 3, w > 0, hypot(c, sn) / w >= 0.3 else { continue }
            let o = atan2(sn, c) / (2 * Double.pi) * step
            if let last = offs.last { var d = o - last; d -= (d / step).rounded() * step; offs.append(last + d) } else { offs.append(o) }
        }
        if offs.count >= 2 { stats.drift2 = offs.max()! - offs.min()! }
        return stats
    }
    /// What O1 would decide for a mix from two tracks' stats (the worse of them): "reject", "short", "any", or
    /// "unknown" when neither was measured (one side unmeasured counts as at most "short"). For the log only.
    static func o1Verdict(_ a: GridStats?, _ b: GridStats?) -> String {
        func one(_ s: GridStats) -> Int { s.align < 0.6 || s.drift > 0.025 || s.brk >= 2 ? 0 : s.align < 0.8 || s.presence < 0.5 ? 1 : 2 }
        let known = [a, b].compactMap { $0 }
        guard !known.isEmpty else { return "unknown" }
        let v = min(known.map(one).min()!, known.count < 2 ? 1 : 2)
        return ["reject", "short", "any"][v]
    }
    static func o1Note(_ s: GridStats?) -> String {
        s.map { String(format: "align %.2f drift %.0f ms presence %.2f brk %d peaks %d [R 4/8/16 %.2f/%.2f/%.2f lag %+.0f ms drift2 %@]",
                       $0.align, $0.drift * 1000, $0.presence, $0.brk, $0.peaks, $0.r4, $0.r8, $0.r16, $0.lag * 1000,
                       $0.drift2.map { String(format: "%.0f ms", $0 * 1000) } ?? "-") } ?? "not measured"
    }
    /// How loud `a`…`b` is on average, dB against the loud parts; nil outside what was heard.
    func level(_ a: Double, _ b: Double) -> Double? {
        let i = max(0, Int((a - heardFrom).rounded(.down))), j = min(levels.count, Int((b - heardFrom).rounded(.up)))
        guard j > i else { return nil }
        return Double(levels[i..<j].reduce(0, +)) / Double(j - i)
    }
    /// Where the beat comes back after the last run of skipped beats in `a`…`b` (a whole bar of grid beats with no
    /// hit: a break, or the tempo wandering off the grid); nil when the beat holds all through.
    func skips(_ a: Double, _ b: Double) -> Double? {
        guard hasGrid, !onset.isEmpty else { return nil }
        let lo = max(a, heardFrom), hi = min(b, heardTo)
        let i0 = Int(((lo - heardFrom) / hop).rounded()), i1 = Int(((hi - heardFrom) / hop).rounded())
        guard i1 - i0 > 8 else { return nil }
        var mean: Float = 0; for i in i0..<i1 { mean += onset[i] }; mean /= Float(i1 - i0)
        let w = max(1, Int((0.035 / hop).rounded()))
        var run = 0, back: Double?, t = beatAtOrAfter(lo)
        while t < hi {
            let c = Int(((t - heardFrom) / hop).rounded())
            var m: Float = 0
            for j in max(0, c - w)...min(onset.count - 1, c + w) { m = max(m, onset[j]) }
            if m >= 1.5 * mean { run = 0 } else { run += 1; if run >= 4 { back = t + beat } }
            t += beat
        }
        return back
    }
    /// The first section change at least `minBars` bars after `t`, if any.
    func sectionAfter(_ t: Double, minBars: Double) -> Double? { sections.first { $0 >= t + minBars * 4 * beat - 0.03 } }
    /// The last section change at or before `t`, if any.
    func sectionAtOrBefore(_ t: Double) -> Double? { sections.last { $0 <= t + 0.03 } }
}

/// Where a whole track's beats hit, for the screen to pulse with: 0…1 per hop, jumping on each kick and dying away.
struct Pulse: Sendable {
    let hop: Double
    let curve: [Float]
    func at(_ t: Double) -> Float { let i = Int(t / hop); return curve.indices.contains(i) ? curve[i] : 0 }
}

enum Analyzer {
    /// Decodes a whole local audio file and finds its beats (well under a second). Nil on failure.
    nonisolated static func pulse(_ url: URL) async -> Pulse? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let rate = 22050.0
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ])
        reader.add(out)
        guard reader.startReading() else { return nil }
        var env = Envelope(rate: rate, start: 0)
        while let buffer = out.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            var length = 0
            var pointer: UnsafeMutablePointer<CChar>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer) == noErr, let pointer else { continue }
            pointer.withMemoryRebound(to: Float.self, capacity: length / 4) { p in for i in 0..<(length / 4) { env.add(p[i]) } }
        }
        guard env.all.count > 200 else { return nil }
        return Pulse(hop: env.hopS, curve: env.pulse())
    }

    /// Decodes `from`…`to` seconds of a local audio file and measures it. Nil on failure.
    /// `ending`: the piece is a track's end, so the loud part to check the tempo on is its last one.
    nonisolated static func analyze(_ url: URL, from: Double, to: Double, ending: Bool) async -> Features? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let rate = 22050.0
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ])
        reader.add(out)
        let start = max(0, from)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 1000), end: CMTime(seconds: to, preferredTimescale: 1000))
        guard reader.startReading() else { return nil }
        var env = Envelope(rate: rate, start: start)
        var pcm: [Float] = []
        pcm.reserveCapacity(Int((to - start) * rate) + 1)
        while let buffer = out.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            var length = 0
            var pointer: UnsafeMutablePointer<CChar>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer) == noErr, let pointer else { continue }
            pointer.withMemoryRebound(to: Float.self, capacity: length / 4) { p in
                for i in 0..<(length / 4) { env.add(p[i]) }
                pcm.append(contentsOf: UnsafeBufferPointer(start: p, count: length / 4))
            }
        }
        guard env.all.count > 200 else { return nil }
        var f = env.features(ending: ending)
        f.heardFrom = start
        f.chroma = Listen.chroma(pcm, rate: rate)
        if let v = Listen.voice(pcm, rate: rate) { f.voice = v; f.voiceKnown = true }
        return f
    }

    /// Per-hop loudness of the whole sound and of the bass (below ~150 Hz).
    private struct Envelope {
        let rate: Double
        let start: Double
        let hop: Int
        let hopS: Double
        private let a: Float
        private var low: Float = 0
        private var sumAll = 0.0, sumLow = 0.0, n = 0
        var all: [Float] = [], bass: [Float] = []

        init(rate: Double, start: Double) {
            self.rate = rate; self.start = start
            hop = max(64, Int((rate * 0.0116).rounded())); hopS = Double(hop) / rate
            a = Float(1 - exp(-2 * Double.pi * 150 / rate))
            all.reserveCapacity(4096); bass.reserveCapacity(4096)
        }

        mutating func add(_ x: Float) {
            low += a * (x - low)
            sumAll += Double(x * x); sumLow += Double(low * low); n += 1
            if n == hop { all.append(Float(sumAll / Double(n))); bass.append(Float(sumLow / Double(n))); sumAll = 0; sumLow = 0; n = 0 }
        }

        /// The beats as a pulse, like the big players do: a jump on every beat of the track's tempo, as big as the
        /// hit on that beat (a kick more, a quiet beat less, quiet parts least), dying away before the next one.
        /// The beats are the best chain of onsets about a beat apart (dynamic programming, after D. Ellis's beat
        /// tracker), so they stay on the beat through breaks and fills. Same as the Android app's.
        func pulse() -> [Float] {
            let n = all.count, fps = 1 / hopS
            var curve = [Float](repeating: 0, count: n)
            guard n >= 64 else { return curve }
            let fl = Double(max(all.max() ?? 0, 1e-9) * 1e-5)
            var o = [Double](repeating: 0, count: n)
            for i in 2..<n {
                let db = log(Double(bass[i]) + fl) - log(Double(bass[i - 2]) + fl)
                let da = log(Double(all[i]) + fl) - log(Double(all[i - 2]) + fl)
                o[i] = 0.7 * max(0, db) + 0.3 * max(0, da)
            }
            let period = tempo(o, 0, n, fps: fps).0
            guard period > 4 else { return curve }
            // Loudness over the second around each moment, against the loud parts.
            let w = Int((0.5 / hopS).rounded())
            var ca = [Double](repeating: 0, count: n + 1)
            for i in 0..<n { ca[i + 1] = ca[i] + Double(all[i]) }
            let loud = (0..<n).map { i -> Double in let lo = max(0, i - w), hi = min(n, i + w + 1); return 10 * log10((ca[hi] - ca[lo]) / Double(hi - lo) + 1e-12) }
            let ref = loud.sorted()[min(n - 1, Int(Double(n) * 0.9))]
            // The beat chain.
            let mean = o.reduce(0, +) / Double(n)
            let sd = (o.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(n)).squareRoot() + 1e-9
            var score = o.map { $0 / sd }
            var back = [Int](repeating: -1, count: n)
            let near = max(1, Int((period / 2).rounded())), far = Int((period * 2).rounded())
            let penalty = (0...far).map { g -> Double in g < near ? 0 : { let d = log(Double(g) / period); return 100 * d * d }() }
            if near < n {
                for t in near..<n {
                    var best = -Double.infinity, arg = -1
                    for tau in max(0, t - far)...(t - near) {
                        let sc = score[tau] - penalty[t - tau]
                        if sc > best { best = sc; arg = tau }
                    }
                    score[t] += best; back[t] = arg
                }
            }
            var t = max(0, n - Int(period.rounded()))
            for i in t..<n where score[i] > score[t] { t = i }
            var beats: [Int] = []
            while t >= 0 { beats.append(t); t = back[t] }
            beats.reverse()
            // How hard each beat hits.
            let hits = beats.map { b in (max(0, b - 2)...min(n - 1, b + 2)).map { o[$0] }.max() ?? 0 }
            let r = max(1e-9, hits.sorted()[min(hits.count - 1, Int(Double(hits.count) * 0.9))])
            let decay = Float(exp(-hopS / 0.12))
            var k = 0, v: Float = 0
            for i in 0..<n {
                v *= decay
                if k < beats.count, beats[k] == i {
                    let gate = min(1, max(0, (loud[i] - (ref - 18)) / 12))
                    v = max(v, Float((0.25 + 0.75 * min(1, hits[k] / r)) * gate)); k += 1
                }
                curve[i] = v
            }
            return curve
        }

        /// The tempo over hops `from`..<`to`: the beat in hops (0 if none) and how sure it is.
        private func tempo(_ onset: [Double], _ from: Int, _ to: Int, fps: Double) -> (Double, Double) {
            let count = to - from
            let minLag = Int(fps * 60 / 180), maxLag = min(Int(fps * 60 / 70), count / 3)
            guard maxLag > minLag + 2 else { return (0, 0) }
            var mean = 0.0; for i in from..<to { mean += onset[i] }; mean /= Double(count)
            var zero = 0.0; for i in from..<to { zero += (onset[i] - mean) * (onset[i] - mean) }
            var ac = [Double](repeating: 0, count: maxLag + 2)
            for lag in max(1, minLag - 1)...(maxLag + 1) {
                var s = 0.0
                for i in from..<(to - lag) { s += (onset[i] - mean) * (onset[i + lag] - mean) }
                ac[lag] = s
            }
            // The autocorrelation peak between 70 and 180 BPM, gently preferring ~120.
            var bestLag = -1, bestScore = 0.0
            for lag in minLag...maxLag {
                let x = log2(60 * fps / Double(lag) / 120) / 0.7
                let score = ac[lag] * exp(-0.5 * x * x)
                if score > bestScore { bestScore = score; bestLag = lag }
            }
            guard bestLag > 0, zero > 0 else { return (0, 0) }
            let y0 = ac[bestLag - 1], y1 = ac[bestLag], y2 = ac[bestLag + 1]
            let den = y0 - 2 * y1 + y2
            let d = den != 0 ? min(0.5, max(-0.5, 0.5 * (y0 - y2) / den)) : 0
            return (Double(bestLag) + d, y1 / zero)
        }

        func features(ending: Bool) -> Features {
            let count = all.count
            let fps = 1 / hopS
            let peak = max(all.max() ?? 0, 1e-9)
            let floor = Double(peak) * 1e-5
            var onset = [Double](repeating: 0, count: count)
            for i in 1..<count {
                let dl = log(Double(bass[i]) + floor) - log(Double(bass[i - 1]) + floor)
                let da = log(Double(all[i]) + floor) - log(Double(all[i - 1]) + floor)
                onset[i] = 0.6 * max(0, dl) + 0.4 * max(0, da)
            }
            // Loudness, smoothed over ~1 s, against the loud parts of this piece.
            let win = max(1, Int(fps.rounded()))
            var db = [Double](repeating: 0, count: count)
            var acc = 0.0
            for i in 0..<count {
                acc += Double(all[i]); if i >= win { acc -= Double(all[i - win]) }
                db[i] = 10 * log10(acc / Double(min(i + 1, win)) + 1e-12)
            }
            let ref = db.sorted()[min(count - 1, Int(Double(count) * 0.9))]
            let first = all.firstIndex { 10 * log10(Double($0) + 1e-12) > ref - 30 } ?? 0
            let bodyStart = db.firstIndex { $0 > ref - 6 }.map { max(first, $0 - win / 2) } ?? first
            let bodyEnd = db.lastIndex { $0 > ref - 8 } ?? (count - 1)
            let introDb = bodyStart - first < win ? 0 : db[first..<bodyStart].sorted()[(bodyStart - first) / 2] - ref

            // Tempo over the whole piece and over its loud part (the 30 s before its end, or after its start).
            // Rap and trap easily read as 2:3 of themselves; a beat that holds in both is one to mix on.
            let span = Int(30 * fps)
            let lo = ending ? max(0, bodyEnd - span) : bodyStart
            let hi = ending ? bodyEnd : min(count, bodyStart + span)
            let (pAll, cAll) = tempo(onset, 0, count, fps: fps)
            let (pBody, cBody) = Double(hi - lo) >= 12 * fps ? tempo(onset, lo, hi, fps: fps) : (0, 0)
            let steady = pAll > 0 && pBody > 0 && abs(pAll / pBody - 1) < 0.02 && cAll >= 0.06 && cBody >= 0.05
            let (period, conf) = steady || pBody <= 0 ? (pAll, cAll) : (pBody, cBody)

            var beat = 0.0, bpm = 0.0, down = 0.0
            var meter = 4, accents = (r2: 0.0, r3: 0.0, r4: 0.0)
            if period > 0 {
                var bestPhase = 0, phaseScore = -Double.infinity
                for p in 0..<max(1, Int(period)) {
                    var s = 0.0, t = Double(p)
                    while t < Double(count) {
                        let i = min(count - 1, Int(t.rounded()))
                        s += onset[i] + 0.5 * ((i > 0 ? onset[i - 1] : 0) + (i + 1 < count ? onset[i + 1] : 0))
                        t += period
                    }
                    if s > phaseScore { phaseScore = s; bestPhase = p }
                }
                var bestBar = 0, barScore = -1.0
                for j in 0..<4 {
                    var s = 0.0, t = Double(bestPhase) + Double(j) * period
                    while t < Double(count) { s += Double(bass[min(count - 1, Int(t.rounded()))]); t += 4 * period }
                    if s > barScore { barScore = s; bestBar = j }
                }
                beat = period * hopS; bpm = 60 / beat
                down = start + (Double(bestPhase) + Double(bestBar) * period) * hopS
                if conf < 0.06 { beat = 0 }
                // Time signature: the bass on every beat, and how it repeats every 2, 3 and 4 beats. In 4/4 the kick
                // comes back every 2 or 4 beats; a waltz's bass every 3, and much more than every 2 or 4.
                var acc: [Double] = []
                var bt = Double(bestPhase)
                while bt < Double(count) {
                    let c = Int(bt.rounded()); var m: Float = 0
                    for j in max(0, c - 2)...min(count - 1, c + 2) { m = max(m, bass[j]) }
                    acc.append(log(Double(m) + floor)); bt += period
                }
                if acc.count >= 32 {
                    // Against the 12 beats around each (a loud chorus or a quiet verse is not an accent).
                    let a = acc.indices.map { k -> Double in
                        let w = acc[max(0, k - 6)...min(acc.count - 1, k + 6)]
                        return acc[k] - w.reduce(0, +) / Double(w.count)
                    }
                    let zero = a.reduce(0) { $0 + $1 * $1 }
                    func r(_ l: Int) -> Double { zero > 0 ? (0..<(a.count - l)).reduce(0.0) { $0 + a[$1] * a[$1 + l] } / zero : 0 }
                    accents = (r(2), r(3), r(4))
                    if accents.r3 > 0.4 && accents.r3 > accents.r2 + 0.2 && accents.r3 > accents.r4 + 0.2 { meter = 3 }
                }
            }
            // Phrases: music changes every 8 bars (a new verse, the drop, the outro). Of the 8 ways to lay an 8-bar
            // grid on the bars, the one whose lines fall where the loudness and the bass change most. Same as Android.
            var phrase = down, phraseSure = 0.0, sections: [Double] = []
            if beat > 0 {
                let barH = 4 * period
                let h0 = (down - start) / hopS
                let d0 = h0 - (h0 / barH).rounded(.down) * barH
                let nb = Int((Double(count) - d0) / barH)
                if nb >= 12 {
                    var e = [Double](repeating: 0, count: nb), l = [Double](repeating: 0, count: nb)
                    for b in 0..<nb {
                        let a = Int((d0 + Double(b) * barH).rounded()), z = min(count, Int((d0 + Double(b + 1) * barH).rounded()))
                        var sa = 0.0, sl = 0.0
                        if z > a { for i in a..<z { sa += Double(all[i]); sl += Double(bass[i]) } }
                        e[b] = 10 * log10(sa / Double(max(1, z - a)) + 1e-12); l[b] = 10 * log10(sl / Double(max(1, z - a)) + 1e-12)
                    }
                    var sums = [Double](repeating: 0, count: 8), ns = [Int](repeating: 0, count: 8)
                    var novs = [Double](repeating: 0, count: nb)
                    for b in 2..<(nb - 1) {
                        let nov = abs((e[b] + e[b + 1]) - (e[b - 1] + e[b - 2])) / 2 + 0.5 * abs((l[b] + l[b + 1]) - (l[b - 1] + l[b - 2])) / 2
                        sums[b % 8] += nov; ns[b % 8] += 1; novs[b] = nov
                    }
                    // Sections: bars where the music changes far more than usual (a local peak, 1σ above the mean).
                    let nm = novs.reduce(0, +) / Double(max(1, nb - 3))
                    let nsd = (novs[2..<(nb - 1)].reduce(0) { $0 + ($1 - nm) * ($1 - nm) } / Double(max(1, nb - 3))).squareRoot()
                    for b in 2..<(nb - 1) where novs[b] > nm + nsd && novs[b] >= novs[b - 1] && novs[b] >= (b + 1 < nb ? novs[b + 1] : 0) {
                        sections.append(start + (d0 + Double(b) * barH) * hopS)
                    }
                    let avg = (0..<8).map { ns[$0] > 0 ? sums[$0] / Double(ns[$0]) : 0 }
                    let k = avg.indices.max { avg[$0] < avg[$1] } ?? 0
                    let mean = avg.reduce(0, +) / 8
                    phraseSure = min(1, max(0, (avg[k] - mean) / (mean + 1e-9)))
                    phrase = start + (d0 + Double(k) * barH) * hopS
                }
            }
            func t(_ i: Int) -> Double { start + Double(i) * hopS }
            var f = Features(beat: beat, downbeat: down, bpm: bpm, confidence: conf, firstSound: t(first), bodyStart: t(bodyStart),
                             bodyEnd: t(bodyEnd), steady: steady && beat > 0, introDb: introDb)
            f.phrase = phrase; f.phraseSure = phraseSure; f.loudDb = ref
            f.onset = onset.map(Float.init); f.hop = hopS
            f.sections = sections
            f.lastSound = t(all.lastIndex { 10 * log10(Double($0) + 1e-12) > ref - 30 } ?? (count - 1))
            f.meter = beat > 0 ? meter : 4; f.accents = accents
            // A second's level, every second (the smoothing runs over the second before each point).
            f.levels = (0..<Int(Double(count) * hopS)).map { s in Float(db[min(count - 1, Int((Double(s + 1) / hopS).rounded()) - 1)] - ref) }
            return f
        }
    }
}
